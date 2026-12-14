import Foundation

enum Outcome: String, Sendable { case allow, holdout, paywall }

struct Evaluation: Equatable, Sendable {
    let outcome: Outcome
    let ruleId: String?
    let variantId: String?
    let paywallId: String?

    static let allow = Evaluation(outcome: .allow, ruleId: nil, variantId: nil, paywallId: nil)
}

/// Placement evaluation, identical in every TollWall SDK (system spec section 4) and checked
/// against the shared fixtures. Pure: JSON values in, a decision out.
enum Evaluator {

    static func evaluate(
        placement: JSON?,
        activeEntitlements: Set<String>,
        params: [String: JSON],
        user: [String: JSON],
        device: [String: JSON],
        appUserId: String
    ) -> Evaluation {
        guard let placement, placement.objectValue != nil, placement["paused"] != .bool(true) else { return .allow }
        let scope: JSON = .object(["params": .object(params), "user": .object(user), "device": .object(device)])
        for rule in placement.list("rules") {
            guard rule.objectValue != nil else { continue }
            if rule["paused"] == .bool(true) { continue }
            if rule.list("skip_if_entitled").contains(where: { $0.stringValue.map(activeEntitlements.contains) ?? false }) { continue }
            if !matchConditions(rule["conditions"], scope) { continue }
            // The first matching rule wins, whatever its variants say.
            let ruleId = rule.string("id") ?? "undefined"
            let bucket = Double(bucketFor(appUserId: appUserId, ruleId: ruleId))
            var cumulative = 0.0
            for variant in rule.list("variants") {
                guard variant.objectValue != nil else { continue }
                cumulative += weightOf(variant["weight"])
                if bucket < cumulative {
                    let variantId = variant.string("id")
                    guard let paywallId = variant.string("paywall_id") else {
                        return Evaluation(outcome: .holdout, ruleId: ruleId, variantId: variantId, paywallId: nil)
                    }
                    return Evaluation(outcome: .paywall, ruleId: ruleId, variantId: variantId, paywallId: paywallId)
                }
            }
            return Evaluation(outcome: .allow, ruleId: ruleId, variantId: nil, paywallId: nil) // weights short of 100, or no variants
        }
        return .allow
    }

    /// First 4 bytes of SHA-256("<app_user_id>:<rule_id>") as a big-endian uint32, mod 100.
    static func bucketFor(appUserId: String, ruleId: String) -> Int {
        let d = SHA256.hash("\(appUserId):\(ruleId)")
        let value = UInt32(d[0]) << 24 | UInt32(d[1]) << 16 | UInt32(d[2]) << 8 | UInt32(d[3])
        return Int(value % 100)
    }

    private static func weightOf(_ raw: JSON?) -> Double {
        switch raw {
        case let .number(d)?: return d.isNaN ? 0 : d
        case let .string(s)?: return Double(s.trimmingCharacters(in: .whitespaces)) ?? 0
        case let .bool(b)?: return b ? 1 : 0
        default: return 0
        }
    }

    /// Dotted path into { params, user, device }. nil (or JSON null) means missing.
    static func resolveAttr(_ scope: JSON, _ path: String) -> JSON? {
        var current: JSON = scope
        for segment in path.split(separator: ".", omittingEmptySubsequences: false) {
            guard case let .object(map) = current, let next = map[String(segment)] else { return nil }
            current = next
        }
        return current.isNull ? nil : current
    }

    /// Strict: same JSON type and same value. "2" never equals 2; strings compare by UTF-16 code
    /// unit, as JavaScript does (Swift's `==` would treat canonically equivalent strings as equal).
    private static func eq(_ a: JSON?, _ b: JSON?) -> Bool {
        switch (a, b) {
        case let (.string(x)?, .string(y)?): return x.utf16.elementsEqual(y.utf16)
        case let (.number(x)?, .number(y)?): return x == y
        case let (.bool(x)?, .bool(y)?): return x == y
        default: return false
        }
    }

    private static func compare(_ a: JSON?, _ b: JSON?) -> Int? {
        switch (a, b) {
        case let (.number(x)?, .number(y)?):
            if x.isNaN || y.isNaN { return nil }
            return x < y ? -1 : (x > y ? 1 : 0)
        case let (.string(x)?, .string(y)?):
            if x.utf16.elementsEqual(y.utf16) { return 0 }
            return x.utf16.lexicographicallyPrecedes(y.utf16) ? -1 : 1
        default: return nil
        }
    }

    private static func containsUTF16(_ haystack: String, _ needle: String) -> Bool {
        let h = Array(haystack.utf16), n = Array(needle.utf16)
        if n.isEmpty { return true }
        if n.count > h.count { return false }
        for start in 0 ... (h.count - n.count) where h[start] == n[0] {
            if Array(h[start ..< start + n.count]) == n { return true }
        }
        return false
    }

    static func matchCondition(_ raw: JSON, _ scope: JSON) -> Bool {
        guard raw.objectValue != nil, let attr = raw.string("attr") else { return false }
        let actual = resolveAttr(scope, attr)
        let missing = actual == nil
        let value = raw["value"]
        switch raw.string("op") {
        case "exists": return value == .bool(false) ? missing : !missing
        case "neq": return missing || !eq(actual, value)
        case "eq": return !missing && eq(actual, value)
        case let op? where ["gt", "gte", "lt", "lte"].contains(op):
            guard !missing, let c = compare(actual, value) else { return false }
            switch op {
            case "gt": return c > 0
            case "gte": return c >= 0
            case "lt": return c < 0
            default: return c <= 0
            }
        case "in":
            guard !missing, case let .array(items)? = value else { return false }
            return items.contains { eq(actual, $0) }
        case "contains":
            switch actual {
            case let .string(s)?:
                guard case let .string(needle)? = value else { return false }
                return containsUTF16(s, needle)
            case let .array(items)?:
                return items.contains { eq($0, value) }
            default:
                return false
            }
        default:
            return false // an unknown operator never matches
        }
    }

    static func matchConditions(_ raw: JSON?, _ scope: JSON) -> Bool {
        guard let raw, raw.objectValue != nil else { return true }
        let all = raw["all"]?.arrayValue ?? []
        let any = raw["any"]?.arrayValue ?? []
        if !all.allSatisfy({ matchCondition($0, scope) }) { return false }
        if !any.isEmpty, !any.contains(where: { matchCondition($0, scope) }) { return false }
        return true
    }
}
