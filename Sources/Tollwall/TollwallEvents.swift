import Foundation

/// An analytics event the SDK handled, for forwarding to your own analytics tool. See
/// ``Tollwall/onEvent(_:)``.
///
/// `name` is one of `placement_registered`, `paywall_open`, `paywall_close`, `paywall_decline`,
/// `holdout`, `purchase_start`, `purchase_cancel`, `purchase_fail`, `purchase_complete`, `restore`
/// (the events TollWall records), or `entitlements_changed` (the customer's set of active
/// entitlements changed since the SDK last saw it; never for the first load of a customer).
///
/// `properties` is flat and a key is absent when its value is unknown: `placement`, `paywall_id`,
/// `variant_id`, `rule_id`, `product_identifier`, `environment` (`test` or `live`, from the key),
/// and `entitlements` (comma-separated active entitlement ids) on `entitlements_changed`,
/// `purchase_complete` and `restore`. Events never carry the customer id or personal data.
public struct TollwallEvent: Sendable, Equatable {
    /// The event name, for example `paywall_open`.
    public let name: String
    /// The event's properties. Every value is a string.
    public let properties: [String: String]

    /// Creates an event (useful in your own tests).
    public init(name: String, properties: [String: String]) {
        self.name = name
        self.properties = properties
    }
}

/// Returned by ``Tollwall/onEvent(_:)``. Call ``cancel()`` to stop receiving events. Releasing
/// the subscription does not cancel it.
public final class TollwallEventSubscription: @unchecked Sendable {
    private let lock = NSLock()
    private var onCancel: (() -> Void)?

    init(onCancel: @escaping () -> Void) { self.onCancel = onCancel }

    /// Stops the listener. Safe to call more than once and from any thread.
    public func cancel() {
        let action: (() -> Void)? = lock.locked {
            defer { onCancel = nil }
            return onCancel
        }
        action?()
    }
}

/// Sends TollWall events to Microsoft Clarity, without TollWall depending on the Clarity SDK:
/// pass Clarity's two functions in.
///
/// ```swift
/// let clarity = ClarityAdapter(
///     sendCustomEvent: { ClaritySDK.sendCustomEvent(value: $0) },
///     setCustomTag: { ClaritySDK.setCustomTag(key: $0, value: $1) }
/// )
/// Tollwall.onEvent(clarity.handle)
/// ```
///
/// For each event, every property becomes a custom tag `tollwall_<key>` (values cut to 255
/// characters), then the custom event `tollwall_<name>` is sent.
public struct ClarityAdapter {
    /// Clarity's limit for a custom tag value.
    public static let maxTagValueLength = 255

    private let sendCustomEvent: (String) -> Void
    private let setCustomTag: (String, String) -> Void

    /// - Parameters:
    ///   - sendCustomEvent: calls `ClaritySDK.sendCustomEvent(value:)`.
    ///   - setCustomTag: calls `ClaritySDK.setCustomTag(key:value:)`.
    public init(sendCustomEvent: @escaping (String) -> Void, setCustomTag: @escaping (String, String) -> Void) {
        self.sendCustomEvent = sendCustomEvent
        self.setCustomTag = setCustomTag
    }

    /// Forwards one event to Clarity. Pass this to ``Tollwall/onEvent(_:)``.
    public func handle(_ event: TollwallEvent) {
        for key in event.properties.keys.sorted() {
            setCustomTag("tollwall_" + key, String(event.properties[key]!.prefix(ClarityAdapter.maxTagValueLength)))
        }
        sendCustomEvent("tollwall_" + event.name)
    }
}
