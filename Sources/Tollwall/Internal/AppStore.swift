import Foundation
#if canImport(StoreKit)
import StoreKit
#endif

/// A StoreKit 2 transaction as the SDK needs it: what to send to TollWall and how to finish it.
struct StoreTransaction: Sendable {
    /// `Transaction.id`.
    let id: String
    /// `Transaction.productID` (the App Store product id).
    let productId: String
    /// `VerificationResult.jwsRepresentation`: the signed transaction TollWall verifies.
    let signedTransaction: String
    /// `Transaction.finish()`. Called once TollWall has recorded the transaction.
    let finish: @Sendable () async -> Void
}

enum StorePurchaseOutcome: Sendable {
    /// A purchase StoreKit verified on the device.
    case purchased(StoreTransaction)
    /// The customer backed out.
    case canceled
    /// Ask to Buy, or a payment that needs more steps: the transaction arrives later through
    /// `Transaction.updates`.
    case pending
    /// StoreKit could not verify the transaction on the device.
    case unverified(reason: String)
}

/// The App Store, seen through StoreKit 2. Injected into the engine so it runs (and is tested) on
/// platforms without StoreKit.
protocol AppStoreClient: Sendable {
    /// Buys `productId`; throws a ``TollwallError`` (`product_not_found`, `app_store_error`).
    func purchase(productId: String, appAccountToken: UUID) async throws -> StorePurchaseOutcome
    /// `Transaction.currentEntitlements`, verified ones only.
    func currentEntitlements() async -> [StoreTransaction]
    /// `Transaction.unfinished`, verified ones only.
    func unfinished() async -> [StoreTransaction]
    /// `AppStore.sync()`: may ask the customer to sign in to the App Store.
    func sync() async throws
    /// `Transaction.updates`, verified ones only: renewals, offer codes redeemed in the App Store,
    /// Ask to Buy approvals, family sharing, purchases made on other devices.
    func updates() -> AsyncStream<StoreTransaction>
}

#if canImport(StoreKit)
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
struct StoreKit2Client: AppStoreClient {
    let log: Log

    private static func wrap(_ transaction: Transaction, _ jws: String) -> StoreTransaction {
        StoreTransaction(id: String(transaction.id), productId: transaction.productID, signedTransaction: jws) {
            await transaction.finish()
        }
    }

    func purchase(productId: String, appAccountToken: UUID) async throws -> StorePurchaseOutcome {
        let products: [Product]
        do {
            products = try await Product.products(for: [productId])
        } catch {
            throw TollwallError(code: "app_store_error", message: "The App Store could not be reached: \(error.localizedDescription)")
        }
        guard let product = products.first else {
            throw TollwallError(
                code: "product_not_found",
                message: "The App Store has no product \"\(productId)\" for this app. Check the product id in App Store Connect and in TollWall."
            )
        }
        let result: Product.PurchaseResult
        do {
            result = try await product.purchase(options: [.appAccountToken(appAccountToken)])
        } catch StoreKitError.userCancelled {
            return .canceled
        } catch {
            throw TollwallError(code: "app_store_error", message: "The App Store purchase failed: \(error.localizedDescription)")
        }
        switch result {
        case let .success(verification):
            switch verification {
            case let .verified(transaction):
                return .purchased(StoreKit2Client.wrap(transaction, verification.jwsRepresentation))
            case let .unverified(_, error):
                return .unverified(reason: String(describing: error))
            }
        case .userCancelled:
            return .canceled
        case .pending:
            return .pending
        @unknown default:
            return .canceled
        }
    }

    func currentEntitlements() async -> [StoreTransaction] {
        var out: [StoreTransaction] = []
        for await result in Transaction.currentEntitlements {
            if case let .verified(transaction) = result { out.append(StoreKit2Client.wrap(transaction, result.jwsRepresentation)) }
        }
        return out
    }

    func unfinished() async -> [StoreTransaction] {
        var out: [StoreTransaction] = []
        for await result in Transaction.unfinished {
            if case let .verified(transaction) = result { out.append(StoreKit2Client.wrap(transaction, result.jwsRepresentation)) }
        }
        return out
    }

    func sync() async throws {
        try await AppStore.sync()
    }

    func updates() -> AsyncStream<StoreTransaction> {
        let log = self.log
        return AsyncStream { continuation in
            let task = Task.detached(priority: .utility) {
                for await result in Transaction.updates {
                    switch result {
                    case let .verified(transaction):
                        continuation.yield(StoreKit2Client.wrap(transaction, result.jwsRepresentation))
                    case .unverified:
                        log.warn("StoreKit delivered a transaction it could not verify; it was not sent to TollWall")
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
#endif
