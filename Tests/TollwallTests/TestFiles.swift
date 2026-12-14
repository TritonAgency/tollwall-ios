import Foundation
@testable import Tollwall

/// Test resources (`Tests/TollwallTests/Resources`).
enum TestFiles {
    static func read(_ path: String) -> String {
        guard let base = Bundle.module.url(forResource: "Resources", withExtension: nil) else { fatalError("no test resources") }
        let url = base.appendingPathComponent(path)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { fatalError("missing test resource \(path)") }
        return text
    }

    static func json(_ path: String) -> JSON {
        guard let value = JSON.parse(read(path)) else { fatalError("invalid JSON in \(path)") }
        return value
    }
}
