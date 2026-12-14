import Foundation

/// A non-2xx answer from the API: `{ "error": { "code", "message" } }`.
struct ApiError: Error {
    let status: Int
    let code: String
    let message: String

    static let signatureHeader = "X-Tollwall-User-Signature"
    static let signatureRequired = "user_signature_required"
    static let signatureInvalid = "invalid_user_signature"

    var isSignatureError: Bool { code == ApiError.signatureRequired || code == ApiError.signatureInvalid }
}

enum ConfigResponse {
    case notModified
    case fresh(body: String, etag: String?)
}

/// The SDK API (`/v1/sdk/` + path).
struct Api: Sendable {
    let http: HTTPTransport
    let base: String
    let apiKey: String
    let clientHeaders: [String: String]
    let log: Log

    init(http: HTTPTransport, baseURL: String, apiKey: String, clientHeaders: [String: String], log: Log) {
        self.http = http
        var trimmed = baseURL
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        base = trimmed + "/v1/sdk"
        self.apiKey = apiKey
        self.clientHeaders = clientHeaders
        self.log = log
    }

    func config(etag: String?) async throws -> ConfigResponse {
        let extra = etag.map { ["If-None-Match": $0] } ?? [:]
        let response = try await send("GET", "/config", body: nil, extraHeaders: extra, allow304: true)
        if response.status == 304 { return .notModified }
        return .fresh(body: response.body, etag: response.headers["etag"])
    }

    func customer(_ appUserId: String, signature: String?) async throws -> String {
        try await send("GET", "/customers/" + Api.encodePath(appUserId), body: nil, signature: signature).body
    }

    /// Mints a short-lived manage link: `201 { url, expires_at }`.
    func manageSession(_ appUserId: String, signature: String?) async throws -> JSON {
        let body = try await send("POST", "/customers/" + Api.encodePath(appUserId) + "/manage-session", body: .object([:]), signature: signature).body
        guard let json = JSON.parseObject(body) else { throw ApiError(status: 201, code: "internal", message: "Unexpected manage-session response") }
        return json
    }

    func identify(_ appUserId: String, anonymousId: String?, attributes: [String: JSON], signature: String?) async throws -> String {
        var body: [String: JSON] = ["app_user_id": .string(appUserId)]
        if let anonymousId { body["anonymous_id"] = .string(anonymousId) }
        if !attributes.isEmpty { body["attributes"] = .object(attributes) }
        return try await send("POST", "/identify", body: .object(body), signature: signature).body
    }

    func setAttributes(_ appUserId: String, attributes: [String: JSON], signature: String?) async throws -> String {
        try await send(
            "POST", "/customers/" + Api.encodePath(appUserId) + "/attributes",
            body: .object(["attributes": .object(attributes)]), signature: signature
        ).body
    }

    func checkout(_ body: [String: JSON], signature: String?) async throws -> JSON {
        let text = try await send("POST", "/checkout", body: .object(body), signature: signature).body
        guard let json = JSON.parseObject(text) else { throw ApiError(status: 200, code: "internal", message: "Unexpected checkout response") }
        return json
    }

    func testPurchase(_ appUserId: String, token: String, outcome: String, signature: String?) async throws -> String {
        try await send(
            "POST", "/purchases/test",
            body: .object(["app_user_id": .string(appUserId), "token": .string(token), "outcome": .string(outcome)]),
            signature: signature
        ).body
    }

    /// Submits a StoreKit 2 signed transaction (`Transaction.jwsRepresentation`). `paywall` is the
    /// paywall the purchase was started from (its id, placement and variant are sent as the
    /// purchase's attribution); nil for purchases outside a paywall.
    func appStoreReceipt(_ appUserId: String, signedTransaction: String, productIdentifier: String?, paywall: PaywallInfo? = nil, signature: String?) async throws -> String {
        var body: [String: JSON] = [
            "app_user_id": .string(appUserId),
            "store": .string("app_store"),
            "signed_transaction": .string(signedTransaction),
        ]
        if let productIdentifier { body["product_identifier"] = .string(productIdentifier) }
        if let paywall {
            body["paywall_id"] = .string(paywall.paywallId)
            body["placement"] = .string(paywall.placement)
            body["variant_id"] = paywall.variantId.map(JSON.string)
        }
        return try await send("POST", "/receipts", body: .object(body), signature: signature).body
    }

    func restore(_ appUserId: String, signature: String?) async throws -> String {
        try await send("POST", "/restore", body: .object(["app_user_id": .string(appUserId)]), signature: signature).body
    }

    /// Sends analytics events. Any 2xx is final: a `202 { accepted, dropped }` means the project's
    /// daily cap dropped some of them, and dropped events must not be sent again.
    func events(_ appUserId: String, events: [JSON], signature: String?) async throws {
        _ = try await send("POST", "/events", body: .object(["app_user_id": .string(appUserId), "events": .array(events)]), signature: signature)
    }

    private func send(
        _ method: String,
        _ path: String,
        body: JSON?,
        extraHeaders: [String: String] = [:],
        allow304: Bool = false,
        signature: String? = nil
    ) async throws -> HTTPResponse {
        var headers: [String: String] = [
            "Authorization": "Bearer \(apiKey)",
            "Accept": "application/json",
        ]
        headers.merge(clientHeaders) { _, new in new }
        headers.merge(extraHeaders) { _, new in new }
        // Proof from the app's own server that this customer id is theirs. Never logged.
        if let signature, !signature.isEmpty { headers[ApiError.signatureHeader] = signature }
        if body != nil { headers["Content-Type"] = "application/json" }
        let response: HTTPResponse
        do {
            response = try await http.execute(HTTPRequest(method: method, url: base + path, headers: headers, body: body?.stringify()))
        } catch {
            log.debug("\(method) \(Api.logPath(path)) failed: \(error)")
            throw (error as? NetworkError) ?? NetworkError(reason: String(describing: type(of: error)))
        }
        log.debug("\(method) \(Api.logPath(path)) -> \(response.status)")
        if (200 ... 299).contains(response.status) || (allow304 && response.status == 304) { return response }
        let error = JSON.parseObject(response.body)?["error"]
        throw ApiError(
            status: response.status,
            code: error?.string("code") ?? "http_\(response.status)",
            message: error?.string("message") ?? "Request failed (\(response.status))"
        )
    }

    /// Customer ids stay out of the log.
    static func logPath(_ path: String) -> String {
        guard path.hasPrefix("/customers/") else { return path }
        let last = path.split(separator: "/").last.map(String.init) ?? ""
        return "/customers/…" + (last == "attributes" || last == "manage-session" ? "/\(last)" : "")
    }

    /// Percent-encodes one path segment (everything but unreserved characters).
    static func encodePath(_ segment: String) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        allowed.insert(charactersIn: "-._~")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
    }
}
