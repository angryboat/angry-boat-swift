import CloudKit
import Foundation
import Observation
import Synchronization
import Testing

@testable
import ABSFoundation

@MainActor
@Suite struct `iCloud Status` {
    private func withDefaults(_ body: @MainActor (UserDefaults) async throws -> Void) async throws {
        let name = "ICloudStatusTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(defaults)
    }

    private func status(
        mode: DataStoreManager.Mode = .cloudKit,
        account: ICloudStatus.Account = .available,
        defaults: UserDefaults? = nil,
        defaultsKey: String = "ICloudStatus"
    ) -> ICloudStatus {
        ICloudStatus(mode: mode, defaults: defaults, defaultsKey: defaultsKey) { account }
    }

    @Test(arguments: [
        (DataStoreManager.Mode.local, ICloudStatus.Account?.some(.available), ICloudStatus.State.notSyncing(.disabled)),
        (.localFallback, .available, .notSyncing(.localFallback)),
        (.cloudKit, nil, .checking),
        (.cloudKit, .available, .syncing),
        (.cloudKit, .noAccount, .notSyncing(.noAccount)),
        (.cloudKit, .restricted, .notSyncing(.restricted)),
        (.cloudKit, .temporarilyUnavailable, .notSyncing(.accountNeedsAttention)),
        (.cloudKit, .couldNotDetermine, .unknown),
    ])
    func `state follows the mode then the account`(mode: DataStoreManager.Mode, account: ICloudStatus.Account?, expected: ICloudStatus.State) {
        #expect(ICloudStatus.State(mode: mode, account: account, eventIssue: nil) == expected)
    }

    @Test
    func `an event issue explains an account that is available or undetermined`() {
        #expect(ICloudStatus.State(mode: .cloudKit, account: .available, eventIssue: .quotaExceeded) == .notSyncing(.quotaExceeded))
        #expect(ICloudStatus.State(mode: .cloudKit, account: .couldNotDetermine, eventIssue: .quotaExceeded) == .notSyncing(.quotaExceeded))
        #expect(ICloudStatus.State(mode: .cloudKit, account: .noAccount, eventIssue: .quotaExceeded) == .notSyncing(.noAccount))
    }

    @Test(arguments: [
        (CKAccountStatus.available, ICloudStatus.Account.available),
        (.noAccount, .noAccount),
        (.restricted, .restricted),
        (.temporarilyUnavailable, .temporarilyUnavailable),
        (.couldNotDetermine, .couldNotDetermine),
    ])
    func `account mirrors the cloudkit status`(status: CKAccountStatus, expected: ICloudStatus.Account) {
        #expect(ICloudStatus.Account(status) == expected)
    }

    @Test(arguments: [
        (CKError.Code.quotaExceeded, ICloudStatus.Issue?.some(.quotaExceeded)),
        (.notAuthenticated, .noAccount),
        (.accountTemporarilyUnavailable, .accountNeedsAttention),
        (.managedAccountRestricted, .restricted),
        (.networkUnavailable, nil),
    ])
    func `cloudkit errors map to issues the user can act on`(code: CKError.Code, expected: ICloudStatus.Issue?) {
        let error = NSError(domain: CKError.errorDomain, code: code.rawValue)
        #expect(ICloudStatus.Issue(cloudKitError: error) == expected)
    }

    @Test
    func `a partial failure reports its highest ranked item issue`() {
        let error = NSError(domain: CKError.errorDomain, code: CKError.Code.partialFailure.rawValue, userInfo: [
            CKPartialErrorsByItemIDKey: [
                "a": NSError(domain: CKError.errorDomain, code: CKError.Code.quotaExceeded.rawValue),
                "b": NSError(domain: CKError.errorDomain, code: CKError.Code.notAuthenticated.rawValue),
            ] as [AnyHashable: any Error],
        ])
        #expect(ICloudStatus.Issue(cloudKitError: error) == .noAccount)
    }

    @Test
    func `an issue wrapped as an underlying error is found`() {
        let underlying = NSError(domain: CKError.errorDomain, code: CKError.Code.quotaExceeded.rawValue)
        let error = NSError(domain: "CoreData", code: 1, userInfo: [NSUnderlyingErrorKey: underlying])
        #expect(ICloudStatus.Issue(cloudKitError: error) == .quotaExceeded)
    }

    @Test
    func `only a named container gives an identifier`() {
        #expect(ICloudStatus.containerIdentifier(.container("iCloud.com.example")) == "iCloud.com.example")
        #expect(ICloudStatus.containerIdentifier(.automatic) == nil)
        #expect(ICloudStatus.containerIdentifier(.disabled) == nil)
    }

    @Test
    func `cloudkit disabled by configuration overrides the mode`() {
        let status = ICloudStatus(mode: .cloudKit, cloudKit: .disabled, defaults: nil)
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
        let status = ICloudStatus(mode: .cloudKit, defaults: nil) {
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
        let status = ICloudStatus(mode: .cloudKit, defaults: nil) {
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
        let events = AsyncStream<ICloudStatus.Event> { continuation in
            continuation.yield(.init(kind: .import, endDate: importedAt, succeeded: true))
            continuation.finish()
        }

        await status.followSyncEvents(events)

        #expect(status.lastImport == importedAt)
    }

    @Test(arguments: [DataStoreManager.Mode.local, .localFallback])
    func `observing a store without cloudkit never checks the account`(mode: DataStoreManager.Mode) async {
        let status = ICloudStatus(mode: mode, defaults: nil) {
            Issue.record("checked the account")
            return .available
        }

        await status.observe()

        #expect(status.account == nil)
    }

    @Test
    func `a data store with cloudkit disabled reports disabled`() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ICloudStatusTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = DataStoreManager(configuration: .init(
            versionedSchema: TestSchemaV1.self,
            storeURL: directory.appendingPathComponent("Test.sqlite"),
            cloudKit: .disabled
        ))
        #expect(ICloudStatus(dataStore: manager, defaults: nil) == nil)

        await manager.load()

        let status = try #require(ICloudStatus(dataStore: manager, defaults: nil))
        #expect(status.state == .notSyncing(.disabled))
        #expect(status.defaultsKey == "ICloudStatus.Test.sqlite")
    }
}

@Suite struct `iCloud Initial Import` {
    private static func stream(_ events: [ICloudStatus.Event], finish: Bool = true) -> AsyncStream<ICloudStatus.Event> {
        AsyncStream { continuation in
            events.forEach { continuation.yield($0) }
            if finish { continuation.finish() }
        }
    }

    @Test
    func `a successful import ignores failures and other kinds before it`() async {
        let result = await ICloudStatus.waitForInitialImport(fetchAccount: { .available }, events: Self.stream([
            .init(kind: .export, endDate: .now, succeeded: true),
            .init(kind: .import, endDate: nil, succeeded: false),
            .init(kind: .import, endDate: .now, succeeded: false),
            .init(kind: .import, endDate: .now, succeeded: true),
        ]))
        #expect(result == .imported)
    }

    @Test(arguments: [
        ICloudStatus.Event(kind: .export, endDate: .now, succeeded: true),
        .init(kind: .setup, endDate: .now, succeeded: true),
        .init(kind: .import, endDate: nil, succeeded: true),
        .init(kind: .import, endDate: .now, succeeded: false),
    ])
    func `only a finished successful import counts`(event: ICloudStatus.Event) async {
        let result = await ICloudStatus.waitForInitialImport(fetchAccount: { .available }, events: Self.stream([event]))
        #expect(result == .timedOut)
    }

    @Test(arguments: [ICloudStatus.Account.noAccount, .restricted])
    func `an account that can never sync stops waiting`(account: ICloudStatus.Account) async {
        let result = await ICloudStatus.waitForInitialImport(fetchAccount: { account }, events: Self.stream([], finish: false))
        #expect(result == .noAccount)
    }

    @Test(arguments: [ICloudStatus.Account.available, .temporarilyUnavailable, .couldNotDetermine])
    func `an account that may still sync counts an import`(account: ICloudStatus.Account) async {
        let result = await ICloudStatus.waitForInitialImport(fetchAccount: { account }, events: Self.stream([
            .init(kind: .import, endDate: .now, succeeded: true),
        ]))
        #expect(result == .imported)
    }

    @Test
    func `silence times out`() async {
        let result = await ICloudStatus.waitForInitialImport(timeout: .milliseconds(50), fetchAccount: { .available }, events: Self.stream([], finish: false))
        #expect(result == .timedOut)
    }

    @Test(.timeLimit(.minutes(1)))
    func `the timeout holds while the account check hangs`() async {
        let gate = Gate()
        let result = await ICloudStatus.waitForInitialImport(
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
    var status: ICloudStatus?
    private(set) var seen: [ICloudStatus.State] = []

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
