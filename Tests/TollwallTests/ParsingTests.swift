import Foundation
import XCTest
@testable import Tollwall

/// Real responses recorded from the live test environment, URL rules and the bridge.
final class ParsingTests: XCTestCase {

    func testConfig() throws {
        let config = try XCTUnwrap(SdkConfig.parse(TestFiles.read("live/config.json")))
        XCTAssertEqual(config.environment, "test")
        XCTAssertFalse(config.signedUserIdsRequired)
        XCTAssertEqual(Set(config.placements.keys), ["add_server", "file_transfer"])
        let paywall = try XCTUnwrap(config.paywalls["pw_nolh65ijvofabsno6wij"])
        XCTAssertTrue(paywall.gated)
        XCTAssertTrue(paywall.closeButton) // absent means shown
        XCTAssertTrue(PaywallURLs.isOnHost(paywall.url, host: "pay.tollwall.com"))
        XCTAssertEqual(Set(config.products.keys), ["pro_monthly", "pro_yearly", "pro_lifetime"])
        let yearly = try XCTUnwrap(config.products["pro_yearly"])
        XCTAssertEqual(yearly.name, "Pro yearly")
        XCTAssertEqual(yearly.formattedPeriod, "$19.99 / year")
        XCTAssertEqual(yearly.entitlements, ["pro"])
        XCTAssertEqual(yearly.stores, ["test"])
        XCTAssertNil(yearly.appStoreProductId)
    }

    func testConfigRejectsGarbage() {
        XCTAssertNil(SdkConfig.parse(nil))
        XCTAssertNil(SdkConfig.parse("<html>"))
        XCTAssertNil(SdkConfig.parse("{\"error\":{}}"))
    }

    func testCustomerWithoutPurchases() throws {
        let info = try XCTUnwrap(CustomerInfo.from(TestFiles.json("live/customer_free.json")))
        XCTAssertTrue(info.appUserId.hasPrefix("$tw_anon:"))
        XCTAssertEqual(info.environment, "test")
        XCTAssertTrue(info.entitlements.isEmpty)
        XCTAssertTrue(info.activeEntitlements.isEmpty)
        XCTAssertTrue(info.purchases.isEmpty)
        XCTAssertFalse(info.hasActiveSubscription)
        XCTAssertEqual(info.asOf, IsoTime.parse("2026-12-13T18:47:01.045Z"))
        XCTAssertNotNil(info.asOf)
    }

    func testCustomerWithLifetimePurchase() throws {
        let info = try XCTUnwrap(CustomerInfo.from(TestFiles.json("live/customer_pro.json")))
        XCTAssertEqual(info.activeEntitlements, ["pro"])
        XCTAssertTrue(info.isActive("pro"))
        let pro = try XCTUnwrap(info.entitlements["pro"])
        XCTAssertTrue(pro.isActive)
        XCTAssertEqual(pro.productIdentifier, "pro_lifetime")
        XCTAssertEqual(pro.store, "test")
        XCTAssertEqual(pro.periodType, "normal")
        XCTAssertNil(pro.expiresAt)
        XCTAssertFalse(pro.willRenew)
        XCTAssertNotNil(pro.purchasedAt)
        XCTAssertEqual(info.purchases.first?.status, "active")
        XCTAssertEqual(info.purchases.first?.productIdentifier, "pro_lifetime")
        XCTAssertNil(CustomerInfo.from(TestFiles.json("live/error.json")))
    }

    func testCheckoutProduct() throws {
        let checkout = TestFiles.json("live/checkout_test.json")
        XCTAssertEqual(checkout.string("store"), "test")
        XCTAssertNotNil(checkout.string("token"))
        let product = try XCTUnwrap(ProductDef.from(checkout["product"]))
        XCTAssertEqual(product.name, "Pro lifetime")
        XCTAssertEqual(product.formattedPeriod, "$39.99")
    }

    func testIsoTime() {
        XCTAssertEqual(IsoTime.parse("1970-01-01T00:00:00.000Z"), Date(timeIntervalSince1970: 0))
        XCTAssertEqual(IsoTime.parse("1970-01-01T00:00:01Z"), Date(timeIntervalSince1970: 1))
        XCTAssertNil(IsoTime.parse("soon"))
        XCTAssertNil(IsoTime.parse(nil))
        XCTAssertEqual(IsoTime.format(Date(timeIntervalSince1970: 1.5)), "1970-01-01T00:00:01.500Z")
    }

    func testPaywallURL() {
        XCTAssertEqual(
            PaywallURLs.build(base: "https://pay.tollwall.com/p/pw_1", apiKey: "tw_pk_test_k", appUserId: "$tw_anon:a b", placement: "add_server", returnURL: "myapp://tollwall"),
            "https://pay.tollwall.com/p/pw_1?pk=tw_pk_test_k&user=%24tw_anon%3Aa%20b&embed=webview&placement=add_server&return_url=myapp%3A%2F%2Ftollwall"
        )
        XCTAssertFalse(PaywallURLs.build(base: "https://pay.tollwall.com/p/pw_1", apiKey: "k", appUserId: "u", placement: nil, returnURL: nil).contains("return_url"))
    }

    func testNavigationLock() {
        XCTAssertTrue(PaywallURLs.isOnHost("https://pay.tollwall.com/p/pw_1?x=1", host: "pay.tollwall.com"))
        XCTAssertTrue(PaywallURLs.isOnHost("https://PAY.tollwall.com:443/p", host: "pay.tollwall.com"))
        XCTAssertFalse(PaywallURLs.isOnHost("http://pay.tollwall.com/p/pw_1", host: "pay.tollwall.com"))
        XCTAssertFalse(PaywallURLs.isOnHost("https://pay.tollwall.com.evil.example/p", host: "pay.tollwall.com"))
        XCTAssertFalse(PaywallURLs.isOnHost("https://pay.tollwall.com@evil.example/p", host: "pay.tollwall.com"))
        XCTAssertFalse(PaywallURLs.isOnHost("https://evil.example/pay.tollwall.com", host: "pay.tollwall.com"))
        XCTAssertFalse(PaywallURLs.isOnHost("https://pay.tollwall.com:8443/p", host: "pay.tollwall.com"))
        XCTAssertFalse(PaywallURLs.isOnHost(nil, host: "pay.tollwall.com"))
        XCTAssertTrue(PaywallURLs.isHTTPS("https://checkout.stripe.com/c/pay"))
        XCTAssertFalse(PaywallURLs.isHTTPS("javascript:alert(1)"))
        XCTAssertFalse(PaywallURLs.isHTTPS("http://example.com"))
    }

    func testReturnURL() {
        XCTAssertEqual(PaywallURLs.returnOutcome("myapp://tollwall?tollwall=success", returnURL: "myapp://tollwall"), "success")
        XCTAssertEqual(PaywallURLs.returnOutcome("myapp://tollwall/?a=1&tollwall=canceled#x", returnURL: "myapp://tollwall"), "canceled")
        XCTAssertEqual(PaywallURLs.returnOutcome("myapp://tollwall", returnURL: "myapp://tollwall"), "")
        XCTAssertNil(PaywallURLs.returnOutcome("myapp://tollwallx?tollwall=success", returnURL: "myapp://tollwall"))
        XCTAssertNil(PaywallURLs.returnOutcome("other://tollwall", returnURL: "myapp://tollwall"))
        XCTAssertNil(PaywallURLs.returnOutcome("myapp://tollwall", returnURL: nil))
    }

    func testBridgeMessages() {
        XCTAssertEqual(BridgeMessage.parse("{\"v\":1,\"type\":\"ready\",\"close_button\":true,\"gated\":false}")?.type, "ready")
        XCTAssertEqual(
            BridgeMessage.parse("{\"v\":1,\"type\":\"purchase\",\"product_identifier\":\"pro_yearly\"}"),
            BridgeMessage(type: "purchase", productIdentifier: "pro_yearly", url: nil)
        )
        XCTAssertEqual(BridgeMessage.parse("{\"v\":1,\"type\":\"open_url\",\"url\":\"https://x.example\"}")?.url, "https://x.example")
        XCTAssertNil(BridgeMessage.parse("{\"v\":2,\"type\":\"ready\"}"))
        XCTAssertNil(BridgeMessage.parse("{\"v\":\"1\",\"type\":\"ready\"}"))
        XCTAssertNil(BridgeMessage.parse("{\"v\":1,\"type\":\"eval\"}"))
        XCTAssertNil(BridgeMessage.parse("[1]"))
        XCTAssertNil(BridgeMessage.parse(String(repeating: " ", count: 9000)))
        // The WKWebView channel hands over objects; they arrive as converted JSON.
        XCTAssertEqual(BridgeMessage.parse(JSON.from(["v": 1, "type": "close"] as [String: Any]))?.type, "close")
    }

    func testCSSColor() {
        XCTAssertTrue(CSSColor.parse("rgb(255, 249, 236)")! == (255, 249, 236))
        XCTAssertTrue(CSSColor.parse("rgba(18, 16, 31, 1)")! == (18, 16, 31))
        XCTAssertNil(CSSColor.parse("rgba(0, 0, 0, 0)"))
        XCTAssertNil(CSSColor.parse("transparent"))
        XCTAssertTrue(CSSColor.isLight((255, 249, 236)))
        XCTAssertFalse(CSSColor.isLight((18, 16, 31)))
    }

    func testJSONRoundTripsAndKeepsTypes() throws {
        let text = "{\"a\":[1,2.5,-3e2,true,false,null,\"x\\\"y\\u00e9\\ud83d\\ude00\"],\"b\":{}}"
        let value = try XCTUnwrap(JSON.parse(text))
        XCTAssertEqual(value["a"]?.arrayValue?[0], .number(1))
        XCTAssertEqual(value["a"]?.arrayValue?[2], .number(-300))
        XCTAssertEqual(value["a"]?.arrayValue?[3], .bool(true))
        XCTAssertEqual(value["a"]?.arrayValue?[6], .string("x\"y\u{e9}\u{1F600}"))
        XCTAssertEqual(JSON.parse(value.stringify()), value)
        XCTAssertNil(JSON.parse("{\"a\":}"))
        XCTAssertNil(JSON.parse("01x"))
        XCTAssertNil(JSON.parse("[1,]"))
        XCTAssertEqual(JSON.from(true), .bool(true))
        XCTAssertEqual(JSON.from(1), .number(1))
        XCTAssertEqual(JSON.from(Int64(7)), .number(7))
        XCTAssertEqual(JSON.from(2.5), .number(2.5))
        XCTAssertEqual(JSON.from(nil), .null)
        XCTAssertEqual(JSON.from(Optional<Int>.none as Any), .null)
        XCTAssertEqual(JSON.from(["k": [1, "two"]] as [String: Any]), .object(["k": .array([.number(1), .string("two")])]))
        // Safe to hand to evaluateJavaScript.
        XCTAssertEqual(JSON.quote("</script>\u{2028}"), "\"\\u003c/script>\\u2028\"")
    }

    func testRedactedKeys() {
        XCTAssertEqual(Log.redactKey("tw_pk_test_xpliwtdj47ufubvmcujyziyns7zypjvs"), "tw_pk_test_…pjvs")
        XCTAssertEqual(Log.redactKey("secret"), "…cret")
        XCTAssertEqual(Api.logPath("/customers/user_1/attributes"), "/customers/…/attributes")
        XCTAssertEqual(Api.logPath("/customers/user_1"), "/customers/…")
    }
}
