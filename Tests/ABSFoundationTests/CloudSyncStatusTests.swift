import CloudKit
import Foundation
import Observation
import Synchronization
import Testing

@testable
import ABSFoundation

@MainActor
@Suite struct `Cloud Sync Status` {
    private func withDefaults(_ body: @MainActor (UserDefaults) async throws -> Void) async throws {
        let name = "CloudSyncStatusTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(defaults)
    }

    private func status(
        mode: DataStoreManager.Mode = .cloudKit,
        account: CloudSyncStatus.Account = .available,
        defaults: UserDefaults? = nil,
        defaultsKey: String = "CloudSyncStatus"
    ) -> CloudSyncStatus {
        CloudSyncStatus(mode: mode, defaults: defaults, defaultsKey: defaultsKey) { account }
    }

    @Test(arguments: [
        (DataStoreManager.Mode.local, CloudSyncStatus.Account?.some(.available), CloudSyncStatus.State.notSyncing(.disabled)),
        (.localFallback, .available, .notSyncing(.localFallback)),
        (.cloudKit, nil, .checking),
        (.cloudKit, .available, .syncing),
        (.cloudKit, .noAccount, .notSyncing(.noAccount)),
        (.cloudKit, .restricted, .notSyncing(.restricted)),
        (.cloudKit, .temporarilyUnavailable, .notSyncing(.accountNeedsAttention)),
        (.cloudKit, .couldNotDetermine, .unknown),
    ])
    func `state follows the mode then the account`(mode: DataStoreManager.Mode, account: CloudSyncStatus.Account?, expected: CloudSyncStatus.State) {
        #expect(CloudSyncStatus.State(mode: mode, account: account, eventIssue: nil) == expected)
    }

    @Test
    func `an event issue explains an account that is available or undetermined`() {
        #expect(CloudSyncStatus.State(mode: .cloudKit, account: .available, eventIssue: .quotaExceeded) == .notSyncing(.quotaExceeded))
        #expect(CloudSyncStatus.State(mode: .cloudKit, account: .couldNotDetermine, eventIssue: .quotaExceeded) == .notSyncing(.quotaExceeded))
        #expect(CloudSyncStatus.State(mode: .cloudKit, account: .noAccount, eventIssue: .quotaExceeded) == .notSyncing(.noAccount))
    }

    @Test(arguments: [
        (CKAccountStatus.available, CloudSyncStatus.Account.available),
        (.noAccount, .noAccount),
        (.restricted, .restricted),
        (.temporarilyUnavailable, .temporarilyUnavailable),
        (.couldNotDetermine, .couldNotDetermine),
    ])
    func `account mirrors the cloudkit status`(status: CKAccountStatus, expected: CloudSyncStatus.Account) {
        #expect(CloudSyncStatus.Account(status) == expected)
    }

    @Test(arguments: [
        (CKError.Code.quotaExceeded, CloudSyncStatus.Issue?.some(.quotaExceeded)),
        (.notAuthenticated, .noAccount),
        (.accountTemporarilyUnavailable, .accountNeedsAttention),
        (.managedAccountRestricted, .restricted),
        (.networkUnavailable, nil),
    ])
    func `cloudkit errors map to issues the user can act on`(code: CKError.Code, expected: CloudSyncStatus.Issue?) {
        let error = NSError(domain: CKError.errorDomain, code: code.rawValue)
        #expect(CloudSyncStatus.Issue(cloudKitError: error) == expected)
    }

    @Test
    func `a partial failure reports its highest ranked item issue`() {
        let error = NSError(domain: CKError.errorDomain, code: CKError.Code.partialFailure.rawValue, userInfo: [
            CKPartialErrorsByItemIDKey: [
                "a": NSError(domain: CKError.errorDomain, code: CKError.Code.quotaExceeded.rawValue),
                "b": NSError(domain: CKError.errorDomain, code: CKError.Code.notAuthenticated.rawValue),
            ] as [AnyHashable: any Error],
        ])
        #expect(CloudSyncStatus.Issue(cloudKitError: error) == .noAccount)
    }

    @Test
    func `an issue wrapped as an underlying error is found`() {
        let underlying = NSError(domain: CKError.errorDomain, code: CKError.Code.quotaExceeded.rawValue)
        let error = NSError(domain: "CoreData", code: 1, userInfo: [NSUnderlyingErrorKey: underlying])
        #expect(CloudSyncStatus.Issue(cloudKitError: error) == .quotaExceeded)
    }

    @Test
    func `only a named container gives an identifier`() {
        #expect(CloudSyncStatus.containerIdentifier(.container("iCloud.com.example")) == "iCloud.com.example")
        #expect(CloudSyncStatus.containerIdentifier(.automatic) == nil)
        #expect(CloudSyncStatus.containerIdentifier(.disabled) == nil)
    }

    @Test
    func `cloudkit disabled by configuration overrides the mode`() {
        let status = CloudSyncStatus(mode: .cloudKit, cloudKit: .disabled, defaults: nil)
        #expect(status.state == .notSyncing(.disabled))
    }

    @Test
    func `in flight events are ignored`() {
        let status = status()

        status.record(.init(kind: .import, endDate: nil, succeeded: false, issue: .quotaExceeded))

        #expect(status.lastFailure == nil)
        #expect(status.lastImport == nil)
    }

    @Test
    func `successful imports and exports are kept across launches`() async throws {
        try await withDefaults { defaults in
            let importedAt = Date(timeIntervalSince1970: 1_000)
            let exportedAt = Date(timeIntervalSince1970: 2_000)
            let status = status(defaults: defaults)

            status.record(.init(kind: .import, endDate: importedAt, succeeded: true))
            status.record(.init(kind: .export, endDate: exportedAt, succeeded: true))

            let relaunched = self.status(defaults: defaults)
            #expect(relaunched.lastImport == importedAt)
            #expect(relaunched.lastExport == exportedAt)
        }
    }

    @Test
    func `stores with different keys keep their own timestamps`() async throws {
        try await withDefaults { defaults in
            status(defaults: defaults, defaultsKey: "First").record(.init(kind: .import, endDate: .now, succeeded: true))

            #expect(status(defaults: defaults, defaultsKey: "Second").lastImport == nil)
        }
    }

    @Test
    func `a failure is recorded without touching the timestamps`() async {
        let status = status()
        await status.refreshAccount()
        let failedAt = Date(timeIntervalSince1970: 3_000)

        status.record(.init(kind: .export, endDate: failedAt, succeeded: false, issue: .quotaExceeded, errorDescription: "full"))

        #expect(status.lastFailure == .init(kind: .export, date: failedAt, issue: .quotaExceeded, message: "full"))
        #expect(status.lastExport == nil)
        #expect(status.state == .notSyncing(.quotaExceeded))
    }

    @Test
    func `a success clears only its own kind's issue and failure`() async {
        let status = status()
        await status.refreshAccount()

        status.record(.init(kind: .export, endDate: .now, succeeded: false, issue: .quotaExceeded))
        status.record(.init(kind: .import, endDate: .now, succeeded: true))

        #expect(status.lastFailure?.kind == .export)
        #expect(status.state == .notSyncing(.quotaExceeded))

        status.record(.init(kind: .export, endDate: .now, succeeded: true))

        #expect(status.lastFailure == nil)
        #expect(status.state == .syncing)
    }

    @Test
    func `a success that changes nothing doesn't notify observers`() async {
        let status = status()
        await status.refreshAccount()
        let changed = Flag()

        withObservationTracking {
            _ = status.state
            _ = status.lastFailure
        } onChange: {
            changed.set()
        }
        status.record(.init(kind: .setup, endDate: .now, succeeded: true))

        #expect(!changed.isSet)
    }

    @Test
    func `a transient failure keeps the last known issue`() async {
        let status = status()
        await status.refreshAccount()

        status.record(.init(kind: .export, endDate: .now, succeeded: false, issue: .quotaExceeded))
        status.record(.init(kind: .export, endDate: .now, succeeded: false, errorDescription: "offline"))

        #expect(status.state == .notSyncing(.quotaExceeded))
        #expect(status.lastFailure?.message == "offline")
    }

    private func fail(_ status: CloudSyncStatus, _ kind: CloudSyncStatus.Event.Kind, times: Int = 1, isTransient: Bool = false) {
        for _ in 0..<times {
            status.record(.init(kind: kind, endDate: .now, succeeded: false, isTransient: isTransient))
        }
    }

    @Test(arguments: CloudSyncStatus.Event.Kind.allCases)
    func `repeated unexplained failures read as failing until that kind succeeds`(kind: CloudSyncStatus.Event.Kind) async {
        let status = status()
        await status.refreshAccount()

        fail(status, kind, times: CloudSyncStatus.failingThreshold - 1)
        #expect(status.state == .syncing)

        fail(status, kind)
        #expect(status.state == .notSyncing(.syncFailing))

        status.record(.init(kind: kind, endDate: .now, succeeded: true))
        #expect(status.state == .syncing)

        fail(status, kind, times: CloudSyncStatus.failingThreshold - 1)
        #expect(status.state == .syncing)
    }

    @Test
    func `failures of different kinds aren't added up`() async {
        let status = status()
        await status.refreshAccount()

        fail(status, .import, times: CloudSyncStatus.failingThreshold - 1)
        fail(status, .export, times: CloudSyncStatus.failingThreshold - 1)

        #expect(status.state == .syncing)
    }

    @Test
    func `another kind's success doesn't hide a failing one`() async {
        let status = status()
        await status.refreshAccount()

        fail(status, .export, times: CloudSyncStatus.failingThreshold)
        status.record(.init(kind: .import, endDate: .now, succeeded: true))
        status.record(.init(kind: .setup, endDate: .now, succeeded: true))

        #expect(status.state == .notSyncing(.syncFailing))
    }

    @Test(arguments: [CloudSyncStatus.Event.Kind.import, .export])
    func `an import or export that succeeds proves setup works`(kind: CloudSyncStatus.Event.Kind) async {
        let status = status()
        await status.refreshAccount()
        fail(status, .setup, times: CloudSyncStatus.failingThreshold)

        status.record(.init(kind: kind, endDate: .now, succeeded: true))

        #expect(status.state == .syncing)
        #expect(status.lastFailure == nil)
    }

    @Test
    func `transient failures never read as failing`() async {
        let status = status()
        await status.refreshAccount()

        fail(status, .export, times: CloudSyncStatus.failingThreshold * 10, isTransient: true)

        #expect(status.state == .syncing)
        #expect(status.lastFailure != nil)
    }

    @Test
    func `transient failures don't interrupt a run of unexplained ones`() async {
        let status = status()
        await status.refreshAccount()

        fail(status, .export, times: CloudSyncStatus.failingThreshold - 1)
        fail(status, .export, isTransient: true)
        #expect(status.state == .syncing)

        fail(status, .export)
        #expect(status.state == .notSyncing(.syncFailing))
    }

    @Test
    func `a known issue replaces failing and restarts the count`() async {
        let status = status()
        await status.refreshAccount()
        fail(status, .export, times: CloudSyncStatus.failingThreshold)

        status.record(.init(kind: .export, endDate: .now, succeeded: false, issue: .quotaExceeded))
        fail(status, .export, times: CloudSyncStatus.failingThreshold - 1)
        #expect(status.state == .notSyncing(.quotaExceeded))

        fail(status, .export)
        #expect(status.state == .notSyncing(.syncFailing))
    }

    @Test
    func `failures are counted across launches`() async throws {
        try await withDefaults { defaults in
            for _ in 1..<CloudSyncStatus.failingThreshold {
                let status = status(defaults: defaults)
                await status.refreshAccount()
                fail(status, .export)
                #expect(status.state == .syncing)
            }
            fail(status(defaults: defaults), .export)

            let relaunched = status(defaults: defaults)
            await relaunched.refreshAccount()
            #expect(relaunched.state == .notSyncing(.syncFailing))

            relaunched.record(.init(kind: .export, endDate: .now, succeeded: true))
            let recovered = status(defaults: defaults)
            await recovered.refreshAccount()
            #expect(recovered.state == .syncing)
        }
    }

    @Test
    func `an account change forgets repeated failures`() async throws {
        try await withDefaults { defaults in
            let status = status(defaults: defaults)
            fail(status, .export, times: CloudSyncStatus.failingThreshold)

            await status.accountChanged()
            #expect(status.state == .syncing)

            fail(status, .export, times: CloudSyncStatus.failingThreshold - 1)
            #expect(status.state == .syncing)
        }
    }

    @Test
    func `a different user at launch forgets repeated failures`() async throws {
        try await withDefaults { defaults in
            let first = CloudSyncStatus(mode: .cloudKit, defaults: defaults, fetchUserID: { "alice" }) { .available }
            await first.refreshAccount()
            fail(first, .export, times: CloudSyncStatus.failingThreshold)

            let relaunched = CloudSyncStatus(mode: .cloudKit, defaults: defaults, fetchUserID: { "bob" }) { .available }
            await relaunched.refreshAccount()

            #expect(relaunched.state == .syncing)
        }
    }

    @Test
    func `an account change forgets what described the previous account`() async throws {
        try await withDefaults { defaults in
            let status = status(defaults: defaults)
            status.record(.init(kind: .import, endDate: .now, succeeded: true))
            status.record(.init(kind: .export, endDate: .now, succeeded: false, issue: .quotaExceeded))

            await status.accountChanged()

            #expect(status.state == .syncing)
            #expect(status.lastFailure == nil)
            #expect(status.lastImport == nil)
            #expect(self.status(defaults: defaults).lastImport == nil)
        }
    }

    @Test
    func `an account change reads as checking until the recheck answers`() async {
        let probe = StateProbe()
        let status = CloudSyncStatus(mode: .cloudKit, defaults: nil) {
            await probe.capture()
            return .available
        }
        probe.status = status
        await status.refreshAccount()
        status.record(.init(kind: .export, endDate: .now, succeeded: false, issue: .quotaExceeded))

        await status.accountChanged()

        #expect(probe.seen == [.checking, .checking])
        #expect(status.state == .syncing)
    }

    @Test(.timeLimit(.minutes(1)))
    func `an account change during the first check is rechecked`() async {
        let checks = Counter()
        let (checked, continuation) = AsyncStream<Int>.makeStream()
        let status = CloudSyncStatus(mode: .cloudKit, defaults: nil) {
            let count = checks.increment()
            if count == 1 {
                NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
            }
            continuation.yield(count)
            return count == 1 ? .available : .noAccount
        }

        let observing = Task { await status.observe() }
        for await count in checked where count == 2 {
            break
        }
        observing.cancel()
        await observing.value

        #expect(status.account == .noAccount)
    }

    @Test
    func `following sync events records each one`() async {
        let status = status()
        let importedAt = Date(timeIntervalSince1970: 4_000)
        let events = AsyncStream<CloudSyncStatus.Event> { continuation in
            continuation.yield(.init(kind: .import, endDate: importedAt, succeeded: true))
            continuation.finish()
        }

        await status.followSyncEvents(events)

        #expect(status.lastImport == importedAt)
    }

    @Test(arguments: [DataStoreManager.Mode.local, .localFallback])
    func `observing a store without cloudkit never checks the account`(mode: DataStoreManager.Mode) async {
        let status = CloudSyncStatus(mode: mode, defaults: nil) {
            Issue.record("checked the account")
            return .available
        }

        await status.observe()

        #expect(status.account == nil)
    }

    @Test
    func `a data store with cloudkit disabled reports disabled`() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CloudSyncStatusTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = DataStoreManager(configuration: .init(
            versionedSchema: TestSchemaV1.self,
            storeURL: directory.appendingPathComponent("Test.sqlite"),
            cloudKit: .disabled
        ))
        #expect(CloudSyncStatus(dataStore: manager, defaults: nil) == nil)

        await manager.load()

        let status = try #require(CloudSyncStatus(dataStore: manager, defaults: nil))
        #expect(status.state == .notSyncing(.disabled))
        #expect(status.defaultsKey == CloudSyncStatus.defaultsKey(forStoreAt: directory.appendingPathComponent("Test.sqlite")))
    }

    @Test
    func `stores with the same file name in different folders get their own keys`() {
        let first = CloudSyncStatus.defaultsKey(forStoreAt: URL(filePath: "/tmp/a/Test.sqlite"))
        let second = CloudSyncStatus.defaultsKey(forStoreAt: URL(filePath: "/tmp/b/Test.sqlite"))
        #expect(first != second)
    }

    @Test
    func `a store key survives the home directory moving`() {
        let before = CloudSyncStatus.defaultsKey(
            forStoreAt: URL(filePath: "/Containers/A/Library/Application Support/app.store"),
            home: URL(filePath: "/Containers/A")
        )
        let after = CloudSyncStatus.defaultsKey(
            forStoreAt: URL(filePath: "/Containers/B/Library/Application Support/app.store"),
            home: URL(filePath: "/Containers/B")
        )
        #expect(before == "CloudSyncStatus.Library/Application Support/app.store")
        #expect(before == after)
    }

    @Test
    func `a different user at launch forgets the previous user's timestamps`() async throws {
        try await withDefaults { defaults in
            let first = CloudSyncStatus(mode: .cloudKit, defaults: defaults, fetchUserID: { "alice" }) { .available }
            await first.refreshAccount()
            first.record(.init(kind: .import, endDate: .now, succeeded: true))

            let relaunched = CloudSyncStatus(mode: .cloudKit, defaults: defaults, fetchUserID: { "bob" }) { .available }
            #expect(relaunched.lastImport != nil)
            await relaunched.refreshAccount()

            #expect(relaunched.lastImport == nil)
            #expect(self.status(defaults: defaults).lastImport == nil)
        }
    }

    @Test
    func `the same user at launch keeps the timestamps`() async throws {
        try await withDefaults { defaults in
            let first = CloudSyncStatus(mode: .cloudKit, defaults: defaults, fetchUserID: { "alice" }) { .available }
            await first.refreshAccount()
            first.record(.init(kind: .import, endDate: .now, succeeded: true))

            let relaunched = CloudSyncStatus(mode: .cloudKit, defaults: defaults, fetchUserID: { "alice" }) { .available }
            await relaunched.refreshAccount()

            #expect(relaunched.lastImport != nil)
        }
    }

    @Test
    func `an unknown user keeps the timestamps`() async throws {
        try await withDefaults { defaults in
            let first = CloudSyncStatus(mode: .cloudKit, defaults: defaults, fetchUserID: { "alice" }) { .available }
            await first.refreshAccount()
            first.record(.init(kind: .import, endDate: .now, succeeded: true))

            let offline = CloudSyncStatus(mode: .cloudKit, defaults: defaults, fetchUserID: { nil }) { .available }
            await offline.refreshAccount()

            #expect(offline.lastImport != nil)
        }
    }

    @Test(arguments: [CloudSyncStatus.Account.noAccount, .restricted, .temporarilyUnavailable, .couldNotDetermine])
    func `the user is only read from an available account`(account: CloudSyncStatus.Account) async {
        let status = CloudSyncStatus(mode: .cloudKit, defaults: nil, fetchUserID: {
            Issue.record("read the user")
            return nil
        }) { account }

        await status.refreshAccount()
    }
}

@Suite struct `Cloud Sync Events` {
    private static func cloudKitError(_ code: CKError.Code, userInfo: [String: Any] = [:]) -> NSError {
        NSError(domain: CKError.errorDomain, code: code.rawValue, userInfo: userInfo)
    }

    private static func partialFailure(_ codes: CKError.Code...) -> NSError {
        let items = Dictionary(uniqueKeysWithValues: codes.enumerated().map { index, code in
            (AnyHashable(index), cloudKitError(code) as any Error)
        })
        return cloudKitError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: items])
    }

    @Test(arguments: [
        (CKError.Code.networkUnavailable, true),
        (.networkFailure, true),
        (.serviceUnavailable, true),
        (.serverResponseLost, true),
        (.requestRateLimited, true),
        (.zoneBusy, true),
        (.operationCancelled, true),
        (.partialFailure, false),
        (.invalidArguments, false),
        (.serverRejectedRequest, false),
        (.internalError, false),
    ])
    func `only errors that pass on their own are transient`(code: CKError.Code, expected: Bool) {
        #expect(CloudSyncStatus.Event.isTransient(Self.cloudKitError(code)) == expected)
    }

    @Test
    func `a partial failure is transient only when every cause is`() {
        #expect(CloudSyncStatus.Event.isTransient(Self.partialFailure(.networkFailure, .batchRequestFailed)))
        #expect(!CloudSyncStatus.Event.isTransient(Self.partialFailure(.networkFailure, .invalidArguments)))
        #expect(!CloudSyncStatus.Event.isTransient(Self.partialFailure(.batchRequestFailed)))
    }

    @Test
    func `a transient error is found when it's wrapped`() {
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: 1, userInfo: [NSUnderlyingErrorKey: offline])
        #expect(CloudSyncStatus.Event.isTransient(wrapped))
        #expect(!CloudSyncStatus.Event.isTransient(NSError(domain: NSCocoaErrorDomain, code: 1)))
    }

    @Test
    func `an event belongs to its own store however the path is spelled`() {
        let event = CloudSyncStatus.Event(kind: .import, endDate: .now, succeeded: true, storeURL: URL(filePath: "/tmp/a/Test.sqlite"))
        #expect(event.belongs(toStoreAt: URL(filePath: "/tmp/a/../a/Test.sqlite")))
        #expect(!event.belongs(toStoreAt: URL(filePath: "/tmp/b/Test.sqlite")))
    }

    @Test
    func `an event belongs to any store when either side is unknown`() {
        let unknown = CloudSyncStatus.Event(kind: .import, endDate: .now, succeeded: true)
        let known = CloudSyncStatus.Event(kind: .import, endDate: .now, succeeded: true, storeURL: URL(filePath: "/tmp/a/Test.sqlite"))
        #expect(unknown.belongs(toStoreAt: URL(filePath: "/tmp/b/Test.sqlite")))
        #expect(known.belongs(toStoreAt: nil))
    }
}

@Suite struct `Cloud Sync Initial Import` {
    private static func stream(_ events: [CloudSyncStatus.Event], finish: Bool = true) -> AsyncStream<CloudSyncStatus.Event> {
        AsyncStream { continuation in
            events.forEach { continuation.yield($0) }
            if finish { continuation.finish() }
        }
    }

    @Test
    func `a successful import ignores failures and other kinds before it`() async {
        let result = await CloudSyncStatus.waitForInitialImport(fetchAccount: { .available }, events: Self.stream([
            .init(kind: .export, endDate: .now, succeeded: true),
            .init(kind: .import, endDate: nil, succeeded: false),
            .init(kind: .import, endDate: .now, succeeded: false),
            .init(kind: .import, endDate: .now, succeeded: true),
        ]))
        #expect(result == .imported)
    }

    @Test(arguments: [
        CloudSyncStatus.Event(kind: .export, endDate: .now, succeeded: true),
        .init(kind: .setup, endDate: .now, succeeded: true),
        .init(kind: .import, endDate: nil, succeeded: true),
        .init(kind: .import, endDate: .now, succeeded: false),
    ])
    func `only a finished successful import counts`(event: CloudSyncStatus.Event) async {
        let result = await CloudSyncStatus.waitForInitialImport(fetchAccount: { .available }, events: Self.stream([event]))
        #expect(result == .timedOut)
    }

    @Test(arguments: [CloudSyncStatus.Account.noAccount, .restricted])
    func `an account that can never sync stops waiting`(account: CloudSyncStatus.Account) async {
        let result = await CloudSyncStatus.waitForInitialImport(fetchAccount: { account }, events: Self.stream([], finish: false))
        #expect(result == .noAccount)
    }

    @Test(arguments: [CloudSyncStatus.Account.available, .temporarilyUnavailable, .couldNotDetermine])
    func `an account that may still sync counts an import`(account: CloudSyncStatus.Account) async {
        let result = await CloudSyncStatus.waitForInitialImport(fetchAccount: { account }, events: Self.stream([
            .init(kind: .import, endDate: .now, succeeded: true),
        ]))
        #expect(result == .imported)
    }

    @Test
    func `silence times out`() async {
        let result = await CloudSyncStatus.waitForInitialImport(timeout: .milliseconds(50), fetchAccount: { .available }, events: Self.stream([], finish: false))
        #expect(result == .timedOut)
    }

    @Test(.timeLimit(.minutes(1)))
    func `the timeout holds while the account check hangs`() async {
        let gate = Gate()
        let result = await CloudSyncStatus.waitForInitialImport(
            timeout: .milliseconds(50),
            fetchAccount: {
                await gate.wait()
                return .available
            },
            events: Self.stream([], finish: false)
        )
        gate.open()
        #expect(result == .timedOut)
    }
}

@MainActor
private final class StateProbe {
    var status: CloudSyncStatus?
    private(set) var seen: [CloudSyncStatus.State] = []

    func capture() {
        if let status {
            seen.append(status.state)
        }
    }
}

private final class Flag : Sendable {
    private let value = Mutex(false)

    var isSet: Bool { value.withLock { $0 } }

    func set() {
        value.withLock { $0 = true }
    }
}

private final class Counter : Sendable {
    private let value = Mutex(0)

    func increment() -> Int {
        value.withLock { value in
            value += 1
            return value
        }
    }
}

private final class Gate : Sendable {
    private struct State {
        var isOpen = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())

    func wait() async {
        await withCheckedContinuation { continuation in
            let isOpen = state.withLock { state in
                if !state.isOpen {
                    state.waiter = continuation
                }
                return state.isOpen
            }
            if isOpen {
                continuation.resume()
            }
        }
    }

    func open() {
        let waiter = state.withLock { state in
            state.isOpen = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }
}
