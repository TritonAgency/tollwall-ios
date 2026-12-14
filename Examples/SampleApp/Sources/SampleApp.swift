import SwiftUI
import Tollwall

@main
struct SampleApp: App {
    init() {
        Tollwall.configure(
            publicKey: SampleApp.testPublicKey,
            options: TollwallOptions(logLevel: .debug, returnURL: "tollwallsample://tollwall")
        )
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onTollwallOpenURL() // web checkout return link
        }
    }

    /// A PUBLIC TEST key (`tw_pk_test_...`) of a demo project, the same one the Android sample
    /// uses. Public keys are made to be embedded in apps, and a test key can only make test
    /// purchases: no real charge, ever. The project has two placements:
    /// - `add_server`: paywall when `params.server_count >= 2`
    /// - `file_transfer`: paywall when `params.size_bytes > 5242880` (5 MB)
    /// Both are skipped for customers with the `pro` entitlement. Its products have no App Store
    /// product ids, so purchases go through the TollWall test store.
    static let testPublicKey = "tw_pk_test_xpliwtdj47ufubvmcujyziyns7zypjvs"
}
