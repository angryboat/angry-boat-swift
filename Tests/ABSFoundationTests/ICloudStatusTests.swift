import CloudKit
import Foundation
import Testing

@testable
import ABSFoundation

@MainActor
@Suite struct `iCloud Status` {
    private func makeDefaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "ICloudStatusTests-\(UUID().uuidString)"))
    }

    private func status(mode: DataStoreManager.Mode = .cloudKit, account: ICloudStatus.Account = .available, defaults: UserDefaults? = nil) -> ICloudStatus {
        ICloudStatus(mode: mode, defaults: defaults) { account }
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
    func `in flight events are ignored`() {
        let status = status()

        status.record(.init(kind: .import, endDate: nil, succeeded: false, issue: .quotaExceeded))

        #expect(status.lastFailure == nil)
        #expect(status.lastImport == nil)
    }

    @Test
    func `successful imports and exports are kept across launches`() throws {
        let defaults = try makeDefaults()
        let importedAt = Date(timeIntervalSince1970: 1_000)
        let exportedAt = Date(timeIntervalSince1970: 2_000)
        let status = status(defaults: defaults)

        status.record(.init(kind: .import, endDate: importedAt, succeeded: true))
        status.record(.init(kind: .export, endDate: exportedAt, succeeded: true))

        let relaunched = self.status(defaults: defaults)
        #expect(relaunched.lastImport == importedAt)
        #expect(relaunched.lastExport == exportedAt)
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
    func `a success clears its own kind's issue but not another's`() async {
        let status = status()
        await status.refreshAccount()

        status.record(.init(kind: .export, endDate: .now, succeeded: false, issue: .quotaExceeded))
        status.record(.init(kind: .import, endDate: .now, succeeded: true))

        #expect(status.lastFailure == nil)
        #expect(status.state == .notSyncing(.quotaExceeded))

        status.record(.init(kind: .export, endDate: .now, succeeded: true))

        #expect(status.state == .syncing)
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
    func `an account change clears issues from the previous account`() async {
        let status = status()
        status.record(.init(kind: .export, endDate: .now, succeeded: false, issue: .quotaExceeded))

        await status.accountChanged()

        #expect(status.state == .syncing)
        #expect(status.lastFailure == nil)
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
    }
}

@Suite struct `iCloud Initial Import` {
    private static func stream(_ events: [ICloudStatus.Event], finish: Bool = true) -> @Sendable () -> AsyncStream<ICloudStatus.Event> {
        {
            AsyncStream { continuation in
                events.forEach { continuation.yield($0) }
                if finish { continuation.finish() }
            }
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

    @Test(arguments: [ICloudStatus.Account.noAccount, .restricted])
    func `an account that can never sync stops waiting`(account: ICloudStatus.Account) async {
        let result = await ICloudStatus.waitForInitialImport(fetchAccount: { account }, events: Self.stream([], finish: false))
        #expect(result == .noAccount)
    }

    @Test
    func `an undetermined account still counts an import`() async {
        let result = await ICloudStatus.waitForInitialImport(fetchAccount: { .couldNotDetermine }, events: Self.stream([
            .init(kind: .import, endDate: .now, succeeded: true),
        ]))
        #expect(result == .imported)
    }

    @Test
    func `silence times out`() async {
        let result = await ICloudStatus.waitForInitialImport(timeout: .milliseconds(50), fetchAccount: { .available }, events: Self.stream([], finish: false))
        #expect(result == .timedOut)
    }
}
