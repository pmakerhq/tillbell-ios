import Foundation
import os
import StoreKit
#if canImport(UIKit)
import UIKit
#endif

/// A subscription product of the App Store, with its price formatted for the storefront.
struct StoreProduct: Equatable, Sendable {
    let id: String
    let displayPrice: String
    /// Promotional offers of the product, with an identifier.
    var offers: [StoreOffer] = []
}

/// A promotional offer of a subscription: [displayPrice] is the price of one billing period,
/// for [periodCount] periods.
struct StoreOffer: Equatable, Sendable {
    let id: String
    let displayPrice: String
    let periodCount: Int
}

/// A promotional offer signed by the server, decoded for StoreKit.
struct StoreSignedOffer: Equatable, Sendable {
    let offerId: String
    let keyId: String
    let nonce: UUID
    let signature: Data
    let timestamp: Int
}

/// Outcome of the App Store offer code sheet.
enum StoreRedeemOutcome: Equatable, Sendable {
    case redeemed(StoreTransaction)
    /// The sheet closed and no new subscription transaction showed up.
    case dismissed
    case unavailable(String)
    case failed(String)
}

/// A verified StoreKit transaction, reduced to what the contract reports. [jws] is the signed
/// transaction (`VerificationResult.jwsRepresentation`), sent to the server as the purchase
/// token: the server verifies its signature and reads every detail of the purchase from it.
struct StoreTransaction: Equatable, Sendable {
    let productId: String
    let jws: String
}

/// Outcome of the App Store purchase sheet.
enum StorePurchaseOutcome: Equatable, Sendable {
    case purchased(StoreTransaction)
    /// Waiting for approval (Ask to Buy, Strong Customer Authentication). StoreKit gives no
    /// transaction until then.
    case pending
    case canceled
    case unavailable(String)
    case failed(String)
}

/// A failed App Store query. [unavailable] means the App Store cannot be used here.
struct StoreError: Error, Equatable {
    let unavailable: Bool
    let message: String
}

/// The few StoreKit calls Tillbell makes. It exists so [TillbellStore] can be tested without
/// the App Store; [AppStoreClient] is the only production implementation.
@MainActor
protocol StoreClient {
    /// Whether the account can pay (`AppStore.canMakePayments`), false under parental controls.
    var canMakePayments: Bool { get }

    /// The auto-renewable subscriptions with the given product identifiers. Throws a [StoreError].
    func products(ids: [String]) async throws -> [StoreProduct]

    /// Opens the purchase sheet and returns its outcome. A purchased transaction is finished.
    /// With [offer], the purchase uses that signed promotional offer.
    func purchase(productId: String, appAccountToken: UUID, offer: StoreSignedOffer?) async -> StorePurchaseOutcome

    /// Opens the offer code redemption sheet and returns the subscription it granted, if any.
    func redeemCode() async -> StoreRedeemOutcome

    /// The auto-renewable subscriptions the account is entitled to (`Transaction.currentEntitlements`).
    func subscriptions() async -> [StoreTransaction]
}

/// [StoreClient] backed by StoreKit 2.
@MainActor
final class AppStoreClient: StoreClient {
    // The products last returned by `products(ids:)`, reused by `purchase` so the sheet opens
    // without asking the App Store for the product again. The paywall loads its products before
    // it lets anyone buy, so a purchase almost always finds its product here.
    private var loaded: [String: Product] = [:]

    init() {
        // Subscription purchases completed outside the purchase sheet (Ask to Buy approved,
        // renewals, a purchase interrupted by the app being killed) arrive here, unfinished ones
        // as soon as this listener starts: at launch with `TillbellComponent.start()` (or
        // `allowedHosts`), otherwise with the first paywall message, since the client is created
        // lazily. Until then StoreKit keeps them, nothing is lost. The server hears about
        // them from App Store Server Notifications; the device only finishes them. Other product
        // types belong to the host app's own StoreKit code and are left alone.
        // The client lives as long as the process, so the task is never cancelled.
        Task.detached {
            for await result in Transaction.updates {
                if case .verified(let transaction) = result, transaction.productType == .autoRenewable {
                    await transaction.finish()
                }
            }
        }
    }

    var canMakePayments: Bool { AppStore.canMakePayments }

    func products(ids: [String]) async throws -> [StoreProduct] {
        do {
            let started = Date()
            let products = try await Product.products(for: ids).filter { $0.type == .autoRenewable }
            logger.debug("App Store products answered in \(Self.milliseconds(since: started)) ms")
            // A product the App Store no longer returns is forgotten, so a purchase asks for it again.
            ids.forEach { loaded[$0] = nil }
            products.forEach { loaded[$0.id] = $0 }
            return products.map { product in
                    let offers = (product.subscription?.promotionalOffers ?? []).compactMap { offer in
                        offer.id.map { StoreOffer(id: $0, displayPrice: offer.displayPrice, periodCount: offer.periodCount) }
                    }
                    return StoreProduct(id: product.id, displayPrice: product.displayPrice, offers: offers)
                }
        } catch {
            throw StoreError(unavailable: Self.isUnavailable(error), message: String(describing: error))
        }
    }

    func purchase(productId: String, appAccountToken: UUID, offer: StoreSignedOffer?) async -> StorePurchaseOutcome {
        do {
            let started = Date()
            var product = loaded[productId]
            if product == nil {
                product = try await Product.products(for: [productId]).first(where: { $0.type == .autoRenewable })
            }
            guard let product else {
                return .failed("Unknown App Store subscription: \(productId)")
            }
            var options: Set<Product.PurchaseOption> = [.appAccountToken(appAccountToken)]
            if let offer {
                // Deprecated since iOS 26 in favor of JWS-signed offers; the bridge contract
                // carries the original ECDSA signature, which every supported iOS accepts.
                options.insert(.promotionalOffer(offerID: offer.offerId, keyID: offer.keyId, nonce: offer.nonce,
                                                 signature: offer.signature, timestamp: offer.timestamp))
            }
            logger.debug("Purchase sheet requested \(Self.milliseconds(since: started)) ms after the purchase message")
            switch try await product.purchase(options: options) {
            case .success(let verification):
                guard case .verified(let transaction) = verification else {
                    return .failed("StoreKit could not verify the transaction")
                }
                // Finishing tells StoreKit the purchase was delivered. It does not grant access:
                // the server does, after verifying the signed transaction. Access is never lost
                // by finishing, since currentEntitlements (restore) still lists the subscription.
                await transaction.finish()
                return .purchased(StoreTransaction(productId: transaction.productID, jws: verification.jwsRepresentation))
            case .pending:
                return .pending
            case .userCancelled:
                return .canceled
            @unknown default:
                return .failed("Unknown StoreKit purchase result")
            }
        } catch {
            if case StoreKitError.userCancelled = error { return .canceled }
            let message = String(describing: error)
            return Self.isUnavailable(error) ? .unavailable(message) : .failed(message)
        }
    }

    func redeemCode() async -> StoreRedeemOutcome {
        #if canImport(UIKit) && !os(watchOS) && !os(tvOS)
        guard let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene else {
            return .unavailable("No active window scene to present the offer code sheet")
        }
        guard #available(iOS 16.0, *) else { return .unavailable("Offer codes need iOS 16") }
        let known = Set(await entitlements().map(\.id))
        do {
            try await AppStore.presentOfferCodeRedeemSheet(in: scene)
        } catch {
            return .failed(String(describing: error))
        }
        // The sheet reports nothing about the code. The transaction it creates reaches the app
        // a moment after the sheet closes, so look for a subscription that was not there before.
        // ponytail: polls for 6 s, then reports dismissed; a late transaction is still returned by restore.
        for _ in 0..<12 {
            if let new = await entitlements().first(where: { !known.contains($0.id) }) {
                return .redeemed(StoreTransaction(productId: new.productId, jws: new.jws))
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return .dismissed
        #else
        return .unavailable("Offer codes need UIKit")
        #endif
    }

    private func entitlements() async -> [(id: UInt64, productId: String, jws: String)] {
        var found: [(id: UInt64, productId: String, jws: String)] = []
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result, transaction.productType == .autoRenewable,
                  transaction.ownershipType == .purchased else { continue }
            found.append((transaction.id, transaction.productID, result.jwsRepresentation))
        }
        return found
    }

    func subscriptions() async -> [StoreTransaction] {
        // Unverified and family-shared transactions are not reported: neither carries this
        // customer's appAccountToken, so the server would reject them anyway, and a shared
        // subscription must not stop the customer from buying their own.
        let started = Date()
        let found = await entitlements()
        logger.debug("Subscription entitlements read in \(Self.milliseconds(since: started)) ms")
        return found.map { StoreTransaction(productId: $0.productId, jws: $0.jws) }
    }

    private static func milliseconds(since start: Date) -> Int {
        Int(Date().timeIntervalSince(start) * 1000)
    }

    // The contract's "unavailable": the App Store cannot sell this here, as opposed to an error.
    private static func isUnavailable(_ error: Error) -> Bool {
        switch error {
        case StoreKitError.notAvailableInStorefront,
             Product.PurchaseError.productUnavailable,
             Product.PurchaseError.purchaseNotAllowed:
            return true
        default:
            return false
        }
    }
}

private let logger = Logger(subsystem: "com.pmaker.tillbell", category: "storekit")
