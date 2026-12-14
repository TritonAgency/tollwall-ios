# Changelog

All notable changes to the TollWall iOS SDK. Versions follow [Semantic Versioning](https://semver.org).

## 0.2.1

- `entitlements_changed` now also fires when `identify` or `reset` switches to a customer whose
  active entitlements differ from what the app last saw (spec section 8.3), like the web, Android
  and Flutter SDKs.

## 0.2.0

- **Client event hook** (spec section 8.3): `Tollwall.onEvent(_:)` calls a listener on the main
  thread with each analytics event the SDK handles (`TollwallEvent`: `name` and flat string
  `properties`), and returns a `TollwallEventSubscription` to `cancel()`. Same names as the events
  TollWall records, plus the client-only `entitlements_changed`, sent when the customer's active
  entitlements change (not for the first load, also not after switching customers). Properties:
  `placement`, `paywall_id`, `variant_id`, `rule_id`, `product_identifier`, `environment`, and
  `entitlements` on `entitlements_changed`, `purchase_complete` and `restore`. No customer id.
- **`ClarityAdapter`**: forwards events to Microsoft Clarity through the app's own Clarity SDK
  functions (`setCustomTag` for each `tollwall_<property>`, cut to 255 characters, then
  `sendCustomEvent("tollwall_<name>")`). No new dependency.

## 0.1.1

- **Purchase attribution**: an App Store purchase started from a paywall now sends that paywall's
  `paywall_id`, `placement` and `variant_id` with its `POST /v1/sdk/receipts`, the same fields the
  checkout already sends, so App Store revenue counts toward the paywall and experiment that sold
  it. Purchases outside a paywall (`Transaction.updates`, unfinished transactions, `restore()`,
  `purchase(productIdentifier:)`) send no attribution. The server keeps the first attribution a
  purchase gets.

## 0.1.0

First release. Same behavior and contract as the Android SDK 0.2.0, plus the App Store.

- `Tollwall.configure(publicKey:appUserId:options:)`, `logIn` / `identify`, `logOut`, `setAttributes`.
- `register(placement:params:feature:)`: on-device placement evaluation (shared fixtures), holdouts,
  gated and ungated paywalls, fails open without configuration. UIKit
  (`register(placement:params:from:feature:)`) and SwiftUI (`.tollwallPlacement(_:isPresented:...)`).
- Hosted paywall in a hardened `WKWebView` with the page bridge
  (`webkit.messageHandlers.tollwall`): native loading and error states, native test purchase sheet,
  insets handed to the page, status bar matched to the page.
- **App Store (StoreKit 2)**: products with an `app_store_product_id` are bought with
  `Product.purchase` (with a deterministic `appAccountToken`), sent to `POST /v1/sdk/receipts` as
  `signed_transaction`, and finished once recorded. `Transaction.updates` and unfinished
  transactions are submitted automatically. `restore()` = `AppStore.sync()`, every current
  entitlement through `/receipts`, then `/restore`.
- Test store for `tw_pk_test_` keys, Stripe web checkout in `SFSafariViewController` with the return
  link (`Tollwall.handle(url:)`, `.onTollwallOpenURL()`).
- `purchase(productIdentifier:)` without a paywall.
- `customerInfo()`, `cachedCustomerInfo`, `customerInfoUpdates`, `customerInfoDidChangeNotification`,
  `TollwallCustomer` (`ObservableObject`), `isEntitled(_:)` with a 3-day offline grace.
- `showManageSubscriptions(from:)`: the App Store's sheet for App Store subscriptions, TollWall's
  manage page (fresh `manage-session` link) otherwise; `manageSubscriptionsURL()`.
- Signed user ids (`userSignature`, `userSignatureProvider`), sent as `X-Tollwall-User-Signature`.
- Analytics events: batched, persisted, bounded, params over 1 kB left out, capped events never resent.
- Privacy manifest. No dependencies. The non-UI core builds and is tested on Linux.
