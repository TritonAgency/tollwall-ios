import Foundation
import XCTest
@testable import Tollwall

/// The engine against the scripted API: cache, offline behavior, identity, the checkout state
/// machine and events. Mirrors the Android SDK's CoreTest.
final class CoreTests: XCTestCase {
    private let day: TimeInterval = 24 * 60 * 60

    // MARK: cache, staleness, offline

    func testFailsOpenWhenThereIsNoConfigAndNoNetwork() async {
        let h = Harness()
        h.http.set { $0.offline = true }
        let core = h.core()
        h.register(core, "add_server", ["server_count": 50])
        await core.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 1)
        XCTAssertTrue(h.presented.isEmpty)
    }

    func testDecidesFromTheDiskCacheWhenOffline() async {
        let h = Harness()
        let first = h.core()
        await first.waitUntilIdle()
        XCTAssertEqual(h.http.count("GET", "/config"), 1)

        h.http.set { $0.offline = true }
        let restarted = h.core()
        h.register(restarted, "add_server", ["server_count": 1])
        h.register(restarted, "file_transfer", ["size_bytes": 5 * 1024 * 1024, "direction": "upload"])
        await restarted.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 2)
        XCTAssertTrue(h.presented.isEmpty)

        h.register(restarted, "file_transfer", ["size_bytes": 5 * 1024 * 1024 + 1, "direction": "download"])
        await restarted.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 2)
        XCTAssertEqual(h.presented.count, 1)
    }

    func testUnknownPlacementIsAllowed() async {
        let h = Harness()
        let core = h.core()
        h.register(core, "does_not_exist")
        await core.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 1)
    }

    func testConfigIsRevalidatedWithItsEtag() async {
        let h = Harness()
        await h.core().waitUntilIdle()
        h.now += 10 * 60
        let restarted = h.core()
        await restarted.waitUntilIdle()
        let revalidation = h.http.allRequests.last { $0.url.hasSuffix("/config") }
        XCTAssertEqual(revalidation?.headers["If-None-Match"], "\"v1\"")
        // A 304 keeps the cached config usable.
        h.register(restarted, "add_server", ["server_count": 2])
        await restarted.waitUntilIdle()
        XCTAssertEqual(h.presented.count, 1)

        // Fresh again: a new instance inside the staleness window does not ask at all.
        let before = h.http.count("GET", "/config")
        await h.core().waitUntilIdle()
        XCTAssertEqual(h.http.count("GET", "/config"), before)
    }

    func testChangedConfigReplacesTheCache() async {
        let h = Harness()
        await h.core().waitUntilIdle()
        h.http.set {
            $0.configEtag = "\"v2\""
            $0.configBody = $0.configBody.replacingOccurrences(of: "\"value\":2}", with: "\"value\":10}")
        }
        h.now += 10 * 60
        let restarted = h.core()
        await restarted.waitUntilIdle()
        h.register(restarted, "add_server", ["server_count": 2])
        await restarted.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 1)
    }

    func testCustomerInfoIsCachedForFiveMinutes() async throws {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        XCTAssertEqual(h.http.count("GET", "/customers/"), 1)
        _ = try await core.customerInfo(forceRefresh: false)
        XCTAssertEqual(h.http.count("GET", "/customers/"), 1)
        h.now += 4 * 60
        _ = try await core.customerInfo(forceRefresh: false)
        XCTAssertEqual(h.http.count("GET", "/customers/"), 1)
        h.now += 61
        _ = try await core.customerInfo(forceRefresh: false)
        XCTAssertEqual(h.http.count("GET", "/customers/"), 2)
        _ = try await core.customerInfo(forceRefresh: true)
        XCTAssertEqual(h.http.count("GET", "/customers/"), 3)
    }

    func testCustomerInfoFallsBackToTheCacheOrThrows() async throws {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        h.http.set { $0.offline = true }
        _ = try await core.customerInfo(forceRefresh: true)

        let other = Harness()
        other.http.set { $0.offline = true }
        let offline = other.core()
        await assertThrowsCode("network") { _ = try await offline.customerInfo(forceRefresh: false) }
    }

    func testEntitlementSurvivesOfflineUntilExpiryPlusGrace() async {
        let h = Harness()
        let expires = IsoTime.format(h.now.addingTimeInterval(3600))
        h.http.set { $0.customerBody = $0.pro.replacingOccurrences(of: "\"expires_at\":null", with: "\"expires_at\":\"\(expires)\"") }
        await h.core().waitUntilIdle()

        h.http.set { $0.offline = true }
        let restarted = h.core()
        await restarted.waitUntilIdle()
        XCTAssertTrue(restarted.activeEntitlements().contains("pro"))

        h.now += 2 * day // expired a day and 23 hours ago, inside the 3-day grace
        XCTAssertTrue(restarted.activeEntitlements().contains("pro"))
        h.register(restarted, "add_server", ["server_count": 9])
        await restarted.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 1)
        XCTAssertTrue(h.presented.isEmpty)

        h.now += 2 * day // past expiry + grace
        XCTAssertFalse(restarted.activeEntitlements().contains("pro"))
        h.register(restarted, "add_server", ["server_count": 9])
        await restarted.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 1)
        XCTAssertEqual(h.presented.count, 1)
    }

    func testServerAnswerEndsTheGrace() async {
        let h = Harness()
        let expires = IsoTime.format(h.now.addingTimeInterval(3600))
        h.http.set { $0.customerBody = $0.pro.replacingOccurrences(of: "\"expires_at\":null", with: "\"expires_at\":\"\(expires)\"") }
        let core = h.core()
        await core.waitUntilIdle()
        h.now += day
        h.http.set { $0.customerBody = $0.free } // the subscription lapsed
        h.register(core, "add_server", ["server_count": 9])
        await core.waitUntilIdle()
        XCTAssertFalse(core.activeEntitlements().contains("pro"))
    }

    func testStaleCustomerIsRefreshedBeforeAPaywall() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        h.http.set { $0.customerBody = $0.pro } // bought on another device
        h.now += 6 * 60
        h.register(core, "add_server", ["server_count": 9])
        await core.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 1)
        XCTAssertTrue(h.presented.isEmpty)
    }

    func testCustomerInfoIsPublishedAndCachedOnDisk() async {
        let h = Harness()
        h.http.set { $0.customerBody = $0.pro }
        let core = h.core()
        await core.waitUntilIdle()
        XCTAssertEqual(h.published?.activeEntitlements, ["pro"])
        h.http.set { $0.offline = true }
        let restarted = h.core()
        await restarted.waitUntilIdle()
        XCTAssertEqual(restarted.cachedInfo?.activeEntitlements, ["pro"])
    }

    // MARK: identity

    func testAnonymousIdIsCreatedOnceAndPersisted() async {
        let h = Harness()
        let first = h.core()
        await first.waitUntilIdle()
        let id = first.userId()
        XCTAssertTrue(id.hasPrefix("$tw_anon:"))
        let second = h.core()
        await second.waitUntilIdle()
        XCTAssertEqual(second.userId(), id)
        XCTAssertTrue(h.http.allRequests.contains { $0.url.contains("/customers/%24tw_anon%3A") })
    }

    func testIdentifyAliasesTheAnonymousCustomerOnce() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        let anonymous = core.userId()
        core.identify("user_1", attributes: JSON.object(from: ["plan": "team", "seats": 3]), userSignature: nil)
        await core.waitUntilIdle()
        XCTAssertEqual(core.userId(), "user_1")
        let first = h.http.bodies("/identify")
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first[0].string("app_user_id"), "user_1")
        XCTAssertEqual(first[0].string("anonymous_id"), anonymous)
        XCTAssertEqual(first[0]["attributes"], .object(["plan": .string("team"), "seats": .number(3)]))

        core.identify("user_2", attributes: [:], userSignature: nil)
        await core.waitUntilIdle()
        let second = h.http.bodies("/identify").last!
        XCTAssertEqual(second.string("app_user_id"), "user_2")
        XCTAssertNil(second["anonymous_id"]) // a named customer is never absorbed
        XCTAssertNil(second["attributes"])
    }

    func testIdentifyIsRetriedAfterAnOfflineStart() async {
        let h = Harness()
        h.http.set { $0.offline = true }
        await h.core(userId: "user_1").waitUntilIdle()
        XCTAssertEqual(h.http.count("POST", "/identify"), 1)
        h.http.set { $0.offline = false }
        let restarted = h.core(userId: "user_1")
        await restarted.waitUntilIdle()
        XCTAssertEqual(h.http.count("POST", "/identify"), 2)
        XCTAssertEqual(restarted.userId(), "user_1")
        await h.core(userId: "user_1").waitUntilIdle()
        XCTAssertEqual(h.http.count("POST", "/identify"), 2)
    }

    func testInvalidUserIdsAreRejected() {
        for bad in ["", " a", "a/b", "null", "Guest", "0", String(repeating: "x", count: 101), "a\nb"] {
            XCTAssertFalse(Core.isValidUserId(bad), bad)
        }
        for good in ["u_1", "$tw_anon:1", "jane@example.com"] { XCTAssertTrue(Core.isValidUserId(good), good) }
    }

    func testAttributesFeedTheUserScopeAndAreSent() async {
        let h = Harness()
        h.http.set {
            $0.configBody = $0.configBody.replacingOccurrences(
                of: "\"attr\":\"params.server_count\",\"op\":\"gte\",\"value\":2",
                with: "\"attr\":\"user.plan\",\"op\":\"eq\",\"value\":\"free\""
            )
        }
        let core = h.core()
        await core.waitUntilIdle()
        h.register(core, "add_server")
        await core.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 1)
        core.setAttributes(["plan": .string("free")])
        await core.waitUntilIdle()
        XCTAssertEqual(h.http.bodies("/customers/").last?["attributes"], .object(["plan": .string("free")]))
        h.register(core, "add_server")
        await core.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 1)
        XCTAssertEqual(h.presented.count, 1)
    }

    func testLogOutStartsANewAnonymousCustomer() async {
        let h = Harness()
        let core = h.core(userId: "user_1")
        await core.waitUntilIdle()
        core.reset()
        await core.waitUntilIdle()
        XCTAssertTrue(core.userId().hasPrefix("$tw_anon:"))
        XCTAssertNotEqual(core.userId(), "user_1")
    }

    // MARK: checkout state machine

    func testTestStorePurchaseUnlocksTheFeature() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        XCTAssertTrue(session.url!.hasPrefix("https://pay.tollwall.com/p/pw_nolh65ijvofabsno6wij?pk=\(testKey)&user=%24tw_anon%3A"), session.url!)
        XCTAssertTrue(session.url!.contains("&embed=webview&placement=add_server&return_url=myapp%3A%2F%2Ftollwall"))
        XCTAssertEqual(h.featureRuns, 0)

        session.purchase("pro_lifetime")
        XCTAssertEqual(session.state, .starting(product: "pro_lifetime"))
        session.purchase("pro_yearly") // a second tap while busy is ignored
        await core.waitUntilIdle()
        guard case let .awaitingTestConfirmation(product, _) = session.state else { return XCTFail("\(session.state)") }
        XCTAssertEqual(product.name, "Pro lifetime")
        XCTAssertEqual(product.formattedPeriod, "$39.99")
        let checkout = h.http.bodies("/checkout")
        XCTAssertEqual(checkout.count, 1)
        XCTAssertEqual(checkout[0].string("product_identifier"), "pro_lifetime")
        XCTAssertEqual(checkout[0].string("paywall_id"), "pw_nolh65ijvofabsno6wij")
        XCTAssertEqual(checkout[0].string("placement"), "add_server")
        XCTAssertEqual(checkout[0].string("variant_id"), "var_a")
        XCTAssertEqual(checkout[0].string("return_url"), "myapp://tollwall")
        XCTAssertEqual(checkout[0].string("app_user_id"), core.userId())
        XCTAssertNil(checkout[0]["store"])

        session.confirmTestPurchase(simulate: true)
        await core.waitUntilIdle()
        XCTAssertEqual(session.state, .completed(.purchased))
        XCTAssertEqual(h.http.bodies("/purchases/test").first?.string("outcome"), "success")
        XCTAssertEqual(h.featureRuns, 1)
        XCTAssertTrue(session.finished)
        XCTAssertNil(core.activeSession())
        XCTAssertTrue(core.activeEntitlements().contains("pro"))
        XCTAssertEqual(h.published?.activeEntitlements, ["pro"])
        XCTAssertEqual(h.delegate.calls, ["presented", "started:pro_lifetime", "completed:pro_lifetime", "dismissed:purchased"])
        XCTAssertEqual(h.http.eventNames(), ["placement_registered", "paywall_open", "purchase_start", "purchase_complete", "paywall_close"])

        // Entitled now: the same placement runs the feature without a paywall.
        h.register(core, "add_server", ["server_count": 2])
        await core.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 2)
        XCTAssertEqual(h.presented.count, 1)
    }

    func testCancelingTheTestSheetKeepsThePaywallAndTheGate() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        session.purchase("pro_yearly")
        await core.waitUntilIdle()
        session.confirmTestPurchase(simulate: false)
        await core.waitUntilIdle()
        XCTAssertEqual(session.state, .idle(nil))
        XCTAssertFalse(session.finished)
        XCTAssertEqual(h.http.bodies("/purchases/test").first?.string("outcome"), "cancel")

        session.dismiss()
        await core.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 0) // gated
        XCTAssertEqual(h.delegate.calls, ["presented", "started:pro_yearly", "canceled:pro_yearly", "dismissed:dismissed"])
        XCTAssertEqual(
            h.http.eventNames(),
            ["placement_registered", "paywall_open", "purchase_start", "purchase_cancel", "paywall_decline", "paywall_close"]
        )
    }

    func testDismissingAPaywallThatIsNotGatedRunsTheFeature() async {
        let h = Harness()
        h.http.set { $0.configBody = $0.configBody.replacingOccurrences(of: "\"gated\":true", with: "\"gated\":false") }
        let core = h.core()
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        session.dismiss()
        await core.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 1)
    }

    func testAPaywallThatNeverLoadedGrantsNothingAndSendsNoViewEvents() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        h.register(core, "add_server", ["server_count": 2])
        await core.waitUntilIdle()
        let session = core.session(h.presented.first)!
        session.attach { _ in }
        session.dismiss() // "Not now" on the error state
        await core.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 0)
        XCTAssertEqual(h.http.eventNames(), ["placement_registered"])
        XCTAssertEqual(h.delegate.calls, ["dismissed:dismissed"])
    }

    func testCheckoutErrorReturnsToIdleWithAMessage() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        h.http.set { $0.checkoutResponse = $0.error(404, "product_not_found") }
        session.purchase("nope")
        await core.waitUntilIdle()
        XCTAssertEqual(session.state, .idle(.purchaseFailed))
        XCTAssertTrue(h.delegate.calls.contains("failed:product_not_found"))

        h.http.set { $0.offline = true }
        session.purchase("pro_yearly")
        await core.waitUntilIdle()
        XCTAssertEqual(session.state, .idle(.purchaseFailed))
        XCTAssertTrue(h.delegate.calls.contains("failed:network"))
        XCTAssertEqual(h.featureRuns, 0)
    }

    private func stripeCheckout(_ h: Harness, url: String = "https://checkout.stripe.com/c/pay/cs_test_1") {
        h.http.set { $0.checkoutResponse = HTTPResponse(status: 200, body: "{\"store\":\"stripe\",\"url\":\"\(url)\",\"checkout_id\":\"chk_1\"}") }
    }

    func testWebCheckoutPollsUntilTheEntitlementAppears() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        stripeCheckout(h)
        session.purchase("pro_yearly")
        await core.waitUntilIdle()
        XCTAssertEqual(session.state, .awaitingBrowser(product: "pro_yearly", url: "https://checkout.stripe.com/c/pay/cs_test_1", opened: false))

        session.browserReturned(hint: nil) // not opened yet: ignored
        if case .awaitingBrowser = session.state {} else { XCTFail("\(session.state)") }
        session.browserOpened()

        h.http.set { $0.proAfterReads = 3 } // the webhook lands a few seconds later
        let readsBefore = h.http.count("GET", "/customers/")
        XCTAssertFalse(core.handleReturnURL("otherapp://tollwall?tollwall=success"))
        XCTAssertTrue(core.handleReturnURL("myapp://tollwall?tollwall=success"))
        await core.waitUntilIdle()
        XCTAssertEqual(session.state, .completed(.purchased))
        XCTAssertEqual(h.http.count("GET", "/customers/") - readsBefore, 4)
        XCTAssertEqual(h.featureRuns, 1)
        XCTAssertTrue(h.delegate.calls.contains("completed:pro_yearly"))
    }

    func testWebCheckoutCanceledByTheReturnLink() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        stripeCheckout(h)
        session.purchase("pro_yearly")
        await core.waitUntilIdle()
        session.browserOpened()
        let readsBefore = h.http.count("GET", "/customers/")
        XCTAssertTrue(core.handleReturnURL("myapp://tollwall?tollwall=canceled"))
        await core.waitUntilIdle()
        XCTAssertEqual(session.state, .idle(nil))
        XCTAssertEqual(h.http.count("GET", "/customers/") - readsBefore, 1)
        XCTAssertFalse(session.finished)
        XCTAssertEqual(h.featureRuns, 0)
        XCTAssertTrue(h.delegate.calls.contains("canceled:pro_yearly"))
    }

    func testWebCheckoutGivesUpAfterAboutAMinute() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        stripeCheckout(h)
        session.purchase("pro_yearly")
        await core.waitUntilIdle()
        session.browserOpened()
        let readsBefore = h.http.count("GET", "/customers/")
        session.browserReturned(hint: nil) // the customer closed the browser
        await core.waitUntilIdle()
        XCTAssertEqual(session.state, .idle(nil))
        XCTAssertEqual(h.http.count("GET", "/customers/") - readsBefore, PaywallSession.pollDelays.count)
        XCTAssertEqual(PaywallSession.pollDelays.reduce(0, +), 60)
        XCTAssertEqual(h.featureRuns, 0)
    }

    func testPaidButUnconfirmedCheckoutShowsPending() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        stripeCheckout(h)
        session.purchase("pro_yearly")
        await core.waitUntilIdle()
        session.browserOpened()
        session.browserReturned(hint: "success")
        await core.waitUntilIdle()
        XCTAssertEqual(session.state, .idle(.purchasePending))
        XCTAssertEqual(h.featureRuns, 0)
    }

    func testClosingWhilePollingCancelsThePurchase() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        stripeCheckout(h)
        session.purchase("pro_yearly")
        await core.waitUntilIdle()
        session.browserOpened()
        session.browserReturned(hint: nil)
        session.dismiss()
        await core.waitUntilIdle()
        XCTAssertTrue(session.finished)
        XCTAssertEqual(h.featureRuns, 0)
        XCTAssertTrue(h.delegate.calls.contains("canceled:pro_yearly"))
        XCTAssertTrue(h.delegate.calls.contains("dismissed:dismissed"))
    }

    func testPollingContinuesWhenTheScreenWentAway() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        stripeCheckout(h)
        session.purchase("pro_yearly")
        await core.waitUntilIdle()
        session.browserOpened()
        h.http.set { $0.proAfterReads = 2 }
        session.screenGone()
        await core.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 1)
        XCTAssertTrue(session.finished)
    }

    func testACheckoutURLThatIsNotHTTPSIsRefused() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        stripeCheckout(h, url: "javascript:alert(1)")
        session.purchase("pro_yearly")
        await core.waitUntilIdle()
        XCTAssertEqual(session.state, .idle(.purchaseFailed))
    }

    func testRestoreFromThePaywall() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        let session = await h.openPaywall(core)
        session.restore()
        await core.waitUntilIdle()
        XCTAssertEqual(session.state, .idle(.restoreNone))
        XCTAssertEqual(h.featureRuns, 0)

        h.http.set { $0.customerBody = $0.pro }
        session.restore()
        await core.waitUntilIdle()
        XCTAssertEqual(session.state, .completed(.restored))
        XCTAssertEqual(h.featureRuns, 1)
        XCTAssertTrue(h.delegate.calls.contains("dismissed:restored"))
        XCTAssertEqual(h.http.eventNames().filter { $0 == "restore" }.count, 2)
    }

    func testRestoreAPI() async throws {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        h.http.set { $0.customerBody = $0.pro }
        let info = try await core.restore()
        XCTAssertEqual(info.activeEntitlements, ["pro"])
        XCTAssertTrue(core.activeEntitlements().contains("pro"))
        h.http.set { $0.offline = true }
        await assertThrowsCode("network") { _ = try await core.restore() }
    }

    func testSecondRegisterWhileAPaywallIsOpenIsIgnored() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        _ = await h.openPaywall(core)
        h.register(core, "add_server", ["server_count": 5])
        await core.waitUntilIdle()
        XCTAssertEqual(h.presented.count, 1)
        XCTAssertEqual(h.featureRuns, 0)
    }

    func testHoldoutRunsTheFeatureAndIsReported() async {
        let h = Harness()
        h.http.set {
            $0.configBody = $0.configBody.replacingOccurrences(
                of: "\"variants\":[{\"id\":\"var_a\",\"weight\":100,\"paywall_id\":\"pw_nolh65ijvofabsno6wij\"}]}]},{\"name\":\"file_transfer\"",
                with: "\"variants\":[{\"id\":\"var_hold\",\"weight\":100,\"paywall_id\":null}]}]},{\"name\":\"file_transfer\""
            )
        }
        let core = h.core()
        await core.waitUntilIdle()
        h.register(core, "add_server", ["server_count": 5])
        await core.waitUntilIdle()
        XCTAssertEqual(h.featureRuns, 1)
        XCTAssertTrue(h.presented.isEmpty)
        core.flushSoon(0)
        await core.waitUntilIdle()
        XCTAssertTrue(h.http.eventNames().contains("holdout"))
    }

    func testAGonePresenterDropsTheSession() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        core.register(placement: "add_server", params: ["server_count": .number(2)], presenter: { _ in false }) {}
        await core.waitUntilIdle()
        XCTAssertNil(core.activeSession())
        // The next register can show a paywall again.
        h.register(core, "add_server", ["server_count": 2])
        await core.waitUntilIdle()
        XCTAssertEqual(h.presented.count, 1)
    }

    // MARK: direct purchase (no paywall)

    func testDirectPurchaseThroughTheTestStore() async throws {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        let info = try await core.purchase("pro_lifetime") { session in
            // The checkout screen: confirm the test sheet as soon as it shows.
            session.attach { state in
                if case .awaitingTestConfirmation = state { session.confirmTestPurchase(simulate: true) }
            }
            return true
        }
        XCTAssertEqual(info.activeEntitlements, ["pro"])
        XCTAssertNil(h.http.bodies("/checkout").first?["paywall_id"])
        await core.waitUntilIdle()
        XCTAssertNil(core.activeSession())
    }

    func testDirectPurchaseCanceledThrows() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        await assertThrowsCode("purchase_canceled") {
            _ = try await core.purchase("pro_lifetime") { session in
                session.attach { state in
                    if case .awaitingTestConfirmation = state { session.confirmTestPurchase(simulate: false) }
                }
                return true
            }
        }
        await assertThrowsCode("product_not_found") { _ = try await core.purchase("nope", ui: nil) }
        await assertThrowsCode("store_unavailable") { _ = try await core.purchase("pro_lifetime", ui: nil) }
    }

    // MARK: events

    func testEventsAreBatchedBoundedAndSurviveARestart() async {
        let h = Harness()
        h.http.set { $0.offline = true }
        let core = h.core()
        await core.waitUntilIdle()
        for i in 0 ..< 250 { core.track("placement_registered", userId: nil, fields: ["placement": .string("p\(i)")]) }
        await core.waitUntilIdle()
        XCTAssertEqual(core.pendingEventCount, 200)

        h.http.set { $0.offline = false }
        let restarted = h.core()
        await restarted.waitUntilIdle()
        XCTAssertEqual(restarted.pendingEventCount, 0)
        let calls = h.http.bodies("/events")
        XCTAssertTrue(calls.allSatisfy { $0.list("events").count <= 50 })
        XCTAssertEqual(h.http.eventNames().count, 200)
    }

    func testOldEventsAreDroppedWhenOfflineTooLong() async {
        let h = Harness()
        h.http.set { $0.offline = true }
        let core = h.core()
        await core.waitUntilIdle()
        core.track("paywall_open", userId: nil, fields: [:])
        await core.waitUntilIdle()
        h.now += 8 * day
        await core.flushEvents()
        XCTAssertEqual(core.pendingEventCount, 0)
    }

    func testRejectedEventsAreNotRetriedForever() async {
        let h = Harness()
        let core = h.core()
        await core.waitUntilIdle()
        h.http.set { $0.eventsStatus = 400 }
        core.track("paywall_open", userId: nil, fields: [:])
        await core.waitUntilIdle()
        XCTAssertEqual(core.pendingEventCount, 0) // a refused batch is dropped
        XCTAssertEqual(h.http.count("POST", "/events"), 1)

        h.http.set { $0.eventsStatus = 429 }
        core.track("paywall_open", userId: nil, fields: [:])
        await core.waitUntilIdle()
        XCTAssertEqual(core.pendingEventCount, 1) // rate limited: kept for later
    }
}
