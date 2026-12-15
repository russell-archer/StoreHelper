#!/usr/bin/env bash
set -euo pipefail

export TMPDIR=/tmp/
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
run_dir="$(mktemp -d /tmp/storehelper-gate.XXXXXX)"
summary="$run_dir/gate-summary.txt"
printf 'Artifacts: %s\n' "$run_dir"
current_step=setup
trap 'code=$?; if (( code != 0 )); then printf "Gate failed in %s (exit %s). Artifacts: %s\n" "$current_step" "$code" "$run_dir" >&2; fi' EXIT

cd "$repo"
git ls-files --error-unmatch Package.resolved >/dev/null
git diff --check
git diff --cached --check
git rev-parse HEAD > "$run_dir/base-head.txt"
git write-tree > "$run_dir/index-tree.txt"
mkdir "$run_dir/source" "$run_dir/legacy-manifest"
paths=(Package.swift Package@swift-5.9.swift Package.resolved Sources Tests Samples scripts)
# Snapshot local changes without altering the contributor's index or copying Xcode caches.
(
    export GIT_INDEX_FILE="$run_dir/test.index"
    git read-tree "$(cat "$run_dir/index-tree.txt")"
    git add -A -- "${paths[@]}"
    git write-tree > "$run_dir/tested-tree.txt"
)
git archive "$(cat "$run_dir/tested-tree.txt")" -- "${paths[@]}" | tar -xf - -C "$run_dir/source"
if ! cmp -s "$run_dir/index-tree.txt" "$run_dir/tested-tree.txt"; then
    printf 'Testing local changes that differ from the staged tree.\n' | tee -a "$summary"
fi
cd "$run_dir/source"
export SWIFTPM_MODULECACHE_OVERRIDE="$run_dir/manifest-cache"
mkdir "$SWIFTPM_MODULECACHE_OVERRIDE"

step() {
    local name="$1"
    shift
    current_step="$name"
    printf '\n%s\n' "$name"
    printf '%q ' "$@" > "$run_dir/$name.command"
    printf '\n' >> "$run_dir/$name.command"
    if "$@" > "$run_dir/$name.log" 2>&1; then
        printf 'PASS %s\n' "$name" | tee -a "$summary"
    else
        local result=$?
        printf 'FAIL %s (exit %s)\n' "$name" "$result" | tee -a "$summary"
        tail -40 "$run_dir/$name.log" >&2
        return "$result"
    fi
}

xcodebuild -version | tee "$run_dir/xcode-version.txt"
xcrun swift --version | tee "$run_dir/swift-version.txt"
xcodebuild -showsdks > "$run_dir/sdks.txt"
xcrun simctl list devices available -j > "$run_dir/simulators.json"
check_manifests() {
    local dump="$run_dir/manifest.json"
    local legacy_dump="$run_dir/legacy-manifest.json"
    cp Package.swift "$run_dir/legacy-manifest/"
    xcrun swift package dump-package > "$dump" || return
    xcrun swift package --package-path "$run_dir/legacy-manifest" dump-package > "$legacy_dump" || return

    local dump_path platforms
    for dump_path in "$dump" "$legacy_dump"; do
        platforms='{"ios":"15.0","macos":"12.0","tvos":"15.0","visionos":"1.0"}'
        if [[ "$dump_path" == "$legacy_dump" ]]; then
            platforms='{"ios":"15.0","macos":"12.0"}'
        fi
        jq -e --argjson platforms "$platforms" '
            ([.platforms[] | {key: .platformName, value: .version}] | from_entries) == $platforms
            and [.products[] | select(.type.library != null and .targets == ["StoreHelper"]) | .name] == ["StoreHelper"]
            and (.products | length) == 1
            and ([.targets[] | select(.type == "test") | .name] == ["StoreHelperTests"])
            and ([.targets[] | select(.name == "StoreHelper") | .resources[].path] == ["Resources"])
            and ([.dependencies[].sourceControl[].identity] == ["swift-collections", "swift-docc-plugin"])
        ' "$dump_path" || return
    done
    jq -e '.pins | length == 3 and all(.[]; .state.revision | test("^[0-9a-f]{40}$"))' Package.resolved
}

package=(
    -scheme StoreHelper
    -derivedDataPath "$run_dir/DerivedData"
    -clonedSourcePackagesDirPath "$run_dir/SourcePackages"
    -onlyUsePackageVersionsFromResolvedFile
)
project=Samples/HostConsumer/HostConsumer.xcodeproj
mkdir -p "$project/project.xcworkspace/xcshareddata/swiftpm"
cp Package.resolved "$project/project.xcworkspace/xcshareddata/swiftpm/"
consumer=(
    -project "$project" -scheme HostConsumer
    -derivedDataPath "$run_dir/HostedData"
    -clonedSourcePackagesDirPath "$run_dir/SourcePackages"
    -onlyUsePackageVersionsFromResolvedFile
)
select_simulator() {
    local destinations simulator_id
    destinations=$(xcodebuild "${package[@]}" -showdestinations) || return
    simulator_id=$(jq -er --arg destinations "$destinations" --arg requested "${IOS_SIM_UDID:-}" '
    [.devices | to_entries | sort_by(.key | split("-") | .[1:] | map(tonumber)) | reverse
      | .[] | select(.key | contains(".iOS-")) | .value[]
      | select(.isAvailable and (.deviceTypeIdentifier | contains(".iPhone-")))
      | select(.udid as $udid | $destinations | contains("id:" + $udid + ","))
      | select($requested == "" or .udid == $requested)]
    | (map(select(.state == "Booted")) + .)[0].udid // error("No matching available iPhone simulator")
' "$run_dir/simulators.json") || return
    printf '%s\n' "$simulator_id"
}
current_step=select-simulator
simulator=$(select_simulator)
printf 'iPhone simulator: %s\n' "$simulator"

test_options=(-destination "id=$simulator" -parallel-testing-enabled NO -test-timeouts-enabled YES -default-test-execution-time-allowance 60)

package_cases=(
    testCatalogAndRestoreErrorsAreIndependentOfEntitlementQueries
    testDuplicateDeliveryAndRevocationAndLifecycle
    testFailedUpdateRetriesOnlyItsVerifiedRevisionFromHistory
    testFailuresFromEachEntryPointRemainUnfinishedAndReplay
    testDisabledPaymentsAndIdleProcessorDoNotSubmitPayment
    testListenerDoesNotKeepInstanceAlive
    testPendingVerificationAndPaymentErrorsDoNotKeepPaymentOccupied
    testPersistedCommitBeforeFinishCanReplayIdempotently
    testPurchaseUpdatesAndStartupReplayWaitForCommit
    testStopDrainsAdmittedDeliveryBeforeRestart
    testUnverifiedRefundExpiredAndUpgradeContinueToFollowingEvent
)
storekit_cases=(
    testLocalLifetimeCommitFailureUnfinishedReplayAndRefund
    testLocalSubscriptionAndExplicitSync
)

check_xcresult() {
    local name="$1" suite="$2"
    shift 2
    local bundle="$run_dir/$name.xcresult"
    local result_summary="$run_dir/$name-summary.json"
    local results="$run_dir/$name-tests.json"
    [[ -d "$bundle" ]] || { echo "Tests did not produce a result bundle"; return 1; }
    xcrun xcresulttool get test-results summary --path "$bundle" > "$result_summary" || return
    xcrun xcresulttool get test-results tests --path "$bundle" > "$results" || return
    jq '{result,passedTests,failedTests,skippedTests,totalTestCount,devicesAndConfigurations}' "$result_summary" || return
    jq -e '(.passedTests > 0) and (.failedTests == 0) and (.skippedTests == 0) and (.totalTestCount == .passedTests)' "$result_summary" || return
    local name
    for name in "$@"; do
        jq -e --arg id "$suite/$name()" '
            any(.. | objects; .nodeType == "Test Case" and .nodeIdentifier == $id and .result == "Passed")
        ' "$results" || { echo "Required passing test missing: $suite/$name"; return 1; }
    done
}

check_macos() {
    local results="$run_dir/macos-tests.xml"
    [[ -s "$results" ]] || { echo "Tests did not produce xUnit results"; return 1; }
    local passed failed skipped name
    passed=$(xmllint --xpath 'count(//testcase[not(failure or error or skipped)])' "$results") || return
    failed=$(xmllint --xpath 'count(//testcase[failure or error])' "$results") || return
    skipped=$(xmllint --xpath 'count(//testcase[skipped])' "$results") || return
    printf 'Passed: %s, failed: %s, skipped: %s\n' "$passed" "$failed" "$skipped"
    (( passed > 0 && failed == 0 && skipped == 0 )) || return 1
    for name in "${package_cases[@]}"; do
        [[ "$(xmllint --xpath "count(//testcase[@classname='StoreHelperTests.HostDeliveryTests' and @name='$name'])" "$results")" == 1 ]] ||
            { echo "Required test missing: $name"; return 1; }
    done
}

build_simulator_sdk() {
    local sdk_name="$1" triple="$2" sdk
    sdk=$(xcrun --sdk "$sdk_name" --show-sdk-path) || return
    xcrun swift build --scratch-path "$run_dir/$sdk_name-swiftpm" --disable-automatic-resolution \
        --target StoreHelper --triple "$triple" --sdk "$sdk"
}

check_legacy_api() {
    local sdk platform target
    sdk=$(xcrun --sdk iphonesimulator --show-sdk-path) || return
    platform="$(uname -m)"
    target="$platform-apple-ios17.6-simulator"
    local consumer="$run_dir/LegacyConsumer.swift"
    cat > "$consumer" <<'SWIFT' || return
import StoreHelper
import SwiftUI

struct LegacyConsumer: View {
    @StateObject private var store = StoreHelper()

    var body: some View {
        ProductListView(
            showRefundSheet: .constant(false),
            refundRequestTransactionId: .constant(0),
            productInfoCompletion: { _ in }
        )
            .environmentObject(store)
            .task { await store.startAsync() }
    }
}
SWIFT
    xcrun --sdk iphonesimulator swiftc -typecheck -parse-as-library -swift-version 5 -target "$target" -sdk "$sdk" \
        -module-cache-path "$run_dir/example-module-cache" -I "$run_dir/DerivedData/Build/Products/Debug-iphonesimulator" \
        "$consumer"
}

status=0
step manifest-check check_manifests || status=1
step package-schemes xcodebuild "${package[@]}" -list -json || status=1
if step ios-17.6-target xcodebuild "${package[@]}" -destination 'generic/platform=iOS Simulator' \
    IPHONEOS_DEPLOYMENT_TARGET=17.6 CODE_SIGNING_ALLOWED=NO build; then
    step legacy-api check_legacy_api || status=1
else
    printf 'NOT RUN legacy-api (iOS build failed)\n' | tee -a "$summary"
    status=1
fi
architecture="$(uname -m)"
step tvos-build build_simulator_sdk appletvsimulator "$architecture-apple-tvos15.0-simulator" || status=1
step visionos-build build_simulator_sdk xrsimulator "$architecture-apple-xros1.0-simulator" || status=1

step macos-tests xcrun swift test --scratch-path "$run_dir/swiftpm" --disable-automatic-resolution \
    --parallel --xunit-output "$run_dir/macos-tests.xml" || status=1
step macos-test-results check_macos || status=1

step ios-tests xcodebuild "${package[@]}" "${test_options[@]}" -resultBundlePath "$run_dir/ios-tests.xcresult" test || status=1
step ios-test-results check_xcresult ios-tests HostDeliveryTests "${package_cases[@]}" || status=1

# The App and package are compiled as separate modules. The shared plan runs tests inside that App.
step storekit-tests xcodebuild "${consumer[@]}" -testPlan StoreKitLocal "${test_options[@]}" ONLY_ACTIVE_ARCH=YES \
    -resultBundlePath "$run_dir/storekit-tests.xcresult" test || status=1
step storekit-test-results check_xcresult storekit-tests StoreKitIntegrationTests "${storekit_cases[@]}" || status=1

if ! jq -e '.devicesAndConfigurations | any(.device.osVersion == "17.6")' "$run_dir/storekit-tests-summary.json" >/dev/null 2>&1; then
    printf 'NOT RUN iOS 17.6 runtime acceptance\n' | tee -a "$summary"
fi
cat "$summary"
current_step=summary
exit "$status"
