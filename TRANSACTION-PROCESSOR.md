# Commit StoreKit transactions before finishing them

Use the optional StoreKit 2 transaction processor when your app owns entitlement storage or fulfillment. The processor starts with no catalog and uses the StoreKit 2 transaction streams directly. It uses no StoreKit 1 observer, purchase cache, App Group, or StoreHelper UI. Use a single long-lived processor as the app's transaction consumer.

```swift
import StoreHelper
import StoreKit

protocol PurchaseLedger: Sendable {
    func commit(_ transaction: StoreKit.Transaction) async throws
}

@MainActor
func startStore(with ledger: any PurchaseLedger) -> StoreKitTransactionProcessor {
    let processor = StoreKitTransactionProcessor(
        commit: { transaction in try await ledger.commit(transaction) },
        onEvent: { event in
            if case .deliveryFailed(let failure) = event {
                print("Could not save transaction \(failure.transaction.id)")
            }
        }
    )
    processor.start()
    return processor
}
```

Retain the processor before using it for purchases. The sample's [separate SwiftUI app](Samples/HostConsumer/App/HostConsumerApp.swift) shows a complete example with an atomic file store and an explicit replay action.

## API

```swift
@MainActor
public final class StoreKitTransactionProcessor {
    public var hasStarted: Bool { get }

    public convenience init(
        commit: @escaping @Sendable (StoreKit.Transaction) async throws -> Void,
        onEvent: @escaping @MainActor @Sendable (Event) -> Void = { _ in }
    )

    public func start()
    public func startAsync() async
    public func stop() async
    public func retryUnfinishedTransactions() async

    public func loadProducts(for productIDs: [ProductId]) async throws -> [Product]
    public func purchase(
        _ product: Product, options: Set<Product.PurchaseOption> = []
    ) async throws -> (transaction: StoreKit.Transaction?, purchaseState: PurchaseState)
    public func currentEntitlementResults() async -> [VerificationResult<StoreKit.Transaction>]
    public func subscriptionStatuses(for groupID: String) async throws -> [Product.SubscriptionInfo.Status]
    public func restorePurchases() async throws
}
```

- **Lifecycle.** Call `start()` early to start transaction updates, subscription updates, and a scan of unfinished transactions. `startAsync()` also waits for the current scan. Concurrent scans share one task. `stop()` cancels the listeners and scan, waits for their admitted work, and allows a fresh start. A payment already in flight can still deliver. Releasing an idle processor cancels its tasks.
- **Commit.** The callback receives only verified transactions, including revoked, expired and upgraded transactions. Return after the effect is stored. Throwing skips the call to `finish()`. A refund may refer to a purchase that was already finished. The processor reports the failure and continues with later transactions. Commits are serialized. Concurrent deliveries with the same transaction reference share the in-flight commit and finish, and each source receives its own result. Make commits idempotent across retries and process restarts, and handle updates such as revocation under the same ID. Keep the callback independent of the processor. Awaiting a purchase, startup, replay or stop from inside the callback can cause a circular wait.
- **Payment.** `.purchased` means commit and finish completed. Pending and cancelled responses release the payment slot immediately. An approved pending purchase can arrive through the updates stream. `PurchaseError` distinguishes an occupied payment slot, an underlying StoreKit payment error, a verification error and a commit failure. A processor that is idle or cannot make payments returns `.notStarted` or `.userCannotMakePayments`.
- **Events.** `Event.received` marks a verified arrival from `.purchase`, `.updates`, `.unfinished` or `.history`. `delivered` marks successful commit and finish. `deliveryFailed` carries the source, verified reference and original storage error. `verificationFailed` carries the source and verification error. The handler runs on the main actor.
- **Queries.** A product request can return an empty array or throw. It does not affect the transaction listener. Entitlement and subscription queries work independently of product lookup and preserve StoreKit verification results. Classify entitlements in the app and use verified data for access decisions.
- **Subscription updates.** `Event.subscriptionStatusChanged` carries StoreKit status, including separate transaction and renewal-info verification results. The processor observes this stream on all supported platforms. Query a known subscription group to get the initial state.
- **Restore and retry.** Call `restorePurchases()` in response to an explicit user action. It awaits `AppStore.sync()` and propagates its error. The app can then query entitlements or request `retryUnfinishedTransactions()`. Retry scans `Transaction.unfinished` and reports delivery attempts through `onEvent` before returning.

### Recovering failed updates

A refund can arrive after the original purchase was finished. If saving that update fails, StoreKit may omit it from the unfinished queue. The processor remembers failed transaction references in memory. If any were missing from the scan, it checks `Transaction.all` for verified matches and retries each matching reference once with source `.history`. A scan can return without finding a match.

The references live for the lifetime of the processor. Reconcile your stored entitlements with verified StoreKit data at launch, including after a crash or account change. If your app requires durable tracking of failed updates, persist the pending work in your own ledger.

## Local validation

Run `bash scripts/ci-test.sh` with Xcode 26.6, the iOS, tvOS and visionOS simulator SDKs, an iPhone simulator and `jq` installed. For package tests alone, run `swift test` on macOS. Set `IOS_SIM_UDID` to choose an available iPhone simulator. The gate writes logs, xUnit and xcresult bundles to `/tmp/storehelper-gate.*`. The sample uses the shared `HostConsumer` scheme and `StoreKitLocal` test plan for local purchases. The deployment-target build and simulator tests report their target and runtime separately.
