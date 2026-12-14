#if os(iOS)
import SafariServices
import UIKit
import WebKit

/// The paywall screen: a hardened WKWebView on the hosted paywall page, with a native loading
/// state, a native error state and the native test purchase sheet. All state lives in the
/// `PaywallSession`; this controller only renders it.
@MainActor
final class PaywallViewController: UIViewController, WKNavigationDelegate, WKScriptMessageHandler, SFSafariViewControllerDelegate {
    static let bridgeName = "tollwall"
    private static let loadTimeout: TimeInterval = 20

    private let session: PaywallSession
    private let paywallHost: String
    private var webView: WKWebView?
    private let spinner = UIActivityIndicatorView(style: .large)
    private var errorView: UIView!
    private var testSheet: TestPurchaseSheet?
    private var pageShown = false
    private var pageFailed = false
    private var pageHandlesInsets = true
    private var loadTimer: Timer?
    private var darkStatusBar: Bool?
    private var edgeConstraints: [NSLayoutConstraint] = []
    private var safeConstraints: [NSLayoutConstraint] = []

    init(session: PaywallSession) {
        self.session = session
        paywallHost = session.options.paywallHost
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
        isModalInPresentation = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        guard let dark = darkStatusBar else { return .default }
        return dark ? .darkContent : .lightContent
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Theme.background
        spinner.color = Theme.muted
        spinner.accessibilityLabel = Strings.loading
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        errorView = buildErrorView()
        errorView.isHidden = true
        view.addSubview(errorView)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 32),
            errorView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -32),
            errorView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        session.attach { [weak self] state in
            MainActor.assumeIsolated { self?.render(state) }
        }
        loadPage()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        if pageShown { pushInsetsToPage() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        loadTimer?.invalidate()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: PaywallViewController.bridgeName)
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        // Closed without the customer's choice (for example the app dismissed it): end the session.
        session.screenGone()
    }

    private func closeByUser() {
        session.dismiss()
        dismiss(animated: true)
    }

    // MARK: - layout

    private func buildErrorView() -> UIView {
        let title = UILabel()
        title.text = Strings.errorTitle
        title.font = .preferredFont(forTextStyle: .title3).bold()
        title.textColor = Theme.foreground
        title.textAlignment = .center
        title.numberOfLines = 0
        title.adjustsFontForContentSizeCategory = true
        let message = UILabel()
        message.text = Strings.errorMessage
        message.font = .preferredFont(forTextStyle: .subheadline)
        message.textColor = Theme.muted
        message.textAlignment = .center
        message.numberOfLines = 0
        message.adjustsFontForContentSizeCategory = true
        let retry = Theme.filledButton(Strings.tryAgain) { [weak self] in self?.loadPage() }
        let notNow = Theme.plainButton(Strings.notNow) { [weak self] in self?.closeByUser() }
        let stack = UIStackView(arrangedSubviews: [title, message, retry, notNow])
        stack.axis = .vertical
        stack.spacing = 8
        stack.setCustomSpacing(28, after: message)
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    // MARK: - page

    private func createWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true // the page is one inline script
        configuration.dataDetectorTypes = []
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.userContentController.add(WeakMessageHandler(self), name: PaywallViewController.bridgeName)
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.allowsLinkPreview = false
        web.allowsBackForwardNavigationGestures = false
        web.navigationDelegate = self
        web.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(web, at: 0)
        edgeConstraints = [
            web.topAnchor.constraint(equalTo: view.topAnchor),
            web.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ]
        safeConstraints = [
            web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            web.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
        ]
        NSLayoutConstraint.activate([
            web.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
        ] + edgeConstraints)
        return web
    }

    private func loadPage() {
        pageShown = false
        pageFailed = false
        pageHandlesInsets = true
        errorView.isHidden = true
        spinner.startAnimating()
        guard let urlString = session.url, PaywallURLs.isOnHost(urlString, host: paywallHost), let url = URL(string: urlString) else {
            showError()
            return
        }
        let web = webView ?? createWebView()
        webView = web
        useSafeArea(false)
        web.isHidden = true
        web.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: PaywallViewController.loadTimeout))
        loadTimer?.invalidate()
        loadTimer = Timer.scheduledTimer(withTimeInterval: PaywallViewController.loadTimeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.pageShown else { return }
                self.showError()
            }
        }
    }

    /// The page reported `ready`: reveal it.
    private func showPage() {
        guard !pageShown, !pageFailed else { return }
        pageShown = true
        loadTimer?.invalidate()
        // Reveal the page only once it has its insets, so it never flashes under the status bar.
        pushInsetsToPage { [weak self] in
            guard let self, self.pageShown, !self.pageFailed else { return }
            self.spinner.stopAnimating()
            self.errorView.isHidden = true
            self.webView?.isHidden = false
        }
        session.onPresented()
        render(session.state)
        matchPageBackground()
    }

    /// Native error state. A paywall that did not load never grants the feature by itself.
    private func showError() {
        pageFailed = true
        pageShown = false
        loadTimer?.invalidate()
        webView?.stopLoading()
        webView?.isHidden = true
        spinner.stopAnimating()
        errorView.isHidden = false
    }

    private func useSafeArea(_ safe: Bool) {
        NSLayoutConstraint.deactivate(safe ? edgeConstraints : safeConstraints)
        NSLayoutConstraint.activate(safe ? safeConstraints : edgeConstraints)
    }

    /// Hands the vertical safe-area insets to the page as padding of its shell, so its background
    /// runs edge to edge; when the page cannot take them, the web view is inset instead.
    private func pushInsetsToPage(then: (() -> Void)? = nil) {
        let insets = view.safeAreaInsets
        let script = "(function(t,b){try{var s=document.querySelector('.tw-shell');if(!s)return false;"
            + "s.style.paddingTop='calc(12px + '+t+'px)';s.style.paddingBottom='calc(12px + '+b+'px)';return true}"
            + "catch(e){return false}})(\(Int(insets.top.rounded())),\(Int(insets.bottom.rounded())))"
        webView?.evaluateJavaScript(script) { [weak self] result, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let handled = (result as? Bool) ?? false
                if handled != self.pageHandlesInsets {
                    self.pageHandlesInsets = handled
                    self.useSafeArea(!handled)
                }
                then?()
            }
        }
    }

    /// Paints the area behind the status bar in the page's own background color.
    private func matchPageBackground() {
        let script = "(function(){try{var b=getComputedStyle(document.body).backgroundColor;"
            + "if(!b||b==='transparent'||/,\\s*0\\)$/.test(b))b=getComputedStyle(document.documentElement).backgroundColor;"
            + "return b}catch(e){return ''}})()"
        webView?.evaluateJavaScript(script) { [weak self] value, _ in
            MainActor.assumeIsolated {
                guard let self, let c = CSSColor.parse(value as? String) else { return }
                self.view.backgroundColor = UIColor(red: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1)
                self.darkStatusBar = CSSColor.isLight(c)
                self.setNeedsStatusBarAppearanceUpdate()
            }
        }
    }

    private func pushState(purchasing: Bool, error: String?) {
        guard pageShown else { return }
        var message: [String: JSON] = ["type": .string("state"), "purchasing": .bool(purchasing)]
        message["error"] = error.map(JSON.string) ?? .null
        let json = JSON.object(message).stringify()
        webView?.evaluateJavaScript("window.tollwall&&window.tollwall.receive(" + JSON.quote(json) + ");", completionHandler: nil)
    }

    /// Opens an https URL outside the paywall, in an in-app browser.
    @discardableResult
    private func openExternal(_ url: String?) -> Bool {
        guard PaywallURLs.isHTTPS(url), let url, let target = URL(string: url) else { return false }
        let browser = SFSafariViewController(url: target)
        browser.dismissButtonStyle = .close
        topmost().present(browser, animated: true)
        return true
    }

    private func topmost() -> UIViewController {
        var top: UIViewController = self
        while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }

    // MARK: - WKNavigationDelegate

    @objc(webView:decidePolicyForNavigationAction:decisionHandler:)
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url?.absoluteString
        // Navigation is locked to the paywall host; everything else leaves the web view.
        if PaywallURLs.isOnHost(url, host: paywallHost) {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        if navigationAction.targetFrame?.isMainFrame ?? true, navigationAction.navigationType == .linkActivated || navigationAction.targetFrame == nil {
            openExternal(url)
        }
    }

    @objc(webView:decidePolicyForNavigationResponse:decisionHandler:)
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse, http.statusCode >= 400 {
            decisionHandler(.cancel)
            showError()
            return
        }
        decisionHandler(.allow)
    }

    @objc(webView:didFailProvisionalNavigation:withError:)
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code == NSURLErrorCancelled, (error as NSError).domain == NSURLErrorDomain { return }
        showError()
    }

    @objc(webView:didFailNavigation:withError:)
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code == NSURLErrorCancelled, (error as NSError).domain == NSURLErrorDomain { return }
        if !pageShown { showError() }
    }

    @objc(webViewWebContentProcessDidTerminate:)
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.removeFromSuperview()
        self.webView = nil
        showError()
    }

    // MARK: - bridge

    /// `window.webkit.messageHandlers.tollwall.postMessage(obj)`: the page-to-host half of the bridge.
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        // Only the paywall page itself (main frame, https, paywall host) may drive the host.
        guard message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.protocol == "https",
              message.frameInfo.securityOrigin.host.lowercased() == paywallHost.lowercased(),
              PaywallURLs.isOnHost(webView?.url?.absoluteString, host: paywallHost),
              let parsed = PaywallViewController.parse(message.body) else { return }
        switch parsed.type {
        case "ready": showPage()
        case "purchase": session.purchase(parsed.productIdentifier)
        case "restore": session.restore()
        case "close": closeByUser()
        case "open_url": openExternal(parsed.url)
        default: break
        }
    }

    static func parse(_ body: Any) -> BridgeMessage? {
        if let text = body as? String { return BridgeMessage.parse(text) }
        guard JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body), data.count <= 8192 else { return nil }
        return BridgeMessage.parse(JSON.parse(data))
    }

    // MARK: - checkout state

    private func render(_ state: CheckoutState) {
        switch state {
        case let .idle(error):
            hideTestSheet()
            pushState(purchasing: false, error: error.map(Strings.text))
        case let .awaitingTestConfirmation(product, _):
            pushState(purchasing: true, error: nil)
            showTestSheet(product)
        case let .awaitingBrowser(_, url, opened):
            hideTestSheet()
            pushState(purchasing: true, error: nil)
            if !opened { openCheckout(url) }
        case .completed:
            hideTestSheet()
            if presentingViewController != nil, !isBeingDismissed { presentingViewController?.dismiss(animated: true) }
        default:
            hideTestSheet()
            pushState(purchasing: true, error: nil)
        }
    }

    private func openCheckout(_ url: String) {
        session.browserOpened()
        guard let target = URL(string: url) else {
            session.browserFailed()
            return
        }
        let browser = SFSafariViewController(url: target)
        browser.delegate = self
        browser.dismissButtonStyle = .cancel
        CheckoutPresenter.trackBrowser(browser)
        topmost().present(browser, animated: true)
    }

    /// The customer closed the checkout browser ("Cancel").
    nonisolated func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        MainActor.assumeIsolated { session.browserReturned(hint: nil) }
    }

    // MARK: - test purchase sheet

    private func showTestSheet(_ product: ProductDef) {
        guard testSheet == nil, view.window != nil || isViewLoaded else { return }
        let sheet = TestPurchaseSheet(product: product) { [weak self] simulate in
            self?.session.confirmTestPurchase(simulate: simulate)
        }
        sheet.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(sheet)
        NSLayoutConstraint.activate([
            sheet.topAnchor.constraint(equalTo: view.topAnchor),
            sheet.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            sheet.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            sheet.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        testSheet = sheet
        UIAccessibility.post(notification: .screenChanged, argument: sheet)
    }

    private func hideTestSheet() {
        testSheet?.removeFromSuperview()
        testSheet = nil
    }
}

/// Breaks the retain cycle between WKUserContentController and the controller.
@MainActor
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
#endif
