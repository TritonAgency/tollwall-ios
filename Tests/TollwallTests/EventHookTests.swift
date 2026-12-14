import Foundation
import XCTest
@testable import Tollwall

/// `Tollwall.onEvent` and the Clarity adapter (spec section 8.3).
final class EventHookTests: XCTestCase {

    /// Records the events a listener receives.
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var received: [TollwallEvent] = []
        func add(_ event: TollwallEvent) { lock.locked { received.append(event) } }
        var events: [TollwallEvent] { lock.locked { received } }
        var names: [String] { events.map(\.name) }
        func first(_ name: String) -> TollwallEvent? { events.first { $0.name == name } }
    }

    func testListenerGetsThePurchaseFlowWithProperties() async {
        let h = Harness()
        let recorder = Recorder()
        _ = h.listeners.add(recorder.add)
        let core = h.core()
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        session.purchase("pro_lifetime")
        await core.waitUntilIdle()
        session.confirmTestPurchase(simulate: true)
        await core.waitUntilIdle()

        XCTAssertEqual(recorder.names, [
            "placement_registered", "paywall_open", "purchase_start",
            "entitlements_changed", "purchase_complete", "paywall_close",
        ])
        let open = recorder.first("paywall_open")!
        XCTAssertEqual(open.properties["placement"], "add_server")
        XCTAssertEqual(open.properties["paywall_id"], "pw_nolh65ijvofabsno6wij")
        XCTAssertEqual(open.properties["variant_id"], "var_a")
        XCTAssertEqual(open.properties["environment"], "test")
        XCTAssertEqual(Set(open.properties.keys).subtracting(["rule_id"]), ["placement", "paywall_id", "variant_id", "environment"])
        XCTAssertNil(open.properties["entitlements"])
        XCTAssertNil(open.properties["product_identifier"])

        let complete = recorder.first("purchase_complete")!
        XCTAssertEqual(complete.properties["product_identifier"], "pro_lifetime")
        XCTAssertEqual(complete.properties["entitlements"], "pro")
        XCTAssertEqual(recorder.first("entitlements_changed")?.properties, ["entitlements": "pro", "environment": "test"])

        // No customer id and no rule params reach listeners.
        for event in recorder.events {
            XCTAssertNil(event.properties["app_user_id"])
            XCTAssertNil(event.properties["params"])
            XCTAssertFalse(event.properties.values.contains(core.userId()))
        }
        // The server events are unchanged.
        core.flushSoon(0)
        await core.waitUntilIdle()
        XCTAssertEqual(h.http.eventNames(), ["placement_registered", "paywall_open", "purchase_start", "purchase_complete", "paywall_close"])
    }

    func testCancelStopsTheListener() async {
        let h = Harness()
        let kept = Recorder()
        let dropped = Recorder()
        _ = h.listeners.add(kept.add)
        let subscription = h.listeners.add(dropped.add)
        let core = h.core()
        await core.waitUntilIdle()
        h.register(core, "unknown_placement")
        await core.waitUntilIdle()
        subscription.cancel()
        subscription.cancel() // twice is fine
        h.register(core, "unknown_placement")
        await core.waitUntilIdle()
        XCTAssertEqual(kept.names, ["placement_registered", "placement_registered"])
        XCTAssertEqual(dropped.names, ["placement_registered"])
        XCTAssertEqual(kept.events[0].properties, ["placement": "unknown_placement", "environment": "test"])
    }

    func testEntitlementsChangedOnlyOnAChange() async throws {
        let h = Harness()
        let recorder = Recorder()
        _ = h.listeners.add(recorder.add)
        let core = h.core()
        await core.waitUntilIdle() // first load: free, no event
        _ = try await core.customerInfo(forceRefresh: true) // same set: no event
        XCTAssertFalse(recorder.names.contains("entitlements_changed"))

        h.http.set { $0.customerBody = $0.pro }
        _ = try await core.customerInfo(forceRefresh: true)
        _ = try await core.customerInfo(forceRefresh: true)
        XCTAssertEqual(recorder.names.filter { $0 == "entitlements_changed" }.count, 1)
        XCTAssertEqual(recorder.first("entitlements_changed")?.properties["entitlements"], "pro")

        h.http.set { $0.customerBody = $0.free }
        _ = try await core.customerInfo(forceRefresh: true)
        let changes = recorder.events.filter { $0.name == "entitlements_changed" }
        XCTAssertEqual(changes.count, 2)
        XCTAssertEqual(changes.last?.properties, ["entitlements": "", "environment": "test"])
    }

    func testEntitlementsChangedOnUserSwitch() async throws {
        let h = Harness()
        let recorder = Recorder()
        _ = h.listeners.add(recorder.add)
        let core = h.core()
        await core.waitUntilIdle() // first load: free, no event

        // Signing in to a customer with access is a change.
        h.http.set { $0.customerBody = $0.pro }
        core.identify("user_b", attributes: [:], userSignature: nil)
        await core.waitUntilIdle()
        XCTAssertEqual(recorder.names, ["entitlements_changed"])
        XCTAssertEqual(recorder.first("entitlements_changed")?.properties["entitlements"], "pro")

        // Another customer with the same access: no event.
        core.identify("user_c", attributes: [:], userSignature: nil)
        await core.waitUntilIdle()
        XCTAssertEqual(recorder.names, ["entitlements_changed"])

        // Signing out to a fresh anonymous customer without access is a change.
        h.http.set { $0.customerBody = $0.free }
        core.reset()
        await core.waitUntilIdle()
        XCTAssertEqual(recorder.names, ["entitlements_changed", "entitlements_changed"])
        XCTAssertEqual(recorder.events.last?.properties, ["entitlements": "", "environment": "test"])
    }

    func testFirstLoadFromTheDiskCacheIsNotAChange() async throws {
        let h = Harness()
        h.http.set { $0.customerBody = $0.pro }
        let first = h.core()
        await first.waitUntilIdle()

        let recorder = Recorder()
        _ = h.listeners.add(recorder.add)
        let restarted = h.core()
        await restarted.waitUntilIdle()
        _ = try await restarted.customerInfo(forceRefresh: true)
        XCTAssertFalse(recorder.names.contains("entitlements_changed"))
    }

    func testRestoreCarriesTheEntitlements() async throws {
        let h = Harness()
        let recorder = Recorder()
        let core = h.core()
        await core.waitUntilIdle()
        _ = h.listeners.add(recorder.add)
        h.http.set { $0.customerBody = $0.pro }
        _ = try await core.restore()
        await core.waitUntilIdle()
        XCTAssertEqual(recorder.first("restore")?.properties, ["entitlements": "pro", "environment": "test"])
    }

    func testFacadeOnEventReturnsACancelableSubscription() {
        let recorder = Recorder()
        let subscription = Tollwall.onEvent(recorder.add)
        subscription.cancel()
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testClarityAdapterSetsPrefixedTagsThenSendsTheEvent() {
        var calls: [String] = []
        let clarity = ClarityAdapter(
            sendCustomEvent: { calls.append("event:\($0)") },
            setCustomTag: { calls.append("tag:\($0)=\($1)") }
        )
        let long = String(repeating: "x", count: 300)
        clarity.handle(TollwallEvent(name: "purchase_complete", properties: [
            "placement": "add_server",
            "environment": "live",
            "entitlements": long,
        ]))
        XCTAssertEqual(calls, [
            "tag:tollwall_entitlements=" + String(repeating: "x", count: 255),
            "tag:tollwall_environment=live",
            "tag:tollwall_placement=add_server",
            "event:tollwall_purchase_complete",
        ])

        calls.removeAll()
        clarity.handle(TollwallEvent(name: "paywall_close", properties: [:]))
        XCTAssertEqual(calls, ["event:tollwall_paywall_close"])
    }
}
