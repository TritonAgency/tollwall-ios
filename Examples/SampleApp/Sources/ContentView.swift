import SwiftUI
import Tollwall

/// Two gated features and the customer's status. Each button registers a placement; the closure is
/// the feature and runs when the customer may use it.
struct ContentView: View {
    @StateObject private var customer = TollwallCustomer()
    @State private var addServerRuns = 0
    @State private var transferRuns = 0
    @State private var gateAddServer = false
    @State private var message = ""

    var body: some View {
        NavigationView {
            List {
                Section {
                    Text(customer.isEntitled("pro") ? "Status: Pro" : "Status: Free")
                        .accessibilityIdentifier("status")
                }
                Section("Gated features") {
                    // SwiftUI style: a binding drives the placement.
                    Button("Add a 3rd server") { gateAddServer = true }
                        .accessibilityIdentifier("add_server")
                        .tollwallPlacement("add_server", isPresented: $gateAddServer, params: ["server_count": 2]) {
                            addServerRuns += 1
                        }
                    Text("add_server ran: \(addServerRuns)").accessibilityIdentifier("add_server_runs")

                    // Direct style: call register from the action.
                    Button("Upload a 6 MB file") {
                        Tollwall.register(placement: "file_transfer", params: ["size_bytes": 6 * 1024 * 1024, "direction": "upload"]) {
                            transferRuns += 1
                        }
                    }
                    .accessibilityIdentifier("file_transfer")
                    Text("file_transfer ran: \(transferRuns)").accessibilityIdentifier("file_transfer_runs")
                }
                Section("Account") {
                    Button("Buy Pro lifetime (no paywall)") {
                        Task {
                            do {
                                _ = try await Tollwall.purchase(productIdentifier: "pro_lifetime")
                                message = "Purchased"
                            } catch let error as TollwallError {
                                message = error.isCanceled ? "Purchase canceled" : "Purchase failed: \(error.code)"
                            } catch {
                                message = "Purchase failed"
                            }
                        }
                    }
                    Button("Restore purchases") {
                        Task {
                            do {
                                let restored = try await Tollwall.restore()
                                message = restored.activeEntitlements.isEmpty ? "Nothing to restore" : "Restored"
                            } catch let error as TollwallError {
                                message = "Restore failed: \(error.code)"
                            } catch {
                                message = "Restore failed"
                            }
                        }
                    }
                    Button("Manage subscription") {
                        Task {
                            do {
                                try await Tollwall.showManageSubscriptions()
                            } catch let error as TollwallError {
                                message = "Manage subscription failed: \(error.code)"
                            } catch {
                                message = "Manage subscription failed"
                            }
                        }
                    }
                    .accessibilityIdentifier("manage")
                    Button("Reset customer") {
                        Tollwall.logOut()
                        message = "Signed out: new anonymous customer"
                    }
                }
                if !message.isEmpty {
                    Section { Text(message).accessibilityIdentifier("message") }
                }
            }
            .navigationTitle("TollWall sample")
        }
        .navigationViewStyle(.stack)
    }
}
