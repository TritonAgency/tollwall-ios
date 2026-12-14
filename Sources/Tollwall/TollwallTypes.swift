import Foundation

/// How much the SDK writes to the console (prefix `[Tollwall]`). API keys are never logged in full.
public enum TollwallLogLevel: Int, Comparable, Sendable {
    /// Nothing.
    case none = 0
    /// Failures only.
    case error = 1
    /// Failures and recoverable problems. The default.
    case warn = 2
    /// Plus lifecycle messages: configuration, decisions, purchases.
    case info = 3
    /// Plus every request (method, path and status; never headers or bodies).
    case debug = 4

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Optional settings for ``Tollwall/configure(publicKey:appUserId:options:)``.
public struct TollwallOptions: Sendable {
    /// Verbosity of console output.
    public var logLevel: TollwallLogLevel
    /// Deep link a web (Stripe) checkout returns to, for example `"myapp://tollwall"`. It must be
    /// under one of the project's allowed return URL prefixes. Pass the link to
    /// ``Tollwall/handle(url:)`` when your app receives it. Leave nil when the app sells only
    /// through the App Store; without it the SDK re-reads the customer when the checkout closes.
    public var returnURL: String?
    /// How long a cached ``CustomerInfo`` is used without asking the server again. Default 5 minutes.
    public var customerInfoStaleness: TimeInterval
    /// How long the cached project configuration is used before it is revalidated. Default 5 minutes.
    public var configStaleness: TimeInterval
    /// How long past its cached expiry an entitlement stays active while the server cannot be
    /// reached. Default 3 days.
    public var offlineGrace: TimeInterval
    /// Upper bound for the network calls that `register` waits for (first configuration, customer
    /// refresh before a paywall). When it passes, the SDK decides with what it has. Default 5 seconds.
    public var requestTimeout: TimeInterval
    /// Supplies the user signature of a signed-in customer when the SDK has none yet (see
    /// ``Tollwall/logIn(appUserId:userSignature:attributes:)``). Called off the main thread, only for
    /// ids that are not anonymous; the answer is remembered for that customer. Fetch it from
    /// **your server**, which computes `hex(HMAC-SHA256(signing secret, appUserId))`; never compute
    /// it in the app. Return nil when none is available.
    public var userSignatureProvider: (@Sendable (_ appUserId: String) async -> String?)?
    /// Buy products that have an App Store product id through StoreKit. Default true. Turn it off
    /// only to force the web checkout during development.
    public var useAppStore: Bool
    /// Listen to `Transaction.updates` and submit every StoreKit transaction to TollWall
    /// (renewals, offer codes, Ask to Buy approvals, family sharing). Default true. Turn it off
    /// only when another library already finishes your transactions.
    public var observeAppStoreTransactions: Bool
    /// TollWall API origin. Only change it for a self-hosted or staging service.
    public var apiBaseURL: String
    /// The only host the paywall web view may navigate to.
    public var paywallHost: String

    public init(
        logLevel: TollwallLogLevel = .warn,
        returnURL: String? = nil,
        customerInfoStaleness: TimeInterval = 5 * 60,
        configStaleness: TimeInterval = 5 * 60,
        offlineGrace: TimeInterval = 3 * 24 * 60 * 60,
        requestTimeout: TimeInterval = 5,
        userSignatureProvider: (@Sendable (_ appUserId: String) async -> String?)? = nil,
        useAppStore: Bool = true,
        observeAppStoreTransactions: Bool = true,
        apiBaseURL: String = "https://api.tollwall.com",
        paywallHost: String = "pay.tollwall.com"
    ) {
        self.logLevel = logLevel
        self.returnURL = returnURL
        self.customerInfoStaleness = customerInfoStaleness
        self.configStaleness = configStaleness
        self.offlineGrace = offlineGrace
        self.requestTimeout = requestTimeout
        self.userSignatureProvider = userSignatureProvider
        self.useAppStore = useAppStore
        self.observeAppStoreTransactions = observeAppStoreTransactions
        self.apiBaseURL = apiBaseURL
        self.paywallHost = paywallHost
    }
}

/// Describes a paywall presentation.
public struct PaywallInfo: Equatable, Sendable {
    /// The placement that was registered.
    public let placement: String
    /// The paywall shown (`pw_...`).
    public let paywallId: String
    /// The placement rule that matched.
    public let ruleId: String?
    /// The variant the customer was bucketed into.
    public let variantId: String?
    /// Whether the feature stays locked when the paywall is dismissed.
    public let gated: Bool
}

/// How a paywall ended.
public enum PaywallResult: String, Sendable {
    /// A purchase gave the customer an entitlement.
    case purchased
    /// A restore gave the customer an entitlement.
    case restored
    /// The customer closed the paywall without buying.
    case dismissed
}

/// An error from the SDK, the TollWall API or the App Store.
public struct TollwallError: Error, Equatable, LocalizedError, Sendable {
    /// The API error code (for example `product_not_found`), or one of the SDK's own:
    /// `network` (TollWall could not be reached), `not_configured`, `purchase_canceled`,
    /// `purchase_pending` (Ask to Buy, or a payment still processing), `store_unavailable`,
    /// `app_store_error`, `unverified_transaction`.
    public let code: String
    /// A plain-language message for developers. Not localized; do not show it to customers as is.
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }

    /// TollWall refused the request because of the customer's user signature: it is missing where
    /// the project requires one (`user_signature_required`) or it does not match
    /// (`invalid_user_signature`). Cached entitlements stay in place when this happens.
    public var isUserSignatureError: Bool { code == "user_signature_required" || code == "invalid_user_signature" }

    /// True when a signature was required but none was sent.
    public var isUserSignatureMissing: Bool { code == "user_signature_required" }

    /// The customer backed out of the purchase.
    public var isCanceled: Bool { code == "purchase_canceled" }

    static let notConfigured = TollwallError(code: "not_configured", message: "Call Tollwall.configure(publicKey:) first")
}

/// Receives SDK events. Every method has an empty default, so implement only what you need.
/// All methods are called on the main thread.
public protocol TollwallDelegate: AnyObject {
    /// The paywall page finished loading and is visible.
    func tollwallDidPresentPaywall(_ paywall: PaywallInfo)
    /// The paywall closed. The feature runs right after when it is due.
    func tollwallDidDismissPaywall(_ paywall: PaywallInfo, result: PaywallResult)
    /// The customer tapped the purchase button for `productIdentifier`.
    func tollwallDidStartPurchase(productIdentifier: String)
    /// A purchase of `productIdentifier` completed and granted an entitlement.
    func tollwallDidCompletePurchase(productIdentifier: String, customerInfo: CustomerInfo)
    /// The customer backed out of buying `productIdentifier`.
    func tollwallDidCancelPurchase(productIdentifier: String)
    /// Buying `productIdentifier` failed.
    func tollwallDidFailPurchase(productIdentifier: String, error: TollwallError)
    /// A restore finished; check ``CustomerInfo/activeEntitlements`` for the outcome.
    func tollwallDidRestore(customerInfo: CustomerInfo)
    /// The cached ``CustomerInfo`` changed.
    func tollwallDidUpdate(customerInfo: CustomerInfo)
}

public extension TollwallDelegate {
    func tollwallDidPresentPaywall(_ paywall: PaywallInfo) {}
    func tollwallDidDismissPaywall(_ paywall: PaywallInfo, result: PaywallResult) {}
    func tollwallDidStartPurchase(productIdentifier: String) {}
    func tollwallDidCompletePurchase(productIdentifier: String, customerInfo: CustomerInfo) {}
    func tollwallDidCancelPurchase(productIdentifier: String) {}
    func tollwallDidFailPurchase(productIdentifier: String, error: TollwallError) {}
    func tollwallDidRestore(customerInfo: CustomerInfo) {}
    func tollwallDidUpdate(customerInfo: CustomerInfo) {}
}
