import StoreKit
import StoreKitTest
import XCTest
@testable import Tollwall

/// The SDK's StoreKit 2 code against Xcode's local StoreKit testing (`Sample.storekit`). These run
/// inside the sample app (StoreKit testing needs an app process), on the iOS simulator.
///
/// Transactions signed by local StoreKit testing are refused by TollWall's server (it accepts only
/// Apple-signed sandbox and production data), so the API is scripted here: these tests cover the
/// device side (purchase outcomes, the signed transaction, the account token, finishing,
/// entitlements) and what the engine sends to `/v1/sdk/receipts`.
final class StoreKitHostedTests: XCTestCase {
    private var session: SKTestSession!
    private let client = StoreKit2Client(log: .none)
    private let yearly = "com.tollwall.sample.pro.yearly"
    private let lifetime = "com.tollwall.sample.pro.lifetime"

    override func setUp() async throws {
        session = try SKTestSession(configurationFileNamed: "Sample")
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
        // The simulator's StoreKit daemon can take a moment to pick up the configuration.
        for _ in 0 ..< 20 {
            if let products = try? await Product.products(for: [yearly, lifetime]), products.count == 2 { return }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw XCTSkip("Local StoreKit testing returned no products in this environment (Sample.storekit not served)")
    }

    override func tearDown() {
        session?.clearTransactions()
        session = nil
    }

    private func payload(_ jws: String) throws -> JSON {
        let part = String(jws.split(separator: ".")[1])
        let base64 = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            + String(repeating: "=", count: (4 - part.count % 4) % 4)
        return try XCTUnwrap(Data(base64Encoded: base64).flatMap { JSON.parse($0) })
    }

    func testProductsLoad() async throws {
        let products = try await Product.products(for: [yearly, lifetime])
        XCTAssertEqual(Set(products.map(\.id)), [yearly, lifetime])
    }

    func testPurchaseReturnsASignedTransactionWithTheAccountToken() async throws {
        let token = AppAccountToken.uuid(for: "user_1")
        let outcome = try await client.purchase(productId: yearly, appAccountToken: token)
        guard case let .purchased(transaction) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(transaction.productId, yearly)
        XCTAssertEqual(transaction.signedTransaction.split(separator: ".").count, 3, "a compact JWS")
        let claims = try payload(transaction.signedTransaction)
        XCTAssertEqual(claims.string("appAccountToken")?.lowercased(), token.uuidString.lowercased())
        XCTAssertEqual(claims.string("productId"), yearly)

        let unfinished = await client.unfinished()
        XCTAssertTrue(unfinished.contains { $0.id == transaction.id })
        await transaction.finish()
        let after = await client.unfinished()
        XCTAssertFalse(after.contains { $0.id == transaction.id })
        let entitlements = await client.currentEntitlements()
        XCTAssertTrue(entitlements.contains { $0.productId == yearly })
    }

    func testAskToBuyIsPending() async throws {
        session.askToBuyEnabled = true
        let outcome = try await client.purchase(productId: lifetime, appAccountToken: UUID())
        guard case .pending = outcome else { return XCTFail("\(outcome)") }
    }

    func testUnknownProductIsReported() async throws {
        do {
            _ = try await client.purchase(productId: "com.tollwall.sample.nope", appAccountToken: UUID())
            XCTFail("expected an error")
        } catch let e as TollwallError {
            XCTAssertEqual(e.code, "product_not_found")
        }
    }

    func testEngineBuysThroughStoreKitAndSubmitsTheTransaction() async throws {
        let api = ScriptedAPI(appStoreId: yearly)
        let core = Core(
            apiKey: "tw_pk_test_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", options: TollwallOptions(), store: MemoryStore(), http: api,
            clock: { Date() }, sleeper: { _ in }, main: { $0() }, deviceProvider: { [:] }, clientHeaders: [:], log: .none,
            requestedUserId: "user_1", appStore: client, infoChanged: { _ in }, delegateProvider: { nil }
        )
        core.start()
        await core.waitUntilIdle()
        let info = try await core.purchase("pro_yearly", ui: nil)
        XCTAssertTrue(info.activeEntitlements.contains("pro"))
        let receipt = try XCTUnwrap(api.receipts.first)
        XCTAssertEqual(receipt.string("app_user_id"), "user_1")
        XCTAssertEqual(receipt.string("store"), "app_store")
        let claims = try payload(try XCTUnwrap(receipt.string("signed_transaction")))
        XCTAssertEqual(claims.string("appAccountToken")?.lowercased(), AppAccountToken.uuid(for: "user_1").uuidString.lowercased())
        let unfinished = await client.unfinished()
        XCTAssertTrue(unfinished.isEmpty, "finished once TollWall recorded it")
        core.stop()
    }

    func testRestoreSubmitsCurrentEntitlementsFirst() async throws {
        guard case let .purchased(transaction) = try await client.purchase(productId: lifetime, appAccountToken: UUID()) else {
            return XCTFail("purchase failed")
        }
        await transaction.finish()
        let api = ScriptedAPI(appStoreId: yearly)
        let core = Core(
            apiKey: "tw_pk_test_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", options: TollwallOptions(), store: MemoryStore(), http: api,
            clock: { Date() }, sleeper: { _ in }, main: { $0() }, deviceProvider: { [:] }, clientHeaders: [:], log: .none,
            requestedUserId: "user_1", appStore: client, infoChanged: { _ in }, delegateProvider: { nil }
        )
        core.start()
        await core.waitUntilIdle()
        _ = try await core.restore()
        XCTAssertEqual(api.paths.filter { $0 == "/receipts" || $0 == "/restore" }, ["/receipts", "/restore"])
        core.stop()
    }
}

/// A minimal scripted TollWall API: one App Store product, and a customer who becomes pro once a
/// receipt arrives.
private final class ScriptedAPI: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let appStoreId: String
    private var pro = false
    private(set) var receipts: [JSON] = []
    private(set) var paths: [String] = []

    init(appStoreId: String) { self.appStoreId = appStoreId }

    func execute(_ request: HTTPRequest) async throws -> HTTPResponse {
        lock.lock()
        defer { lock.unlock() }
        let path = String(URL(string: request.url)!.path.dropFirst("/v1/sdk".count))
        paths.append(path)
        if path == "/receipts", let body = JSON.parseObject(request.body) {
            receipts.append(body)
            pro = true
        }
        if path == "/config" {
            return HTTPResponse(status: 200, body: """
            {"environment":"test","entitlements":[{"identifier":"pro","name":"Pro"}],
             "products":[{"identifier":"pro_yearly","name":"Pro yearly","type":"subscription","entitlements":["pro"],
                          "stores":["app_store"],"app_store_product_id":"\(appStoreId)"}],
             "offerings":[],"paywalls":[],"placements":[]}
            """)
        }
        if path == "/events" { return HTTPResponse(status: 200, body: "{\"accepted\":1}") }
        let entitlements = pro
            ? "{\"pro\":{\"active\":true,\"product_identifier\":\"pro_yearly\",\"store\":\"app_store\",\"period_type\":\"normal\",\"purchased_at\":null,\"expires_at\":null,\"will_renew\":true}}"
            : "{}"
        return HTTPResponse(status: 200, body: "{\"app_user_id\":\"user_1\",\"environment\":\"test\",\"entitlements\":\(entitlements),\"active_entitlements\":\(pro ? "[\"pro\"]" : "[]"),\"purchases\":[]}")
    }
}
