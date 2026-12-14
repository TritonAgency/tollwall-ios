# tollwall-ios: notes for agents

The iOS SDK for TollWall (Swift Package `Tollwall`, iOS 15+, StoreKit 2). The contract is the TollWall
system spec in the `tollwall-api` repo (`docs/SPEC.md`, sections 4 and 5: SDK API, placement
evaluation, receipts, hosted paywalls and the page bridge; section 6 for the App Store). If the SDK
and the spec disagree, the spec wins; never change a JSON field name, an event name or the placement
algorithm here alone. Behavior mirrors the Android SDK (`tollwall-android`); keep them in step.

## Layout

- `Sources/Tollwall/`
  - `Tollwall.swift`: the public facade (an `enum` of static members). Keep the public API small;
    document every public symbol.
  - `TollwallTypes.swift`, `CustomerInfo.swift`: public options, errors, delegate, models.
  - `Internal/`: everything that is not UI, with no UIKit, WebKit or StoreKit types, so it builds
    and is tested on Linux: `Core` (engine: cache, identity, decisions, receipts, events),
    `PaywallSession` (checkout state machine), `Evaluator` (placement evaluation), `Api` +
    `Support` (HTTP, storage, locks), `Config` (models, URL rules, bridge messages, account token),
    `EventQueue`, `JSON` (own parser), `SHA256`. `AppStore.swift` holds the `AppStoreClient` seam
    and its StoreKit 2 implementation behind `#if canImport(StoreKit)`.
  - `UI/` (`#if os(iOS)`): `PaywallViewController` (WKWebView, loading and error states, bridge),
    `Theme` (colors, strings, test purchase sheet), `Presentation` (UIKit entry points, direct
    purchase UI, manage subscriptions), `SwiftUISupport`.
- `Tests/TollwallTests/`: XCTest. `Harness.swift` scripts the API (`FakeHTTP`) and StoreKit
  (`FakeAppStore`). StoreKit testing (`SKTestSession`) needs an app process, so those tests live in
  `Examples/SampleApp/Tests` and run hosted by the sample app on the simulator.
- `Tests/TollwallTests/TestData/fixtures/placements.json`: the shared placement fixtures, copied
  verbatim from the API repo. Never edit them here; copy a new version and note the source commit in
  `fixtures/SOURCE`. (The folder is not called `Resources`: codesign rejects that name inside an
  iOS resource bundle.)
- `Examples/SampleApp/`: SwiftUI sample on a public test key, described with XcodeGen.

## Rules

- `Internal/` stays free of UIKit/WebKit/StoreKit imports (StoreKit only inside `AppStore.swift`,
  guarded). Platform pieces are injected (`KeyValueStore`, `HTTPTransport`, `AppStoreClient`, clock,
  sleeper, main executor).
- Fail open: when there is no cached config and no network, `register` runs the feature. A paywall
  that fails to load never grants a gated feature and never traps the customer.
- StoreKit: finish a transaction only after TollWall recorded it, or refused it for good. Never send
  unverified transactions. Listen to `Transaction.updates` from `configure`.
- No work on the main thread, no view controllers held strongly by the engine, no secrets, customer
  ids or full API keys in logs (`Log.redactKey`).
- WKWebView: non-persistent data store, navigation locked to the paywall host, bridge messages only
  from the main frame of the https paywall host, `open_url` https only. Do not loosen these.
- No dependencies. US English. No AI attribution in commits or PRs. Never push to `main`; PR and
  squash merge.

## Commands

```sh
swift build && swift test                     # macOS or Linux
docker run --rm -v "$PWD":/src -w /src swift:5.10 swift test
xcodebuild test -scheme Tollwall -destination 'platform=iOS Simulator,name=iPhone 16'
cd Examples/SampleApp && xcodegen generate     # then build TollwallSample
```

Release: bump `Tollwall.sdkVersion`, update `CHANGELOG.md`, merge, tag `vX.Y.Z` (SPM resolves tags).
