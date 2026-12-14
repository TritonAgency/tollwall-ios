import Foundation

/// What the paywall page should show as a message above its button.
enum SessionError: Equatable, Sendable { case purchaseFailed, purchasePending, restoreNone }

/// The checkout state machine of one paywall presentation (or one direct purchase).
enum CheckoutState: Equatable, Sendable {
    /// Nothing in flight. The error is the outcome of the last attempt, if it failed.
    case idle(SessionError?)
    /// Deciding how to buy, or `POST /v1/sdk/checkout` is running.
    case starting(product: String)
    /// StoreKit: the App Store sheet is up, or the transaction is being recorded.
    case appStore(product: String)
    /// Test store: waiting for the customer to confirm in the native sheet.
    case awaitingTestConfirmation(product: ProductDef, token: String)
    /// Test store: `POST /v1/sdk/purchases/test` is running.
    case confirmingTest(product: String)
    /// Web checkout: the browser must be opened (`opened` false) or is open (`opened` true).
    case awaitingBrowser(product: String, url: String, opened: Bool)
    /// Web checkout: back from the browser, re-reading the customer until the entitlement shows.
    case polling(product: String)
    /// Restore is running.
    case restoring
    /// The customer is entitled; the paywall closes and the feature runs.
    case completed(PaywallResult)

    var productIdentifier: String? {
        switch self {
        case let .starting(p), let .appStore(p), let .confirmingTest(p), let .polling(p): return p
        case let .awaitingTestConfirmation(product, _): return product.identifier
        case let .awaitingBrowser(p, _, _): return p
        default: return nil
        }
    }
}

/// One paywall presentation (or one direct `purchase` call): owns the feature callback and the
/// checkout state, never a view controller. The screen attaches to it, renders `state` and
/// forwards what the page asks for.
final class PaywallSession: @unchecked Sendable {
    enum Kind {
        case paywall(info: PaywallInfo, paywall: PaywallDef, url: String, feature: () -> Void)
        /// A purchase started by the app; ends with the result instead of a feature callback.
        case direct((Result<CustomerInfo, TollwallError>) -> Void)
    }

    /// Backoff between customer reads after a web checkout: about 60 seconds in total.
    static let pollDelays: [TimeInterval] = [0, 1, 1.5, 2, 3, 4, 5, 6, 8, 9, 10, 10.5]

    let id: String
    let userId: String
    private let core: Core
    private let kind: Kind
    private let lock = NSLock()
    private var currentState: CheckoutState = .idle(nil)
    private var observer: ((CheckoutState) -> Void)?
    private var task: Task<Void, Never>?
    private var isFinished = false
    private var wasAttached = false
    private var attached = false
    private var presented = false
    private var returnHint: String?

    init(id: String, core: Core, userId: String, kind: Kind) {
        self.id = id
        self.core = core
        self.userId = userId
        self.kind = kind
    }

    var state: CheckoutState { lock.locked { currentState } }
    var finished: Bool { lock.locked { isFinished } }
    var everAttached: Bool { lock.locked { wasAttached } }

    var isDirect: Bool {
        if case .direct = kind { return true }
        return false
    }

    var info: PaywallInfo? {
        if case let .paywall(info, _, _, _) = kind { return info }
        return nil
    }

    var paywall: PaywallDef? {
        if case let .paywall(_, paywall, _, _) = kind { return paywall }
        return nil
    }

    /// The hosted page to load (paywall sessions only).
    var url: String? {
        if case let .paywall(_, _, url, _) = kind { return url }
        return nil
    }

    var options: TollwallOptions { core.options }

    // MARK: state

    /// Moves to `next(current)` when it returns a state. Returns the previous state when it moved.
    @discardableResult
    private func move(_ next: (CheckoutState) -> CheckoutState?) -> CheckoutState? {
        let result: (previous: CheckoutState, next: CheckoutState, observer: ((CheckoutState) -> Void)?)? = lock.locked {
            guard !isFinished, let to = next(currentState) else { return nil }
            let previous = currentState
            currentState = to
            return (previous, to, observer)
        }
        guard let result else { return nil }
        publish(result.next, to: result.observer)
        return result.previous
    }

    private func set(_ next: CheckoutState) {
        move { _ in next }
    }

    private func publish(_ state: CheckoutState, to observer: ((CheckoutState) -> Void)?) {
        guard let observer else { return }
        let box = Unchecked(value: observer)
        core.main { box.value(state) }
    }

    private func eventFields(_ productIdentifier: String? = nil) -> [String: JSON] {
        var fields: [String: JSON] = [:]
        if let info {
            fields["placement"] = .string(info.placement)
            fields["rule_id"] = info.ruleId.map(JSON.string)
            fields["variant_id"] = info.variantId.map(JSON.string)
            fields["paywall_id"] = .string(info.paywallId)
        }
        fields["product_identifier"] = productIdentifier.map(JSON.string)
        return fields
    }

    // MARK: screen lifecycle

    /// The screen shows this session. `observer` receives every state change on the main thread,
    /// starting with the current one.
    func attach(_ observer: @escaping (CheckoutState) -> Void) {
        let current: CheckoutState = lock.locked {
            attached = true
            wasAttached = true
            self.observer = observer
            return currentState
        }
        publish(current, to: observer)
    }

    func detach() {
        lock.locked {
            attached = false
            observer = nil
        }
    }

    /// The page loaded and is visible.
    func onPresented() {
        let first: Bool = lock.locked {
            guard !presented, !isFinished else { return false }
            presented = true
            return true
        }
        guard first, let info else { return }
        core.track("paywall_open", userId: userId, fields: eventFields())
        core.notify { $0.tollwallDidPresentPaywall(info) }
    }

    /// The customer closed the paywall (close button, "Not now", or the checkout screen went away).
    func dismiss() {
        let current: CheckoutState = lock.locked {
            task?.cancel()
            return currentState
        }
        if let product = current.productIdentifier, !finished {
            core.track("purchase_cancel", userId: userId, fields: eventFields(product))
            core.notify { $0.tollwallDidCancelPurchase(productIdentifier: product) }
            // A request may have reached the server before it was abandoned.
            if case .awaitingTestConfirmation = current {} else { core.refreshCustomerSoon() }
        }
        finish(.dismissed, customer: nil, error: TollwallError(code: "purchase_canceled", message: "The customer closed the checkout"))
    }

    /// The paywall screen went away for good without going through ``dismiss()``.
    func screenGone() {
        detach()
        if finished { return }
        switch state {
        case let .awaitingBrowser(_, _, opened):
            // The app was brought forward by the checkout return link: keep going without a screen.
            if opened { browserReturned(hint: nil) } else { dismiss() }
        case .polling, .appStore:
            break
        default:
            dismiss()
        }
    }

    private func finish(_ result: PaywallResult, customer: CustomerInfo?, error: TollwallError? = nil) {
        let wasPresented: Bool? = lock.locked {
            guard !isFinished else { return nil }
            isFinished = true
            return presented
        }
        guard let wasPresented else { return }
        if wasPresented {
            if result == .dismissed { core.track("paywall_decline", userId: userId, fields: eventFields()) }
            core.track("paywall_close", userId: userId, fields: eventFields())
        }
        core.sessionFinished(self)
        switch kind {
        case let .paywall(info, paywall, _, feature):
            let runFeature = result != .dismissed || !paywall.gated
            let box = Unchecked(value: feature)
            let core = self.core
            core.main {
                core.delegate()?.tollwallDidDismissPaywall(info, result: result)
                if runFeature { box.value() }
            }
        case let .direct(completion):
            if let customer, result != .dismissed {
                completion(.success(customer))
            } else {
                completion(.failure(error ?? TollwallError(code: "purchase_canceled", message: "The customer canceled the purchase")))
            }
        }
    }

    // MARK: purchase

    /// The page (or the app) asked to buy `productIdentifier`.
    func purchase(_ productIdentifier: String?) {
        guard let productIdentifier, !productIdentifier.isEmpty else { return }
        guard move({ if case .idle = $0 { return .starting(product: productIdentifier) }; return nil }) != nil else { return }
        core.track("purchase_start", userId: userId, fields: eventFields(productIdentifier))
        core.notify { $0.tollwallDidStartPurchase(productIdentifier: productIdentifier) }
        launch(productIdentifier) { [self] in
            if let appStoreId = core.appStoreProductId(for: productIdentifier) {
                set(.appStore(product: productIdentifier))
                do {
                    let customer = try await core.purchaseWithAppStore(productIdentifier, appStoreId: appStoreId, userId: userId, paywall: info)
                    try complete(productIdentifier, customer)
                    return
                } catch let e as TollwallError where e.code == "product_not_found" && core.isTestKey
                    && (core.product(productIdentifier)?.stores.contains("test") ?? false) {
                    // Development convenience: a test key whose StoreKit setup is not ready buys
                    // through the TollWall test store instead. Never with a live key.
                    core.log.warn("\(e.message) Using the TollWall test store (test key only).")
                    set(.starting(product: productIdentifier))
                    try await webCheckout(productIdentifier, forceStore: "test")
                    return
                }
            }
            try await webCheckout(productIdentifier, forceStore: nil)
        }
    }

    private func webCheckout(_ productIdentifier: String, forceStore: String?) async throws {
        var body: [String: JSON] = ["app_user_id": .string(userId), "product_identifier": .string(productIdentifier)]
        if let info {
            body["paywall_id"] = .string(info.paywallId)
            body["placement"] = .string(info.placement)
            body["variant_id"] = info.variantId.map(JSON.string)
        }
        body["return_url"] = core.options.returnURL.map(JSON.string)
        body["store"] = forceStore.map(JSON.string)
        let checkout = try await core.api.checkout(body, signature: await core.signatureFor(userId))
        switch checkout.string("store") {
        case "test":
            guard let token = checkout.string("token") else { throw ApiError(status: 200, code: "internal", message: "Checkout without a token") }
            let described = ProductDef.from(checkout["product"]) ?? core.product(productIdentifier)
                ?? ProductDef(identifier: productIdentifier, name: productIdentifier, type: nil, formattedPrice: nil, formattedPeriod: nil,
                              entitlements: [], stores: [], appStoreProductId: nil)
            set(.awaitingTestConfirmation(product: described.with(identifier: productIdentifier), token: token))
        case "stripe":
            guard let url = checkout.string("url"), PaywallURLs.isHTTPS(url) else {
                throw ApiError(status: 200, code: "internal", message: "Checkout without a URL")
            }
            set(.awaitingBrowser(product: productIdentifier, url: url, opened: false))
        default:
            throw ApiError(status: 200, code: "store_unavailable", message: "This product cannot be bought here")
        }
    }

    /// The customer answered the native test purchase sheet.
    func confirmTestPurchase(simulate: Bool) {
        var token = ""
        guard let previous = move({ state in
            guard case let .awaitingTestConfirmation(product, t) = state else { return nil }
            token = t
            return .confirmingTest(product: product.identifier)
        }), let productIdentifier = previous.productIdentifier else { return }
        let core = self.core, userId = self.userId
        if !simulate {
            canceled(productIdentifier)
            // Tell the server, so the token is spent; the outcome does not matter to the customer.
            core.spawn { [token] in
                _ = try? await core.api.testPurchase(userId, token: token, outcome: "cancel", signature: await core.signatureFor(userId))
            }
            return
        }
        launch(productIdentifier) { [self, token] in
            let body = try await core.api.testPurchase(userId, token: token, outcome: "success", signature: await core.signatureFor(userId))
            guard let customer = core.applyCustomer(userId, body), !customer.activeEntitlements.isEmpty else {
                throw ApiError(status: 200, code: "internal", message: "The test purchase granted nothing")
            }
            try complete(productIdentifier, customer)
        }
    }

    /// The screen opened the checkout URL in a browser.
    func browserOpened() {
        move { state in
            guard case let .awaitingBrowser(p, url, _) = state else { return nil }
            return .awaitingBrowser(product: p, url: url, opened: true)
        }
    }

    /// No browser could open the checkout URL.
    func browserFailed() {
        guard let previous = move({ state in
            guard case .awaitingBrowser = state else { return nil }
            return .idle(.purchaseFailed)
        }), let product = previous.productIdentifier else { return }
        failed(product, ApiError(status: 0, code: "no_browser", message: "No browser to open the checkout"), setState: false)
    }

    /// The customer came back from the browser. `hint` is the `tollwall` value of the return deep
    /// link (`success` or `canceled`), or nil when they just closed the browser.
    func browserReturned(hint: String?) {
        lock.locked { if let hint { returnHint = hint } }
        var wasOpened = false
        guard let previous = move({ state in
            guard case let .awaitingBrowser(p, _, opened) = state else { return nil }
            wasOpened = opened
            return opened ? .polling(product: p) : nil
        }), wasOpened, let productIdentifier = previous.productIdentifier else { return }
        launch(productIdentifier) { [self] in
            let wanted = core.product(productIdentifier)?.entitlements ?? []
            for wait in PaywallSession.pollDelays {
                if wait > 0 { await core.sleep(wait) }
                if Task.isCancelled { return }
                if let customer = await core.fetchCustomer(userId), isEntitled(customer, wanted) {
                    try complete(productIdentifier, customer)
                    return
                }
                if lock.locked({ returnHint }) == "canceled" { break }
            }
            if lock.locked({ returnHint }) == "success" {
                // Paid, but the store has not confirmed yet. The entitlement arrives on a later read.
                failed(productIdentifier, TollwallError(code: "purchase_pending", message: "The purchase is still processing"), shown: .purchasePending)
            } else {
                canceled(productIdentifier)
            }
            if !lock.locked({ attached }), !isDirect { finish(.dismissed, customer: nil) }
        }
    }

    /// The page asked to restore purchases.
    func restore() {
        guard move({ if case .idle = $0 { return .restoring }; return nil }) != nil else { return }
        let task = core.spawn { [self] in
            do {
                let customer = try await core.restoreAll(userId)
                core.track("restore", userId: userId, fields: eventFields(), entitlements: customer.activeEntitlements)
                core.notify { $0.tollwallDidRestore(customerInfo: customer) }
                if customer.activeEntitlements.isEmpty {
                    set(.idle(.restoreNone))
                } else {
                    set(.completed(.restored))
                    finish(.restored, customer: customer)
                }
            } catch {
                core.log.warn("Restore failed: \(core.toPublic(error).code)")
                set(.idle(.purchaseFailed))
            }
        }
        lock.locked { self.task = task }
    }

    private func launch(_ productIdentifier: String, _ block: @escaping @Sendable () async throws -> Void) {
        let task = core.spawn { [self] in
            do {
                try await block()
            } catch let e as TollwallError where e.code == "purchase_canceled" {
                canceled(productIdentifier)
            } catch let e as TollwallError where e.code == "purchase_pending" {
                failed(productIdentifier, e, shown: .purchasePending)
            } catch {
                if Task.isCancelled { return }
                failed(productIdentifier, error)
            }
        }
        lock.locked { self.task = task }
    }

    private func isEntitled(_ customer: CustomerInfo, _ wanted: [String]) -> Bool {
        wanted.isEmpty ? !customer.activeEntitlements.isEmpty : wanted.contains { customer.activeEntitlements.contains($0) }
    }

    private func complete(_ productIdentifier: String, _ customer: CustomerInfo) throws {
        let wanted = core.product(productIdentifier)?.entitlements ?? []
        guard isEntitled(customer, wanted) else {
            throw ApiError(status: 200, code: "internal", message: "The purchase was recorded but granted no entitlement")
        }
        set(.completed(.purchased))
        core.track("purchase_complete", userId: userId, fields: eventFields(productIdentifier), entitlements: customer.activeEntitlements)
        core.notify { $0.tollwallDidCompletePurchase(productIdentifier: productIdentifier, customerInfo: customer) }
        finish(.purchased, customer: customer)
    }

    private func canceled(_ productIdentifier: String) {
        core.track("purchase_cancel", userId: userId, fields: eventFields(productIdentifier))
        core.notify { $0.tollwallDidCancelPurchase(productIdentifier: productIdentifier) }
        set(.idle(nil))
        if isDirect { finish(.dismissed, customer: nil) }
    }

    private func failed(_ productIdentifier: String, _ error: Error, shown: SessionError = .purchaseFailed, setState: Bool = true) {
        let publicError = core.toPublic(error)
        core.log.warn("Purchase of \(productIdentifier) failed: \(publicError.code)")
        var fields = eventFields(productIdentifier)
        fields["params"] = .object(["code": .string(publicError.code)])
        core.track("purchase_fail", userId: userId, fields: fields)
        core.notify { $0.tollwallDidFailPurchase(productIdentifier: productIdentifier, error: publicError) }
        if setState { set(.idle(shown)) }
        if isDirect { finish(.dismissed, customer: nil, error: publicError) }
    }
}
