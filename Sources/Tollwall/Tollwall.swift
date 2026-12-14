import Foundation
#if os(iOS)
import UIKit
#endif

/// The TollWall SDK. Call ``configure(publicKey:appUserId:options:)`` once at launch, then wrap
/// paid features in ``register(placement:params:feature:)``:
///
/// ```swift
/// Tollwall.register(placement: "add_server", params: ["server_count": servers.count]) {
///     saveServer() // runs when the customer may use the feature
/// }
/// ```
///
/// Every method is safe to call from the main thread: disk and network work happens in the
/// background. Methods called before `configure` do nothing, except `register`, which runs the
/// feature (the SDK never locks a customer out because it is not ready).
public enum Tollwall {

    /// The version of this SDK, sent to the API as `X-Tollwall-Sdk-Version`.
    public static let sdkVersion = "0.2.0"

    /// Posted on the main thread whenever the cached ``CustomerInfo`` changes. The `object` is the
    /// new `CustomerInfo`, or nil when there is none (after ``logOut()``, before the first read).
    public static let customerInfoDidChangeNotification = Notification.Name("TollwallCustomerInfoDidChange")

    private static let state = FacadeState()

    /// True once ``configure(publicKey:appUserId:options:)`` was called.
    public static var isConfigured: Bool { state.core != nil }

    /// Receives paywall and purchase events on the main thread. Held weakly.
    public static var delegate: TollwallDelegate? {
        get { state.delegate }
        set { state.delegate = newValue }
    }

    /// Calls `listener` with every analytics event the SDK handles, so you can forward them to
    /// your own analytics tool (see ``TollwallEvent`` for the names and properties, and
    /// ``ClarityAdapter`` for Microsoft Clarity). The listener runs on the main thread, right after
    /// the SDK handled the event; keep it short. It may be added before ``configure(publicKey:appUserId:options:)``.
    ///
    /// ```swift
    /// let subscription = Tollwall.onEvent { event in
    ///     MyAnalytics.track(event.name, event.properties)
    /// }
    /// subscription.cancel() // when you no longer want events
    /// ```
    ///
    /// - Returns: a subscription; call ``TollwallEventSubscription/cancel()`` to stop the listener.
    @discardableResult
    public static func onEvent(_ listener: @escaping (TollwallEvent) -> Void) -> TollwallEventSubscription {
        state.listeners.add(listener)
    }

    /// Sets the SDK up. Returns immediately; cached data loads and refreshes in the background,
    /// and the SDK starts listening to StoreKit transaction updates.
    ///
    /// - Parameters:
    ///   - publicKey: the project's public SDK key (`tw_pk_test_...` or `tw_pk_live_...`).
    ///   - appUserId: your id for the signed-in customer, or nil to use an anonymous id
    ///     (`$tw_anon:<uuid>`) that is created once and persisted. With nil, a customer set earlier
    ///     through ``logIn(appUserId:userSignature:attributes:)`` stays current.
    ///   - options: optional settings.
    public static func configure(publicKey: String, appUserId: String? = nil, options: TollwallOptions = TollwallOptions()) {
        let log = Log.console(options.logLevel)
        let existing: Core? = state.lock.locked {
            if let core = state.storedCore { return core }
            if !publicKey.hasPrefix("tw_pk_") {
                log.error("configure() needs a public key (tw_pk_...). Never ship a secret key in an app.")
            }
            let bundleId = Bundle.main.bundleIdentifier ?? "unknown"
            var appStore: AppStoreClient?
            #if canImport(StoreKit)
            if #available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *) { appStore = StoreKit2Client(log: log) }
            #endif
            let core = Core(
                apiKey: publicKey,
                options: options,
                store: FileStore(directory: storageDirectory(publicKey)),
                http: URLSessionTransport(),
                clock: { Date() },
                sleeper: { seconds in try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) },
                main: { block in
                    if Thread.isMainThread {
                        block()
                    } else {
                        let box = Unchecked(value: block)
                        DispatchQueue.main.async { box.value() }
                    }
                },
                deviceProvider: { deviceInfo() },
                clientHeaders: [
                    "X-Tollwall-Platform": "ios",
                    "X-Tollwall-App": bundleId,
                    "X-Tollwall-Sdk-Version": sdkVersion,
                ],
                log: log,
                requestedUserId: appUserId,
                appStore: appStore,
                infoChanged: { info in state.publish(info) },
                delegateProvider: { state.delegate },
                listeners: state.listeners
            )
            state.storedCore = core
            core.start()
            return nil
        }
        if let existing {
            if existing.apiKey != publicKey {
                log.warn("configure() was already called with another key; ignored")
            } else if let appUserId {
                existing.identify(appUserId, attributes: [:], userSignature: nil)
            }
        }
    }

    /// Switches to the signed-in customer `appUserId`. When the current customer is anonymous, its
    /// purchases move to `appUserId` (the anonymous id becomes an alias). Works offline: the call
    /// is repeated on the next start until the server accepts it.
    ///
    /// Public keys ship inside apps, so with a key alone the id is the only credential: use ids
    /// that cannot be guessed, or sign them. A user signature is
    /// `hex(HMAC-SHA256(signing secret, appUserId))`. **Compute it on your server** and hand it to
    /// the app after sign-in; never compute it on the device, because the signing secret must not
    /// ship inside an app. The SDK sends it as `X-Tollwall-User-Signature` with every request for
    /// this customer.
    ///
    /// - Parameters:
    ///   - userSignature: the signature your server computed for `appUserId`, or nil. See also
    ///     ``TollwallOptions/userSignatureProvider``.
    ///   - attributes: customer attributes to set at the same time (see ``setAttributes(_:)``).
    public static func logIn(appUserId: String, userSignature: String? = nil, attributes: [String: Any?] = [:]) {
        guard let core = requireCore("logIn") else { return }
        core.identify(appUserId, attributes: attributesJSON(attributes), userSignature: userSignature)
    }

    /// The same as ``logIn(appUserId:userSignature:attributes:)``, named like the Android SDK.
    public static func identify(appUserId: String, attributes: [String: Any?] = [:], userSignature: String? = nil) {
        logIn(appUserId: appUserId, userSignature: userSignature, attributes: attributes)
    }

    /// Signs the customer out: forgets the current customer and starts a new anonymous one.
    public static func logOut() {
        requireCore("logOut")?.reset()
    }

    /// Sets customer attributes, readable as `user.<key>` in placement rules. Values are strings,
    /// numbers or booleans; nil deletes a key. Attributes merge with what was set before.
    public static func setAttributes(_ attributes: [String: Any?]) {
        requireCore("setAttributes")?.setAttributes(attributesJSON(attributes))
    }

    /// The gate for a paid feature. Evaluates `placement` for the current customer and
    /// - runs `feature` right away when no paywall applies (also when TollWall has never been
    ///   reachable: the SDK fails open), or
    /// - shows the paywall over the app's top view controller, and runs `feature` after a purchase
    ///   or restore that grants an entitlement, or after the customer closes a paywall that is not
    ///   gated.
    ///
    /// `feature` always runs on the main thread, at most once.
    ///
    /// - Parameters:
    ///   - placement: the placement name from the dashboard, for example `"add_server"`.
    ///   - params: values the placement rules can read as `params.<key>`.
    public static func register(placement: String, params: [String: Any] = [:], feature: @escaping () -> Void) {
        #if os(iOS)
        register(placement: placement, params: params, from: nil, feature: feature)
        #else
        registerWith(placement: placement, params: params, presenter: { _ in false }, feature: feature)
        #endif
    }

    static func registerWith(placement: String, params: [String: Any], presenter: @escaping PaywallPresenter, feature: @escaping () -> Void) {
        guard let core = requireCore("register") else {
            if Thread.isMainThread { feature() } else { DispatchQueue.main.async(execute: feature) }
            return
        }
        core.register(placement: placement, params: JSON.object(from: params), presenter: presenter, feature: feature)
    }

    /// The customer's ``CustomerInfo``. Served from the cache while it is younger than five minutes
    /// (see ``TollwallOptions/customerInfoStaleness``), otherwise read from the server. When the
    /// server cannot be reached, the cached value is returned if there is one.
    ///
    /// - Parameter forceRefresh: ask the server even when the cache is fresh.
    /// - Throws: ``TollwallError`` when there is no cached value and the server cannot be reached.
    public static func customerInfo(forceRefresh: Bool = false) async throws -> CustomerInfo {
        guard let core = state.core else { throw TollwallError.notConfigured }
        return try await core.customerInfo(forceRefresh: forceRefresh)
    }

    /// The cached ``CustomerInfo``, without waiting. Nil until the first read (or cache load).
    public static var cachedCustomerInfo: CustomerInfo? { state.core?.cachedInfo }

    /// Every change of the cached ``CustomerInfo``, starting with the current value.
    public static var customerInfoUpdates: AsyncStream<CustomerInfo?> { state.stream() }

    /// Whether the customer has the entitlement `identifier` right now. Answers from the cache, so
    /// it is safe on the main thread and works offline: an entitlement stays active until its
    /// cached expiry plus a grace period (see ``TollwallOptions/offlineGrace``). Returns false
    /// until the cache has loaded; observe ``customerInfoUpdates`` to react when it does.
    public static func isEntitled(_ identifier: String) -> Bool {
        state.core?.activeEntitlements().contains(identifier) ?? false
    }

    /// The same as ``isEntitled(_:)``, named like the Android SDK.
    public static func hasEntitlement(_ identifier: String) -> Bool { isEntitled(identifier) }

    /// Buys `productIdentifier` (the TollWall product identifier) without a paywall.
    ///
    /// A product sold through the App Store is bought with StoreKit 2 and recorded with TollWall
    /// before this returns. Otherwise TollWall's own checkout runs: the test store sheet for test
    /// keys, or the web checkout (Stripe) in an in-app browser.
    ///
    /// - Returns: the customer after the purchase.
    /// - Throws: ``TollwallError``; ``TollwallError/isCanceled`` when the customer backed out,
    ///   `purchase_pending` for Ask to Buy (the purchase arrives later by itself).
    public static func purchase(productIdentifier: String) async throws -> CustomerInfo {
        guard let core = state.core else { throw TollwallError.notConfigured }
        #if os(iOS)
        return try await core.purchase(productIdentifier, ui: { session in CheckoutPresenter.present(session, from: nil) })
        #else
        return try await core.purchase(productIdentifier, ui: nil)
        #endif
    }

    /// Restores purchases: syncs with the App Store (it may ask the customer to sign in), sends
    /// every current App Store transaction to TollWall, then asks TollWall to re-read the
    /// customer's Stripe and store purchases. Call it from a "Restore purchases" button.
    ///
    /// - Throws: ``TollwallError`` when the server cannot be reached or refuses the request.
    public static func restore() async throws -> CustomerInfo {
        guard let core = state.core else { throw TollwallError.notConfigured }
        return try await core.restore()
    }

    /// A fresh link to TollWall's page where the customer manages or cancels web (Stripe) and test
    /// subscriptions. The link is valid for ten minutes and binds to the first browser that opens
    /// it: open it right away and do not store or share it. App Store subscriptions are managed in
    /// the App Store instead; ``showManageSubscriptions(from:)`` picks the right place.
    ///
    /// - Throws: ``TollwallError``; ``TollwallError/isUserSignatureError`` when the customer is
    ///   signed in and no valid user signature was supplied.
    public static func manageSubscriptionsURL() async throws -> String {
        guard let core = state.core else { throw TollwallError.notConfigured }
        return try await core.manageSubscriptionsURL()
    }

    /// Handles the deep link a web checkout returns to (see ``TollwallOptions/returnURL``). Call it
    /// from `onOpenURL`, `scene(_:openURLContexts:)` or `application(_:open:options:)`.
    ///
    /// - Returns: true when the link was TollWall's and has been handled.
    @discardableResult
    public static func handle(url: URL) -> Bool {
        guard let core = state.core, core.handleReturnURL(url.absoluteString) else { return false }
        #if os(iOS)
        Task { @MainActor in CheckoutPresenter.closeBrowserAfterReturn() }
        #endif
        return true
    }

    /// The StoreKit `appAccountToken` the SDK sets on App Store purchases for `appUserId`: a UUID
    /// derived from the id (the first 16 bytes of SHA-256 of `"tollwall:app_account_token:" +
    /// appUserId`, with UUID version 8 and variant bits). The same customer gets the same token on
    /// every device, and the App Store reports it in transactions and server notifications.
    public static func appAccountToken(for appUserId: String) -> UUID { AppAccountToken.uuid(for: appUserId) }

    // MARK: - internals

    static var core: Core? { state.core }

    @discardableResult
    private static func requireCore(_ method: String) -> Core? {
        guard let core = state.core else {
            print("[Tollwall] error: \(method)() was called before Tollwall.configure()")
            return nil
        }
        return core
    }

    private static func attributesJSON(_ attributes: [String: Any?]) -> [String: JSON] {
        var out: [String: JSON] = [:]
        for (key, value) in attributes { out[key] = JSON.from(value) }
        return out
    }

    /// One cache directory per key, so test and live data never mix. The key is not in the name.
    private static func storageDirectory(_ apiKey: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let name = SHA256.hex(Array(SHA256.hash(apiKey).prefix(8)))
        return base.appendingPathComponent("tollwall", isDirectory: true).appendingPathComponent(name, isDirectory: true)
    }

    /// The `device` scope of placement rules.
    private static func deviceInfo() -> [String: JSON] {
        let bundle = Bundle.main
        var device: [String: JSON] = [
            "platform": .string("ios"),
            "sdk_version": .string(sdkVersion),
            "locale": .string(Locale.current.identifier.replacingOccurrences(of: "_", with: "-")),
        ]
        device["app_version"] = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).map(JSON.string)
        if let region = Locale.current.regionCode, !region.isEmpty { device["country"] = .string(region) }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        device["os_version"] = .string("\(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : ""))
        return device
    }
}

/// The facade's mutable state, behind one lock.
private final class FacadeState: @unchecked Sendable {
    let lock = NSLock()
    let listeners = EventHub()
    var storedCore: Core?
    private weak var weakDelegate: TollwallDelegate?
    private var continuations: [UUID: AsyncStream<CustomerInfo?>.Continuation] = [:]

    var core: Core? { lock.locked { storedCore } }

    var delegate: TollwallDelegate? {
        get { lock.locked { weakDelegate } }
        set { lock.locked { weakDelegate = newValue } }
    }

    func publish(_ info: CustomerInfo?) {
        let targets = lock.locked { Array(continuations.values) }
        targets.forEach { $0.yield(info) }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Tollwall.customerInfoDidChangeNotification, object: info)
        }
    }

    func stream() -> AsyncStream<CustomerInfo?> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            lock.locked { continuations[id] = continuation }
            continuation.yield(core?.cachedInfo)
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.locked { _ = self.continuations.removeValue(forKey: id) }
            }
        }
    }
}
