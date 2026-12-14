import StoreKit
#if os(visionOS)
import UIKit
#endif

/// Coordinates StoreKit 2 transaction delivery for an app with its own entitlement store.
///
/// Retain one processor for the lifetime of the app. Use it as the sole transaction
/// consumer, without starting a separate StoreHelper, StoreKit 1, or StoreKit 2 consumer.
/// The processor serializes commits and finishes each verified transaction after its
/// commit succeeds. StoreKit can redeliver transactions, so commits must be idempotent
/// and must account for changes such as revocation under the same transaction ID.
@MainActor
public final class StoreKitTransactionProcessor {
    private let services: TransactionProcessorServices
    private let commit: @Sendable (VerifiedTransactionDelivery) async throws -> Void
    private let onEvent: @MainActor @Sendable (Event) -> Void
    private let deliveryQueue = TransactionDeliveryQueue()
    private var updates: Task<Void, Never>?
    private var subscriptionUpdates: Task<Void, Never>?
    private var replay: Task<Void, Never>?
    private var stopping: Task<Void, Never>?
    private var isPaying = false

    /// Whether the processor has started its transaction listener.
    public var hasStarted: Bool { updates != nil }

    /// Creates an idle processor. Return from `commit` after saving the transaction's
    /// effect. Throw to skip finish. Use `onEvent` for diagnostics and refreshes.
    public convenience init(
        commit: @escaping @Sendable (Transaction) async throws -> Void,
        onEvent: @escaping @MainActor @Sendable (Event) -> Void = { _ in }
    ) {
        self.init(services: .init(), commit: { event in
            guard let transaction = event.transaction else {
                preconditionFailure("The StoreKit adapter must supply a verified transaction")
            }
            try await commit(transaction)
        }, onEvent: onEvent)
    }

    init(
        services: TransactionProcessorServices,
        commit: @escaping @Sendable (VerifiedTransactionDelivery) async throws -> Void,
        onEvent: @escaping @MainActor @Sendable (Event) -> Void = { _ in }
    ) {
        self.services = services
        self.commit = commit
        self.onEvent = onEvent
    }

    deinit {
        updates?.cancel()
        subscriptionUpdates?.cancel()
        replay?.cancel()
    }

    /// Installs the listeners and starts one unfinished transaction scan.
    /// Repeated calls share the active listeners. Call again after an in-progress stop returns.
    public func start() {
        guard !hasStarted, stopping == nil else { return }
        let listen = services.updates
        updates = Task { [weak self] in
            await listen { [weak self] event in
                guard !Task.isCancelled else { return }
                _ = await self?.deliver(event, from: .updates)
            }
        }
        let listenToStatus = services.subscriptionUpdates
        subscriptionUpdates = Task { [weak self] in
            await listenToStatus { [weak self] status in
                guard !Task.isCancelled else { return }
                self?.onEvent(.subscriptionStatusChanged(status))
            }
        }
        beginReplay()
    }

    /// Starts the processor and waits for the current unfinished transaction scan, if any.
    /// Individual failures are reported through the event handler.
    public func startAsync() async {
        await stopping?.value
        start()
        await replay?.value
    }

    /// Cancels listeners and replay. Waits for their already-admitted deliveries.
    /// A purchase already in flight may still return and deliver its transaction.
    public func stop() async {
        if let stopping {
            await stopping.value
            return
        }
        let tasks = [updates, subscriptionUpdates, replay].compactMap { $0 }
        tasks.forEach { $0.cancel() }
        let task = Task { [weak self] in
            for task in tasks { await task.value }
            self?.stopping = nil
        }
        stopping = task
        updates = nil
        subscriptionUpdates = nil
        await task.value
    }

    /// Scans unfinished transactions, then checks verified history for previous failures
    /// missing from the queue. Concurrent callers share one scan. Failures go to `onEvent`.
    public func retryUnfinishedTransactions() async {
        await stopping?.value
        beginReplay()
        await replay?.value
    }

    /// Requests products from StoreKit. Propagates lookup errors and can return an empty catalog.
    public func loadProducts(for productIDs: [ProductId]) async throws -> [Product] {
        try await services.products(productIDs)
    }

    /// Collects StoreKit's current entitlement results, including unverified results.
    public func currentEntitlementResults() async -> [VerificationResult<Transaction>] {
        await services.entitlements()
    }

    /// Queries a subscription group, preserving verification results for its transactions and renewal information.
    public func subscriptionStatuses(for groupID: String) async throws -> [Product.SubscriptionInfo.Status] {
        try await services.statuses(groupID)
    }

    /// Explicitly synchronizes with the App Store. Call this in response to a user action.
    /// Propagates StoreKit errors, including cancellation.
    public func restorePurchases() async throws {
        try await services.sync()
    }

    /// Purchases a StoreKit product after the processor has started. A purchased result
    /// represents a verified transaction whose commit and finish have completed.
    public func purchase(
        _ product: Product, options: Set<Product.PurchaseOption> = []
    ) async throws -> (transaction: Transaction?, purchaseState: PurchaseState) {
        try await purchase {
            #if os(visionOS)
            guard let scene = UIApplication.shared.connectedScenes.first(where: {
                $0.activationState == .foregroundActive
            }) else { throw StoreException.noAvailableScene }
            return .init(try await product.purchase(confirmIn: scene, options: options))
            #else
            return .init(try await product.purchase(options: options))
            #endif
        }
    }

    func purchase(
        _ pay: @MainActor () async throws -> ProcessorPaymentResult
    ) async throws -> (transaction: Transaction?, purchaseState: PurchaseState) {
        guard hasStarted else { return (nil, .notStarted) }
        guard services.canMakePayments() else { return (nil, .userCannotMakePayments) }
        guard !isPaying else { throw PurchaseError.purchaseInProgress }
        isPaying = true
        defer { isPaying = false }

        let payment: ProcessorPaymentResult
        do {
            payment = try await pay()
        } catch {
            throw PurchaseError.payment(error)
        }
        switch payment {
        case .success(let transaction):
            return (try await deliver(transaction, from: .purchase).get(), .purchased)
        case .pending: return (nil, .pending)
        case .cancelled: return (nil, .cancelled)
        case .unknown: return (nil, .unknown)
        }
    }

    private func beginReplay() {
        guard replay == nil else { return }
        let unfinished = services.unfinished
        let history = services.history
        var pending = deliveryQueue.failed
        replay = Task { [weak self] in
            defer { self?.replay = nil }
            await unfinished { [weak self] event in
                guard !Task.isCancelled else { return }
                if case .verified(let delivery) = event { pending.remove(delivery.reference) }
                _ = await self?.deliver(event, from: .unfinished)
            }

            // Refunds can update a purchase that StoreKit already considers finished.
            guard !Task.isCancelled, !pending.isEmpty else { return }
            await history { [weak self] event in
                guard !Task.isCancelled, case .verified(let delivery) = event,
                      pending.remove(delivery.reference) != nil,
                      self?.deliveryQueue.failed.contains(delivery.reference) == true else { return }
                _ = await self?.deliver(event, from: .history)
            }
        }
    }

    private func deliver(
        _ incoming: IncomingTransaction, from source: Source
    ) async -> Result<Transaction?, PurchaseError> {
        switch incoming {
        case .unverified(let error):
            onEvent(.verificationFailed(source, error))
            return .failure(.verification(error))
        case .verified(let event):
            let reference = event.reference
            let work = deliveryQueue.enqueue(reference) { [commit] in
                do {
                    try await commit(event)
                    await event.finish()
                    return .success(())
                } catch {
                    return .failure(error)
                }
            }
            onEvent(.received(source, reference))
            switch await work.value {
            case .success:
                onEvent(.delivered(source, reference))
                return .success(event.transaction)
            case .failure(let error):
                let failure = DeliveryFailure(source: source, transaction: reference, underlyingError: error)
                onEvent(.deliveryFailed(failure))
                return .failure(.delivery(failure))
            }
        }
    }
}
