#if os(iOS)
import SafariServices
import StoreKit
import UIKit

public extension Tollwall {

    /// The gate for a paid feature, presenting the paywall from `viewController` (or, when nil,
    /// from the app's top view controller). See ``register(placement:params:feature:)``.
    ///
    /// `viewController` is held weakly; when it is gone by the time the paywall would open, nothing
    /// is shown and the feature does not run.
    static func register(placement: String, params: [String: Any] = [:], from viewController: UIViewController?, feature: @escaping () -> Void) {
        let explicit = viewController != nil
        weak var weakHost = viewController
        registerWith(placement: placement, params: params, presenter: { session in
            MainActor.assumeIsolated {
                let host = explicit ? weakHost : UIApplication.tollwallTopViewController()
                guard let host else { return false }
                var top = host
                while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
                top.present(PaywallViewController(session: session), animated: true)
                return true
            }
        }, feature: feature)
    }

    /// Opens the place where the customer manages or cancels subscriptions: the App Store's own
    /// sheet (`AppStore.showManageSubscriptions(in:)`) when the customer's subscription comes from
    /// the App Store, otherwise TollWall's page (Stripe and test subscriptions) in an in-app
    /// browser, through a fresh short-lived link (see ``manageSubscriptionsURL()``).
    ///
    /// - Parameter viewController: where to present from; nil uses the app's top view controller.
    /// - Throws: ``TollwallError``, for example ``TollwallError/isUserSignatureError`` when a
    ///   signed-in customer has no valid user signature, or `network`.
    @MainActor
    static func showManageSubscriptions(from viewController: UIViewController? = nil) async throws {
        guard let core else { throw TollwallError.notConfigured }
        let host = viewController ?? UIApplication.tollwallTopViewController()
        #if !targetEnvironment(macCatalyst)
        if core.manageTarget() == .appStore, let scene = host?.view.window?.windowScene ?? UIApplication.tollwallForegroundScene() {
            do {
                try await AppStore.showManageSubscriptions(in: scene)
                core.refreshCustomerSoon() // the customer may have changed or canceled the plan
                return
            } catch {
                throw TollwallError(code: "app_store_error", message: "The App Store subscription page could not be shown: \(error.localizedDescription)")
            }
        }
        #endif
        let link = try await core.manageSubscriptionsURL()
        guard let url = URL(string: link), var top = host ?? UIApplication.tollwallTopViewController() else {
            throw TollwallError(code: "store_unavailable", message: "No view controller to show the subscription page from")
        }
        while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
        let browser = SFSafariViewController(url: url)
        browser.dismissButtonStyle = .done
        top.present(browser, animated: true)
    }
}

/// The UI a direct ``Tollwall/purchase(productIdentifier:)`` needs besides StoreKit: the test
/// purchase confirmation and the web checkout browser.
@MainActor
final class CheckoutPresenter: NSObject, SFSafariViewControllerDelegate {
    private static var active: CheckoutPresenter?
    private static weak var browser: SFSafariViewController?

    private let session: PaywallSession
    private weak var host: UIViewController?

    private init(session: PaywallSession, host: UIViewController) {
        self.session = session
        self.host = host
    }

    /// Attaches a presenter to a direct-purchase session. Returns false without a view controller.
    nonisolated static func present(_ session: PaywallSession, from viewController: UIViewController?) -> Bool {
        MainActor.assumeIsolated {
            guard let host = viewController ?? UIApplication.tollwallTopViewController() else { return false }
            let presenter = CheckoutPresenter(session: session, host: host)
            active = presenter
            session.attach { [weak presenter] state in
                MainActor.assumeIsolated { presenter?.render(state) }
            }
            return true
        }
    }

    /// Remembers the checkout browser, so the return deep link can close it.
    static func trackBrowser(_ controller: SFSafariViewController) { browser = controller }

    /// The return deep link arrived: the browser has done its job.
    static func closeBrowserAfterReturn() {
        guard let browser, browser.presentingViewController != nil, !browser.isBeingDismissed else { return }
        browser.dismiss(animated: true)
    }

    private func topmost() -> UIViewController? {
        guard var top = host ?? UIApplication.tollwallTopViewController() else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }

    private func render(_ state: CheckoutState) {
        switch state {
        case let .awaitingTestConfirmation(product, _):
            let price = product.formattedPeriod ?? product.formattedPrice
            let message = [product.name, price, Strings.testNotice].compactMap { $0 }.joined(separator: "\n")
            let alert = UIAlertController(title: "\(Strings.testBadge): \(Strings.testTitle)", message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: Strings.testCancel, style: .cancel) { [session] _ in session.confirmTestPurchase(simulate: false) })
            alert.addAction(UIAlertAction(title: Strings.testSimulate, style: .default) { [session] _ in session.confirmTestPurchase(simulate: true) })
            guard let top = topmost() else { return session.confirmTestPurchase(simulate: false) }
            top.present(alert, animated: true)
        case let .awaitingBrowser(_, url, opened):
            guard !opened else { return }
            session.browserOpened()
            guard let target = URL(string: url), let top = topmost() else { return session.browserFailed() }
            let browser = SFSafariViewController(url: target)
            browser.delegate = self
            browser.dismissButtonStyle = .cancel
            CheckoutPresenter.trackBrowser(browser)
            top.present(browser, animated: true)
        case .completed, .idle:
            if session.finished, CheckoutPresenter.active === self { CheckoutPresenter.active = nil }
        default:
            break
        }
    }

    nonisolated func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        MainActor.assumeIsolated { session.browserReturned(hint: nil) }
    }
}

extension UIApplication {
    @MainActor
    static func tollwallForegroundScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }

    /// The view controller at the top of the key window of the foreground scene.
    @MainActor
    static func tollwallTopViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let ordered = scenes.filter { $0.activationState == .foregroundActive } + scenes.filter { $0.activationState != .foregroundActive }
        let windows = ordered.flatMap(\.windows)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first else { return nil }
        var top = window.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }
}
#endif
