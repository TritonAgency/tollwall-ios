import Foundation

/// Starts the paywall UI for a session, on the main thread. Returns false when it cannot.
typealias PaywallPresenter = (PaywallSession) -> Bool

/// Shows what a direct `purchase` needs besides StoreKit: the test purchase sheet and the web
/// checkout. Called on the main thread; returns false when nothing can be shown.
typealias CheckoutUIProvider = (PaywallSession) -> Bool

/// Runs a closure on the main thread (tests: inline).
typealias MainExecutor = @Sendable (@escaping () -> Void) -> Void

struct Decision {
    let evaluation: Evaluation
    let paywall: PaywallDef?
    var failedOpen = false
}

enum ManageTarget: Equatable { case appStore, web }

/// Wraps a non-Sendable value that is only touched on the main thread or under a lock.
struct Unchecked<T>: @unchecked Sendable { let value: T }

/// The SDK engine. No UIKit and no StoreKit types: storage, network, clock, the main thread, the
/// App Store and the UI are injected, so everything here runs in unit tests on Linux.
///
/// Threading: mutable state is guarded by `lock`; disk and network run in tasks; delegate calls
/// and feature callbacks run through `main`.
final class Core: @unchecked Sendable {
    static let anonymousPrefix = "$tw_anon:"
    static let fileIdentity = "identity.json"
    static let fileConfig = "config.json"
    static let fileCustomer = "customer.json"
    static let flushAt = 20
    static let flushDelay: TimeInterval = 5
    static let flushBackoff: TimeInterval = 30
    static let maxEventParamsBytes = 1000

    let apiKey: String
    let options: TollwallOptions
    let api: Api
    let log: Log
    let main: MainExecutor
    let appStore: AppStoreClient?
    private let store: KeyValueStore
    private let clock: @Sendable () -> Date
    private let sleeper: @Sendable (TimeInterval) async -> Void
    private let deviceProvider: @Sendable () -> [String: JSON]
    private let requestedUserId: String?
    private let newUUID: @Sendable () -> String
    private let infoChanged: @Sendable (CustomerInfo?) -> Void
    private let delegateProvider: () -> TollwallDelegate?
    let listeners: EventHub

    private let lock = NSLock()
    private let loaded = Latch()
    private let events: EventQueue

    // Guarded by lock.
    private var identity = Identity(appUserId: "", anonymousId: "")
    private var config: SdkConfig?
    private var configEtag: String?
    private var configFetchedAt: Date = .distantPast
    private var customerFetchedAt: Date = .distantPast
    private var info: CustomerInfo?
    private var device: [String: JSON] = [:]
    private var sessions: [String: PaywallSession] = [:]
    private var flushScheduled = false
    private var inFlight = 0
    private var lastFlushFailureAt: Date = .distantPast
    private var warnedSignatureRequired = false
    private var updatesTask: Task<Void, Never>?
    private var trackBuffer: [(userId: String?, event: JSON)] = []
    /// The active entitlements the SDK last saw for the current customer; nil before its first load.
    private var seenEntitlements: Set<String>?

    private let configMutex = AsyncMutex()
    private let customerMutex = AsyncMutex()
    private let identityMutex = AsyncMutex()
    private let flushMutex = AsyncMutex()

    private struct Identity {
        var appUserId: String
        var anonymousId: String
        var aliasPending: String?
        /// The customer's user signature, from logIn or the app's provider. Nil for anonymous ids.
        var userSignature: String?
        var identifyPending = false
        var attributes: [String: JSON] = [:]
        var pendingAttributes: [String: JSON] = [:]
    }

    init(
        apiKey: String,
        options: TollwallOptions,
        store: KeyValueStore,
        http: HTTPTransport,
        clock: @escaping @Sendable () -> Date,
        sleeper: @escaping @Sendable (TimeInterval) async -> Void,
        main: @escaping MainExecutor,
        deviceProvider: @escaping @Sendable () -> [String: JSON],
        clientHeaders: [String: String],
        log: Log,
        requestedUserId: String?,
        appStore: AppStoreClient?,
        infoChanged: @escaping @Sendable (CustomerInfo?) -> Void,
        delegateProvider: @escaping () -> TollwallDelegate?,
        listeners: EventHub = EventHub(),
        newUUID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() }
    ) {
        self.apiKey = apiKey
        self.options = options
        self.store = store
        self.clock = clock
        self.sleeper = sleeper
        self.main = main
        self.deviceProvider = deviceProvider
        self.log = log
        self.requestedUserId = requestedUserId
        self.appStore = appStore
        self.infoChanged = infoChanged
        self.delegateProvider = delegateProvider
        self.listeners = listeners
        self.newUUID = newUUID
        api = Api(http: http, baseURL: options.apiBaseURL, apiKey: apiKey, clientHeaders: clientHeaders, log: log)
        events = EventQueue(store: store, clock: clock)
    }

    var isTestKey: Bool { apiKey.hasPrefix("tw_pk_test_") }

    /// Waits `seconds` (tests: not at all).
    func sleep(_ seconds: TimeInterval) async { await sleeper(seconds) }

    // MARK: - tasks

    /// Runs `operation` in a new task and counts it, so tests can wait until the engine is idle.
    @discardableResult
    func spawn(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        lock.locked { inFlight += 1 }
        return Task {
            await operation()
            self.lock.locked { self.inFlight -= 1 }
        }
    }

    /// Waits until no spawned task is running (tests).
    func waitUntilIdle() async {
        for _ in 0 ..< 100_000 {
            if lock.locked({ inFlight }) == 0 {
                // Give continuations resumed by the last task a chance to spawn more work.
                await Task.yield()
                if lock.locked({ inFlight }) == 0 { return }
            }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 200_000)
        }
    }

    /// Loads the caches from disk, then syncs with the server. Returns immediately.
    func start() {
        if let appStore, options.useAppStore, options.observeAppStoreTransactions {
            // Listen right away: StoreKit delivers updates that arrive while nobody listens later,
            // but Apple asks apps to listen from launch.
            let stream = appStore.updates()
            updatesTask = Task { [weak self] in
                for await transaction in stream {
                    guard let self else { return }
                    self.spawn { await self.submitInBackground(transaction) }
                }
            }
        }
        spawn {
            self.load()
            self.loaded.signal()
            self.log.info("Configured with \(Log.redactKey(self.apiKey))")
            await self.syncIdentity()
            _ = await self.refreshConfig(force: false)
            _ = await self.refreshCustomer(force: false)
            await self.submitUnfinishedTransactions()
            await self.flushEvents()
        }
    }

    func stop() {
        updatesTask?.cancel()
    }

    // MARK: - loading and persistence

    private func load() {
        let deviceInfo = deviceProvider()
        let saved = JSON.parseObject(store.read(Core.fileIdentity))
        var loadedIdentity: Identity
        var switched = false
        if let saved, let savedAnonymous = saved.string("anonymous_id") {
            loadedIdentity = Identity(appUserId: saved.string("app_user_id") ?? savedAnonymous, anonymousId: savedAnonymous)
            loadedIdentity.aliasPending = saved.string("alias_pending")
            loadedIdentity.identifyPending = saved.bool("identify_pending")
            loadedIdentity.userSignature = saved.string("user_signature")
            loadedIdentity.attributes = saved.object("attributes") ?? [:]
            loadedIdentity.pendingAttributes = saved.object("pending_attributes") ?? [:]
        } else {
            let anonymous = Core.anonymousPrefix + newUUID()
            loadedIdentity = Identity(appUserId: anonymous, anonymousId: anonymous)
            switched = true
        }
        let requested = requestedUserId.flatMap { Core.isValidUserId($0) ? $0 : nil }
        if requestedUserId != nil, requested == nil { log.error("Ignoring an invalid appUserId") }
        if let requested, requested != loadedIdentity.appUserId {
            Core.switchUser(&loadedIdentity, to: requested)
            switched = true
        }

        let savedConfig = JSON.parseObject(store.read(Core.fileConfig))
        let parsedConfig = SdkConfig.parse(savedConfig?.string("body"))

        var cached: CustomerInfo?
        var cachedAt = Date.distantPast
        if !switched || requested == nil {
            let savedCustomer = JSON.parseObject(store.read(Core.fileCustomer))
            if let savedCustomer, savedCustomer.string("app_user_id") == loadedIdentity.appUserId {
                cached = CustomerInfo.from(JSON.parseObject(savedCustomer.string("body")))
                cachedAt = Date(timeIntervalSince1970: savedCustomer["fetched_at"]?.doubleValue ?? 0)
            }
        }

        lock.locked {
            device = deviceInfo
            identity = loadedIdentity
            if let parsedConfig {
                config = parsedConfig
                configEtag = savedConfig?.string("etag")
                configFetchedAt = Date(timeIntervalSince1970: savedConfig?["fetched_at"]?.doubleValue ?? 0)
            }
            customerFetchedAt = cached != nil ? cachedAt : .distantPast
            info = cached
            seenEntitlements = cached?.activeEntitlements
        }
        infoChanged(cached)
        if switched { persistIdentity() }
    }

    /// Points `target` at another customer. An anonymous customer is aliased into a named one.
    private static func switchUser(_ target: inout Identity, to appUserId: String) {
        let wasAnonymous = target.appUserId == target.anonymousId
        let toAnonymous = appUserId.hasPrefix(anonymousPrefix)
        if !wasAnonymous {
            // Another named customer: nothing carries over.
            target.attributes = [:]
            target.pendingAttributes = [:]
        }
        target.aliasPending = wasAnonymous && !toAnonymous ? target.anonymousId : nil
        target.userSignature = nil // a signature belongs to one customer id
        target.identifyPending = true
        target.appUserId = appUserId
    }

    private func persistIdentity() {
        let snapshot: JSON = lock.locked {
            var map: [String: JSON] = [
                "app_user_id": .string(identity.appUserId),
                "anonymous_id": .string(identity.anonymousId),
                "identify_pending": .bool(identity.identifyPending),
                "attributes": .object(identity.attributes),
                "pending_attributes": .object(identity.pendingAttributes),
            ]
            map["alias_pending"] = identity.aliasPending.map(JSON.string) ?? .null
            map["user_signature"] = identity.userSignature.map(JSON.string) ?? .null
            return .object(map)
        }
        store.write(Core.fileIdentity, snapshot.stringify())
    }

    // MARK: - identity

    func userId() -> String { lock.locked { identity.appUserId } }

    func waitUntilLoaded() async { await loaded.wait() }

    /// The signature to send for `userId`: none for anonymous ids, otherwise the one given to
    /// logIn or, failing that, whatever the app's provider returns (asked once, then kept).
    func signatureFor(_ userId: String) async -> String? {
        if userId.hasPrefix(Core.anonymousPrefix) { return nil }
        let known: (current: Bool, signature: String?) = lock.locked { (identity.appUserId == userId, identity.userSignature) }
        guard known.current else { return nil }
        if let signature = known.signature { return signature }
        guard let provider = options.userSignatureProvider else { return nil }
        guard let provided = await provider(userId), !provided.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let stored: Bool = lock.locked {
            guard identity.appUserId == userId else { return false }
            identity.userSignature = provided
            return true
        }
        if stored { persistIdentity() }
        return provided
    }

    /// True when the project requires signed ids and there is none for `userId`: the request would
    /// only be refused, so it is not sent and the SDK keeps working from its cache.
    private func blockedWithoutSignature(_ userId: String, _ signature: String?) -> Bool {
        if signature != nil || userId.hasPrefix(Core.anonymousPrefix) { return false }
        let (required, warn): (Bool, Bool) = lock.locked {
            let required = config?.signedUserIdsRequired == true
            let warn = required && !warnedSignatureRequired
            if warn { warnedSignatureRequired = true }
            return (required, warn)
        }
        if warn {
            log.warn("This project requires signed user ids, and there is no user signature for the current customer. "
                + "Pass userSignature to Tollwall.logIn() or set TollwallOptions.userSignatureProvider "
                + "(compute it on your server). Using cached entitlements until then.")
        }
        return required
    }

    /// A refused signature never touches the cache; a stale one from the provider is asked for again.
    private func noteSignatureError(_ userId: String, _ error: Error) {
        guard let e = error as? ApiError, e.isSignatureError else { return }
        log.warn("User signature problem (\(e.code)): cached entitlements are kept")
        if e.code == ApiError.signatureInvalid, options.userSignatureProvider != nil {
            let cleared: Bool = lock.locked {
                guard identity.appUserId == userId, identity.userSignature != nil else { return false }
                identity.userSignature = nil
                return true
            }
            if cleared { persistIdentity() }
        }
    }

    private func signatureRequired() -> ApiError {
        ApiError(status: 401, code: ApiError.signatureRequired, message: "A user signature is required for this customer")
    }

    func identify(_ appUserId: String, attributes: [String: JSON], userSignature: String?) {
        guard Core.isValidUserId(appUserId) else {
            log.error("logIn: invalid appUserId, ignored")
            return
        }
        let cleaned = cleanAttributes(attributes)
        spawn {
            await self.loaded.wait()
            let switched: Bool = self.lock.locked {
                var switched = false
                if self.identity.appUserId != appUserId {
                    Core.switchUser(&self.identity, to: appUserId)
                    switched = true
                    self.customerFetchedAt = .distantPast
                    self.info = nil
                    // seenEntitlements stays: the new customer's first load is compared with what
                    // the app last saw, so a switch that changes access fires entitlements_changed.
                }
                if let userSignature, !userSignature.trimmingCharacters(in: .whitespaces).isEmpty, !appUserId.hasPrefix(Core.anonymousPrefix),
                   self.identity.userSignature != userSignature {
                    self.identity.userSignature = userSignature
                    self.identity.identifyPending = true // tell the server again, now with proof
                }
                self.mergeAttributesLocked(cleaned)
                return switched
            }
            if switched {
                self.store.remove(Core.fileCustomer)
                self.infoChanged(nil)
            }
            self.persistIdentity()
            await self.syncIdentity()
            _ = await self.refreshCustomer(force: false)
        }
    }

    func setAttributes(_ attributes: [String: JSON]) {
        let cleaned = cleanAttributes(attributes)
        guard !cleaned.isEmpty else { return }
        spawn {
            await self.loaded.wait()
            self.lock.locked { self.mergeAttributesLocked(cleaned) }
            self.persistIdentity()
            await self.syncIdentity()
        }
    }

    /// Forgets the current customer and starts a new anonymous one (log out).
    func reset() {
        spawn {
            await self.loaded.wait()
            self.lock.locked {
                let anonymous = Core.anonymousPrefix + self.newUUID()
                self.identity = Identity(appUserId: anonymous, anonymousId: anonymous)
                self.customerFetchedAt = .distantPast
                self.info = nil
                // seenEntitlements stays (see identify): signing out of a paid account is a change.
            }
            self.infoChanged(nil)
            self.store.remove(Core.fileCustomer)
            self.persistIdentity()
            _ = await self.refreshCustomer(force: true)
        }
    }

    private func mergeAttributesLocked(_ attributes: [String: JSON]) {
        for (key, value) in attributes {
            if value.isNull { identity.attributes.removeValue(forKey: key) } else { identity.attributes[key] = value }
            identity.pendingAttributes[key] = value
        }
    }

    /// Attribute values are string, number, boolean or null (null deletes the key).
    private func cleanAttributes(_ attributes: [String: JSON]) -> [String: JSON] {
        var out: [String: JSON] = [:]
        for (key, value) in attributes {
            guard !key.isEmpty, key.count <= 40 else {
                log.warn("Attribute key dropped (1 to 40 characters allowed)")
                continue
            }
            switch value {
            case .null, .bool, .number: out[key] = value
            case let .string(s): out[key] = .string(String(s.prefix(500)))
            default: out[key] = .string(String(value.stringify().prefix(500)))
            }
        }
        return out
    }

    private func syncIdentity() async {
        await identityMutex.run {
            let snapshot: (userId: String, alias: String?, identify: Bool, attributes: [String: JSON]) = lock.locked {
                (identity.appUserId, identity.aliasPending, identity.identifyPending, identity.pendingAttributes)
            }
            if !snapshot.identify, snapshot.attributes.isEmpty { return }
            let signature = await signatureFor(snapshot.userId)
            if blockedWithoutSignature(snapshot.userId, signature) { return } // stays pending
            var done = false
            var body: String?
            do {
                if snapshot.identify {
                    body = try await api.identify(snapshot.userId, anonymousId: snapshot.alias, attributes: snapshot.attributes, signature: signature)
                } else {
                    body = try await api.setAttributes(snapshot.userId, attributes: snapshot.attributes, signature: signature)
                }
                done = true
            } catch let e as ApiError {
                if e.isSignatureError {
                    noteSignatureError(snapshot.userId, e) // stays pending until a signature works
                } else {
                    log.warn("Identity sync rejected: \(e.code)")
                    done = (400 ... 499).contains(e.status) && e.status != 429 // a retry would be rejected again
                }
            } catch {
                log.debug("Identity sync postponed: offline")
            }
            guard done else { return }
            lock.locked {
                guard identity.appUserId == snapshot.userId else { return }
                if snapshot.identify {
                    identity.identifyPending = false
                    identity.aliasPending = nil
                }
                for (key, value) in snapshot.attributes where identity.pendingAttributes[key] == value {
                    identity.pendingAttributes.removeValue(forKey: key)
                }
            }
            persistIdentity()
            if let body { _ = applyCustomer(snapshot.userId, body) }
        }
    }

    // MARK: - config

    func product(_ identifier: String) -> ProductDef? { lock.locked { config?.products[identifier] } }

    /// The App Store product id to buy `identifier` with, when it is sold through the App Store and
    /// StoreKit is available.
    func appStoreProductId(for identifier: String) -> String? {
        guard appStore != nil, options.useAppStore else { return nil }
        return product(identifier)?.appStoreId
    }

    /// Revalidates the project configuration. Returns true when a usable config is in memory.
    @discardableResult
    func refreshConfig(force: Bool) async -> Bool {
        await configMutex.run {
            let (etag, fresh): (String?, Bool) = lock.locked {
                let has = config != nil
                return (has ? configEtag : nil, has && clock().timeIntervalSince(configFetchedAt) < options.configStaleness)
            }
            if fresh, !force { return true }
            do {
                switch try await api.config(etag: etag) {
                case .notModified:
                    let body = JSON.parseObject(store.read(Core.fileConfig))?.string("body")
                    lock.locked { configFetchedAt = clock() }
                    if let body { persistConfig(body, etag: etag) }
                case let .fresh(body, newEtag):
                    if let parsed = SdkConfig.parse(body) {
                        lock.locked {
                            config = parsed
                            configEtag = newEtag
                            configFetchedAt = clock()
                        }
                        persistConfig(body, etag: newEtag)
                    } else {
                        log.warn("The configuration could not be read")
                    }
                }
            } catch let e as ApiError {
                if e.status == 401 { log.error("The API key \(Log.redactKey(apiKey)) was rejected") } else { log.warn("Configuration refresh failed: \(e.code)") }
            } catch {
                log.debug("Configuration refresh failed: offline")
            }
            return lock.locked { config != nil }
        }
    }

    private func persistConfig(_ body: String, etag: String?) {
        let doc: JSON = .object([
            "etag": etag.map(JSON.string) ?? .null,
            "fetched_at": .number(clock().timeIntervalSince1970),
            "body": .string(body),
        ])
        store.write(Core.fileConfig, doc.stringify())
    }

    // MARK: - customer

    var cachedInfo: CustomerInfo? { lock.locked { info } }

    /// Re-reads the customer when the cache is stale (or `force`). Returns the failure, if any.
    @discardableResult
    func refreshCustomer(force: Bool) async -> Error? {
        await customerMutex.run {
            let (userId, fresh): (String, Bool) = lock.locked {
                (identity.appUserId, info != nil && clock().timeIntervalSince(customerFetchedAt) < options.customerInfoStaleness)
            }
            if fresh, !force { return nil }
            let signature = await signatureFor(userId)
            if blockedWithoutSignature(userId, signature) { return signatureRequired() }
            do {
                _ = applyCustomer(userId, try await api.customer(userId, signature: signature))
                return nil
            } catch let e as ApiError {
                if e.isSignatureError { noteSignatureError(userId, e) } else { log.warn("Customer refresh failed: \(e.code)") }
                return e
            } catch {
                log.debug("Customer refresh failed: offline")
                return error
            }
        }
    }

    /// One direct read for `userId`, ignoring staleness. Nil when it fails.
    func fetchCustomer(_ userId: String) async -> CustomerInfo? {
        do {
            return applyCustomer(userId, try await api.customer(userId, signature: await signatureFor(userId)))
        } catch {
            noteSignatureError(userId, error)
            return nil
        }
    }

    func refreshCustomerSoon() {
        spawn { _ = await self.refreshCustomer(force: true) }
    }

    /// Stores a CustomerInfo response for `userId` when that is still the current customer.
    /// Returns the parsed object either way; nil when the body is not a CustomerInfo.
    @discardableResult
    func applyCustomer(_ userId: String, _ body: String) -> CustomerInfo? {
        guard let parsed = CustomerInfo.from(JSON.parseObject(body), fallbackUserId: userId) else { return nil }
        let result: (changed: Bool, entitlementsChanged: Bool)? = lock.locked {
            guard identity.appUserId == userId else { return nil }
            customerFetchedAt = clock()
            let changed = !parsed.sameContent(as: info)
            info = parsed
            let previous = seenEntitlements
            seenEntitlements = parsed.activeEntitlements
            return (changed, previous != nil && previous != parsed.activeEntitlements)
        }
        guard let (changed, entitlementsChanged) = result else { return parsed }
        let doc: JSON = .object(["app_user_id": .string(userId), "fetched_at": .number(clock().timeIntervalSince1970), "body": .string(body)])
        store.write(Core.fileCustomer, doc.stringify())
        infoChanged(parsed)
        if changed { notify { $0.tollwallDidUpdate(customerInfo: parsed) } }
        if entitlementsChanged { emit("entitlements_changed", fields: [:], entitlements: parsed.activeEntitlements) }
        return parsed
    }

    /// Entitlements that grant access right now, from the cache. An entitlement the server reported
    /// as active stays active until its cached expiry plus the offline grace; a fresh answer from
    /// the server always replaces the cache, so the grace only matters while it is unreachable.
    func activeEntitlements() -> Set<String> {
        guard let current = cachedInfo else { return [] }
        let now = clock()
        return Set(current.activeEntitlements.filter { identifier in
            guard let expiresAt = current.entitlements[identifier]?.expiresAt else { return true }
            return now < expiresAt.addingTimeInterval(options.offlineGrace)
        })
    }

    func customerInfo(forceRefresh: Bool) async throws -> CustomerInfo {
        await loaded.wait()
        let failure = await refreshCustomer(force: forceRefresh)
        if let current = cachedInfo { return current }
        throw toPublic(failure ?? NetworkError(reason: "No customer information"))
    }

    /// Restore for the current customer (the app's call, outside a paywall).
    func restore() async throws -> CustomerInfo {
        await loaded.wait()
        let userId = userId()
        do {
            let restored = try await restoreAll(userId)
            track("restore", userId: nil, fields: [:], entitlements: restored.activeEntitlements)
            notify { $0.tollwallDidRestore(customerInfo: restored) }
            return restored
        } catch {
            noteSignatureError(userId, error)
            throw toPublic(error)
        }
    }

    /// `AppStore.sync()`, every current StoreKit entitlement through `/receipts`, then `/restore`
    /// (spec section 4: an iOS SDK submits its entitlements first).
    func restoreAll(_ userId: String) async throws -> CustomerInfo {
        if let appStore, options.useAppStore {
            do {
                try await appStore.sync()
            } catch {
                log.info("AppStore.sync() did not complete (\(error)); using the transactions on this device")
            }
            for transaction in await appStore.currentEntitlements() {
                do {
                    _ = try await submitTransaction(transaction, userId: userId)
                } catch is NetworkError {
                    throw NetworkError(reason: "offline")
                } catch {
                    log.warn("An App Store transaction was not accepted: \(toPublic(error).code)")
                }
            }
        }
        guard let restored = applyCustomer(userId, try await api.restore(userId, signature: await signatureFor(userId))) else {
            throw ApiError(status: 200, code: "internal", message: "Unexpected restore response")
        }
        return restored
    }

    /// Mints a manage link for the current customer (`POST .../manage-session`). The link is
    /// short-lived and binds to the first browser that opens it, so open it right away.
    func manageSubscriptionsURL() async throws -> String {
        await loaded.wait()
        let userId = userId()
        do {
            let url = try await api.manageSession(userId, signature: await signatureFor(userId)).string("url")
            guard let url, PaywallURLs.isHTTPS(url) else { throw ApiError(status: 201, code: "internal", message: "Manage session without a URL") }
            return url
        } catch {
            noteSignatureError(userId, error)
            throw toPublic(error)
        }
    }

    /// Where the customer manages subscriptions: the App Store when everything active (or, with
    /// nothing active, the latest purchase) came from the App Store; TollWall's page otherwise.
    func manageTarget() -> ManageTarget {
        guard let current = cachedInfo else { return .web }
        let stores = Set(current.activeEntitlements.compactMap { current.entitlements[$0]?.store })
        if !stores.isEmpty {
            return stores.contains("app_store") && stores.isSubset(of: ["app_store", "granted"]) ? .appStore : .web
        }
        let latest = current.purchases.max { ($0.purchasedAt ?? .distantPast) < ($1.purchasedAt ?? .distantPast) }
        return latest?.store == "app_store" ? .appStore : .web
    }

    // MARK: - App Store transactions

    private static let finalReceiptCodes: Set<String> = ["invalid_signature", "product_mismatch", "environment_mismatch", "invalid_request"]

    /// Sends a verified StoreKit transaction to TollWall and finishes it once TollWall recorded it.
    /// A transaction TollWall refuses for good (forged, another app, another environment) is
    /// finished too, so it is not offered again on every launch; anything else stays unfinished
    /// and is sent again later. `paywall` is the paywall the purchase was started from, if any.
    func submitTransaction(_ transaction: StoreTransaction, userId: String, paywall: PaywallInfo? = nil) async throws -> CustomerInfo {
        let signature = await signatureFor(userId)
        if blockedWithoutSignature(userId, signature) { throw signatureRequired() }
        let body: String
        do {
            body = try await api.appStoreReceipt(userId, signedTransaction: transaction.signedTransaction, productIdentifier: nil, paywall: paywall, signature: signature)
        } catch let e as ApiError {
            if e.status == 400, Core.finalReceiptCodes.contains(e.code) {
                log.warn("TollWall refused App Store transaction \(transaction.id) (\(e.code)); it was finished")
                await transaction.finish()
            }
            noteSignatureError(userId, e)
            throw e
        }
        await transaction.finish()
        log.info("App Store transaction \(transaction.id) recorded")
        guard let recorded = applyCustomer(userId, body) else {
            throw ApiError(status: 200, code: "internal", message: "Unexpected receipts response")
        }
        return recorded
    }

    private func submitInBackground(_ transaction: StoreTransaction) async {
        await loaded.wait()
        do {
            _ = try await submitTransaction(transaction, userId: userId())
        } catch {
            log.warn("App Store transaction \(transaction.id) not recorded yet: \(toPublic(error).code)")
        }
    }

    /// Transactions a previous run could not hand to TollWall (offline, app killed mid-purchase).
    private func submitUnfinishedTransactions() async {
        guard let appStore, options.useAppStore, options.observeAppStoreTransactions else { return }
        for transaction in await appStore.unfinished() {
            await submitInBackground(transaction)
        }
    }

    /// Buys `identifier` through StoreKit for `userId` and records it with TollWall, attributed to
    /// `paywall` when the purchase was started from one.
    func purchaseWithAppStore(_ identifier: String, appStoreId: String, userId: String, paywall: PaywallInfo? = nil) async throws -> CustomerInfo {
        guard let appStore else { throw TollwallError(code: "store_unavailable", message: "StoreKit is not available") }
        let outcome = try await appStore.purchase(productId: appStoreId, appAccountToken: AppAccountToken.uuid(for: userId))
        switch outcome {
        case .canceled:
            throw TollwallError(code: "purchase_canceled", message: "The customer canceled the purchase")
        case .pending:
            throw TollwallError(code: "purchase_pending", message: "The purchase is waiting for approval")
        case let .unverified(reason):
            throw TollwallError(code: "unverified_transaction", message: "StoreKit could not verify the purchase: \(reason)")
        case let .purchased(transaction):
            do {
                return try await submitTransaction(transaction, userId: userId, paywall: paywall)
            } catch is NetworkError {
                // Paid, but TollWall has not heard of it yet: it stays unfinished and is sent again.
                throw TollwallError(code: "purchase_pending", message: "The purchase is recorded once TollWall can be reached")
            }
        }
    }

    // MARK: - placements

    /// Evaluates `placement` for the current customer (spec section 4). Never throws.
    func decide(_ placement: String, params: [String: JSON]) async -> Decision {
        await loaded.wait()
        var hasConfig = lock.locked { config != nil }
        if !hasConfig {
            // First run: wait briefly for the configuration, then fail open.
            let fetched = await awaitWithTimeout { await self.refreshConfig(force: false) }
            hasConfig = fetched ?? lock.locked { config != nil }
            if !hasConfig {
                log.warn("No configuration available: \"\(placement)\" is allowed")
                return Decision(evaluation: .allow, paywall: nil, failedOpen: true)
            }
        } else if lock.locked({ clock().timeIntervalSince(configFetchedAt) >= options.configStaleness }) {
            spawn { await self.refreshConfig(force: false) }
        }

        if cachedInfo == nil { _ = await awaitWithTimeout { await self.refreshCustomer(force: false) } }
        var evaluation = evaluate(placement, params: params)
        let stale = lock.locked { clock().timeIntervalSince(customerFetchedAt) >= options.customerInfoStaleness }
        if stale {
            if evaluation.outcome == .paywall {
                // Before asking for money, make sure the customer did not buy elsewhere.
                _ = await awaitWithTimeout { await self.refreshCustomer(force: false) }
                evaluation = evaluate(placement, params: params)
            } else {
                spawn { await self.refreshCustomer(force: false) }
            }
        }
        let paywall = evaluation.paywallId.flatMap { id in lock.locked { config?.paywalls[id] } }
        return Decision(evaluation: evaluation, paywall: paywall)
    }

    private func evaluate(_ placement: String, params: [String: JSON]) -> Evaluation {
        let active = activeEntitlements()
        return lock.locked {
            Evaluator.evaluate(
                placement: config?.placements[placement],
                activeEntitlements: active,
                params: params,
                user: identity.attributes,
                device: device,
                appUserId: identity.appUserId
            )
        }
    }

    /// Runs `operation` in its own task and waits for it at most the configured request timeout.
    /// The operation keeps running after a timeout (its result still lands in the cache).
    private func awaitWithTimeout<T: Sendable>(_ operation: @escaping @Sendable () async -> T) async -> T? {
        let timeout = options.requestTimeout
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let once = Once(continuation)
            spawn { once.resume(await operation()) }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                once.resume(nil)
            }
        }
    }

    /// The gate. Decides for `placement` and either runs `feature` or presents the paywall, in
    /// which case `feature` runs once the customer is entitled (or closes a paywall that is not
    /// gated). `feature` is always called on the main thread.
    func register(placement: String, params: [String: JSON], presenter: @escaping PaywallPresenter, feature: @escaping () -> Void) {
        let feature = Unchecked(value: feature)
        let presenter = Unchecked(value: presenter)
        spawn {
            let decision = await self.decide(placement, params: params)
            let evaluation = decision.evaluation
            let userId = self.userId()
            var fields: [String: JSON] = ["placement": .string(placement)]
            fields["rule_id"] = evaluation.ruleId.map(JSON.string)
            fields["variant_id"] = evaluation.variantId.map(JSON.string)
            fields["paywall_id"] = evaluation.paywallId.map(JSON.string)
            if !params.isEmpty { fields["params"] = .object(params) }
            self.track("placement_registered", userId: userId, fields: fields)
            self.log.info("register(\"\(placement)\") -> \(evaluation.outcome.rawValue)")
            switch evaluation.outcome {
            case .allow:
                self.main { feature.value() }
            case .holdout:
                var holdout: [String: JSON] = ["placement": .string(placement)]
                holdout["rule_id"] = evaluation.ruleId.map(JSON.string)
                holdout["variant_id"] = evaluation.variantId.map(JSON.string)
                self.track("holdout", userId: userId, fields: holdout)
                self.main { feature.value() }
            case .paywall:
                guard let paywall = decision.paywall, PaywallURLs.isOnHost(paywall.url, host: self.options.paywallHost) else {
                    self.log.error("Paywall \(evaluation.paywallId ?? "?") is not usable: \"\(placement)\" is allowed")
                    self.main { feature.value() }
                    return
                }
                self.main {
                    self.present(presenter.value, placement: placement, evaluation: evaluation, paywall: paywall, userId: userId, feature: feature.value)
                }
            }
        }
    }

    /// On the main thread.
    private func present(
        _ presenter: PaywallPresenter,
        placement: String,
        evaluation: Evaluation,
        paywall: PaywallDef,
        userId: String,
        feature: @escaping () -> Void
    ) {
        let busy: Bool = lock.locked {
            for existing in sessions.values {
                if existing.everAttached || existing.isDirect { return true }
                sessions.removeValue(forKey: existing.id) // never reached the screen
            }
            return false
        }
        if busy {
            log.info("A paywall or purchase is already open: register(\"\(placement)\") ignored")
            return
        }
        let session = PaywallSession(
            id: newUUID(),
            core: self,
            userId: userId,
            kind: .paywall(
                info: PaywallInfo(placement: placement, paywallId: paywall.id, ruleId: evaluation.ruleId, variantId: evaluation.variantId, gated: paywall.gated),
                paywall: paywall,
                url: PaywallURLs.build(base: paywall.url, apiKey: apiKey, appUserId: userId, placement: placement, returnURL: options.returnURL),
                feature: feature
            )
        )
        lock.locked { sessions[session.id] = session }
        if !presenter(session) {
            log.error("The paywall could not be shown (no view controller to present it from)")
            lock.locked { _ = sessions.removeValue(forKey: session.id) }
        }
    }

    /// Buys `identifier` outside a paywall: StoreKit for App Store products, otherwise TollWall's
    /// checkout, which needs `ui` for the test purchase sheet or the web checkout.
    func purchase(_ identifier: String, ui: CheckoutUIProvider?) async throws -> CustomerInfo {
        await loaded.wait()
        if lock.locked({ config == nil }) { await refreshConfig(force: false) }
        guard product(identifier) != nil else {
            throw TollwallError(code: "product_not_found", message: "No product \"\(identifier)\" in this project's configuration")
        }
        let needsUI = appStoreProductId(for: identifier) == nil
        if needsUI, ui == nil {
            throw TollwallError(code: "store_unavailable", message: "\"\(identifier)\" is not sold through the App Store and no checkout screen can be shown")
        }
        let userId = userId()
        let result: Result<CustomerInfo, TollwallError> = await withCheckedContinuation { continuation in
            let once = Once(continuation)
            main {
                let busy: Bool = self.lock.locked { self.sessions.values.contains { !$0.finished && ($0.everAttached || $0.isDirect) } }
                if busy {
                    once.resume(.failure(TollwallError(code: "purchase_in_progress", message: "Another paywall or purchase is open")))
                    return
                }
                let session = PaywallSession(id: self.newUUID(), core: self, userId: userId, kind: .direct { once.resume($0) })
                self.lock.locked { self.sessions[session.id] = session }
                if needsUI, let ui, !ui(session) {
                    self.lock.locked { _ = self.sessions.removeValue(forKey: session.id) }
                    once.resume(.failure(TollwallError(code: "store_unavailable", message: "No view controller to show the checkout from")))
                    return
                }
                session.purchase(identifier)
            }
        }
        return try result.get()
    }

    func session(_ id: String?) -> PaywallSession? {
        guard let id else { return nil }
        return lock.locked { sessions[id] }
    }

    func activeSession() -> PaywallSession? { lock.locked { sessions.values.first { !$0.finished } } }

    func sessionFinished(_ session: PaywallSession) {
        lock.locked { _ = sessions.removeValue(forKey: session.id) }
        flushSoon(0)
    }

    /// Handles the web checkout return deep link. Returns false when `url` is not the configured
    /// return URL.
    func handleReturnURL(_ url: String?) -> Bool {
        guard let outcome = PaywallURLs.returnOutcome(url, returnURL: options.returnURL) else { return false }
        if let session = activeSession() {
            session.browserReturned(hint: outcome.isEmpty ? nil : outcome)
        } else {
            refreshCustomerSoon()
        }
        return true
    }

    // MARK: - events

    /// Queues an analytics event, then hands it to the app's listeners (`Tollwall.onEvent`). Nil
    /// fields are left out. `entitlements` is the customer's active set, for the listeners only.
    func track(_ name: String, userId: String?, fields: [String: JSON], entitlements: Set<String>? = nil) {
        defer { emit(name, fields: fields, entitlements: entitlements) }
        var event: [String: JSON] = ["name": .string(name), "at": .string(IsoTime.format(clock()))]
        for (key, value) in fields where !value.isNull { event[key] = value }
        if let params = event["params"], params.stringify().utf8.count > Core.maxEventParamsBytes {
            log.debug("Event \"\(name)\": params over 1 kB were left out")
            event.removeValue(forKey: "params")
        }
        // Queued in call order: the list is appended under the lock and drained in order.
        lock.locked { trackBuffer.append((userId, .object(event))) }
        spawn {
            await self.loaded.wait()
            self.lock.locked {
                for (user, queued) in self.trackBuffer {
                    self.events.add(userId: user ?? self.identity.appUserId, event: queued)
                }
                self.trackBuffer.removeAll()
            }
            let offline = self.clock().timeIntervalSince(self.lock.locked { self.lastFlushFailureAt }) < Core.flushBackoff
            self.flushSoon(self.events.count >= Core.flushAt && !offline ? 0 : Core.flushDelay)
        }
    }

    /// The event properties listeners get (spec section 8.3): flat strings, no customer id.
    static let listenerKeys = ["placement", "paywall_id", "variant_id", "rule_id", "product_identifier"]

    /// Hands an event to the app's listeners on the main thread.
    func emit(_ name: String, fields: [String: JSON], entitlements: Set<String>?) {
        guard !listeners.isEmpty else { return }
        var properties: [String: String] = [:]
        for key in Core.listenerKeys { properties[key] = fields[key]?.stringValue }
        if apiKey.hasPrefix("tw_pk_test_") {
            properties["environment"] = "test"
        } else if apiKey.hasPrefix("tw_pk_live_") {
            properties["environment"] = "live"
        }
        if let entitlements { properties["entitlements"] = entitlements.sorted().joined(separator: ",") }
        let event = TollwallEvent(name: name, properties: properties)
        let hub = listeners
        main { hub.emit(event) }
    }

    /// Schedules a flush. A delayed flush absorbs later requests; an immediate one always runs.
    func flushSoon(_ delay: TimeInterval) {
        let schedule: Bool = lock.locked {
            if delay > 0 {
                if flushScheduled { return false }
                flushScheduled = true
            }
            return true
        }
        guard schedule else { return }
        spawn {
            if delay > 0 {
                await self.sleeper(delay)
                self.lock.locked { self.flushScheduled = false }
            }
            await self.flushEvents()
            // Events that arrived while the last batch was on the wire get their own flush.
            let more = self.events.count > 0
                && self.clock().timeIntervalSince(self.lock.locked { self.lastFlushFailureAt }) >= Core.flushBackoff
            if more { self.flushSoon(Core.flushDelay) }
        }
    }

    func flushEvents() async {
        await flushMutex.run {
            while let batch = events.peek() {
                do {
                    // Any 2xx is final, also a 202 that reports dropped events: those are never sent again.
                    try await api.events(batch.userId, events: batch.entries.map(\.event), signature: await signatureFor(batch.userId))
                    events.remove(batch)
                } catch let e as ApiError {
                    if (400 ... 499).contains(e.status), e.status != 429 {
                        log.warn("Events rejected (\(e.code)): dropped")
                        events.remove(batch) // never retry a batch the server refuses
                    } else {
                        lock.locked { lastFlushFailureAt = clock() }
                        break
                    }
                } catch {
                    lock.locked { lastFlushFailureAt = clock() }
                    events.prune()
                    break
                }
            }
        }
    }

    var pendingEventCount: Int { events.count }

    // MARK: - delegate

    func delegate() -> TollwallDelegate? { delegateProvider() }

    /// Calls the app's delegate on the main thread.
    func notify(_ call: @escaping (TollwallDelegate) -> Void) {
        let call = Unchecked(value: call)
        main {
            guard let delegate = self.delegateProvider() else { return }
            call.value(delegate)
        }
    }

    func toPublic(_ error: Error) -> TollwallError {
        switch error {
        case let e as TollwallError:
            return e
        case let e as ApiError:
            if e.code == ApiError.signatureRequired {
                return TollwallError(code: e.code, message: "TollWall needs a user signature for this customer. Pass userSignature to Tollwall.logIn() or set "
                    + "TollwallOptions.userSignatureProvider; compute it on your server, never in the app.")
            }
            if e.code == ApiError.signatureInvalid {
                return TollwallError(code: e.code, message: "TollWall rejected the user signature of this customer. It must be hex(HMAC-SHA256(signing secret, "
                    + "appUserId)), computed on your server for exactly this id and environment.")
            }
            return TollwallError(code: e.code, message: e.message)
        case is NetworkError:
            return TollwallError(code: "network", message: "TollWall could not be reached")
        default:
            return TollwallError(code: "internal", message: String(describing: error))
        }
    }

    private static let reserved: Set<String> = ["null", "none", "unknown", "anonymous", "guest", "0", "-1"]

    /// The spec's app_user_id rules, so a bad id fails here and not on every request.
    static func isValidUserId(_ id: String) -> Bool {
        !id.isEmpty && id.utf16.count <= 100 && id == id.trimmingCharacters(in: .whitespacesAndNewlines) && !id.contains("/")
            && !id.unicodeScalars.contains { $0.value < 0x20 || (0x7F ... 0x9F).contains($0.value) } && !reserved.contains(id.lowercased())
    }
}
