import Foundation
import XCTest
@testable import Tollwall

/// The StoreKit 2 flow against a scripted App Store: purchase, receipts, finishing, updates,
/// restore. Runs everywhere; the real StoreKit is covered by StoreKitTests on Apple platforms.
final class AppStoreTests: XCTestCase {
    private let appleId = "com.example.pro.yearly"

    /// pro_yearly is also sold in the App Store.
    private func appStoreHarness() -> Harness {
        let h = Harness()
        h.http.set {
            $0.configBody = $0.configBody.replacingOccurrences(
                of: "\"entitlements\":[\"pro\"],\"stores\":[\"test\"]},{\"identifier\":\"pro_lifetime\"",
                with: "\"entitlements\":[\"pro\"],\"stores\":[\"app_store\",\"test\"],\"app_store_product_id\":\"\(self.appleId)\"},{\"identifier\":\"pro_lifetime\""
            )
        }
        XCTAssertTrue(h.http.configBody.contains(appleId))
        return h
    }

    func testConfigExposesTheAppStoreProductId() {
        let h = appStoreHarness()
        let config = SdkConfig.parse(h.http.configBody)!
        XCTAssertEqual(config.products["pro_yearly"]?.appStoreId, appleId)
        XCTAssertNil(config.products["pro_monthly"]?.appStoreId)
        XCTAssertEqual(config.product(appStoreId: appleId)?.identifier, "pro_yearly")
    }

    func testPaywallPurchaseGoesThroughStoreKitAndIsRecorded() async {
        let h = appStoreHarness()
        h.appStore.outcome = .purchased(h.appStore.transaction("2000000123"))
        let core = h.core(withAppStore: true)
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        session.purchase("pro_yearly")
        await core.waitUntilIdle()

        XCTAssertEqual(session.state, .completed(.purchased))
        XCTAssertEqual(h.featureRuns, 1)
        XCTAssertEqual(h.appStore.purchases.map(\.productId), [appleId])
        XCTAssertEqual(h.appStore.purchases.first?.token, AppAccountToken.uuid(for: core.userId()))
        let receipt = try! XCTUnwrap(h.http.bodies("/receipts").first)
        XCTAssertEqual(receipt.string("store"), "app_store")
        XCTAssertEqual(receipt.string("signed_transaction"), "eyJhbGciOiJFUzI1NiJ9.jws-2000000123.sig")
        XCTAssertEqual(receipt.string("app_user_id"), core.userId())
        XCTAssertNil(receipt["transaction_id"])
        // Attributed to the paywall the purchase was started from.
        XCTAssertEqual(receipt.string("paywall_id"), "pw_nolh65ijvofabsno6wij")
        XCTAssertEqual(receipt.string("placement"), "add_server")
        XCTAssertEqual(receipt.string("variant_id"), "var_a")
        XCTAssertEqual(h.appStore.finishedIds, ["2000000123"]) // finished only after TollWall recorded it
        XCTAssertEqual(h.http.count("POST", "/checkout"), 0)
        XCTAssertEqual(h.delegate.calls, ["presented", "started:pro_yearly", "completed:pro_yearly", "dismissed:purchased"])
        XCTAssertEqual(core.manageTarget(), .appStore)
    }

    func testProductsWithoutAnAppStoreIdUseTheCheckout() async {
        let h = appStoreHarness()
        let core = h.core(withAppStore: true)
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        session.purchase("pro_lifetime")
        await core.waitUntilIdle()
        guard case .awaitingTestConfirmation = session.state else { return XCTFail("\(session.state)") }
        XCTAssertTrue(h.appStore.purchases.isEmpty)
    }

    func testCanceledAndPendingStoreKitPurchases() async {
        let h = appStoreHarness()
        h.appStore.outcome = .canceled
        let core = h.core(withAppStore: true)
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        session.purchase("pro_yearly")
        await core.waitUntilIdle()
        XCTAssertEqual(session.state, .idle(nil))
        XCTAssertTrue(h.delegate.calls.contains("canceled:pro_yearly"))

        h.appStore.lock.locked { h.appStore.outcome = .pending } // Ask to Buy
        session.purchase("pro_yearly")
        await core.waitUntilIdle()
        XCTAssertEqual(session.state, .idle(.purchasePending))
        XCTAssertTrue(h.delegate.calls.contains("failed:purchase_pending"))
        XCTAssertEqual(h.featureRuns, 0)
        XCTAssertEqual(h.http.count("POST", "/receipts"), 0)
    }

    func testOfflineAfterPaymentKeepsTheTransactionUnfinished() async {
        let h = appStoreHarness()
        let transaction = h.appStore.transaction("2000000200")
        h.appStore.outcome = .purchased(transaction)
        let core = h.core(withAppStore: true)
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        h.http.set { $0.offline = true }
        session.purchase("pro_yearly")
        await core.waitUntilIdle()
        XCTAssertEqual(session.state, .idle(.purchasePending))
        XCTAssertTrue(h.appStore.finishedIds.isEmpty)

        // Next launch: StoreKit still has it as unfinished, and it goes through.
        h.http.set { $0.offline = false }
        h.appStore.lock.locked { h.appStore.unfinishedTransactions = [transaction] }
        let restarted = h.core(withAppStore: true)
        await restarted.waitUntilIdle()
        XCTAssertEqual(h.appStore.finishedIds, ["2000000200"])
        XCTAssertTrue(restarted.activeEntitlements().contains("pro"))
    }

    func testRefusedTransactionsAreFinishedOthersAreNot() async {
        let h = appStoreHarness()
        let core = h.core(withAppStore: true)
        await core.waitUntilIdle()

        h.http.set { $0.receiptsError = $0.error(400, "environment_mismatch") }
        do {
            _ = try await core.submitTransaction(h.appStore.transaction("1"), userId: core.userId())
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(core.toPublic(error).code, "environment_mismatch")
        }
        XCTAssertEqual(h.appStore.finishedIds, ["1"]) // never valid here: do not offer it again

        h.http.set { $0.receiptsError = $0.error(400, "store_not_configured") }
        do {
            _ = try await core.submitTransaction(h.appStore.transaction("2"), userId: core.userId())
            XCTFail("expected an error")
        } catch {}
        h.http.set { $0.receiptsError = $0.error(500, "internal") }
        do {
            _ = try await core.submitTransaction(h.appStore.transaction("3"), userId: core.userId())
            XCTFail("expected an error")
        } catch {}
        XCTAssertEqual(h.appStore.finishedIds, ["1"]) // fixable on the server: kept for a retry
    }

    func testTransactionUpdatesAreRecorded() async {
        let h = appStoreHarness()
        let core = h.core(withAppStore: true)
        await core.waitUntilIdle()
        XCTAssertFalse(core.activeEntitlements().contains("pro"))
        // A renewal, an offer code redeemed in the App Store, an approved Ask to Buy...
        h.appStore.deliver(h.appStore.transaction("2000000300"))
        for _ in 0 ..< 200 where h.appStore.finishedIds.isEmpty { await core.waitUntilIdle() }
        XCTAssertEqual(h.appStore.finishedIds, ["2000000300"])
        XCTAssertTrue(core.activeEntitlements().contains("pro"))
        XCTAssertEqual(h.http.bodies("/receipts").first?.string("app_user_id"), core.userId())
        assertNoAttribution(h.http.bodies("/receipts"))
    }

    private func assertNoAttribution(_ receipts: [JSON], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(receipts.isEmpty, file: file, line: line)
        for receipt in receipts {
            for field in ["paywall_id", "placement", "variant_id"] {
                XCTAssertNil(receipt[field], "\(field) sent outside a paywall", file: file, line: line)
            }
        }
    }

    func testObservingCanBeTurnedOff() async {
        let h = appStoreHarness()
        h.appStore.lock.locked { h.appStore.unfinishedTransactions = [h.appStore.transaction("9")] }
        let core = h.core(options: TollwallOptions(observeAppStoreTransactions: false), withAppStore: true)
        await core.waitUntilIdle()
        XCTAssertEqual(h.http.count("POST", "/receipts"), 0)
    }

    func testRestoreSyncsSubmitsEntitlementsThenRestores() async throws {
        let h = appStoreHarness()
        let core = h.core(withAppStore: true)
        await core.waitUntilIdle()
        h.appStore.lock.locked { h.appStore.entitlements = [h.appStore.transaction("10"), h.appStore.transaction("11")] }
        let info = try await core.restore()
        XCTAssertEqual(info.activeEntitlements, ["pro"])
        XCTAssertEqual(h.appStore.lock.locked { h.appStore.syncCount }, 1)
        let order = h.http.allRequests.map { h.http.path($0) }.filter { $0 == "/receipts" || $0 == "/restore" }
        XCTAssertEqual(order, ["/receipts", "/receipts", "/restore"])
        XCTAssertEqual(h.appStore.finishedIds, ["10", "11"])
        assertNoAttribution(h.http.bodies("/receipts"))
    }

    func testTestKeyFallsBackToTheTestStoreWhenStoreKitHasNoProduct() async {
        let h = appStoreHarness()
        h.appStore.purchaseError = TollwallError(code: "product_not_found", message: "The App Store has no product.")
        let core = h.core(withAppStore: true)
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        session.purchase("pro_yearly")
        await core.waitUntilIdle()
        guard case .awaitingTestConfirmation = session.state else { return XCTFail("\(session.state)") }
        XCTAssertEqual(h.http.bodies("/checkout").first?.string("store"), "test")
    }

    func testDirectPurchaseNeedsNoUIForAppStoreProducts() async throws {
        let h = appStoreHarness()
        h.appStore.outcome = .purchased(h.appStore.transaction("2000000400"))
        let core = h.core(withAppStore: true)
        await core.waitUntilIdle()
        let info = try await core.purchase("pro_yearly", ui: nil)
        XCTAssertTrue(info.activeEntitlements.contains("pro"))
        XCTAssertEqual(h.appStore.finishedIds, ["2000000400"])
        assertNoAttribution(h.http.bodies("/receipts"))
        h.appStore.lock.locked { h.appStore.outcome = .canceled }
        await assertThrowsCode("purchase_canceled") { _ = try await core.purchase("pro_yearly", ui: nil) }
    }

    func testAppAccountTokenIsStableAndAValidUUID() {
        let a = AppAccountToken.uuid(for: "user_1")
        XCTAssertEqual(a, AppAccountToken.uuid(for: "user_1"))
        XCTAssertNotEqual(a, AppAccountToken.uuid(for: "user_2"))
        let s = a.uuidString.lowercased()
        XCTAssertEqual(Array(s)[14], "8") // version 8
        XCTAssertTrue("89ab".contains(Array(s)[19])) // RFC 9562 variant
        XCTAssertEqual(Tollwall.appAccountToken(for: "user_1"), a)
        // Pinned, so a change is a deliberate, documented one.
        XCTAssertEqual(s, "c45768dc-4627-8331-8135-0a5ce075a987")
    }
}
