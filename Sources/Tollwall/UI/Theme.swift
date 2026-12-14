#if os(iOS)
import UIKit

/// TollWall's colors for the native parts of the paywall (loading, error, test sheet). They follow
/// the system light and dark appearance, like the hosted page.
@MainActor
enum Theme {
    static let background = dynamic(light: 0xFFF9EC, dark: 0x12101F)
    static let foreground = dynamic(light: 0x17132B, dark: 0xF4EFE3)
    static let muted = dynamic(light: 0x6B6780, dark: 0xA9A4BC)
    static let accent = dynamic(light: 0xFF6B35, dark: 0xFF7A47)
    static let onAccent = rgb(0x17132B)
    static let sheet = dynamic(light: 0xFFFFFF, dark: 0x1D1A30)
    static let badge = rgb(0xFFD23F)
    static let onBadge = rgb(0x17132B)
    static let scrim = UIColor.black.withAlphaComponent(0.6)

    static func rgb(_ hex: Int) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    static func dynamic(light: Int, dark: Int) -> UIColor {
        let l = rgb(light), d = rgb(dark)
        return UIColor { $0.userInterfaceStyle == .dark ? d : l }
    }

    static func filledButton(_ title: String, action: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.setTitleColor(onAccent, for: .normal)
        button.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.backgroundColor = accent
        button.layer.cornerRadius = 12
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 52).isActive = true
        button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered)
        return button
    }

    static func plainButton(_ title: String, action: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.setTitleColor(foreground, for: .normal)
        button.titleLabel?.font = .preferredFont(forTextStyle: .body)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 52).isActive = true
        button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered)
        return button
    }
}

/// The SDK's own texts (US English).
enum Strings {
    static let loading = "Loading"
    static let errorTitle = "This page could not be loaded"
    static let errorMessage = "Check your connection and try again."
    static let tryAgain = "Try again"
    static let notNow = "Not now"
    static let testTitle = "Test purchase"
    static let testBadge = "TEST"
    static let testNotice = "This is the TollWall test store. No real charge is made."
    static let testSimulate = "Simulate purchase"
    static let testCancel = "Cancel"
    static let restoreNone = "No active purchases were found for this account."
    static let purchaseError = "Something went wrong. Please try again."
    static let purchasePending = "Your purchase is still processing. It will unlock shortly."

    static func text(_ error: SessionError) -> String {
        switch error {
        case .purchaseFailed: return purchaseError
        case .purchasePending: return purchasePending
        case .restoreNone: return restoreNone
        }
    }
}

extension UIFont {
    func bold() -> UIFont {
        guard let descriptor = fontDescriptor.withSymbolicTraits(.traitBold) else { return self }
        return UIFont(descriptor: descriptor, size: 0)
    }
}

/// The native "Test purchase" bottom sheet: a scrim over the paywall with the sheet at the bottom
/// edge, clearly labeled TEST. A tap outside the sheet cancels.
@MainActor
final class TestPurchaseSheet: UIView {
    private let answer: (Bool) -> Void
    private var answered = false

    init(product: ProductDef, answer: @escaping (Bool) -> Void) {
        self.answer = answer
        super.init(frame: .zero)
        backgroundColor = Theme.scrim
        accessibilityViewIsModal = true
        let scrimTap = UITapGestureRecognizer(target: self, action: #selector(scrimTapped(_:)))
        scrimTap.cancelsTouchesInView = false // the sheet's buttons keep working
        addGestureRecognizer(scrimTap)

        let card = UIView()
        card.backgroundColor = Theme.sheet
        card.layer.cornerRadius = 20
        card.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        let badge = PaddedLabel()
        badge.text = Strings.testBadge
        badge.font = .systemFont(ofSize: 12, weight: .bold)
        badge.textColor = Theme.onBadge
        badge.backgroundColor = Theme.badge
        badge.layer.cornerRadius = 11
        badge.clipsToBounds = true
        badge.setContentHuggingPriority(.required, for: .horizontal)
        let title = UILabel()
        title.text = Strings.testTitle
        title.font = .preferredFont(forTextStyle: .title3).bold()
        title.textColor = Theme.foreground
        title.adjustsFontForContentSizeCategory = true
        let header = UIStackView(arrangedSubviews: [badge, title])
        header.spacing = 10
        header.alignment = .center

        let name = UILabel()
        name.text = product.name
        name.font = .preferredFont(forTextStyle: .headline)
        name.textColor = Theme.foreground
        name.numberOfLines = 0
        name.adjustsFontForContentSizeCategory = true
        let price = UILabel()
        price.text = product.formattedPeriod ?? product.formattedPrice
        price.font = .preferredFont(forTextStyle: .body)
        price.textColor = Theme.foreground
        price.isHidden = price.text == nil
        price.adjustsFontForContentSizeCategory = true
        let notice = UILabel()
        notice.text = Strings.testNotice
        notice.font = .preferredFont(forTextStyle: .subheadline)
        notice.textColor = Theme.muted
        notice.numberOfLines = 0
        notice.adjustsFontForContentSizeCategory = true

        let simulate = Theme.filledButton(Strings.testSimulate) { [weak self] in self?.finish(true) }
        let cancel = Theme.plainButton(Strings.testCancel) { [weak self] in self?.finish(false) }
        let stack = UIStackView(arrangedSubviews: [header, name, price, notice, simulate, cancel])
        stack.axis = .vertical
        stack.spacing = 2
        stack.setCustomSpacing(20, after: header)
        stack.setCustomSpacing(12, after: price)
        stack.setCustomSpacing(24, after: notice)
        stack.setCustomSpacing(8, after: simulate)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),
            card.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: card.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: card.safeAreaLayoutGuide.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(equalTo: card.safeAreaLayoutGuide.bottomAnchor, constant: -16),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func scrimTapped(_ gesture: UITapGestureRecognizer) {
        // Only taps outside the card cancel.
        let point = gesture.location(in: self)
        if let card = subviews.first, card.frame.contains(point) { return }
        finish(false)
    }

    override func accessibilityPerformEscape() -> Bool {
        finish(false)
        return true
    }

    private func finish(_ simulate: Bool) {
        guard !answered else { return }
        answered = true
        answer(simulate)
    }
}

private final class PaddedLabel: UILabel {
    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: UIEdgeInsets(top: 4, left: 10, bottom: 4, right: 10))) }
    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + 20, height: size.height + 8)
    }
}
#endif
