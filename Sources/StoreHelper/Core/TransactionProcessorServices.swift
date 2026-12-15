import StoreKit

struct TransactionProcessorServices {
    typealias TransactionReceiver = @MainActor (IncomingTransaction) async -> Void
    typealias Transactions = @MainActor (TransactionReceiver) async -> Void
    typealias SubscriptionReceiver = @MainActor (Product.SubscriptionInfo.Status) -> Void

    var updates: Transactions = { receive in
        for await result in Transaction.updates {
            guard !Task.isCancelled else { return }
            await receive(.init(result))
        }
    }
    var unfinished: Transactions = { receive in
        for await result in Transaction.unfinished {
            guard !Task.isCancelled else { return }
            await receive(.init(result))
        }
    }
    var history: Transactions = { receive in
        for await result in Transaction.all {
            guard !Task.isCancelled else { return }
            await receive(.init(result))
        }
    }
    var subscriptionUpdates: @MainActor (SubscriptionReceiver) async -> Void = { receive in
        for await status in Product.SubscriptionInfo.Status.updates {
            guard !Task.isCancelled else { return }
            receive(status)
        }
    }
    var entitlements: @MainActor () async -> [VerificationResult<Transaction>] = {
        var transactions: [VerificationResult<Transaction>] = []
        for await result in Transaction.currentEntitlements { transactions.append(result) }
        return transactions
    }
    var statuses: @MainActor (String) async throws -> [Product.SubscriptionInfo.Status] = {
        try await Product.SubscriptionInfo.status(for: $0)
    }
    var products: @MainActor ([ProductId]) async throws -> [Product] = { try await Product.products(for: $0) }
    var sync: @MainActor () async throws -> Void = { try await AppStore.sync() }
    var canMakePayments: @MainActor () -> Bool = { AppStore.canMakePayments }
}
