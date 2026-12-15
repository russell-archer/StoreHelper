#if os(iOS) && targetEnvironment(simulator)
import StoreKit
import StoreKitTest
import StoreHelper
import XCTest

private actor StoreKitLedger {
    enum Failure: Error { case rejected }
    private var rejectWrites = false
    private var records: [UInt64: Transaction] = [:]

    func setRejectWrites(_ value: Bool) { rejectWrites = value }

    func commit(_ transaction: Transaction) throws {
        if rejectWrites { throw Failure.rejected }
        if records[transaction.id]?.revocationDate != nil && transaction.revocationDate == nil { return }
        records[transaction.id] = transaction
    }

    func contains(_ id: UInt64, revoked: Bool = false) -> Bool {
        guard let record = records[id] else { return false }
        return (record.revocationDate != nil) == revoked
    }
}

final class StoreKitIntegrationTests: XCTestCase {
    private let lifetimeID = "com.rarcher.nonconsumable.flowers.large"
    private let subscriptionID = "com.rarcher.subscription.vip.gold"

    @MainActor private func makeSession() throws -> SKTestSession {
        let session = try SKTestSession(configurationFileNamed: "SampleProducts")
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
        return session
    }

    @MainActor private func unfinishedIDs() async -> Set<UInt64> {
        var ids: Set<UInt64> = []
        for await result in Transaction.unfinished {
            if case .verified(let transaction) = result { ids.insert(transaction.id) }
        }
        return ids
    }

    @MainActor private func eventually(
        _ condition: () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !(await condition()) {
            if Date() >= deadline { throw IntegrationError.timeout }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private enum IntegrationError: Error { case timeout }

    @MainActor func testLocalSubscriptionAndExplicitSync() async throws {
        let session = try makeSession()
        defer { session.clearTransactions(); session.resetToDefaultState() }
        let ledger = StoreKitLedger()
        var renewalDisabledFor: UInt64?
        let helper = StoreKitTransactionProcessor(commit: { try await ledger.commit($0) }, onEvent: { event in
            guard case .subscriptionStatusChanged(let status) = event,
                  case .verified(let renewal) = status.renewalInfo,
                  case .verified(let transaction) = status.transaction,
                  transaction.productID == "com.rarcher.subscription.vip.gold" else { return }
            if !renewal.willAutoRenew { renewalDisabledFor = transaction.id }
        })
        await helper.startAsync()
        do {
            let products = try await helper.loadProducts(for: [subscriptionID])
            let product = try XCTUnwrap(products.first)
            XCTAssertEqual(product.type, .autoRenewable)
            let purchase = try await helper.purchase(product)
            XCTAssertEqual(purchase.purchaseState, .purchased)
            let transaction = try XCTUnwrap(purchase.transaction)
            let committed = await ledger.contains(transaction.id)
            let unf = await unfinishedIDs()
            XCTAssertTrue(committed)
            XCTAssertFalse(unf.contains(transaction.id))
            try await helper.restorePurchases()
            let entitlements = await helper.currentEntitlementResults()
            XCTAssertTrue(entitlements.contains { if case .verified(let current) = $0 { return current.id == transaction.id }; return false })
            let group = try XCTUnwrap(transaction.subscriptionGroupID)
            let statuses = try await helper.subscriptionStatuses(for: group)
            XCTAssertTrue(statuses.contains { status in
                guard case .verified(let current) = status.transaction, case .verified = status.renewalInfo else { return false }
                return current.id == transaction.id
            })
            try session.disableAutoRenewForTransaction(identifier: UInt(transaction.id))
            try await eventually { renewalDisabledFor == transaction.id }
        } catch {
            await helper.stop()
            throw error
        }
        await helper.stop()
    }

    @MainActor func testLocalLifetimeCommitFailureUnfinishedReplayAndRefund() async throws {
        let session = try makeSession()
        defer { session.clearTransactions(); session.resetToDefaultState() }
        let ledger = StoreKitLedger()
        await ledger.setRejectWrites(true)
        var failedRefund: UInt64?
        var recoveredRefund: UInt64?
        let helper = StoreKitTransactionProcessor(commit: { try await ledger.commit($0) }, onEvent: { event in
            switch event {
            case .deliveryFailed(let failure) where failure.transaction.revocationDate != nil:
                failedRefund = failure.transaction.id
            case .delivered(_, let transaction) where transaction.revocationDate != nil:
                recoveredRefund = transaction.id
            default:
                break
            }
        })
        await helper.startAsync()
        do {
            let products = try await helper.loadProducts(for: [lifetimeID])
            let product = try XCTUnwrap(products.first)
            XCTAssertEqual(product.type, .nonConsumable)
            let failedID: UInt64
            do {
                _ = try await helper.purchase(product)
                XCTFail("Expected host failure")
                await helper.stop()
                return
            } catch StoreKitTransactionProcessor.PurchaseError.delivery(let failure) {
                XCTAssertEqual(failure.source, .purchase)
                XCTAssertEqual(failure.transaction.productID, lifetimeID)
                XCTAssertTrue(failure.underlyingError is StoreKitLedger.Failure)
                failedID = failure.transaction.id
            }
            try await eventually { await self.unfinishedIDs().contains(failedID) }
            let committedBeforeReplay = await ledger.contains(failedID)
            XCTAssertFalse(committedBeforeReplay)
            await ledger.setRejectWrites(false)
            await helper.retryUnfinishedTransactions()
            let unfinishedAfterReplay = await unfinishedIDs()
            let committed = await ledger.contains(failedID)
            XCTAssertFalse(unfinishedAfterReplay.contains(failedID))
            XCTAssertTrue(committed)

            await ledger.setRejectWrites(true)
            try session.refundTransaction(identifier: UInt(failedID))
            try await eventually { failedRefund == failedID }
            let retained = await ledger.contains(failedID)
            XCTAssertTrue(retained)
            await ledger.setRejectWrites(false)
            await helper.retryUnfinishedTransactions()
            XCTAssertEqual(recoveredRefund, failedID)
            let revoked = await ledger.contains(failedID, revoked: true)
            XCTAssertTrue(revoked)
            let current = await helper.currentEntitlementResults()
            XCTAssertFalse(current.contains {
                guard case .verified(let transaction) = $0 else { return false }
                return transaction.productID == lifetimeID && transaction.revocationDate == nil
            })
        } catch {
            await helper.stop()
            throw error
        }
        await helper.stop()
    }
}
#endif
