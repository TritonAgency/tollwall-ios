# TollWall iOS SDK

Paywalls and entitlements for iOS apps, powered by [TollWall](https://tollwall.com).
You define products, paywalls and placements in the TollWall dashboard; the app wraps each paid
feature in one call and TollWall decides whether to show a paywall, takes the purchase and
answers "what does this customer own right now".

- Swift Package, iOS 15 or later, Swift 5.9 or later, no dependencies
- StoreKit 2 for App Store products; every transaction is verified by TollWall's server
- Decides on-device from a cached configuration: instant, and it works offline
- Fails open: if TollWall was never reachable, the feature runs
- Hosted paywall in a hardened `WKWebView`, follows the system dark mode
- Built-in test store for development, Stripe web checkout in an in-app browser
- UIKit and SwiftUI
- MIT licensed

Full documentation: [tollwall.com/docs/ios](https://tollwall.com/docs/ios).

## Install

Swift Package Manager. In Xcode: File > Add Package Dependencies, enter
`https://github.com/TritonAgency/tollwall-ios`, and add the `Tollwall` library to your app target.
Or in `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/TritonAgency/tollwall-ios", from: "0.1.0"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "Tollwall", package: "tollwall-ios")]),
]
```

## Quickstart

Configure once, at launch:

```swift
import Tollwall

@main
struct MyApp: App {
    init() {
        Tollwall.configure(
            publicKey: "tw_pk_test_...",   // the project's public SDK key
            appUserId: nil,                // nil = anonymous customer, created once and persisted
            options: TollwallOptions(returnURL: "myapp://tollwall")  // only for web (Stripe) checkout
        )
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onTollwallOpenURL()   // hands the web checkout return link to the SDK
        }
    }
}
```

In a UIKit app, call `Tollwall.configure` in `application(_:didFinishLaunchingWithOptions:)`.
Configure early: the SDK starts listening to StoreKit transaction updates right away.

### Gate a feature

The closure is the feature; it runs when the customer may use it:

```swift
Tollwall.register(placement: "add_server", params: ["server_count": servers.count]) {
    saveServer()
}
```

In SwiftUI, either call `register` from a button action, or drive it with a binding:

```swift
Button("Add server") { addServer = true }
    .tollwallPlacement("add_server", isPresented: $addServer, params: ["server_count": servers.count]) {
        servers.append(Server())
    }
```

In UIKit, pass the view controller to present from (otherwise the app's top view controller is
used): `Tollwall.register(placement: "add_server", params: [:], from: self) { ... }`.

### Check entitlements

```swift
if Tollwall.isEntitled("pro") { /* from the cache: instant, works offline */ }

let info = try await Tollwall.customerInfo()          // cached for 5 minutes, falls back to the cache offline
info.activeEntitlements                                // ["pro"]

// SwiftUI: an ObservableObject that follows every change
@StateObject private var customer = TollwallCustomer()
Text(customer.isEntitled("pro") ? "Pro" : "Free")
```

`Tollwall.customerInfoUpdates` (an `AsyncStream`) and `Tollwall.customerInfoDidChangeNotification`
report changes too.

### Purchase and restore

The paywall handles buying by itself. To sell without a paywall (a "Buy" button of your own):

```swift
do {
    let info = try await Tollwall.purchase(productIdentifier: "pro_yearly")  // the TollWall product identifier
} catch let error as TollwallError where error.isCanceled {
    // the customer backed out
}
```

A "Restore purchases" button (App Review expects one when you sell through the App Store):

```swift
let info = try await Tollwall.restore()
```

`restore()` runs `AppStore.sync()` (it may ask the customer to sign in), sends every current
App Store transaction to TollWall, then asks TollWall to re-read the customer's Stripe and store
purchases.

### Sign in and sign out

```swift
Tollwall.logIn(appUserId: "user_123", userSignature: signatureFromYourServer)  // the anonymous customer is aliased
Tollwall.logOut()                                                              // a new anonymous customer
Tollwall.setAttributes(["plan": "team", "seats": 5])                           // user.<key> in placement rules
```

### Manage subscriptions

```swift
try await Tollwall.showManageSubscriptions()          // UIKit: showManageSubscriptions(from: viewController)
let link = try await Tollwall.manageSubscriptionsURL() // TollWall's page; valid 10 minutes, open it right away
```

`showManageSubscriptions` opens the App Store's own subscription sheet
(`AppStore.showManageSubscriptions(in:)`) when the customer's subscription comes from the App Store,
and TollWall's page (Stripe and test subscriptions) in an in-app browser otherwise.

### Customer ids and user signatures

A public key ships inside the app, so anyone can extract it: with a key alone, the `appUserId` is
the only credential. Whoever knows a customer's id can read that customer's entitlements. Use ids
that cannot be guessed, or sign them.

- Anonymous ids (`$tw_anon:<uuid>`, made by the SDK) are unguessable and need nothing.
- Do not use emails, usernames or sequential numbers as `appUserId` unless you sign them.
- A **user signature** is `hex(HMAC-SHA256(signing secret, appUserId))`. **Your server** computes
  it (the signing secret comes from the TollWall dashboard) and hands it to the app after sign-in.
  Never compute it on the device: the signing secret must never ship inside an app.

```swift
Tollwall.logIn(appUserId: "user_123", userSignature: signatureFromYourServer)

// or let the SDK ask when it needs one (called off the main thread, result remembered):
TollwallOptions(userSignatureProvider: { appUserId in try? await myAPI.tollwallSignature(for: appUserId) })
```

The SDK sends the signature as `X-Tollwall-User-Signature` with every request for that customer.
A project can require signatures for all signed-in ids. When a signature is missing or wrong, the
SDK keeps working from its cache (cached entitlements are never wiped), logs one clear warning,
and the async functions throw a `TollwallError` whose `isUserSignatureError` is true. A manage link
for a signed-in customer always needs a valid signature.

## App Store

Set up the App Store connection in the TollWall dashboard first:
[tollwall.com/docs/app-store](https://tollwall.com/docs/app-store) (In-App Purchase key, bundle id,
App Store Server Notifications URL, and the App Store product id of each TollWall product).

How the SDK uses StoreKit 2:

- A product is bought through the App Store when its entry in `GET /v1/sdk/config` lists
  `app_store` in `stores` and has an `app_store_product_id`. Everything else goes through
  TollWall's checkout (the test store for `tw_pk_test_` keys, or Stripe).
- After a purchase that StoreKit verified, the SDK sends `Transaction.jwsRepresentation` to
  `POST /v1/sdk/receipts` (`store: "app_store"`, `signed_transaction`). TollWall verifies Apple's
  signature and re-reads the transaction from the App Store Server API, then answers with the
  customer's entitlements. Only then does the SDK call `transaction.finish()`. A transaction
  TollWall refuses for good (`invalid_signature`, `product_mismatch`, `environment_mismatch`) is
  finished so it is not offered again; anything else (offline, server error) stays unfinished and is
  sent again on the next launch.
- At `configure` the SDK listens to `Transaction.updates` and sends every transaction it delivers:
  renewals, offer codes redeemed in the App Store, Ask to Buy approvals, family sharing, purchases
  made on another device. Unfinished transactions from earlier runs are sent at launch.
  `TollwallOptions(observeAppStoreTransactions: false)` turns this off, only for apps where another
  library finishes transactions.
- **`appAccountToken`**: every purchase carries a UUID derived from the TollWall customer id, so the
  App Store reports the same token for the same customer on every device. It is the first 16 bytes
  of SHA-256 of `"tollwall:app_account_token:" + appUserId`, with the UUID version set to 8 and
  the RFC 9562 variant bits; `Tollwall.appAccountToken(for:)` returns it. An anonymous customer has
  its own token; after `logIn` new purchases carry the signed-in customer's token.
- Ask to Buy and other deferred purchases end with `purchase_pending`; the transaction arrives later
  through `Transaction.updates` and unlocks by itself.
- Sandbox transactions (TestFlight, sandbox accounts) belong to `tw_pk_test_` keys, production ones
  to `tw_pk_live_` keys. Transactions from Xcode's local StoreKit testing are signed on your Mac and
  are refused by the server; test against the sandbox instead. As a development convenience, a test
  key whose App Store product cannot be found falls back to the TollWall test store (never with a
  live key).

## API reference

Everything is on `Tollwall` and safe to call from the main thread.

| Call | What it does |
|---|---|
| `configure(publicKey:appUserId:options:)` | Sets the SDK up. Returns at once; caches load and refresh in the background. |
| `logIn(appUserId:userSignature:attributes:)` | Switches to a signed-in customer. An anonymous customer's purchases move to it. Retried until the server accepts it. (`identify(appUserId:attributes:userSignature:)` is the same.) |
| `logOut()` | Signs out: forgets the customer and starts a new anonymous one. |
| `setAttributes(_:)` | Customer attributes (`user.<key>` in placement rules). String, number or boolean; `nil` deletes a key. |
| `register(placement:params:feature:)` | The gate. Runs `feature` or shows the paywall (see below). `feature` runs on the main thread, at most once. UIKit: `register(placement:params:from:feature:)`. |
| `customerInfo(forceRefresh:) async throws` | The customer's entitlements and purchases. Cached for 5 minutes; falls back to the cache offline. |
| `cachedCustomerInfo`, `customerInfoUpdates`, `customerInfoDidChangeNotification` | The cached `CustomerInfo` and its changes. |
| `isEntitled(_:)` | From the cache. Stays true offline until the cached expiry plus a 3-day grace. (`hasEntitlement(_:)` is the same.) |
| `purchase(productIdentifier:) async throws` | Buys without a paywall: StoreKit for App Store products, otherwise TollWall's checkout. |
| `restore() async throws` | App Store sync, then re-reads the customer's purchases from every store. |
| `showManageSubscriptions(from:) async throws` | The App Store subscription sheet, or TollWall's manage page. |
| `manageSubscriptionsURL() async throws` | A fresh, short-lived link to TollWall's subscription page. |
| `handle(url:)` | Handles the web checkout return link. Returns true when it was TollWall's. |
| `appAccountToken(for:)` | The StoreKit `appAccountToken` used for a customer id. |
| `onEvent(_:)` | Calls a listener with every analytics event, for your own analytics tool. Returns a `TollwallEventSubscription` (`cancel()`). See [Use your own analytics](#use-your-own-analytics). |
| `delegate` | `TollwallDelegate` (held weakly): paywall presented / dismissed, purchase started / completed / canceled / failed, restore, customer info updated. Called on the main thread. |
| `isConfigured`, `sdkVersion` | |

SwiftUI: `.tollwallPlacement(_:isPresented:params:feature:)`, `.onTollwallOpenURL(perform:)`,
`TollwallCustomer` (an `ObservableObject`).

`TollwallOptions`: `logLevel` (default `.warn`), `returnURL`, `customerInfoStaleness` (5 min),
`configStaleness` (5 min), `offlineGrace` (3 days), `requestTimeout` (5 s),
`userSignatureProvider`, `useAppStore` (true), `observeAppStoreTransactions` (true), `apiBaseURL`,
`paywallHost`.

`CustomerInfo`: `appUserId`, `environment`, `entitlements` (by identifier: `isActive`,
`productIdentifier`, `store`, `periodType`, `purchasedAt`, `expiresAt`, `willRenew`),
`activeEntitlements`, `purchases`, `hasActiveSubscription`, `asOf`.

Errors are `TollwallError(code, message)`: an API error code such as `product_not_found`, `network`
when the service cannot be reached, `not_configured`, `purchase_canceled`, `purchase_pending`,
`app_store_error`, or `user_signature_required` / `invalid_user_signature`
(`isUserSignatureError`).

### What `register` decides

1. The placement is evaluated on the device against the cached project configuration, the
   customer's active entitlements, `params`, the customer attributes and the device
   (`platform`, `app_version`, `sdk_version`, `locale`, `country`, `os_version`). The algorithm is
   the same in every TollWall SDK and is tested against shared fixtures.
2. No matching rule, an unknown placement or a holdout: the feature runs.
3. A matching rule with a paywall: the paywall opens. A purchase or restore that grants an
   entitlement closes it and runs the feature. Closing it runs the feature only when the paywall
   is not gated.
4. No configuration at all (first start with no network): the feature runs. The SDK never locks
   a customer out because TollWall cannot be reached.
5. The paywall page fails to load: a native error state offers "Try again" and "Not now". It
   never grants a gated feature and never traps the customer.

When the cached customer is older than five minutes and the decision would be a paywall, the SDK
re-reads the customer first (bounded by `requestTimeout`), so someone who bought on another
device is not asked again.

## Paywall and purchase sequence

```
app                     SDK                         pay.tollwall.com        api.tollwall.com      App Store
 |  register(placement)  |                                 |                       |                  |
 |---------------------->| evaluate (cached config)        |                       |                  |
 |                       | PaywallViewController: WKWebView loads                  |                  |
 |                       |-------- GET /p/<paywall>?pk&user&embed=webview&placement ------->|          |
 |                       |<------- webkit.messageHandlers.tollwall {type:"ready"} -|        |          |
 |                       |<------- {type:"purchase", product_identifier} ----------|        |          |
 |                       |   App Store product: Product.purchase(appAccountToken) ------------------->|
 |                       |-------- POST /v1/sdk/receipts {signed_transaction} --------------->|        |
 |                       |   transaction.finish()                                                     |
 |                       |   otherwise: POST /v1/sdk/checkout -------------------------------->|       |
 |                       |     store "test":   native "Test purchase" sheet, POST /purchases/test     |
 |                       |     store "stripe": in-app browser -> Stripe -> return link, poll customer |
 |                       | entitlement active: close the paywall                                       |
 |<---- feature() -------|                                                                             |
```

- The page talks to the SDK through `window.webkit.messageHandlers.tollwall.postMessage(obj)` with
  `ready`, `purchase`, `restore`, `close` and `open_url`; the SDK answers with
  `window.tollwall.receive({ type: "state", purchasing, error })`. Messages are accepted only from
  the main frame of an https page on `pay.tollwall.com`.
- Test keys (`tw_pk_test_...`) buy products without an App Store product id through the built-in
  test store: a native sheet, clearly labeled TEST, with "Simulate purchase" and "Cancel". No real
  charge is ever made.
- Web view hardening: JavaScript on (the page is one inline script), a non-persistent data store,
  no automatic windows, no link previews, navigation locked to `https://pay.tollwall.com`; other
  links and `open_url` open in an in-app browser, https only.
- Analytics events (`placement_registered`, `paywall_open`, `paywall_close`, `paywall_decline`,
  `holdout`, `purchase_start`, `purchase_cancel`, `purchase_fail`, `purchase_complete`, `restore`)
  are batched, persisted and sent in the background. The queue is bounded (200 events, 7 days),
  event params over 1 kB are left out, and events the server drops at a project's daily cap are
  never sent again.

### Web checkout return link

When a product is sold through Stripe, checkout opens in an in-app browser and returns to the app
through a deep link. Add the link (for example `myapp://tollwall`) as an allowed return URL prefix
in the TollWall dashboard, register the URL scheme in the app's Info.plist (`CFBundleURLTypes`),
pass it as `TollwallOptions.returnURL`, and hand incoming links to the SDK: `.onTollwallOpenURL()`
in SwiftUI, or `Tollwall.handle(url:)` from `scene(_:openURLContexts:)`. Without a return URL the
SDK still works: it re-reads the customer when the browser closes.

## Use your own analytics

`Tollwall.onEvent` hands you every analytics event the SDK handles, on the main thread, so you can
forward it to any tool from the app:

```swift
let subscription = Tollwall.onEvent { event in
    MyAnalytics.track(event.name, properties: event.properties)
}
// later, to stop:
subscription.cancel()
```

Names: `placement_registered`, `paywall_open`, `paywall_close`, `paywall_decline`, `holdout`,
`purchase_start`, `purchase_cancel`, `purchase_fail`, `purchase_complete`, `restore`, and
`entitlements_changed` (the customer's active entitlements changed; not sent for the first load).
Properties are flat strings, left out when unknown: `placement`, `paywall_id`, `variant_id`,
`rule_id`, `product_identifier`, `environment` (`test` or `live`), and `entitlements`
(comma-separated) on `entitlements_changed`, `purchase_complete` and `restore`. Events never carry
the customer id.

**Microsoft Clarity**: TollWall does not depend on the Clarity SDK. Pass its two functions to
`ClarityAdapter`; each event sets the custom tags `tollwall_<property>` and then sends the custom
event `tollwall_<name>`:

```swift
let clarity = ClarityAdapter(
    sendCustomEvent: { ClaritySDK.sendCustomEvent(value: $0) },
    setCustomTag: { ClaritySDK.setCustomTag(key: $0, value: $1) }
)
Tollwall.onEvent(clarity.handle)
```

TollWall can also forward events server-side (webhooks and analytics destinations in the dashboard).

## Good to know

- **No dependencies.** Networking is `URLSession` (no cache, no redirects), JSON is parsed by a small
  built-in parser so numbers, booleans and strings keep their exact types for the placement rules,
  and SHA-256 is built in.
- **Storage**: `Application Support/tollwall/<key hash>/` (configuration with its ETag, the
  customer, the anonymous id, queued events), excluded from backups. One directory per API key.
- **Logging**: `print` with the prefix `[Tollwall]`, level from `TollwallOptions.logLevel`. API keys
  are logged as prefix plus the last 4 characters only; customer ids and signatures never.
- **Privacy manifest**: the package ships `PrivacyInfo.xcprivacy` (purchase history, user id and
  product interaction, linked to the user, not used for tracking).
- **Platforms**: iOS 15+. The non-UI core also builds on macOS 12+ and Linux (that is how its tests
  run in CI); the paywall UI is iOS only.

## Sample app

`Examples/SampleApp` is a small SwiftUI app with two gated buttons, a direct purchase, restore and
manage subscription, wired to the same public test key as the Android sample (test store only). It
is described with [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`):

```sh
cd Examples/SampleApp && xcodegen generate && open TollwallSample.xcodeproj
```

The scheme uses `Sample.storekit` for local StoreKit testing. `Examples/SampleApp/Tests` holds the
SDK's StoreKit tests (`SKTestSession` needs an app process, so they run hosted by the sample app):
`xcodebuild test -project TollwallSample.xcodeproj -scheme TollwallSample -destination 'platform=iOS Simulator,name=iPhone 16'`.

## Development

```sh
swift build && swift test                 # core and tests, on macOS or Linux (Swift 5.10+)
docker run --rm -v "$PWD":/src -w /src swift:5.10 swift test   # the same in a container
xcodebuild test -scheme Tollwall -destination 'platform=iOS Simulator,name=iPhone 16'
```

CI (`.github/workflows/ci.yml`) runs the core tests on Linux (Swift 5.10 and 6.0) and, on a
macOS runner, builds and tests the package for the iOS simulator, runs the tests on the macOS host,
and builds the sample app and runs the StoreKit tests hosted by it on the simulator. On GitHub's
macOS runners local StoreKit testing currently serves no products, so those tests skip there (they
say so); run them in Xcode on a Mac. The StoreKit purchase flow is otherwise covered by the engine
tests against a scripted App Store.

## License

[MIT](LICENSE). Copyright (c) 2026 Triton Agency.
