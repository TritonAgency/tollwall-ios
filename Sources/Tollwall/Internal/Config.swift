import Foundation

struct PaywallDef: Equatable, Sendable {
    let id: String
    let identifier: String?
    let gated: Bool
    let closeButton: Bool
    let url: String
}

struct ProductDef: Equatable, Sendable {
    let identifier: String
    let name: String
    let type: String?
    let formattedPrice: String?
    let formattedPeriod: String?
    let entitlements: [String]
    let stores: [String]
    /// The id StoreKit knows the product by (`products[].app_store_product_id`), or nil.
    let appStoreProductId: String?

    /// A product as `/v1/sdk/config` and `/v1/sdk/checkout` describe it.
    static func from(_ json: JSON?) -> ProductDef? {
        guard let json, let identifier = json.string("identifier") else { return nil }
        let price = json["price"]
        let appStoreId = json.string("app_store_product_id").flatMap { $0.isEmpty ? nil : $0 }
        return ProductDef(
            identifier: identifier,
            name: json.string("name") ?? identifier,
            type: json.string("type"),
            formattedPrice: price?.string("formatted"),
            formattedPeriod: price?.string("formatted_period"),
            entitlements: json.strings("entitlements"),
            stores: json.strings("stores"),
            appStoreProductId: appStoreId
        )
    }

    func with(identifier: String) -> ProductDef {
        ProductDef(identifier: identifier, name: name, type: type, formattedPrice: formattedPrice, formattedPeriod: formattedPeriod,
                   entitlements: entitlements, stores: stores, appStoreProductId: appStoreProductId)
    }

    /// The StoreKit product id when this product is sold through the App Store.
    var appStoreId: String? { stores.contains("app_store") ? appStoreProductId : nil }
}

/// The parsed `/v1/sdk/config` document. Placements stay raw: the evaluator reads them as-is.
struct SdkConfig: Sendable {
    let environment: String?
    /// The project refuses signed-in (not anonymous) customer ids that carry no user signature.
    let signedUserIdsRequired: Bool
    let placements: [String: JSON]
    let paywalls: [String: PaywallDef]
    let products: [String: ProductDef]

    init(_ raw: JSON) {
        environment = raw.string("environment")
        signedUserIdsRequired = raw.bool("signed_user_ids_required")
        var placements: [String: JSON] = [:]
        for p in raw.list("placements") {
            guard let name = p.string("name") else { continue }
            placements[name] = p
        }
        self.placements = placements
        var paywalls: [String: PaywallDef] = [:]
        for w in raw.list("paywalls") {
            guard let id = w.string("id"), let url = w.string("url") else { continue }
            paywalls[id] = PaywallDef(id: id, identifier: w.string("identifier"), gated: w.bool("gated"),
                                      closeButton: w["close_button"] != .bool(false), url: url)
        }
        self.paywalls = paywalls
        var products: [String: ProductDef] = [:]
        for item in raw.list("products") {
            guard let product = ProductDef.from(item) else { continue }
            products[product.identifier] = product
        }
        self.products = products
    }

    static func parse(_ text: String?) -> SdkConfig? {
        guard let json = JSON.parseObject(text), json["placements"]?.arrayValue != nil else { return nil }
        return SdkConfig(json)
    }

    /// The TollWall product sold under the App Store product id `appStoreId`.
    func product(appStoreId: String) -> ProductDef? {
        products.values.first { $0.appStoreProductId == appStoreId }
    }
}

enum PaywallURLs {
    /// The hosted paywall URL with the query the page expects (spec section 5).
    static func build(base: String, apiKey: String, appUserId: String, placement: String?, returnURL: String?) -> String {
        var query: [String] = []
        func add(_ name: String, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            query.append(name + "=" + Api.encodePath(value))
        }
        add("pk", apiKey)
        add("user", appUserId)
        add("embed", "webview")
        add("placement", placement)
        add("return_url", returnURL)
        return base + (base.contains("?") ? "&" : "?") + query.joined(separator: "&")
    }

    /// True for an https URL on exactly `host` (default port, no user info).
    static func isOnHost(_ url: String?, host: String) -> Bool {
        guard let url, let c = URLComponents(string: url) else { return false }
        return c.scheme?.lowercased() == "https" && c.host?.lowercased() == host.lowercased()
            && (c.port == nil || c.port == 443) && c.user == nil && c.password == nil
    }

    static func isHTTPS(_ url: String?) -> Bool {
        guard let url, let c = URLComponents(string: url) else { return false }
        return c.scheme?.lowercased() == "https" && !(c.host ?? "").isEmpty
    }

    /// Whether `url` is the checkout return deep link `returnURL` (same prefix on a boundary).
    /// Returns the `tollwall` query value (`success`, `canceled`), "" when it has none, or nil when
    /// the URL is not ours.
    static func returnOutcome(_ url: String?, returnURL: String?) -> String? {
        guard let url, !url.isEmpty, let returnURL, !returnURL.isEmpty, url.hasPrefix(returnURL) else { return nil }
        let rest = url.dropFirst(returnURL.count)
        if let first = rest.first, !"?/#&".contains(first) { return nil }
        guard let q = url.firstIndex(of: "?") else { return "" }
        var query = url[url.index(after: q)...]
        if let hash = query.firstIndex(of: "#") { query = query[..<hash] }
        for pair in query.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.first == "tollwall" { return parts.count > 1 ? String(parts[1]) : "" }
        }
        return ""
    }
}

/// A message from the paywall page: `{ "v": 1, "type": ..., "product_identifier"?, "url"? }`.
struct BridgeMessage: Equatable, Sendable {
    let type: String
    let productIdentifier: String?
    let url: String?

    private static let types: Set<String> = ["ready", "purchase", "restore", "close", "open_url"]

    static func parse(_ json: String?) -> BridgeMessage? {
        guard let json, json.utf8.count <= 8192 else { return nil }
        return parse(JSON.parseObject(json))
    }

    static func parse(_ map: JSON?) -> BridgeMessage? {
        guard let map, map.objectValue != nil, map["v"] == .number(1),
              let type = map.string("type"), types.contains(type) else { return nil }
        return BridgeMessage(type: type, productIdentifier: map.string("product_identifier"), url: map.string("url"))
    }
}

enum CSSColor {
    /// Parses a computed CSS color (`rgb(255, 249, 236)`, `rgba(0, 0, 0, 0.5)`) to opaque RGB
    /// components 0–255. Nil for anything else, and for a fully transparent color.
    static func parse(_ css: String?) -> (r: Int, g: Int, b: Int)? {
        guard var s = css?.trimmingCharacters(in: .whitespaces).lowercased() else { return nil }
        if s.hasPrefix("rgba(") { s.removeFirst(5) } else if s.hasPrefix("rgb(") { s.removeFirst(4) } else { return nil }
        guard s.hasSuffix(")") else { return nil }
        s.removeLast()
        let parts = s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 3 || parts.count == 4 else { return nil }
        guard let r = Int(parts[0]), let g = Int(parts[1]), let b = Int(parts[2]),
              (0 ... 255).contains(r), (0 ... 255).contains(g), (0 ... 255).contains(b) else { return nil }
        if parts.count == 4, (Double(parts[3]) ?? 0) <= 0 { return nil }
        return (r, g, b)
    }

    /// True when dark text reads better on the color (so the status bar should be dark).
    static func isLight(_ c: (r: Int, g: Int, b: Int)) -> Bool {
        0.299 * Double(c.r) + 0.587 * Double(c.g) + 0.114 * Double(c.b) >= 150
    }
}

/// The App Store `appAccountToken` for a customer: a UUID derived from the TollWall customer id,
/// so the same customer always gets the same token on every device. It is the first 16 bytes of
/// SHA-256("tollwall:app_account_token:" + app_user_id), with the RFC 9562 version (8, custom)
/// and variant bits set.
enum AppAccountToken {
    static func uuid(for appUserId: String) -> UUID {
        var b = Array(SHA256.hash("tollwall:app_account_token:" + appUserId).prefix(16))
        b[6] = (b[6] & 0x0F) | 0x80
        b[8] = (b[8] & 0x3F) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}
