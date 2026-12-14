import Foundation
import XCTest
@testable import Tollwall

/// Signed user ids, manage sessions, event caps: the same contract as the Android SDK 0.2.0.
final class SignedIdsTests: XCTestCase {
    private let header = "X-Tollwall-User-Signature"
    private let signed = "\"environment\":\"test\",\"signed_user_ids_required\":true"

    // MARK: manage sessions

    func testManageURLForAnAnonymousCustomer() async throws {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        let url = try await core.manageSubscriptionsURL()
        XCTAssertEqual(url, "https://pay.tollwall.com/manage/ms_abc")
        let request = try XCTUnwrap(h.http.lastRequest)
        XCTAssertEqual(request.method, "POST")
        XCTAssertTrue(request.url.contains("/v1/sdk/customers/%24tw_anon%3A"))
        XCTAssertTrue(request.url.hasSuffix("/manage-session"))
        XCTAssertNil(request.headers[header])
    }

    func testManageURLNeedsASignatureForASignedInCustomer() async throws {
        let h = Harness()
        let core = h.core(userId: "user_1")
        await core.waitUntilIdle()
        do {
            _ = try await core.manageSubscriptionsURL()
            XCTFail("expected a signature error")
        } catch let e as TollwallError {
            XCTAssertEqual(e.code, "user_signature_required")
            XCTAssertTrue(e.isUserSignatureError)
            XCTAssertTrue(e.isUserSignatureMissing)
            XCTAssertTrue(e.message.contains("your server"))
        }
        h.http.set { $0.signatures = ["user_1": "abc123"] }
        core.identify("user_1", attributes: [:], userSignature: "abc123")
        await core.waitUntilIdle()
        let url = try await core.manageSubscriptionsURL()
        XCTAssertEqual(url, "https://pay.tollwall.com/manage/ms_abc")
        XCTAssertEqual(h.http.lastRequest?.headers[header], "abc123")
    }

    func testManageURLFailsCleanlyOffline() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        h.http.set { $0.offline = true }
        await assertThrowsCode("network") { _ = try await core.manageSubscriptionsURL() }
    }

    func testManageTargetFollowsWhereTheCustomerBought() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        XCTAssertEqual(core.manageTarget(), .web) // nothing bought
        h.http.set { $0.customerBody = $0.pro }
        _ = await core.refreshCustomer(force: true)
        XCTAssertEqual(core.manageTarget(), .web) // test store
        h.http.set { $0.customerBody = $0.pro.replacingOccurrences(of: "\"store\":\"test\"", with: "\"store\":\"app_store\"") }
        _ = await core.refreshCustomer(force: true)
        XCTAssertEqual(core.manageTarget(), .appStore)
    }

    // MARK: signatures

    func testSignatureFromLogInIsSentWithEveryRequestForThatCustomer() async throws {
        let h = Harness()
        h.http.set { $0.signatures = ["user_1": "sig_1"] }
        let core = h.core()
        await core.waitUntilIdle()
        XCTAssertFalse(h.http.allRequests.contains { $0.headers[header] != nil }, "anonymous requests carry no signature")
        let before = h.http.allRequests.count

        core.identify("user_1", attributes: [:], userSignature: "sig_1")
        await core.waitUntilIdle()
        _ = try await core.customerInfo(forceRefresh: true)
        _ = try await core.restore()
        let session = await h.openPaywall(core)
        session.purchase("pro_yearly")
        await core.waitUntilIdle()
        session.confirmTestPurchase(simulate: true)
        await core.waitUntilIdle()
        core.flushSoon(0)
        await core.waitUntilIdle()

        let after = h.http.allRequests.dropFirst(before).filter { !$0.url.hasSuffix("/config") }
        let paths = Set(after.map { h.http.path($0) })
        for expected in ["/identify", "/customers/user_1", "/restore", "/checkout", "/purchases/test", "/events"] {
            XCTAssertTrue(paths.contains(expected), "\(expected) was called")
        }
        for request in after { XCTAssertEqual(request.headers[header], "sig_1", request.url) }
        XCTAssertEqual(h.featureRuns, 1)

        // It survives a restart, and a sign-out forgets it.
        let restarted = h.core(userId: "user_1")
        await restarted.waitUntilIdle()
        _ = try await restarted.customerInfo(forceRefresh: true)
        XCTAssertEqual(h.http.lastRequest?.headers[header], "sig_1")
        restarted.reset()
        await restarted.waitUntilIdle()
        XCTAssertNil(h.http.allRequests.last { $0.url.contains("/customers/") }?.headers[header])
    }

    func testProviderSuppliesTheSignatureOnce() async throws {
        let h = Harness()
        h.http.set {
            $0.signatures = ["user_1": "from_server"]
            $0.requireSignatures = true
        }
        let asked = Counter()
        let core = h.core(userId: "user_1", options: TollwallOptions(userSignatureProvider: { id in
            asked.increment()
            return id == "user_1" ? "from_server" : nil
        }))
        await core.waitUntilIdle()
        _ = try await core.customerInfo(forceRefresh: true)
        XCTAssertEqual(asked.value, 1)
        XCTAssertEqual(h.http.lastRequest?.headers[header], "from_server")
        XCTAssertEqual(core.userId(), "user_1")
        XCTAssertNotNil(h.published)
    }

    func testAnonymousCustomersNeverAskTheProvider() async throws {
        let h = Harness()
        let asked = Counter()
        let core = h.core(options: TollwallOptions(userSignatureProvider: { _ in asked.increment(); return "x" }))
        await core.waitUntilIdle()
        _ = try await core.customerInfo(forceRefresh: true)
        _ = try await core.manageSubscriptionsURL()
        XCTAssertEqual(asked.value, 0)
        XCTAssertFalse(h.http.allRequests.contains { $0.headers[header] != nil })
    }

    func testRejectedSignatureKeepsCachedEntitlements() async throws {
        let h = Harness()
        h.http.set {
            $0.signatures = ["user_1": "good"]
            $0.customerBody = $0.pro
        }
        let core = h.core()
        await core.waitUntilIdle()
        core.identify("user_1", attributes: [:], userSignature: "good")
        await core.waitUntilIdle()
        XCTAssertTrue(core.activeEntitlements().contains("pro"))

        // The server rotates the signing secret: the stored signature is now wrong.
        h.http.set { $0.signatures = ["user_1": "rotated"] }
        h.now += 10 * 60
        let info = try await core.customerInfo(forceRefresh: true) // falls back to the cache
        XCTAssertEqual(info.activeEntitlements, ["pro"])
        h.register(core, "add_server", ["server_count": 9])
        await core.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 1)
        XCTAssertTrue(h.presented.isEmpty)
        do {
            _ = try await core.restore()
            XCTFail("expected a signature error")
        } catch let e as TollwallError {
            XCTAssertEqual(e.code, "invalid_user_signature")
            XCTAssertFalse(e.isUserSignatureMissing)
        }
        XCTAssertTrue(core.activeEntitlements().contains("pro"))
    }

    func testWithoutACacheASignatureErrorIsTyped() async throws {
        let h = Harness()
        h.http.set { $0.requireSignatures = true }
        let core = h.core(userId: "user_1")
        await core.waitUntilIdle()
        await assertThrowsCode("user_signature_required") { _ = try await core.customerInfo(forceRefresh: false) }
        // The identify stays pending and goes through once a signature is there.
        h.http.set { $0.signatures = ["user_1": "late"] }
        core.identify("user_1", attributes: [:], userSignature: "late")
        await core.waitUntilIdle()
        XCTAssertEqual(h.http.allRequests.last { $0.url.hasSuffix("/identify") }?.headers[header], "late")
        _ = try await core.customerInfo(forceRefresh: false)
    }

    func testRequiredSignaturesWithoutOneUseTheCacheAndSendNothing() async throws {
        let h = Harness()
        h.http.set {
            $0.configBody = $0.configBody.replacingOccurrences(of: "\"environment\":\"test\"", with: self.signed)
            $0.requireSignatures = true
            $0.signatures = ["user_1": "good"]
            $0.customerBody = $0.pro
        }
        let first = h.core()
        await first.waitUntilIdle()
        first.identify("user_1", attributes: [:], userSignature: "good")
        await first.waitUntilIdle()
        XCTAssertTrue(first.activeEntitlements().contains("pro"))

        // Next start: the app has no signature at hand. Simulate by dropping it from storage.
        let saved = try XCTUnwrap(h.store.read("identity.json"))
        XCTAssertTrue(saved.contains("\"user_signature\":\"good\""))
        h.store.write("identity.json", saved.replacingOccurrences(of: "\"user_signature\":\"good\"", with: "\"user_signature\":null"))
        h.now += 10 * 60
        func customerCalls() -> Int { h.http.allRequests.filter { $0.url.contains("/customers/") || $0.url.hasSuffix("/identify") }.count }
        let before = customerCalls()
        let restarted = h.core()
        await restarted.waitUntilIdle()
        XCTAssertEqual(restarted.userId(), "user_1")
        XCTAssertTrue(restarted.activeEntitlements().contains("pro"))
        h.register(restarted, "add_server", ["server_count": 9])
        await restarted.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 1)
        XCTAssertEqual(customerCalls(), before)
        let info = try await restarted.customerInfo(forceRefresh: true)
        XCTAssertEqual(info.activeEntitlements, ["pro"])
    }

    func testFirstLaunchStillFailsOpenWhenSignaturesAreRequired() async {
        let h = Harness()
        h.http.set {
            $0.offline = true
            $0.requireSignatures = true
        }
        let core = h.core(userId: "user_1")
        h.register(core, "add_server", ["server_count": 50])
        await core.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 1)
    }

    func testSwitchingCustomersDropsTheSignature() async {
        let h = Harness()
        h.http.set { $0.signatures = ["user_1": "sig_1"] }
        let core = h.core()
        await core.waitUntilIdle()
        core.identify("user_1", attributes: [:], userSignature: "sig_1")
        await core.waitUntilIdle()
        core.identify("user_2", attributes: [:], userSignature: nil)
        await core.waitUntilIdle()
        let second = h.http.allRequests.last { $0.url.hasSuffix("/identify") }
        XCTAssertEqual(JSON.parseObject(second?.body)?.string("app_user_id"), "user_2")
        XCTAssertNil(second?.headers[header])
    }

    // MARK: caps

    func testDroppedEventsAreNeverRetried() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        h.http.set { $0.eventsStatus = 202 }
        for _ in 0 ..< 3 { core.track("paywall_open", userId: nil, fields: [:]) }
        await core.waitUntilIdle()
        XCTAssertEqual(core.pendingEventCount, 0)
        let calls = h.http.count("POST", "/events")
        h.http.set { $0.eventsStatus = 200 }
        core.track("paywall_close", userId: nil, fields: [:])
        await core.waitUntilIdle()
        XCTAssertEqual(h.http.count("POST", "/events"), calls + 1)
        XCTAssertEqual(h.http.bodies("/events").last?.list("events").count, 1)
    }

    func testOversizedParamsAreLeftOutAndBatchesStaySmall() async {
        let h = Harness()
        h.http.set { $0.offline = true }
        let core = h.core()
        await core.waitUntilIdle()
        core.track("placement_registered", userId: nil, fields: ["placement": .string("p"), "params": .object(["blob": .string(String(repeating: "x", count: 2000))])])
        core.track("placement_registered", userId: nil, fields: ["placement": .string("q"), "params": .object(["n": .number(2)])])
        await core.waitUntilIdle()
        h.http.set { $0.offline = false }
        h.now += 60
        core.track("paywall_open", userId: nil, fields: [:])
        await core.waitUntilIdle()
        let sent = h.http.accepted()
        XCTAssertEqual(sent.count, 3)
        XCTAssertNil(sent[0]["params"])
        XCTAssertEqual(sent[1]["params"], .object(["n": .number(2)]))
        for request in h.http.allRequests where request.url.hasSuffix("/events") {
            XCTAssertLessThan(request.body?.utf8.count ?? 0, 128 * 1024)
        }

        // The byte bound splits what the count bound would allow.
        let queue = EventQueue(store: MemoryStore(), clock: { Date(timeIntervalSince1970: 0) })
        for i in 0 ..< 10 { queue.add(userId: "u", event: .object(["name": .string("e\(i)"), "pad": .string(String(repeating: "y", count: 900))])) }
        XCTAssertEqual(queue.peek(max: 50, maxBytes: 100_000)?.entries.count, 10)
        XCTAssertEqual(queue.peek(max: 50, maxBytes: 3000)?.entries.count, 3)
        XCTAssertEqual(queue.peek(max: 50, maxBytes: 10)?.entries.count, 1)
    }

    func testEmptyCustomerAtTheCapMeansNoEntitlements() async throws {
        let h = Harness()
        h.http.set { $0.customerBody = "{\"entitlements\":{},\"active_entitlements\":[],\"purchases\":[]}" }
        let core = h.core()
        await core.waitUntilIdle()
        let info = try await core.customerInfo(forceRefresh: false)
        XCTAssertEqual(info.appUserId, core.userId())
        XCTAssertTrue(info.activeEntitlements.isEmpty)
        h.register(core, "add_server", ["server_count": 2])
        await core.waitUntilIdle()
        XCTAssertEqual(h.presented.count, 1)
        XCTAssertEqual(core.session(h.presented.first)?.state, .idle(nil))
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.locked { n } }
    func increment() { lock.locked { n += 1 } }
}
