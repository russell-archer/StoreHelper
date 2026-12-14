import Foundation
import StoreKit

public extension StoreKitTransactionProcessor {
    /// The entry point that observed a transaction.
    enum Source: Sendable, Equatable {
        case purchase, updates, unfinished
        /// A previously failed delivery recovered from verified transaction history.
        case history
    }

    /// Correlation fields derived from a verified transaction.
    struct TransactionReference: Sendable, Hashable {
        public let id: UInt64
        public let productID: ProductId
        public let expirationDate: Date?
        public let revocationDate: Date?
        public let revocationReason: Transaction.RevocationReason?
        public let isUpgraded: Bool
    }

    /// A failed commit. The processor skips finish, even for updates to previously finished purchases.
    struct DeliveryFailure: Error {
        public let source: Source
        public let transaction: TransactionReference
        public let underlyingError: Error
    }

    /// Failures specific to the transaction processor's purchase path.
    enum PurchaseError: Error {
        case purchaseInProgress
        case payment(Error)
        case verification(VerificationResult<Transaction>.VerificationError)
        case delivery(DeliveryFailure)
    }

    /// Diagnostic and refresh events emitted on the main actor.
    enum Event: Sendable {
        case received(Source, TransactionReference)
        case verificationFailed(Source, VerificationResult<Transaction>.VerificationError)
        case delivered(Source, TransactionReference)
        case deliveryFailed(DeliveryFailure)
        case subscriptionStatusChanged(Product.SubscriptionInfo.Status)
    }
}

// Keeping finish paired with a verified payload lets tests drive the production delivery path
// without constructing StoreKit's opaque Transaction type.
struct VerifiedTransactionDelivery: Sendable {
    let transaction: Transaction?
    let reference: StoreKitTransactionProcessor.TransactionReference
    let finish: @Sendable () async -> Void
}

enum IncomingTransaction: Sendable {
    case verified(VerifiedTransactionDelivery)
    case unverified(VerificationResult<Transaction>.VerificationError)

    init(_ result: VerificationResult<Transaction>) {
        switch result {
        case .verified(let transaction):
            self = .verified(.init(
                transaction: transaction,
                reference: .init(id: transaction.id, productID: transaction.productID,
                                 expirationDate: transaction.expirationDate, revocationDate: transaction.revocationDate,
                                 revocationReason: transaction.revocationReason, isUpgraded: transaction.isUpgraded),
                finish: { await transaction.finish() }
            ))
        case .unverified(_, let error):
            self = .unverified(error)
        }
    }
}

enum ProcessorPaymentResult {
    case success(IncomingTransaction)
    case pending, cancelled, unknown

    init(_ result: Product.PurchaseResult) {
        switch result {
        case .success(let transaction): self = .success(.init(transaction))
        case .pending: self = .pending
        case .userCancelled: self = .cancelled
        @unknown default: self = .unknown
        }
    }
}

@MainActor
final class TransactionDeliveryQueue {
    typealias Work = Task<Result<Void, Error>, Never>

    private var deliveries: [StoreKitTransactionProcessor.TransactionReference: Work] = [:]
    private(set) var failed = Set<StoreKitTransactionProcessor.TransactionReference>()
    private var tail: Work?

    func enqueue(
        _ reference: StoreKitTransactionProcessor.TransactionReference,
        operation: @escaping @MainActor () async -> Result<Void, Error>
    ) -> Work {
        if let existing = deliveries[reference] { return existing }

        failed.remove(reference)
        let predecessor = tail
        let work = Task { [weak self] in
            _ = await predecessor?.value
            let result = await operation()
            if case .failure = result { self?.failed.insert(reference) }
            self?.deliveries[reference] = nil
            if self?.deliveries.isEmpty == true { self?.tail = nil }
            return result
        }
        deliveries[reference] = work
        tail = work
        return work
    }
}
