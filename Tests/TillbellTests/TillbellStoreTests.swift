import Foundation
import XCTest
@testable import Tillbell

/// A StoreKit stand-in that records what the store asks for.
@MainActor
final class FakeStoreClient: StoreClient {
    var canMakePayments = true
    var catalog: [StoreProduct] = []
    var productsError: StoreError?
    var entitlements: [StoreTransaction] = []
    var outcome: StorePurchaseOutcome = .canceled
    var redeemOutcome: StoreRedeemOutcome = .dismissed

    private(set) var queriedIds: [[String]] = []
    private(set) var purchases: [(productId: String, appAccountToken: UUID)] = []
    private(set) var offers: [StoreSignedOffer?] = []
    private(set) var redeemCalls = 0

    func products(ids: [String]) async throws -> [StoreProduct] {
        queriedIds.append(ids)
        if let productsError { throw productsError }
        return catalog.filter { ids.contains($0.id) }
    }

    func purchase(productId: String, appAccountToken: UUID, offer: StoreSignedOffer?) async -> StorePurchaseOutcome {
        purchases.append((productId, appAccountToken))
        offers.append(offer)
        return outcome
    }

    func redeemCode() async -> StoreRedeemOutcome {
        redeemCalls += 1
        return redeemOutcome
    }

    func subscriptions() async -> [StoreTransaction] { entitlements }
}

@MainActor
final class TillbellStoreTests: XCTestCase {
    private let accountId = "6f1c2a8e-3b7d-4e59-9a0c-2d4f8b1e7c35"
    private var client: FakeStoreClient!
    private var store: TillbellStore!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: "tillbell-tests-\(UUID().uuidString)")
        client = FakeStoreClient()
        client.catalog = [
            StoreProduct(id: "premium.monthly", displayPrice: "€4.99", offers: [StoreOffer(id: "launch40", displayPrice: "€2.99", periodCount: 1)]),
            StoreProduct(id: "premium.yearly", displayPrice: "€49.99"),
        ]
        store = TillbellStore(client: client, defaults: defaults)
    }

    // MARK: allowed hosts

    func testEveryPageIsTrustedWithoutAllowedHosts() async {
        let reply = await store.answer(event: "restore", jsonData: #"{"metadata":{"url":"https://elsewhere.test/page"}}"#)
        XCTAssertTrue(reply?.contains(#""result":"ok""#) ?? false)
        XCTAssertTrue(store.isTrusted(jsonData: "{}"))
    }

    func testOnlyPagesOnAnAllowedHostReachTheStore() async {
        store.allowedHosts = ["Example.com"]

        XCTAssertTrue(store.isTrusted(jsonData: #"{"metadata":{"url":"https://example.com/paywall"}}"#))
        XCTAssertFalse(store.isTrusted(jsonData: #"{"metadata":{"url":"https://evil.test/example.com"}}"#))
        XCTAssertFalse(store.isTrusted(jsonData: #"{"metadata":{"url":"https://example.com.evil.test/"}}"#))
        XCTAssertFalse(store.isTrusted(jsonData: "{}"))
        XCTAssertFalse(store.isTrusted(jsonData: #"{"metadata":{"url":"https://example.com@evil.test/"}}"#))
        XCTAssertTrue(store.isTrusted(jsonData: #"{"metadata":{"url":"https://EXAMPLE.com:8443/paywall"}}"#))
        XCTAssertFalse(store.isTrusted(jsonData: #"{"metadata":{"url":"javascript:alert(1)"}}"#))

        store.allowedHosts = [URL(string: "https://xn--bcher-kva.de")!.host!]
        XCTAssertTrue(store.isTrusted(jsonData: #"{"metadata":{"url":"https://xn--bcher-kva.de/paywall"}}"#))

        let purchase = #"{"productId":"premium.monthly","obfuscatedAccountId":"\#(accountId)","metadata":{"url":"https://evil.test/"}}"#
        let reply = await store.answer(event: "purchase", jsonData: purchase)
        XCTAssertTrue(reply?.contains(#""result":"error""#) ?? false)
        XCTAssertTrue(client.purchases.isEmpty)
        let restore = await store.answer(event: "restore", jsonData: #"{"metadata":{"url":"https://evil.test/"}}"#)
        XCTAssertTrue(restore?.contains(#""result":"error""#) ?? false)
    }

    // MARK: products

    func testPricesComeFromTheAppStoreInTheRequestedOrder() async {
        let reply = await store.products([Plan(productId: "premium.yearly"), Plan(productId: "premium.monthly")])
        XCTAssertEqual(reply, ProductsReply(result: .ok, products: [
            PricedPlan(productId: "premium.yearly", basePlanId: nil, formattedPrice: "€49.99"),
            PricedPlan(productId: "premium.monthly", basePlanId: nil, formattedPrice: "€4.99"),
        ]))
    }

    func testUnknownProductsAndPlansWithABasePlanAreLeftOut() async {
        let reply = await store.products([
            Plan(productId: "premium.monthly"), Plan(productId: "missing"), Plan(productId: "premium.yearly", basePlanId: "yearly"),
        ])
        XCTAssertEqual(reply.products, [PricedPlan(productId: "premium.monthly", basePlanId: nil, formattedPrice: "€4.99")])
        XCTAssertEqual(client.queriedIds, [["premium.monthly", "missing"]])
    }

    func testDuplicatePlansAreQueriedOnceAndPricedEach() async {
        let reply = await store.products([Plan(productId: "premium.monthly"), Plan(productId: "premium.monthly")])
        XCTAssertEqual(reply.products?.count, 2)
        XCTAssertEqual(client.queriedIds, [["premium.monthly"]])
    }

    func testKnownProductsAreAnsweredAtOnceAndRefreshedBehind() async {
        _ = await store.products([Plan(productId: "premium.monthly")])
        client.catalog = [StoreProduct(id: "premium.monthly", displayPrice: "€5.99")]

        let cached = await store.products([Plan(productId: "premium.monthly")])
        XCTAssertEqual(cached.products?.first?.formattedPrice, "€4.99")
        // The refresh runs behind the reply, on the main actor: let it finish.
        for _ in 0..<100 where client.queriedIds.count < 2 { await Task.yield() }
        for _ in 0..<10 { await Task.yield() }
        let refreshed = await store.products([Plan(productId: "premium.monthly")])
        XCTAssertEqual(refreshed.products?.first?.formattedPrice, "€5.99")
    }

    func testAPlanNotYetKnownWaitsForTheAppStore() async {
        _ = await store.products([Plan(productId: "premium.monthly")])
        let reply = await store.products([Plan(productId: "premium.monthly"), Plan(productId: "premium.yearly")])
        XCTAssertEqual(reply.products?.count, 2)
        XCTAssertEqual(client.queriedIds.last, ["premium.monthly", "premium.yearly"])
    }

    func testPreloadAsksForTheProductsOfTheLastPaywall() async {
        await store.preload()
        XCTAssertTrue(client.queriedIds.isEmpty)

        _ = await store.products([Plan(productId: "premium.yearly")])
        let relaunched = TillbellStore(client: client, defaults: defaults)
        await relaunched.preload()
        XCTAssertEqual(client.queriedIds.last, ["premium.yearly"])

        let reply = await relaunched.products([Plan(productId: "premium.yearly")])
        XCTAssertEqual(reply.products?.first?.formattedPrice, "€49.99")
        XCTAssertEqual(client.queriedIds.count, 2)
    }

    func testPreloadDoesNothingWhenTheAccountCannotPay() async {
        defaults.set(["premium.monthly"], forKey: TillbellStore.productIdsKey)
        client.canMakePayments = false
        await store.preload()
        XCTAssertTrue(client.queriedIds.isEmpty)
    }

    func testAnEmptyRequestDoesNotCallTheAppStore() async {
        let reply = await store.products([])
        XCTAssertEqual(reply, ProductsReply(result: .ok, products: []))
        XCTAssertTrue(client.queriedIds.isEmpty)
    }

    func testProductsAreUnavailableWhenTheAccountCannotPay() async {
        client.canMakePayments = false
        let reply = await store.products([Plan(productId: "premium.monthly")])
        XCTAssertEqual(reply.result, .unavailable)
        XCTAssertTrue(client.queriedIds.isEmpty)
    }

    func testProductQueryFailuresMapToUnavailableOrError() async {
        client.productsError = StoreError(unavailable: true, message: "notAvailableInStorefront")
        let unavailable = await store.products([Plan(productId: "premium.monthly")])
        XCTAssertEqual(unavailable, ProductsReply(result: .unavailable, message: "notAvailableInStorefront"))

        client.productsError = StoreError(unavailable: false, message: "networkError")
        let error = await store.products([Plan(productId: "premium.monthly")])
        XCTAssertEqual(error, ProductsReply(result: .error, message: "networkError"))
    }

    func testAnOfferIsPricedWhenTheProductHasIt() async {
        let reply = await store.products([
            Plan(productId: "premium.monthly", offerId: "launch40"),
            Plan(productId: "premium.yearly", offerId: "launch40"),
            Plan(productId: "premium.monthly", offerId: "unknown"),
        ])
        XCTAssertEqual(reply.products, [
            PricedPlan(productId: "premium.monthly", basePlanId: nil, formattedPrice: "€4.99", offer: PricedOffer(offerId: "launch40", formattedPrice: "€2.99", periods: 1)),
            PricedPlan(productId: "premium.yearly", basePlanId: nil, formattedPrice: "€49.99"),
            PricedPlan(productId: "premium.monthly", basePlanId: nil, formattedPrice: "€4.99"),
        ])
    }

    // MARK: purchase

    func testPurchasePassesTheAccountIdUnchangedAsTheAppAccountToken() async {
        client.outcome = .purchased(StoreTransaction(productId: "premium.monthly", jws: "signed"))
        let reply = await store.purchase(request("premium.monthly"))
        XCTAssertEqual(reply, PurchaseReply(result: .purchased, productId: "premium.monthly", purchaseToken: "signed"))
        XCTAssertEqual(client.purchases.map(\.appAccountToken), [UUID(uuidString: accountId)!])
        XCTAssertEqual(client.purchases.first?.appAccountToken.uuidString.lowercased(), accountId)
    }

    func testEachOutcomeMapsToOneReply() async {
        let cases: [(StorePurchaseOutcome, PurchaseReply)] = [
            (.canceled, PurchaseReply(result: .canceled)),
            (.unavailable("productUnavailable"), PurchaseReply(result: .unavailable, message: "productUnavailable")),
            (.failed("networkError"), PurchaseReply(result: .error, message: "networkError")),
        ]
        for (outcome, expected) in cases {
            client.outcome = outcome
            let reply = await store.purchase(request("premium.monthly"))
            XCTAssertEqual(reply, expected)
        }
    }

    func testAPurchaseWaitingForApprovalIsPendingWithoutAToken() async {
        client.outcome = .pending
        let reply = await store.purchase(request("premium.monthly"))
        XCTAssertEqual(reply, PurchaseReply(result: .pending, productId: "premium.monthly"))
    }

    func testAProductAlreadySubscribedIsAlreadyOwnedWithoutTheSheet() async {
        client.entitlements = [StoreTransaction(productId: "premium.monthly", jws: "signed")]
        let reply = await store.purchase(request("premium.monthly"))
        XCTAssertEqual(reply, PurchaseReply(result: .alreadyOwned))
        XCTAssertTrue(client.purchases.isEmpty)
    }

    func testAPlanChangeGoesToTheSheetAndRepliesWithTheNewTransaction() async {
        client.entitlements = [StoreTransaction(productId: "premium.monthly", jws: "old")]
        client.outcome = .purchased(StoreTransaction(productId: "premium.yearly", jws: "new"))
        var change = request("premium.yearly")
        change.oldPurchaseToken = "old"
        change.replacementMode = .CHARGE_PRORATED_PRICE
        let reply = await store.purchase(change)
        XCTAssertEqual(reply, PurchaseReply(result: .purchased, productId: "premium.yearly", purchaseToken: "new"))
        XCTAssertEqual(client.purchases.map(\.productId), ["premium.yearly"])
    }

    func testASignedPromotionalOfferIsDecodedAndPassedToStoreKit() async {
        let nonce = "6f1c2a8e-3b7d-4e59-9a0c-2d4f8b1e7c36"
        let json = #"{"productId":"premium.monthly","obfuscatedAccountId":"\#(accountId)","offerId":"launch40","promotionalOffer":{"offerId":"launch40","keyId":"KEY1","nonce":"\#(nonce)","signature":"c2ln","timestamp":1700000000000}}"#
        client.outcome = .canceled
        _ = await store.answer(event: "purchase", jsonData: json)
        XCTAssertEqual(client.offers, [StoreSignedOffer(offerId: "launch40", keyId: "KEY1", nonce: UUID(uuidString: nonce)!, signature: Data("sig".utf8), timestamp: 1_700_000_000_000)])
    }

    func testAnOfferIdWithoutASignedOfferIsIgnored() async {
        let json = #"{"productId":"premium.monthly","obfuscatedAccountId":"\#(accountId)","offerId":"launch40"}"#
        _ = await store.answer(event: "purchase", jsonData: json)
        XCTAssertEqual(client.offers.count, 1)
        XCTAssertNil(client.offers[0])
    }

    func testABadSignedOfferIsRefusedBeforeTheSheet() async {
        for (nonce, signature) in [("nope", "c2ln"), ("6f1c2a8e-3b7d-4e59-9a0c-2d4f8b1e7c36", "***")] {
            let offer = PromotionalOffer(offerId: "launch40", keyId: "KEY1", nonce: nonce, signature: signature, timestamp: 1)
            var bad = request("premium.monthly")
            bad.promotionalOffer = offer
            let reply = await store.purchase(bad)
            XCTAssertEqual(reply.result, .error)
        }
        XCTAssertTrue(client.purchases.isEmpty)
    }

    func testMalformedRequestsAreRefusedBeforeTheSheet() async {
        var tokenOnly = request("premium.yearly")
        tokenOnly.oldPurchaseToken = "old"
        var modeOnly = request("premium.yearly")
        modeOnly.replacementMode = .DEFERRED
        var basePlan = request("premium")
        basePlan.basePlanId = "monthly"
        let notUUID = PurchaseRequest(productId: "premium.monthly", obfuscatedAccountId: "not-a-uuid")

        for bad in [tokenOnly, modeOnly, basePlan, notUUID] {
            let reply = await store.purchase(bad)
            XCTAssertEqual(reply.result, .error)
            XCTAssertNotNil(reply.message)
        }
        XCTAssertTrue(client.purchases.isEmpty)
    }

    func testPurchaseIsUnavailableWhenTheAccountCannotPay() async {
        client.canMakePayments = false
        let reply = await store.purchase(request("premium.monthly"))
        XCTAssertEqual(reply.result, .unavailable)
        XCTAssertTrue(client.purchases.isEmpty)
    }

    func testAMalformedPurchaseMessageGetsAnErrorReply() async {
        let reply = await store.answer(event: "purchase", jsonData: #"{"productId":"premium.monthly"}"#)
        let json = try? JSONSerialization.jsonObject(with: Data((reply ?? "").utf8)) as? NSDictionary
        XCTAssertEqual(json, ["result": "error", "message": "Malformed purchase request"])
        XCTAssertTrue(client.purchases.isEmpty)
    }

    // MARK: restore

    func testRestoreReturnsEverySubscriptionEntitlement() async {
        client.entitlements = [StoreTransaction(productId: "premium.monthly", jws: "a"), StoreTransaction(productId: "family", jws: "b")]
        let reply = await store.restore()
        XCTAssertEqual(reply, RestoreReply(result: .ok, purchases: [
            OwnedPurchase(productId: "premium.monthly", purchaseToken: "a"), OwnedPurchase(productId: "family", purchaseToken: "b"),
        ]))
    }

    // MARK: redeemCode

    func testRedeemCodeRepliesWithTheGrantedSubscription() async {
        client.redeemOutcome = .redeemed(StoreTransaction(productId: "premium.monthly", jws: "jws"))
        let reply = await store.redeemCode()
        XCTAssertEqual(reply, RedeemReply(result: .redeemed, productId: "premium.monthly", purchaseToken: "jws"))
    }

    func testRedeemCodeOtherOutcomes() async {
        let cases: [(StoreRedeemOutcome, RedeemReply)] = [
            (.dismissed, RedeemReply(result: .dismissed)),
            (.unavailable("x"), RedeemReply(result: .unavailable, message: "x")),
            (.failed("y"), RedeemReply(result: .error, message: "y")),
        ]
        for (outcome, expected) in cases {
            client.redeemOutcome = outcome
            let reply = await store.redeemCode()
            XCTAssertEqual(reply, expected)
        }
        client.canMakePayments = false
        let reply = await store.redeemCode()
        XCTAssertEqual(reply.result, .unavailable)
        XCTAssertEqual(client.redeemCalls, 3)
    }

    func testRedeemCodeFromAnUntrustedPageIsRefused() async {
        store.allowedHosts = ["example.com"]
        let reply = await store.answer(event: "redeemCode", jsonData: #"{"metadata":{"url":"https://evil.test/"}}"#)
        XCTAssertTrue(reply?.contains(#""result":"error""#) ?? false)
        XCTAssertEqual(client.redeemCalls, 0)
    }

    // MARK: externalOffer

    func testExternalOfferIsAlwaysUnavailableOnTheAppStore() async {
        let unavailable: NSDictionary = ["result": "unavailable", "message": "The App Store has no external offers program"]
        for jsonData in [#"{"action":"availability"}"#, #"{"action":"token"}"#, #"{"action":"launch","url":"https://example.com/checkout"}"#, "not json"] {
            let reply = await store.answer(event: "externalOffer", jsonData: jsonData)
            let json = try? JSONSerialization.jsonObject(with: Data((reply ?? "").utf8)) as? NSDictionary
            XCTAssertEqual(json, unavailable, jsonData)
        }

        store.allowedHosts = ["example.com"]
        let refused = await store.answer(event: "externalOffer", jsonData: #"{"action":"availability","metadata":{"url":"https://evil.test/"}}"#)
        XCTAssertTrue(refused?.contains(#""result":"error""#) ?? false)
    }

    private func request(_ productId: String) -> PurchaseRequest {
        PurchaseRequest(productId: productId, obfuscatedAccountId: accountId)
    }
}
