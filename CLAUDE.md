# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Commands

```bash
swift build          # build all targets
swift test           # run all tests
swift test --filter MyTestCase   # run a single test class or method
```

No linter is configured. CI runs on macOS 26 via `.github/workflows/swift.yml`.

## Platform Requirements

- macOS 26 / iOS 26 minimum
- Swift 6.2
- Swift 6 strict concurrency enabled

## Package Structure

Four targets with a clean dependency graph:

```
ABSMacro (compiler plugin)
    ↑
ABSFoundation ← AngryBoatData
                AngryBoatUI ← ABSFoundation
```

**ABSMacro** — Swift macro implementations (compiler plugin, depends on `swift-syntax`). Contains freestanding expression macros (`#UUID`, `#ULID`, `#URL`) that validate string literals at compile time, plus attached macros (`@LocalizedEnum`, `@SeedDataProvider`).

**ABSFoundation** — Core utilities: ULID type, keychain actor, OSLog wrapper, debouncer, semantic versioning, push notification controller, web auth session helpers. Macro declarations live here.

**AngryBoatData** — SwiftData layer: type-safe query extensions on `PersistentModel`, `Validatable` protocol with `ValidationContext` error aggregation, `SeedDataProvider` macro/protocol for test fixtures, `ModelContainer` convenience init with CloudKit support.

**AngryBoatUI** — SwiftUI components: `TaskButton` (async task with loading/error states), `QueryView`, `ModelProviderView`, `PushControllerStatusView`.

## Key Patterns

**Compile-time validation macros** — `#UUID("...")`, `#ULID("...")`, `#URL("...")` expand to force-unwrapped values if valid, or emit a compile error. Macro logic lives in `ABSMacro/`; declarations (the `macro` keyword) live in `ABSFoundation/ABSFoundation.swift`.

**ULID** — Full implementation in `ABSFoundation/ULID.swift`. 128-bit sortable ID, Crockford Base32 encoded (26 chars). First character must be ≤ `7` to avoid overflow. Conforms to `Comparable`, `Hashable`, `Codable`.

**DataStoreManager** — `ABSFoundation/DataStore/`. `@MainActor @Observable` owner of an app's SwiftData store: `load()` opens the store off the main actor and falls back to a local store if CloudKit fails; failures carry a `.retry`/`.reset`/`.updateApp` recovery decided by probing the store file with Core Data (`DataStoreFiles`). A store matching no known schema is `.updateApp` when its metadata version is newer than every known schema, `.reset` otherwise. `load()` returns the current state once loaded rather than opening a second container. `reset()` refuses while loaded and moves the store into a pruned `.corrupt-<timestamp>` backup. Its config is nested as `DataStoreManager.Configuration` because SwiftData already declares a `DataStoreConfiguration` protocol. Real CloudKit can't run under `swift test` (no bundle identifier), so the fallback path is tested through `Configuration.Simulation`.

**CloudSyncStatus** — `ABSFoundation/CloudSync/`. `@MainActor @Observable` sync status for a store opened by `DataStoreManager`: `state` combines the store `Mode`, the iCloud account and CloudKit event errors into one ranked `Issue`. Three failures in a row of one event kind with no known cause become `.syncFailing`; transient errors (offline, throttled, cancelled) neither count nor reset the run, and the count persists across launches. `lastImport`/`lastExport` persist in `UserDefaults` because events are process-local, under a `defaultsKey` built from the store path relative to home (iOS container paths change on update), and are forgotten on account change, including one made while the app wasn't running (detected by persisting the CloudKit user record name). `observe()` runs for the task's lifetime and never touches CloudKit unless the mode is `.cloudKit`. `waitForInitialImport` tells an empty account from one that hasn't synced yet; its timeout is hard even if the account check hangs, and callers create `Event.stream(storeURL:)` before `load()` so an early import isn't missed; events are scoped to a store by resolving the posting container's store URL, so a second store's import can't end the wait. Tests drive it through internal `record(_:)`/`accountChanged()` and injected account/event closures.

**Validatable** — `AngryBoatData/Validatable.swift`. Types conform to `Validatable` and call `context.add(error:)` inside `validate(context:)`. Validation errors accumulate rather than short-circuit.

**SeedDataProvider** — `@SeedDataProvider` macro synthesizes a `modelContainer` property and `SeedDataProvider` conformance. Used in tests to provide pre-populated in-memory SwiftData containers.

**SwiftData queries** — `AngryBoatData/PersistentModel.swift` adds `.count()`, `.fetch()`, `.exists()`, `.first()` static methods to `PersistentModel` subtypes. These accept `#Predicate` and `SortDescriptor` parameters.

**Concurrency** — `MainActor` isolation on UI types; `KeychainService` is an `actor`; `Debouncer` is `@Observable`. All types are `Sendable` where crossing actor boundaries.
