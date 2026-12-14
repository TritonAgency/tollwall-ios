#if os(iOS) && canImport(SwiftUI) && canImport(Combine)
import Combine
import SwiftUI

public extension View {
    /// Gates a feature from SwiftUI. When `isPresented` becomes true, the SDK registers
    /// `placement` (see ``Tollwall/register(placement:params:feature:)``), sets `isPresented` back
    /// to false, and runs `feature` when the customer may use it, showing the paywall first when
    /// one applies.
    ///
    /// ```swift
    /// Button("Add server") { addServer = true }
    ///     .tollwallPlacement("add_server", isPresented: $addServer, params: ["server_count": servers.count]) {
    ///         servers.append(Server())
    ///     }
    /// ```
    func tollwallPlacement(
        _ placement: String,
        isPresented: Binding<Bool>,
        params: [String: Any] = [:],
        feature: @escaping () -> Void
    ) -> some View {
        modifier(TollwallPlacementModifier(placement: placement, isPresented: isPresented, params: params, feature: feature))
    }

    /// Hands TollWall's web checkout return link to the SDK (see ``TollwallOptions/returnURL``).
    /// Other links reach `perform`.
    func onTollwallOpenURL(perform: ((URL) -> Void)? = nil) -> some View {
        onOpenURL { url in
            if !Tollwall.handle(url: url) { perform?(url) }
        }
    }
}

struct TollwallPlacementModifier: ViewModifier {
    let placement: String
    @Binding var isPresented: Bool
    let params: [String: Any]
    let feature: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: isPresented) { requested in
            guard requested else { return }
            isPresented = false
            Tollwall.register(placement: placement, params: params, feature: feature)
        }
    }
}

/// The customer's ``CustomerInfo`` as an `ObservableObject`, for SwiftUI views:
///
/// ```swift
/// @StateObject private var customer = TollwallCustomer()
/// ...
/// Text(customer.isEntitled("pro") ? "Pro" : "Free")
/// ```
@MainActor
public final class TollwallCustomer: ObservableObject {
    /// The cached customer, updated whenever the SDK reads it from the server.
    @Published public private(set) var customerInfo: CustomerInfo?
    private var task: Task<Void, Never>?

    public init() {
        customerInfo = Tollwall.cachedCustomerInfo
        task = Task { [weak self] in
            for await info in Tollwall.customerInfoUpdates {
                self?.customerInfo = info
            }
        }
    }

    deinit { task?.cancel() }

    /// Whether the customer has `identifier` right now (see ``Tollwall/isEntitled(_:)``).
    public func isEntitled(_ identifier: String) -> Bool {
        _ = customerInfo // read the published value, so views refresh when it changes
        return Tollwall.isEntitled(identifier)
    }
}
#endif
