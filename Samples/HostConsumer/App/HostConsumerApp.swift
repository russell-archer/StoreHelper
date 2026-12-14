import StoreHelper
import StoreKit
import SwiftUI

protocol TransactionStore: Sendable {
    func commit(_ transaction: StoreKit.Transaction) async throws
}

/// A small durable store for the sample's positive and revoked transaction records.
actor FileTransactionStore: TransactionStore {
    private struct Record: Codable {
        let productID: String
        let purchaseDate: Date
        let expirationDate: Date?
        let revocationDate: Date?
        let isUpgraded: Bool
    }

    private let receipts: URL

    init(receipts: URL) { self.receipts = receipts }

    func commit(_ transaction: StoreKit.Transaction) throws {
        var records: [UInt64: Record] = [:]
        if FileManager.default.fileExists(atPath: receipts.path) {
            records = try JSONDecoder().decode([UInt64: Record].self, from: Data(contentsOf: receipts))
        }
        if records[transaction.id]?.revocationDate != nil && transaction.revocationDate == nil { return }
        records[transaction.id] = Record(
            productID: transaction.productID, purchaseDate: transaction.purchaseDate,
            expirationDate: transaction.expirationDate, revocationDate: transaction.revocationDate,
            isUpgraded: transaction.isUpgraded
        )
        try FileManager.default.createDirectory(at: receipts.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(records).write(to: receipts, options: .atomic)
    }
}

@MainActor
final class HostModel: ObservableObject {
    @Published private(set) var products: [Product] = []
    @Published private(set) var message = ""
    @Published private(set) var paymentInProgress = false

    private var store: StoreKitTransactionProcessor?
    private let productIDs = ["com.rarcher.nonconsumable.flowers.large", "com.rarcher.subscription.vip.gold"]

    init(storage: any TransactionStore) {
        store = StoreKitTransactionProcessor(commit: { try await storage.commit($0) }, onEvent: { [weak self] event in
            switch event {
            case .deliveryFailed:
                self?.message = "The purchase could not be saved. Try Replay Unfinished."
            case .verificationFailed:
                self?.message = "StoreKit could not verify a transaction."
            case .delivered, .subscriptionStatusChanged:
                Task { await self?.refreshEntitlements() }
            case .received:
                break
            }
        })
    }

    func start() async {
        guard let store else { return }
        store.start()
        await refreshEntitlements()
        do { products = try await store.loadProducts(for: productIDs) }
        catch { message = error.localizedDescription }
    }

    func buy(_ product: Product) async {
        guard let store, !paymentInProgress else { return }
        paymentInProgress = true
        defer { paymentInProgress = false }
        do {
            let result = try await store.purchase(product)
            message = result.purchaseState.shortDescription()
        } catch StoreKitTransactionProcessor.PurchaseError.delivery {
            message = "The purchase could not be saved. Try Replay Unfinished."
        } catch {
            message = error.localizedDescription
        }
    }

    func replay() async { await store?.retryUnfinishedTransactions() }

    func restore() async {
        guard let store else { return }
        do {
            try await store.restorePurchases()
            await refreshEntitlements()
        } catch { message = error.localizedDescription }
    }

    private func refreshEntitlements() async {
        guard let store else { return }
        let results = await store.currentEntitlementResults()
        let transactions = results.compactMap { result -> StoreKit.Transaction? in
            guard case .verified(let transaction) = result else { return nil }
            return transaction
        }
        let groups = Set(transactions.compactMap(\.subscriptionGroupID))
        for group in groups {
            do {
                let statuses = try await store.subscriptionStatuses(for: group)
                for status in statuses {
                    guard case .verified = status.transaction, case .verified = status.renewalInfo else {
                        message = "A subscription status could not be verified."
                        return
                    }
                }
            } catch { message = error.localizedDescription }
        }
    }
}

@main
struct HostConsumerApp: App {
    @StateObject private var model = HostModel(storage: FileTransactionStore(
        receipts: URL.applicationSupportDirectory.appending(path: "StoreHelperHost/transactions.json")
    ))

    var body: some Scene {
        WindowGroup {
            List {
                ForEach(model.products) { product in
                    Button("\(product.displayName) · \(product.displayPrice)") { Task { await model.buy(product) } }
                        .disabled(model.paymentInProgress)
                }
                Button("Replay Unfinished") { Task { await model.replay() } }
                Button("Restore Purchases") { Task { await model.restore() } }
                if !model.message.isEmpty { Text(model.message) }
            }
            // Hosted StoreKit tests own the only live transaction processor in their process.
            .task {
                if ProcessInfo.processInfo.environment["STOREHELPER_HOSTED_TEST"] != "1" { await model.start() }
            }
        }
    }
}
