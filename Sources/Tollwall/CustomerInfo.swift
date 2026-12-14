import Foundation

/// What a customer owns right now, as TollWall reports it.
public struct CustomerInfo: Equatable, Sendable {
    /// The customer id this information belongs to.
    public let appUserId: String
    /// `"test"` or `"live"`, decided by the API key.
    public let environment: String
    /// Every entitlement the customer has or had a source for, by identifier. Check
    /// ``EntitlementInfo/isActive``, or use ``activeEntitlements``.
    public let entitlements: [String: EntitlementInfo]
    /// Identifiers of the entitlements that were active when the server produced this object.
    public let activeEntitlements: Set<String>
    /// The customer's purchases, newest state.
    public let purchases: [PurchaseInfo]
    /// When the server produced this object.
    public let asOf: Date?

    /// True when an active entitlement comes from a subscription (it has an end of period).
    public var hasActiveSubscription: Bool {
        entitlements.values.contains { $0.isActive && $0.expiresAt != nil && $0.store != "granted" }
    }

    /// True when `identifier` was active when the server produced this object.
    public func isActive(_ identifier: String) -> Bool { activeEntitlements.contains(identifier) }

    /// Builds a CustomerInfo from an API response; nil when it is not one. An empty answer (the
    /// project's new-customer cap was reached) is simply a customer with nothing.
    static func from(_ json: JSON?, fallbackUserId: String? = nil) -> CustomerInfo? {
        guard let json, json.objectValue != nil, json["error"] == nil else { return nil }
        guard let appUserId = json.string("app_user_id") ?? fallbackUserId else { return nil }
        var entitlements: [String: EntitlementInfo] = [:]
        for (identifier, e) in json.object("entitlements") ?? [:] where e.objectValue != nil {
            entitlements[identifier] = EntitlementInfo(
                identifier: identifier,
                isActive: e.bool("active"),
                productIdentifier: e.string("product_identifier"),
                store: e.string("store"),
                periodType: e.string("period_type"),
                purchasedAt: IsoTime.parse(e.string("purchased_at")),
                expiresAt: IsoTime.parse(e.string("expires_at")),
                willRenew: e.bool("will_renew")
            )
        }
        var active = Set(entitlements.values.filter(\.isActive).map(\.identifier))
        active.formUnion(json.strings("active_entitlements"))
        let purchases: [PurchaseInfo] = json.list("purchases").compactMap { p in
            guard let id = p.string("id") else { return nil }
            return PurchaseInfo(
                id: id,
                productIdentifier: p.string("product_identifier"),
                store: p.string("store"),
                status: p.string("status"),
                periodType: p.string("period_type"),
                purchasedAt: IsoTime.parse(p.string("purchased_at")),
                expiresAt: IsoTime.parse(p.string("expires_at")),
                willRenew: p.bool("will_renew")
            )
        }
        return CustomerInfo(
            appUserId: appUserId,
            environment: json.string("environment") ?? "",
            entitlements: entitlements,
            activeEntitlements: active,
            purchases: purchases,
            asOf: IsoTime.parse(json.string("as_of"))
        )
    }

    /// The same information without `asOf`, to tell whether anything changed.
    func sameContent(as other: CustomerInfo?) -> Bool {
        guard let other else { return false }
        return appUserId == other.appUserId && environment == other.environment && entitlements == other.entitlements
            && activeEntitlements == other.activeEntitlements && purchases == other.purchases
    }
}

/// One entitlement of a customer.
public struct EntitlementInfo: Equatable, Sendable {
    /// The entitlement identifier, for example `"pro"`.
    public let identifier: String
    /// Whether the entitlement granted access when the server produced it.
    public let isActive: Bool
    /// The product that grants it; nil for a granted entitlement.
    public let productIdentifier: String?
    /// `"app_store"`, `"stripe"`, `"play_store"`, `"test"` or `"granted"`.
    public let store: String?
    /// `"normal"` or `"trial"`.
    public let periodType: String?
    /// When the granting purchase was made.
    public let purchasedAt: Date?
    /// When access ends unless it renews; nil for lifetime access.
    public let expiresAt: Date?
    /// Whether the subscription renews at ``expiresAt``.
    public let willRenew: Bool
}

/// One purchase of a customer.
public struct PurchaseInfo: Equatable, Sendable {
    /// The TollWall purchase id (`pur_...`).
    public let id: String
    /// The purchased product.
    public let productIdentifier: String?
    /// `"app_store"`, `"stripe"`, `"play_store"`, `"test"` or `"granted"`.
    public let store: String?
    /// `active`, `in_grace`, `canceled`, `expired`, `refunded` or `paused`.
    public let status: String?
    /// `"normal"` or `"trial"`.
    public let periodType: String?
    /// When the purchase was made.
    public let purchasedAt: Date?
    /// End of the paid period; nil for a one-time purchase.
    public let expiresAt: Date?
    /// Whether the purchase renews at ``expiresAt``.
    public let willRenew: Bool
}
