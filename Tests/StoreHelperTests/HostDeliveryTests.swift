import StoreKit
import XCTest
@testable import StoreHelper

private enum TestError: Error, Equatable { case storage, offline }

private actor Ledger {
    private var failures: Set<StoreKitTransactionProcessor.TransactionReference> = []
    private var receipts: Set<StoreKitTransactionProcessor.TransactionReference> = []
    private var effects = 0

    func reject(_ reference: StoreKitTransactionProcessor.TransactionReference) { failures.insert(reference) }

    func commit(_ event: VerifiedTransactionDelivery) throws {
        if failures.remove(event.reference) != nil { throw TestError.storage }
        if receipts.insert(event.reference).inserted { effects += 1 }
    }

    func effectCount() -> Int { effects }
}

@MainActor
private final class Trace {
    var events: [StoreKitTransactionProcessor.Event] = []
    var steps: [String] = []
    var paths: [StoreKitTransactionProcessor.Source] {
        events.compactMap { if case .delivered(let source, _) = $0 { return source }; return nil }
    }
    var deliveredIDs: [UInt64] {
        events.compactMap { if case .delivered(_, let transaction) = $0 { return transaction.id }; return nil }
    }
    var failures: [StoreKitTransactionProcessor.DeliveryFailure] {
        events.compactMap { if case .deliveryFailed(let failure) = $0 { return failure }; return nil }
    }

    func receive(_ event: StoreKitTransactionProcessor.Event) {
        events.append(event)
        switch event {
        case .received: steps.append("verified")
        case .delivered: steps.append("success")
        default: break
        }
    }
}

@MainActor
private final class StoreFixture {
    private var updates: AsyncStream<IncomingTransaction>!
    private(set) var send: AsyncStream<IncomingTransaction>.Continuation!
    var replayEvents: [IncomingTransaction] = []
    var historyEvents: [IncomingTransaction] = []
    var historyReads = 0
    var listens = 0
    var exits = 0
    var reads = 0
    var canMakePayments = true
    var syncs = 0
    var queries = 0
    var statusGroups: [String] = []
    var catalogError: Error?
    var syncError: Error?
    var beforeReplay: (() async -> Void)?

    init() { resetUpdates() }

    private func resetUpdates() {
        updates = AsyncStream { self.send = $0 }
    }

    func services() -> TransactionProcessorServices {
        var services = TransactionProcessorServices()
        services.updates = { receive in
            self.listens += 1
            defer {
                self.exits += 1
                self.resetUpdates()
            }
            for await event in self.updates {
                guard !Task.isCancelled else { return }
                await receive(event)
            }
        }
        services.unfinished = { receive in
            self.reads += 1
            await self.beforeReplay?()
            for event in self.replayEvents {
                guard !Task.isCancelled else { return }
                await receive(event)
            }
        }
        services.subscriptionUpdates = { _ in }
        services.history = { receive in
            self.historyReads += 1
            for event in self.historyEvents { await receive(event) }
        }
        services.entitlements = { self.queries += 1; return [] }
        services.statuses = { self.statusGroups.append($0); throw TestError.offline }
        services.products = { _ in
            if let error = self.catalogError { throw error }
            return []
        }
        services.sync = {
            self.syncs += 1
            if let error = self.syncError { throw error }
        }
        services.canMakePayments = { self.canMakePayments }
        return services
    }
}

@MainActor
private final class Gate {
    private var continuation: AsyncStream<Void>.Continuation!
    private var signal: AsyncStream<Void>!

    init() { signal = AsyncStream { continuation = $0 } }
    func wait() async { for await _ in signal { return } }
    func open() { continuation.finish() }
}

final class HostDeliveryTests: XCTestCase {
    @MainActor private func event(
        _ id: UInt64 = 1, _ product: ProductId = "lifetime",
        expiration: Date? = nil, revocation: Date? = nil, upgraded: Bool = false,
        finish: @escaping @Sendable () async -> Void = {}
    ) -> VerifiedTransactionDelivery {
        .init(transaction: nil, reference: .init(
            id: id, productID: product, expirationDate: expiration, revocationDate: revocation,
            revocationReason: nil, isUpgraded: upgraded
        ), finish: finish)
    }

    @MainActor private func waitUntil(
        _ predicate: () async -> Bool, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(3)
        while !(await predicate()) {
            if Date() >= deadline {
                XCTFail("Timed out waiting for observable condition", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @MainActor func testPurchaseUpdatesAndStartupReplayWaitForCommit() async throws {
        for source in [StoreKitTransactionProcessor.Source.purchase, .updates, .unfinished] {
            let fixture = StoreFixture()
            let gate = Gate()
            let trace = Trace()
            let verified = event { await MainActor.run { trace.steps.append("finish") } }
            let helper = StoreKitTransactionProcessor(services: fixture.services(), commit: { _ in
                await MainActor.run { trace.steps.append("commit started") }
                await gate.wait()
                await MainActor.run { trace.steps.append("commit succeeded") }
            }, onEvent: { trace.receive($0) })

            if source == .unfinished { fixture.replayEvents = [.verified(verified)] }
            helper.start()
            var purchase: Task<Void, Error>?
            if source == .purchase {
                purchase = Task {
                    let result = try await helper.purchase { .success(.verified(verified)) }
                    XCTAssertEqual(result.purchaseState, .purchased)
                }
            }
            if source == .updates { fixture.send.yield(.verified(verified)) }
            await waitUntil { trace.steps.contains("commit started") }
            XCTAssertEqual(trace.steps, ["verified", "commit started"])
            gate.open()
            try await purchase?.value
            await waitUntil { trace.paths == [source] }
            XCTAssertEqual(trace.steps, ["verified", "commit started", "commit succeeded", "finish", "success"])
            await helper.stop()
        }
    }

    @MainActor func testFailuresFromEachEntryPointRemainUnfinishedAndReplay() async throws {
        for source in [StoreKitTransactionProcessor.Source.purchase, .updates, .unfinished] {
            let fixture = StoreFixture()
            let ledger = Ledger()
            let trace = Trace()
            let original = event(1)
            let refund = event(1, revocation: Date()) { await MainActor.run { trace.steps.append("refund finish") } }
            let next = event(2, "next")
            await ledger.reject(refund.reference)
            fixture.replayEvents = [.verified(original)]
            let helper = StoreKitTransactionProcessor(services: fixture.services(), commit: {
                try await ledger.commit($0)
            }, onEvent: { trace.receive($0) })
            await helper.startAsync()
            fixture.replayEvents = [.verified(refund), .verified(next)]
            switch source {
            case .purchase:
                do {
                    _ = try await helper.purchase { .success(.verified(refund)) }
                    XCTFail("Expected host failure")
                } catch StoreKitTransactionProcessor.PurchaseError.delivery(let failure) {
                    XCTAssertEqual(failure.transaction, refund.reference)
                    XCTAssertEqual(failure.underlyingError as? TestError, .storage)
                }
                fixture.send.yield(.verified(next))
            case .updates:
                fixture.send.yield(.verified(refund))
                fixture.send.yield(.verified(next))
            case .unfinished:
                await helper.stop()
                await helper.startAsync()
            case .history:
                XCTFail("History is only consulted after a failed delivery")
            }
            await waitUntil { trace.failures.count == 1 && trace.deliveredIDs.contains(next.reference.id) }
            XCTAssertEqual(trace.failures.first?.source, source)
            let effectsBeforeRetry = await ledger.effectCount()
            XCTAssertEqual(effectsBeforeRetry, 2)
            XCTAssertFalse(trace.steps.contains("refund finish"))
            await helper.retryUnfinishedTransactions()
            XCTAssertEqual(trace.steps.filter { $0 == "refund finish" }.count, 1)
            let effects = await ledger.effectCount()
            XCTAssertEqual(effects, 3)
            XCTAssertEqual(fixture.historyReads, 0)
            await helper.stop()
        }
    }

    @MainActor func testFailedUpdateRetriesOnlyItsVerifiedRevisionFromHistory() async {
        let fixture = StoreFixture()
        let ledger = Ledger()
        let trace = Trace()
        let refund = event(1, revocation: Date()) { await MainActor.run { trace.steps.append("refund finish") } }
        await ledger.reject(refund.reference)
        let helper = StoreKitTransactionProcessor(services: fixture.services(), commit: {
            try await ledger.commit($0)
        }, onEvent: { trace.receive($0) })
        await helper.startAsync()
        fixture.send.yield(.verified(refund))
        await waitUntil { trace.failures.count == 1 }

        fixture.historyEvents = [.unverified(.invalidSignature), .verified(event(1)), .verified(event(2))]
        await helper.retryUnfinishedTransactions()
        XCTAssertTrue(trace.paths.isEmpty)
        fixture.historyEvents.append(.verified(refund))
        await ledger.reject(refund.reference)
        await helper.retryUnfinishedTransactions()
        XCTAssertEqual(trace.failures.last?.source, .history)
        XCTAssertFalse(trace.steps.contains("refund finish"))
        await helper.retryUnfinishedTransactions()
        await helper.retryUnfinishedTransactions()
        XCTAssertEqual(trace.paths, [.history])
        XCTAssertEqual(fixture.historyReads, 3)
        XCTAssertEqual(trace.steps.filter { $0 == "refund finish" }.count, 1)
        await helper.stop()
    }

    @MainActor func testDuplicateDeliveryAndRevocationAndLifecycle() async throws {
        let fixture = StoreFixture()
        let gate = Gate()
        let ledger = Ledger()
        let trace = Trace()
        let verified = event { await MainActor.run { trace.steps.append("finish") } }
        fixture.replayEvents = [.verified(verified)]
        fixture.catalogError = TestError.offline
        let helper = StoreKitTransactionProcessor(services: fixture.services(), commit: { event in
            if event.reference.revocationDate == nil { await gate.wait() }
            try await ledger.commit(event)
        }, onEvent: { trace.receive($0) })
        helper.start()
        helper.start()
        let start = Task { await helper.startAsync() }
        let retry = Task { await helper.retryUnfinishedTransactions() }
        fixture.send.yield(.verified(verified))
        let purchase = Task {
            let result = try await helper.purchase { .success(.verified(verified)) }
            XCTAssertEqual(result.purchaseState, .purchased)
        }
        await waitUntil { trace.steps.count == 3 }
        XCTAssertEqual(fixture.listens, 1)
        XCTAssertEqual(fixture.reads, 1)
        XCTAssertTrue(helper.hasStarted)
        gate.open()
        await start.value
        await retry.value
        try await purchase.value
        await waitUntil { trace.paths.count == 3 }
        XCTAssertEqual(trace.steps.filter { $0 == "finish" }.count, 1)

        let refund = event(1, revocation: Date())
        fixture.send.yield(.verified(refund))
        await waitUntil { trace.paths.count == 4 }
        let effects = await ledger.effectCount()
        XCTAssertEqual(effects, 2)
        await helper.stop()
        XCTAssertFalse(helper.hasStarted)
        XCTAssertEqual(fixture.exits, 1)
        fixture.replayEvents = []
        await helper.startAsync()
        XCTAssertEqual(fixture.listens, 2)
        XCTAssertEqual(fixture.reads, 2)
        fixture.send.yield(.verified(event(2)))
        await waitUntil { trace.deliveredIDs.last == 2 }
        await helper.stop()
    }

    @MainActor func testStopDrainsAdmittedDeliveryBeforeRestart() async {
        let fixture = StoreFixture()
        let gate = Gate()
        let trace = Trace()
        let helper = StoreKitTransactionProcessor(services: fixture.services(), commit: { _ in
            await gate.wait()
        }, onEvent: { trace.receive($0) })
        await helper.startAsync()
        fixture.send.yield(.verified(event()))
        await waitUntil { trace.steps == ["verified"] }
        let stop = Task {
            await helper.stop()
            trace.steps.append("stopped")
        }
        await waitUntil { !helper.hasStarted }
        XCTAssertEqual(trace.steps, ["verified"])
        let restart = Task { await helper.startAsync() }
        gate.open()
        await stop.value
        await restart.value
        XCTAssertEqual(trace.steps, ["verified", "success", "stopped"])
        XCTAssertTrue(helper.hasStarted)
        XCTAssertEqual(fixture.listens, 2)
        XCTAssertEqual(fixture.exits, 1)
        await helper.stop()
    }

    @MainActor func testPersistedCommitBeforeFinishCanReplayIdempotently() async throws {
        let ledger = Ledger()
        let trace = Trace()
        let transaction = event { await MainActor.run { trace.steps.append("finish") } }
        try await ledger.commit(transaction) // Simulates a previous process exiting after commit.
        let fixture = StoreFixture()
        fixture.replayEvents = [.verified(transaction)]
        let helper = StoreKitTransactionProcessor(services: fixture.services(), commit: {
            try await ledger.commit($0)
        }, onEvent: { trace.receive($0) })
        await helper.startAsync()
        let effects = await ledger.effectCount()
        XCTAssertEqual(effects, 1)
        XCTAssertEqual(trace.steps, ["verified", "finish", "success"])
        await helper.stop()
    }

    @MainActor func testPendingVerificationAndPaymentErrorsDoNotKeepPaymentOccupied() async throws {
        let fixture = StoreFixture()
        let trace = Trace()
        let gate = Gate()
        let ledger = Ledger()
        let helper = StoreKitTransactionProcessor(services: fixture.services(), commit: {
            try await ledger.commit($0)
        }, onEvent: { event in
            trace.receive(event)
            if case .delivered(.updates, _) = event { gate.open() }
        })
        defer { fixture.send.finish(); gate.open() }
        await helper.startAsync()
        let pending = try await helper.purchase { .pending }
        XCTAssertEqual(pending.purchaseState, .pending)
        let original = try await helper.purchase { .cancelled }
        XCTAssertEqual(original.purchaseState, .cancelled)
        let pendingAgain = try await helper.purchase { .pending }
        XCTAssertEqual(pendingAgain.purchaseState, .pending)
        let other = try await helper.purchase { .pending }
        XCTAssertEqual(other.purchaseState, .pending)
        do {
            _ = try await helper.purchase { .success(.unverified(.invalidSignature)) }
            XCTFail("Expected verification error")
        } catch StoreKitTransactionProcessor.PurchaseError.verification(let error) {
            XCTAssertEqual(error, .invalidSignature)
        }
        do {
            _ = try await helper.purchase { throw TestError.offline }
            XCTFail("Expected payment error")
        } catch StoreKitTransactionProcessor.PurchaseError.payment(let error) {
            XCTAssertEqual(error as? TestError, .offline)
        }
        XCTAssertTrue(trace.paths.isEmpty)

        var paymentEntered = false
        let payment = Task {
            let result = try await helper.purchase {
                paymentEntered = true
                await gate.wait()
                return .cancelled
            }
            XCTAssertEqual(result.purchaseState, .cancelled)
        }
        await waitUntil { paymentEntered }
        do {
            _ = try await helper.purchase { .pending }
            XCTFail("Expected purchase contention")
        } catch StoreKitTransactionProcessor.PurchaseError.purchaseInProgress {}
        // A late approval must finish while the unrelated payment API is waiting.
        fixture.send.yield(.verified(event()))
        await waitUntil { trace.paths == [.updates] }
        gate.open()
        try await payment.value
        await helper.stop()
    }

    @MainActor func testUnverifiedRefundExpiredAndUpgradeContinueToFollowingEvent() async {
        let fixture = StoreFixture()
        let ledger = Ledger()
        let trace = Trace()
        let subscription = event(2, "subscription")
        let expired = event(2, "subscription", expiration: .distantPast)
        let upgraded = event(3, "upgraded", upgraded: true)
        let refund = event(1, revocation: Date())
        fixture.replayEvents = [.verified(event()), .verified(subscription)]
        let helper = StoreKitTransactionProcessor(services: fixture.services(), commit: {
            try await ledger.commit($0)
        }, onEvent: { trace.receive($0) })
        await helper.startAsync()
        for incoming: IncomingTransaction in [
            .unverified(.invalidSignature), .verified(refund), .verified(expired), .verified(upgraded),
            .verified(event(4, "following"))
        ] { fixture.send.yield(incoming) }
        await waitUntil { trace.paths.count == 6 }
        XCTAssertTrue(trace.events.contains { if case .verificationFailed(.updates, _) = $0 { return true }; return false })
        let effects = await ledger.effectCount()
        XCTAssertEqual(effects, 6)
        await helper.stop()
    }

    @MainActor func testListenerDoesNotKeepInstanceAlive() async {
        let fixture = StoreFixture()
        var helper: StoreKitTransactionProcessor? = StoreKitTransactionProcessor(services: fixture.services(), commit: { _ in })
        await helper?.startAsync()
        await waitUntil { fixture.listens == 1 }
        weak let weakHelper = helper
        helper = nil
        XCTAssertNil(weakHelper)
        await waitUntil { fixture.exits == 1 }
        fixture.send.finish()
    }

    @MainActor func testDisabledPaymentsAndIdleProcessorDoNotSubmitPayment() async throws {
        let fixture = StoreFixture()
        fixture.canMakePayments = false
        let helper = StoreKitTransactionProcessor(services: fixture.services(), commit: { _ in })
        let idle = try await helper.purchase {
            XCTFail("An idle processor must not present the payment UI")
            return .pending
        }
        XCTAssertEqual(idle.purchaseState, .notStarted)
        await helper.startAsync()
        let restricted = try await helper.purchase {
            XCTFail("A restricted device must not present the payment UI")
            return .pending
        }
        XCTAssertEqual(restricted.purchaseState, .userCannotMakePayments)
        await helper.stop()
    }

    @MainActor func testCatalogAndRestoreErrorsAreIndependentOfEntitlementQueries() async throws {
        let fixture = StoreFixture()
        let helper = StoreKitTransactionProcessor(services: fixture.services(), commit: { _ in })
        await helper.startAsync()
        fixture.catalogError = TestError.offline
        do {
            _ = try await helper.loadProducts(for: ["test"])
            XCTFail("Expected catalog error")
        } catch TestError.offline {}
        XCTAssertTrue(helper.hasStarted)
        let results = await helper.currentEntitlementResults()
        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(fixture.queries, 1)
        do {
            _ = try await helper.subscriptionStatuses(for: "group")
            XCTFail("Expected subscription query error")
        } catch TestError.offline {}
        XCTAssertEqual(fixture.statusGroups, ["group"])
        fixture.catalogError = nil
        let products = try await helper.loadProducts(for: ["test"])
        XCTAssertEqual(products, [])
        await helper.retryUnfinishedTransactions()
        XCTAssertEqual(fixture.syncs, 0)
        try await helper.restorePurchases()
        fixture.syncError = TestError.offline
        do {
            try await helper.restorePurchases()
            XCTFail("Expected original synchronization error")
        } catch TestError.offline {}
        fixture.syncError = CancellationError()
        do {
            try await helper.restorePurchases()
            XCTFail("Expected original cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(fixture.syncs, 3)
        await helper.stop()
    }
}
