import Foundation
import XCTest
@testable import Tollwall

let testKey = "tw_pk_test_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

/// A scripted TollWall API.
final class FakeHTTP: HTTPTransport, @unchecked Sendable {
    let lock = NSLock()
    let free = TestFiles.read("live/customer_free.json")
    let pro = TestFiles.read("live/customer_pro.json")

    var offline = false
    var configBody = TestFiles.read("live/config.json")
    var configEtag = "\"v1\""
    var customerBody: String
    var checkoutResponse = HTTPResponse(status: 200, body: TestFiles.read("live/checkout_test.json"))
    /// Valid user signatures by customer id. A wrong signature is always refused.
    var signatures: [String: String] = [:]
    /// The project setting "require signed user ids".
    var requireSignatures = false
    /// How the events route answers: 200, or 202 with dropped events (daily cap).
    var eventsStatus = 200
    /// When set, the customer becomes entitled after this many more customer reads.
    var proAfterReads = -1
    /// How `/receipts` answers; nil = record the purchase (the customer becomes pro).
    var receiptsError: HTTPResponse?
    private(set) var requests: [HTTPRequest] = []
    private(set) var acceptedEvents: [JSON] = []

    init() { customerBody = free }

    func set(_ body: (FakeHTTP) -> Void) { lock.locked { body(self) } }

    func path(_ request: HTTPRequest) -> String {
        let p = URLComponents(string: request.url)?.percentEncodedPath ?? ""
        return p.hasPrefix("/v1/sdk") ? String(p.dropFirst("/v1/sdk".count)) : p
    }

    func count(_ method: String, _ prefix: String) -> Int {
        lock.locked { requests.filter { $0.method == method && path($0).hasPrefix(prefix) }.count }
    }

    func bodies(_ prefix: String) -> [JSON] {
        lock.locked { requests.filter { path($0).hasPrefix(prefix) }.compactMap { JSON.parseObject($0.body) } }
    }

    var lastRequest: HTTPRequest? { lock.locked { requests.last } }
    var allRequests: [HTTPRequest] { lock.locked { requests } }

    /// The events the server accepted, in order.
    func accepted() -> [JSON] { lock.locked { acceptedEvents.flatMap { $0.list("events") } } }

    func eventNames() -> [String] {
        lock.locked { acceptedEvents.flatMap { $0.list("events") }.compactMap { $0.string("name") } }
    }

    func execute(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let response = lock.locked({ handle(request) }) else { throw NetworkError(reason: "offline") }
        return response
    }

    func error(_ status: Int, _ code: String) -> HTTPResponse {
        HTTPResponse(status: status, body: "{\"error\":{\"code\":\"\(code)\",\"message\":\"\(code)\"}}")
    }

    /// Under the lock. Nil = offline.
    private func handle(_ request: HTTPRequest) -> HTTPResponse? {
        requests.append(request)
        if offline { return nil }
        if request.headers["Authorization"] != "Bearer \(testKey)" { return error(401, "unauthorized") }
        let path = self.path(request)
        let body = JSON.parseObject(request.body)
        var userId = body?.string("app_user_id")
        if userId == nil, path.hasPrefix("/customers/") {
            userId = path.split(separator: "/").dropFirst().first.map { String($0).removingPercentEncoding ?? String($0) }
        }
        let named = userId != nil && !userId!.hasPrefix("$tw_anon:")
        let signature = request.headers["X-Tollwall-User-Signature"]
        let trusted = !named || (signature != nil && signature == signatures[userId!])
        if named, path != "/events" {
            if let signature, signature != signatures[userId!] { return error(401, "invalid_user_signature") }
            if signature == nil, requireSignatures { return error(401, "user_signature_required") }
        }
        switch true {
        case path.hasSuffix("/manage-session") && request.method == "POST":
            return trusted
                ? HTTPResponse(status: 201, body: "{\"url\":\"https://pay.tollwall.com/manage/ms_abc\",\"expires_at\":\"2026-12-13T21:00:00.000Z\"}")
                : error(403, "user_signature_required")
        case path == "/config":
            if request.headers["If-None-Match"] == configEtag { return HTTPResponse(status: 304) }
            return HTTPResponse(status: 200, headers: ["etag": configEtag], body: configBody)
        case path.hasPrefix("/customers/") && request.method == "GET":
            if proAfterReads == 0 { customerBody = pro }
            if proAfterReads >= 0 { proAfterReads -= 1 }
            return HTTPResponse(status: 200, body: customerBody)
        case path.hasPrefix("/customers/") || path == "/identify" || path == "/restore":
            return HTTPResponse(status: 200, body: customerBody)
        case path == "/checkout":
            return checkoutResponse
        case path == "/purchases/test":
            if body?.string("outcome") == "success" { customerBody = pro }
            return HTTPResponse(status: 200, body: customerBody)
        case path == "/receipts":
            if let receiptsError { return receiptsError }
            customerBody = pro.replacingOccurrences(of: "\"store\":\"test\"", with: "\"store\":\"app_store\"")
            return HTTPResponse(status: 200, body: customerBody)
        case path == "/events":
            if eventsStatus >= 400 { return error(eventsStatus, eventsStatus == 429 ? "rate_limited" : "invalid_request") }
            acceptedEvents.append(body ?? .object([:]))
            let n = body?.list("events").count ?? 0
            return eventsStatus == 202
                ? HTTPResponse(status: 202, body: "{\"accepted\":0,\"dropped\":\(n)}")
                : HTTPResponse(status: 200, body: "{\"accepted\":\(n)}")
        default:
            return error(404, "not_found")
        }
    }
}

/// A scripted StoreKit.
final class FakeAppStore: AppStoreClient, @unchecked Sendable {
    let lock = NSLock()
    var outcome: StorePurchaseOutcome?
    var purchaseError: TollwallError?
    var entitlements: [StoreTransaction] = []
    var unfinishedTransactions: [StoreTransaction] = []
    var syncCount = 0
    var purchases: [(productId: String, token: UUID)] = []
    var finished: [String] = []
    private var continuation: AsyncStream<StoreTransaction>.Continuation?

    func transaction(_ id: String, product: String = "com.example.pro.yearly") -> StoreTransaction {
        StoreTransaction(id: id, productId: product, signedTransaction: "eyJhbGciOiJFUzI1NiJ9.jws-\(id).sig") { [weak self] in
            self?.lock.locked { self?.finished.append(id) }
        }
    }

    func purchase(productId: String, appAccountToken: UUID) async throws -> StorePurchaseOutcome {
        let (outcome, error): (StorePurchaseOutcome?, TollwallError?) = lock.locked {
            purchases.append((productId, appAccountToken))
            return (self.outcome, purchaseError)
        }
        if let error { throw error }
        return outcome ?? .canceled
    }

    func currentEntitlements() async -> [StoreTransaction] { lock.locked { entitlements } }
    func unfinished() async -> [StoreTransaction] { lock.locked { unfinishedTransactions } }
    func sync() async throws { lock.locked { syncCount += 1 } }

    func updates() -> AsyncStream<StoreTransaction> {
        AsyncStream { continuation in lock.locked { self.continuation = continuation } }
    }

    /// Delivers a transaction through `Transaction.updates`.
    func deliver(_ transaction: StoreTransaction) { lock.locked { continuation }?.yield(transaction) }

    var finishedIds: [String] { lock.locked { finished } }
}

final class RecordingDelegate: TollwallDelegate {
    let lock = NSLock()
    private var log: [String] = []
    var calls: [String] { lock.locked { log } }
    private func add(_ s: String) { lock.locked { log.append(s) } }

    func tollwallDidPresentPaywall(_ paywall: PaywallInfo) { add("presented") }
    func tollwallDidDismissPaywall(_ paywall: PaywallInfo, result: PaywallResult) { add("dismissed:\(result.rawValue)") }
    func tollwallDidStartPurchase(productIdentifier: String) { add("started:\(productIdentifier)") }
    func tollwallDidCompletePurchase(productIdentifier: String, customerInfo: CustomerInfo) { add("completed:\(productIdentifier)") }
    func tollwallDidCancelPurchase(productIdentifier: String) { add("canceled:\(productIdentifier)") }
    func tollwallDidFailPurchase(productIdentifier: String, error: TollwallError) { add("failed:\(error.code)") }
    func tollwallDidRestore(customerInfo: CustomerInfo) { add("restored") }
}

/// One engine on scripted network, disk, clock and App Store. The main thread is inline.
final class Harness: @unchecked Sendable {
    let lock = NSLock()
    let store = MemoryStore()
    let http = FakeHTTP()
    let appStore = FakeAppStore()
    let delegate = RecordingDelegate()
    let listeners = EventHub()
    private var nowValue = Date(timeIntervalSince1970: 1_800_000_000)
    private var runs = 0
    private var presentedIds: [String] = []
    private var uuid = 0
    private var infoValue: CustomerInfo?
    private var cores: [Core] = []

    var now: Date {
        get { lock.locked { nowValue } }
        set { lock.locked { nowValue = newValue } }
    }

    var featureRuns: Int { lock.locked { runs } }
    var presented: [String] { lock.locked { presentedIds } }
    var published: CustomerInfo? { lock.locked { infoValue } }

    deinit { cores.forEach { $0.stop() } }

    func core(userId: String? = nil, options: TollwallOptions = TollwallOptions(returnURL: "myapp://tollwall"), withAppStore: Bool = false) -> Core {
        let core = Core(
            apiKey: testKey,
            options: options,
            store: store,
            http: http,
            clock: { [weak self] in self?.now ?? Date() },
            sleeper: { _ in await Task.yield() },
            main: { block in block() },
            deviceProvider: { ["platform": .string("ios"), "country": .string("US")] },
            clientHeaders: ["X-Tollwall-Platform": "ios"],
            log: .none,
            requestedUserId: userId,
            appStore: withAppStore ? appStore : nil,
            infoChanged: { [weak self] info in self?.lock.locked { self?.infoValue = info } },
            delegateProvider: { [weak self] in self?.delegate },
            listeners: listeners,
            newUUID: { [weak self] in
                guard let self else { return UUID().uuidString.lowercased() }
                let n = self.lock.locked { () -> Int in self.uuid += 1; return self.uuid }
                return "00000000-0000-4000-8000-" + String(repeating: "0", count: 12 - String(n).count) + String(n)
            }
        )
        lock.locked { cores.append(core) }
        core.start()
        return core
    }

    func presenter() -> PaywallPresenter {
        { [unowned self] session in
            self.lock.locked { self.presentedIds.append(session.id) }
            return true
        }
    }

    func register(_ core: Core, _ placement: String, _ params: [String: Any] = [:]) {
        core.register(placement: placement, params: JSON.object(from: params), presenter: presenter()) { [unowned self] in
            self.lock.locked { self.runs += 1 }
        }
    }

    /// Registers add_server over the free limit and returns the session of the paywall, shown.
    func openPaywall(_ core: Core) async -> PaywallSession {
        register(core, "add_server", ["server_count": 2])
        await core.waitUntilIdle()
        let session = core.session(presented.last)!
        session.attach { _ in }
        session.onPresented()
        return session
    }
}

extension XCTestCase {
    func assertThrowsCode(_ code: String, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("expected a TollwallError \(code)", file: file, line: line)
        } catch let e as TollwallError {
            XCTAssertEqual(e.code, code, file: file, line: line)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }
}
