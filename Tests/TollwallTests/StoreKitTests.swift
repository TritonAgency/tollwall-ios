#if canImport(StoreKitTest) && canImport(StoreKit)
import StoreKit
import StoreKitTest
import XCTest
@testable import Tollwall

/// The real StoreKit 2 client against Xcode's local StoreKit testing (`Resources/StoreKit/Tollwall.storekit`).
/// Apple platforms only. Transactions signed by local StoreKit testing are rejected by TollWall's
/// server (it accepts only Apple-signed sandbox and production data), so these tests stop at the
/// device side: purchase outcomes, the JWS, the account token, finishing, entitlements, sync.
@available(iOS 15.0, macOS 12.0, *)
final class StoreKitTests: XCTestCase {
    private var session: SKTestSession!
    private let client = StoreKit2Client(log: .none)
    private let yearly = "com.tollwall.sample.pro.yearly"
    private let lifetime = "com.tollwall.sample.pro.lifetime"

    override func setUpWithError() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Resources", withExtension: nil))
            .appendingPathComponent("StoreKit/Tollwall.storekit")
        session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
    }

    override func tearDown() {
        session?.clearTransactions()
        session = nil
    }

    /// StoreKit testing needs an app process on some systems; skip instead of failing there.
    private func requireProducts() async throws {
        let products = try await Product.products(for: [yearly, lifetime])
        if products.count < 2 { throw XCTSkip("Local StoreKit testing is not available in this test process") }
    }

    func testPurchaseReturnsASignedTransactionWithTheAccountToken() async throws {
        try await requireProducts()
        let token = AppAccountToken.uuid(for: "user_1")
        let outcome = try await client.purchase(productId: yearly, appAccountToken: token)
        guard case let .purchased(transaction) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(transaction.productId, yearly)
        XCTAssertEqual(transaction.signedTransaction.split(separator: ".").count, 3, "a compact JWS")
        // The payload carries the token the SDK set.
        let payload = String(transaction.signedTransaction.split(separator: ".")[1])
        let padded = payload.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            + String(repeating: "=", count: (4 - payload.count % 4) % 4)
        let json = try XCTUnwrap(Data(base64Encoded: padded).flatMap { JSON.parse($0) })
        XCTAssertEqual(json.string("appAccountToken")?.lowercased(), token.uuidString.lowercased())
        XCTAssertEqual(json.string("productId"), yearly)

        let unfinished = await client.unfinished()
        XCTAssertTrue(unfinished.contains { $0.id == transaction.id })
        await transaction.finish()
        let after = await client.unfinished()
        XCTAssertFalse(after.contains { $0.id == transaction.id })
        let entitlements = await client.currentEntitlements()
        XCTAssertTrue(entitlements.contains { $0.productId == yearly })
    }

    func testAskToBuyIsPending() async throws {
        try await requireProducts()
        session.askToBuyEnabled = true
        let outcome = try await client.purchase(productId: lifetime, appAccountToken: UUID())
        guard case .pending = outcome else { return XCTFail("\(outcome)") }
    }

    func testFailedTransactionIsAnError() async throws {
        try await requireProducts()
        session.failTransactionsEnabled = true
        do {
            let outcome = try await client.purchase(productId: lifetime, appAccountToken: UUID())
            XCTFail("expected an error, got \(outcome)")
        } catch let e as TollwallError {
            XCTAssertEqual(e.code, "app_store_error")
        }
    }

    func testUnknownProductIsReported() async throws {
        try await requireProducts()
        do {
            _ = try await client.purchase(productId: "com.tollwall.sample.nope", appAccountToken: UUID())
            XCTFail("expected an error")
        } catch let e as TollwallError {
            XCTAssertEqual(e.code, "product_not_found")
        }
    }

    func testEngineSubmitsTheStoreKitTransaction() async throws {
        try await requireProducts()
        let h = Harness()
        h.http.set {
            $0.configBody = $0.configBody.replacingOccurrences(
                of: "\"entitlements\":[\"pro\"],\"stores\":[\"test\"]},{\"identifier\":\"pro_lifetime\"",
                with: "\"entitlements\":[\"pro\"],\"stores\":[\"app_store\",\"test\"],\"app_store_product_id\":\"\(self.yearly)\"},{\"identifier\":\"pro_lifetime\""
            )
        }
        let core = Core(
            apiKey: testKey, options: TollwallOptions(), store: h.store, http: h.http, clock: { Date() },
            sleeper: { _ in }, main: { $0() }, deviceProvider: { [:] }, clientHeaders: [:], log: .none,
            requestedUserId: "user_1", appStore: client, infoChanged: { _ in }, delegateProvider: { nil }
        )
        core.start()
        await core.waitUntilIdle()
        let info = try await core.purchase("pro_yearly", ui: nil)
        XCTAssertTrue(info.activeEntitlements.contains("pro"))
        let receipt = try XCTUnwrap(h.http.bodies("/receipts").first)
        XCTAssertEqual(receipt.string("app_user_id"), "user_1")
        XCTAssertEqual(receipt.string("signed_transaction")?.split(separator: ".").count, 3)
        let unfinished = await client.unfinished()
        XCTAssertTrue(unfinished.isEmpty, "finished after TollWall recorded it")
        core.stop()
    }
}
#endif
