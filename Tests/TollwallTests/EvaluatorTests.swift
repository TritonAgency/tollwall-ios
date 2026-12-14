import XCTest
@testable import Tollwall

/// The shared placement fixtures from the API repository: every SDK must agree with every case.
final class EvaluatorTests: XCTestCase {

    func testSharedFixtures() throws {
        let fixtures = TestFiles.json("fixtures/placements.json")
        XCTAssertEqual(fixtures["version"], .number(1))
        let cases = fixtures.list("cases")
        XCTAssertGreaterThanOrEqual(cases.count, 70)
        for c in cases {
            let name = c.string("name") ?? "?"
            let expected = try XCTUnwrap(c["expected"], name)
            let result = Evaluator.evaluate(
                placement: c["placement"].flatMap { $0.isNull ? nil : $0 },
                activeEntitlements: Set(c.strings("active_entitlements")),
                params: c.object("params") ?? [:],
                user: c.object("user") ?? [:],
                device: c.object("device") ?? [:],
                appUserId: c.string("app_user_id") ?? ""
            )
            XCTAssertEqual(result.outcome.rawValue, expected.string("outcome"), name)
            XCTAssertEqual(result.ruleId, expected.string("rule_id"), "\(name): rule_id")
            XCTAssertEqual(result.variantId, expected.string("variant_id"), "\(name): variant_id")
            XCTAssertEqual(result.paywallId, expected.string("paywall_id"), "\(name): paywall_id")
            if let bucket = expected["bucket"]?.doubleValue, let ruleId = expected.string("rule_id") {
                XCTAssertEqual(Double(Evaluator.bucketFor(appUserId: c.string("app_user_id") ?? "", ruleId: ruleId)), bucket, "\(name): bucket")
            }
        }
    }

    func testSHA256KnownVectors() {
        XCTAssertEqual(SHA256.hex(SHA256.hash("")), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256.hex(SHA256.hash("abc")), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(
            SHA256.hex(SHA256.hash("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        )
        XCTAssertEqual(SHA256.hex(SHA256.hash(String(repeating: "a", count: 1000))).count, 64)
    }

    func testBucketIsStable() {
        let a = Evaluator.bucketFor(appUserId: "u_1", ruleId: "rule_x")
        XCTAssertEqual(a, Evaluator.bucketFor(appUserId: "u_1", ruleId: "rule_x"))
        XCTAssertTrue((0 ..< 100).contains(a))
    }

    func testStringsCompareByUTF16CodeUnits() {
        let scope = JSON.object(["params": .object(["s": .string("e\u{301}")]), "user": .object([:]), "device": .object([:])])
        // Canonically equivalent to "é" but not the same code units: not equal.
        XCTAssertFalse(Evaluator.matchCondition(.object(["attr": .string("params.s"), "op": .string("eq"), "value": .string("\u{e9}")]), scope))
        XCTAssertTrue(Evaluator.matchCondition(.object(["attr": .string("params.s"), "op": .string("contains"), "value": .string("\u{301}")]), scope))
    }
}
