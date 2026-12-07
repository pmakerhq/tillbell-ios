import Foundation

/// Runs the App Store side of the bridge contract and answers with its replies. It reports what
/// the App Store says and decides nothing: the server verifies every purchase and grants access.
@MainActor
final class TillbellStore {
    /// The process-wide instance. Its transaction listener and any purchase in flight outlive
    /// the screen that started them, so a purchase is never lost when the page goes away.
    static let shared = TillbellStore(client: AppStoreClient())

    private let client: StoreClient
    private let defaults: UserDefaults

    /// Hosts of the pages allowed to talk to the store, or nil to accept every page. See
    /// `TillbellComponent.allowedHosts`.
    var allowedHosts: Set<String>?

    /// The products the App Store last returned, by identifier. A paywall whose products are all
    /// here is answered at once, and its prices are refreshed behind the reply.
    private var known: [String: StoreProduct] = [:]

    /// Where the identifiers the last paywall asked for are kept, for `preload()` at the next launch.
    static let productIdsKey = "tillbell.productIds"

    init(client: StoreClient, defaults: UserDefaults = .standard) {
        self.client = client
        self.defaults = defaults
    }

    /// Asks the App Store for the products the last paywall showed, so the next paywall is
    /// answered without waiting for it. Called by `TillbellComponent.start()`. Does nothing on a
    /// first launch, or when the account cannot pay; a failure is left for the paywall to report.
    func preload() async {
        let ids = defaults.stringArray(forKey: Self.productIdsKey) ?? []
        guard !ids.isEmpty, client.canMakePayments else { return }
        _ = try? await fetch(ids)
    }

    // Asks the App Store and remembers what it returned. A product it no longer returns is forgotten.
    private func fetch(_ ids: [String]) async throws -> [String: StoreProduct] {
        let found = Dictionary(uniqueKeysWithValues: try await client.products(ids: ids).map { ($0.id, $0) })
        ids.forEach { known[$0] = found[$0] }
        return found
    }

    /// True when the page that sent `jsonData` may talk to the store: its `metadata.url`, added
    /// by the bridge, is on one of `allowedHosts` (any page without them). A message without a
    /// readable URL is refused once hosts are set.
    ///
    /// `URL.host` keeps an internationalized host in punycode, as the web view reports it and
    /// as `URL.host` gives it for the app's own root URL; `URLComponents` would decode it.
    func isTrusted(jsonData: String) -> Bool {
        guard let allowedHosts else { return true }
        guard let message: MessageMetadata = decode(jsonData),
              let host = URL(string: message.metadata.url)?.host?.lowercased() else { return false }
        return allowedHosts.contains { $0.lowercased() == host }
    }

    /// The host of the page that sent `jsonData`, for logs.
    func pageHost(jsonData: String) -> String {
        let message: MessageMetadata? = decode(jsonData)
        return message.flatMap { URL(string: $0.metadata.url)?.host } ?? "unknown"
    }

    /// Prices of the requested [plans]. Plans the App Store does not know are left out, and so
    /// are plans with a base plan: the App Store has none, each duration is its own product.
    func products(_ plans: [Plan]) async -> ProductsReply {
        let ids = plans.filter { $0.basePlanId == nil }.map(\.productId).uniqued()
        // There is nothing to price, and StoreKit would be asked for nothing.
        if ids.isEmpty { return ProductsReply(result: .ok, products: []) }
        guard client.canMakePayments else { return ProductsReply(result: .unavailable, message: cannotPayMessage) }

        defaults.set(ids, forKey: Self.productIdsKey)

        do {
            let found: [String: StoreProduct]
            if ids.allSatisfy({ known[$0] != nil }) {
                // Known from launch or an earlier paywall: answer now, refresh for the next one. The
                // prices are only shown: the purchase sheet shows the price actually charged.
                found = known
                Task { _ = try? await fetch(ids) }
            } else {
                found = try await fetch(ids)
            }
            let priced = plans.filter { $0.basePlanId == nil }.compactMap { plan in
                found[plan.productId].map { product in
                    // No such offer: the plan is priced without one, never an error.
                    let offer = plan.offerId.flatMap { id in product.offers.first { $0.id == id } }
                        .map { PricedOffer(offerId: $0.id, formattedPrice: $0.displayPrice, periods: $0.periodCount) }
                    return PricedPlan(productId: plan.productId, basePlanId: nil, formattedPrice: product.displayPrice, offer: offer)
                }
            }
            return ProductsReply(result: .ok, products: priced)
        } catch let error as StoreError {
            return ProductsReply(result: error.unavailable ? .unavailable : .error, message: error.message)
        } catch {
            return ProductsReply(result: .error, message: String(describing: error))
        }
    }

    /// Opens the purchase sheet and waits for its outcome. Every call returns exactly one reply.
    func purchase(_ request: PurchaseRequest) async -> PurchaseReply {
        let isPlanChange = request.oldPurchaseToken != nil
        if isPlanChange != (request.replacementMode != nil) {
            return PurchaseReply(result: .error, message: "oldPurchaseToken and replacementMode go together")
        }
        if let basePlanId = request.basePlanId {
            return PurchaseReply(result: .error, message: "App Store products have no base plan: \(request.productId)/\(basePlanId)")
        }
        guard let appAccountToken = UUID(uuidString: request.obfuscatedAccountId) else {
            return PurchaseReply(result: .error, message: "obfuscatedAccountId must be a UUID, the App Store appAccountToken")
        }
        var signedOffer: StoreSignedOffer?
        if let offer = request.promotionalOffer {
            guard let nonce = UUID(uuidString: offer.nonce), let signature = Data(base64Encoded: offer.signature) else {
                return PurchaseReply(result: .error, message: "promotionalOffer needs a UUID nonce and a base64 signature")
            }
            signedOffer = StoreSignedOffer(offerId: offer.offerId, keyId: offer.keyId, nonce: nonce, signature: signature, timestamp: offer.timestamp)
        }
        guard client.canMakePayments else { return PurchaseReply(result: .unavailable, message: cannotPayMessage) }

        // The App Store would show its own "already subscribed" sheet. Reply already_owned
        // instead, as Google Play does, so the page restores the purchase. A plan change
        // replaces a subscription of the same group, so it always goes to the sheet.
        if !isPlanChange, await client.subscriptions().contains(where: { $0.productId == request.productId }) {
            return PurchaseReply(result: .alreadyOwned)
        }

        // A plan change needs nothing more: the App Store replaces the subscription of the same
        // subscription group, at once for an upgrade and at the next renewal for a downgrade.
        switch await client.purchase(productId: request.productId, appAccountToken: appAccountToken, offer: signedOffer) {
        case .purchased(let transaction):
            return PurchaseReply(result: .purchased, productId: transaction.productId, purchaseToken: transaction.jws)
        case .pending:
            // Waiting for approval (Ask to Buy): StoreKit has no transaction yet, so the reply has
            // no purchase token. The server records the purchase from App Store Server
            // Notifications once it is approved.
            return PurchaseReply(result: .pending, productId: request.productId)
        case .canceled:
            return PurchaseReply(result: .canceled)
        case .unavailable(let message):
            return PurchaseReply(result: .unavailable, message: message)
        case .failed(let message):
            return PurchaseReply(result: .error, message: message)
        }
    }

    /// Subscriptions the App Store account is entitled to, for the server to check.
    func restore() async -> RestoreReply {
        let purchases = await client.subscriptions().map { OwnedPurchase(productId: $0.productId, purchaseToken: $0.jws) }
        return RestoreReply(result: .ok, purchases: purchases)
    }

    /// Opens the offer code sheet. `redeemed` carries the subscription the code granted, like a purchase.
    func redeemCode() async -> RedeemReply {
        guard client.canMakePayments else { return RedeemReply(result: .unavailable, message: cannotPayMessage) }
        switch await client.redeemCode() {
        case .redeemed(let transaction): return RedeemReply(result: .redeemed, productId: transaction.productId, purchaseToken: transaction.jws)
        case .dismissed: return RedeemReply(result: .dismissed)
        case .unavailable(let message): return RedeemReply(result: .unavailable, message: message)
        case .failed(let message): return RedeemReply(result: .error, message: message)
        }
    }

    /// The JSON reply to a `products`, `purchase`, `restore`, `redeemCode` or `externalOffer` message, or nil
    /// for messages that get no reply. A malformed request gets an `error` reply, so the page
    /// never waits forever, except `externalOffer`, which is always `unavailable` on the App Store.
    func answer(event: String, jsonData: String) async -> String? {
        if !isTrusted(jsonData: jsonData) {
            let message = "The page is not on an allowed host"
            switch event {
            case "products": return encode(ProductsReply(result: .error, message: message))
            case "purchase": return encode(PurchaseReply(result: .error, message: message))
            case "restore": return encode(RestoreReply(result: .error, message: message))
            case "redeemCode": return encode(RedeemReply(result: .error, message: message))
            case "externalOffer": return encode(ExternalOfferReply(result: .error, message: message))
            default: return nil
            }
        }
        switch event {
        case "products":
            let reply = if let request: ProductsRequest = decode(jsonData) {
                await products(request.products)
            } else {
                ProductsReply(result: .error, message: "Malformed products request")
            }
            return encode(reply)
        case "purchase":
            let reply = if let request: PurchaseRequest = decode(jsonData) {
                await purchase(request)
            } else {
                PurchaseReply(result: .error, message: "Malformed purchase request")
            }
            return encode(reply)
        case "restore":
            return encode(await restore())
        case "redeemCode":
            return encode(await redeemCode())
        case "externalOffer":
            // The request is not even decoded: whatever its action, and malformed too, the
            // App Store has no external offers program, so the page keeps the in-app purchase.
            return encode(ExternalOfferReply(result: .unavailable, message: "The App Store has no external offers program"))
        default:
            return nil
        }
    }
}

private let cannotPayMessage = "AppStore.canMakePayments is false"

// The `metadata` object the bridge adds to every message from the page: the URL of the page.
private struct MessageMetadata: Decodable {
    struct Metadata: Decodable { let url: String }
    let metadata: Metadata
}

// The bridge adds a `metadata` object to every message from the page; decoding requests ignores it.
private func decode<T: Decodable>(_ jsonData: String) -> T? {
    try? JSONDecoder().decode(T.self, from: Data(jsonData.utf8))
}

// Encodes with a plain encoder rather than the host app's Hotwire one, whose settings could
// rename or drop fields the contract's schemas forbid or require. The contract's replies are
// plain strings and arrays, so encoding cannot fail.
private func encode<T: Encodable>(_ reply: T) -> String {
    String(decoding: try! JSONEncoder().encode(reply), as: UTF8.self)
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
