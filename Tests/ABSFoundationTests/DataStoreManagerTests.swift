import CoreData
import Foundation
import SwiftData
import Testing

@testable
import ABSFoundation

@MainActor
@Suite struct `Data Store Manager` {
    let storeURL: URL

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DataStoreManagerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        storeURL = directory.appendingPathComponent("Test.sqlite")
    }

    private func configuration(simulation: DataStoreManager.Configuration.Simulation? = nil) -> DataStoreManager.Configuration {
        DataStoreManager.Configuration(versionedSchema: TestSchemaV1.self, storeURL: storeURL, cloudKit: .disabled, simulation: simulation)
    }

    @Test
    func `loading a new store opens it locally`() async throws {
        let manager = DataStoreManager(configuration: configuration())

        await manager.load()

        let container = try #require(manager.container)
        container.mainContext.insert(TestItem(name: "one"))
        try container.mainContext.save()
        #expect(manager.mode == .local)
        #expect(manager.failure == nil)
    }

    @Test
    func `a store that isn't a database fails with a reset that opens a fresh store`() async throws {
        try Data(repeating: 0x41, count: 8_192).write(to: storeURL)
        let manager = DataStoreManager(configuration: configuration())

        await manager.load()
        #expect(manager.failure?.recovery == .reset)

        await manager.reset()
        #expect(manager.container != nil)
        #expect(try manager.backupURLs().count == 1)
    }

    @Test
    func `a store matching no known schema is reset`() throws {
        try makeStore(schema: Schema([UnrelatedModel.self]))

        #expect(DataStoreFiles.recovery(forStoreAt: storeURL, knownSchemas: [TestSchemaV1.self]) == .reset)
    }

    @Test
    func `a simulated failure resets into a working store`() async throws {
        let manager = DataStoreManager(configuration: configuration(simulation: .failure))

        await manager.load()
        #expect(manager.failure?.recovery == .reset)

        await manager.reset()
        #expect(manager.container != nil)
        #expect(manager.configuration.simulation == nil)
    }

    @Test
    func `a simulated local fallback reports it`() async {
        let manager = DataStoreManager(configuration: configuration(simulation: .localFallback))

        await manager.load()

        #expect(manager.mode == .localFallback)
    }

    @Test
    func `launch arguments override the configuration`() {
        let applied = configuration().applyingLaunchArguments([
            DataStoreManager.Configuration.LaunchArgument.inMemory,
            DataStoreManager.Configuration.LaunchArgument.simulateLocalFallback,
        ])

        #expect(applied.isStoredInMemoryOnly)
        #expect(applied.simulation == .localFallback)
        #expect(!applied.usesCloudKit)
    }

    @Test
    func `saved data is there on the next load`() async throws {
        do {
            let manager = DataStoreManager(configuration: configuration())
            await manager.load()
            let container = try #require(manager.container)
            container.mainContext.insert(TestItem(name: "kept"))
            try container.mainContext.save()
        }

        let reopened = DataStoreManager(configuration: configuration())
        await reopened.load()
        let container = try #require(reopened.container)

        #expect(try container.mainContext.fetch(FetchDescriptor<TestItem>()).map(\.name) == ["kept"])
    }

    @Test
    func `an in-memory store is local and leaves the store file alone`() async {
        var configuration = configuration()
        configuration.cloudKit = .automatic
        configuration.isStoredInMemoryOnly = true
        let manager = DataStoreManager(configuration: configuration)

        await manager.load()

        #expect(manager.mode == .local)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
    }

    @Test
    func `an older store is migrated by the migration plan`() async throws {
        try makeStore(schema: Schema(versionedSchema: TestSchemaV1.self))
        let configuration = DataStoreManager.Configuration(
            versionedSchema: TestSchemaV2.self,
            migrationPlan: TestMigrationPlan.self,
            storeURL: storeURL,
            cloudKit: .disabled
        )
        let manager = DataStoreManager(configuration: configuration)

        await manager.load()

        let container = try #require(manager.container)
        container.mainContext.insert(TestSchemaV2.TestItem(name: "new", note: "added in v2"))
        try container.mainContext.save()

        #expect(manager.mode == .local)
        #expect(DataStoreFiles.recovery(forStoreAt: storeURL, knownSchemas: configuration.knownSchemas) == .retry)
    }

    @Test
    func `known schemas come from the migration plan, or the current schema without one`() {
        let planned = DataStoreManager.Configuration(versionedSchema: TestSchemaV2.self, migrationPlan: TestMigrationPlan.self)
        let unplanned = DataStoreManager.Configuration(versionedSchema: TestSchemaV2.self)

        #expect(planned.knownSchemas.map { $0.versionIdentifier } == [TestSchemaV1.versionIdentifier, TestSchemaV2.versionIdentifier])
        #expect(unplanned.knownSchemas.map { $0.versionIdentifier } == [TestSchemaV2.versionIdentifier])
    }

    @Test
    func `resetting keeps only the configured number of backups`() async throws {
        var configuration = configuration()
        configuration.backupsKept = 2
        for _ in 0..<3 {
            try Data(repeating: 0x41, count: 8_192).write(to: storeURL)
            let manager = DataStoreManager(configuration: configuration)
            await manager.load()
            #expect(manager.failure?.recovery == .reset)
            await manager.reset()
            #expect(manager.container != nil)
            try FileManager.default.removeItem(at: storeURL)
        }

        #expect(try DataStoreManager(configuration: configuration).backupURLs().count == 2)
    }

    @Test
    func `a failed backup leaves the store in place and asks for a reset again`() async throws {
        try Data(repeating: 0x41, count: 8_192).write(to: storeURL)
        let directory = storeURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        let manager = DataStoreManager(configuration: configuration())

        await manager.reset()

        #expect(manager.failure?.recovery == .reset)
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        #expect(try manager.backupURLs().isEmpty)
    }

    @Test
    func `resetting an in-memory store makes no backup`() async throws {
        var configuration = configuration()
        configuration.isStoredInMemoryOnly = true
        let manager = DataStoreManager(configuration: configuration)

        await manager.reset()

        #expect(manager.container != nil)
        #expect(try manager.backupURLs().isEmpty)
    }

    @Test
    func `the preview initializer shows the failure without loading`() {
        let failure = DataStoreManager.Failure(message: "Disk full", recovery: .retry)

        let manager = DataStoreManager(configuration: configuration(), failure: failure)

        #expect(manager.failure == failure)
        #expect(manager.container == nil)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
    }

    @Test
    func `a new manager is unloaded`() {
        let manager = DataStoreManager(configuration: configuration())

        guard case .unloaded = manager.state else {
            Issue.record("Expected unloaded, got \(manager.state)")
            return
        }
        #expect(manager.mode == nil)
        #expect(manager.failure == nil)
    }

    @Test
    func `disabling CloudKit from the launch arguments`() {
        var configuration = configuration()
        configuration.cloudKit = .automatic
        #expect(configuration.usesCloudKit)

        let applied = configuration.applyingLaunchArguments([DataStoreManager.Configuration.LaunchArgument.disableCloudKit])

        #expect(applied.cloudKit == .disabled)
        #expect(!applied.usesCloudKit)
    }

    @Test
    func `a simulated failure wins over a simulated fallback`() {
        let applied = configuration().applyingLaunchArguments([
            DataStoreManager.Configuration.LaunchArgument.simulateLocalFallback,
            DataStoreManager.Configuration.LaunchArgument.simulateStoreFailure,
        ])

        #expect(applied.simulation == .failure)
    }

    @Test
    func `no launch arguments leave the configuration alone`() {
        let applied = configuration().applyingLaunchArguments(["--unrelated"])

        #expect(!applied.isStoredInMemoryOnly)
        #expect(applied.cloudKit == .disabled)
        #expect(applied.simulation == nil)
    }

    @Test
    func `a missing store is retried`() {
        #expect(DataStoreFiles.recovery(forStoreAt: storeURL, knownSchemas: [TestSchemaV1.self]) == .retry)
    }

    @Test
    func `a store matching a known schema is retried`() throws {
        try makeStore(schema: Schema(versionedSchema: TestSchemaV1.self))

        #expect(DataStoreFiles.recovery(forStoreAt: storeURL, knownSchemas: [TestSchemaV1.self]) == .retry)
    }

    @Test
    func `corrupt and incompatible store errors count as corruption`() {
        let malformed = NSError(domain: NSSQLiteErrorDomain, code: 11)
        let notADatabase = NSError(domain: NSCocoaErrorDomain, code: NSFileReadCorruptFileError, userInfo: [NSSQLiteErrorDomain: 26])
        let incompatible = NSError(domain: NSCocoaErrorDomain, code: NSPersistentStoreIncompatibleVersionHashError)
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: NSPersistentStoreOpenError, userInfo: [NSUnderlyingErrorKey: malformed])

        #expect(DataStoreFiles.isCorruption(malformed))
        #expect(DataStoreFiles.isCorruption(notADatabase))
        #expect(DataStoreFiles.isCorruption(incompatible))
        #expect(DataStoreFiles.isCorruption(wrapped))
    }

    @Test
    func `temporary errors don't count as corruption`() {
        #expect(!DataStoreFiles.isCorruption(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)))
        #expect(!DataStoreFiles.isCorruption(NSError(domain: NSSQLiteErrorDomain, code: 13)))
        #expect(!DataStoreFiles.isCorruption(NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)))
    }

    @Test
    func `backing up a missing store does nothing`() throws {
        #expect(try DataStoreFiles.backUpStore(at: storeURL, keeping: 3) == nil)
        #expect(try DataStoreFiles.backupURLs(for: storeURL).isEmpty)
    }

    @Test
    func `backing up moves the store and its sidecar files into a timestamped folder`() throws {
        let sentinels = try writeSentinelStore()

        let backupURL = try #require(try DataStoreFiles.backUpStore(at: storeURL, date: Date(timeIntervalSince1970: 1_790_000_000.25), keeping: 3))

        #expect(backupURL.lastPathComponent == "Test.sqlite.corrupt-20260921T141320.250Z")
        for (url, contents) in sentinels {
            #expect(!FileManager.default.fileExists(atPath: url.path))
            #expect(try Data(contentsOf: backupURL.appendingPathComponent(url.lastPathComponent)) == contents)
        }
    }

    @Test
    func `backing up keeps only the newest backups`() throws {
        var backups: [URL] = []
        for offset in 0..<4 {
            try writeSentinelStore()
            let date = Date(timeIntervalSince1970: 1_790_000_000 + Double(offset) * 60)
            backups.append(try #require(try DataStoreFiles.backUpStore(at: storeURL, date: date, keeping: 3)))
        }

        #expect(try DataStoreFiles.backupURLs(for: storeURL).map(\.lastPathComponent) == backups.suffix(3).reversed().map(\.lastPathComponent))
    }

    @Test
    func `a store from a newer schema asks for an app update`() throws {
        try makeStore(schema: Schema(versionedSchema: TestSchemaV2.self))

        #expect(DataStoreFiles.recovery(forStoreAt: storeURL, knownSchemas: [TestSchemaV1.self]) == .updateApp)
    }

    @Test
    func `store versions are read from the metadata`() {
        let metadata: [String: Any] = [NSStoreModelVersionIdentifiersKey: ["2.1.3", "unversioned"]]

        #expect(DataStoreFiles.storeVersions(in: metadata) == [Schema.Version(2, 1, 3)])
        #expect(DataStoreFiles.storeVersions(in: [:]).isEmpty)
    }

    @Test
    func `a newer store with the same shape opens, so its probe stays a retry`() async throws {
        try makeStore(schema: Schema(versionedSchema: TestSchemaV3.self))
        let configuration = DataStoreManager.Configuration(
            versionedSchema: TestSchemaV2.self,
            migrationPlan: TestMigrationPlan.self,
            storeURL: storeURL,
            cloudKit: .disabled
        )

        #expect(await DataStoreManager(configuration: configuration).load().isLoaded)
        #expect(DataStoreFiles.recovery(forStoreAt: storeURL, knownSchemas: configuration.knownSchemas) == .retry)
    }

    @Test
    func `collision suffixes sort in order past nine`() throws {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        var backups: [URL] = []
        for _ in 0..<11 {
            try writeSentinelStore()
            backups.append(try #require(try DataStoreFiles.backUpStore(at: storeURL, date: date, keeping: 20)))
        }

        #expect(try DataStoreFiles.backupURLs(for: storeURL).map(\.lastPathComponent) == backups.reversed().map(\.lastPathComponent))
    }

    @Test
    func `store versions are read from a set too`() {
        let metadata: [String: Any] = [NSStoreModelVersionIdentifiersKey: NSSet(array: ["3.0.0"])]

        #expect(DataStoreFiles.storeVersions(in: metadata) == [Schema.Version(3, 0, 0)])
    }

    @Test
    func `loading an open store keeps its container`() async throws {
        let manager = DataStoreManager(configuration: configuration())
        await manager.load()
        let container = try #require(manager.container)

        await manager.load()

        #expect(manager.container === container)
    }

    @Test
    func `a reset made during a load is refused once the store opens`() async throws {
        let manager = DataStoreManager(configuration: configuration())
        let loading = Task { await manager.load() }
        await Task.yield()

        await manager.reset()

        guard case .loaded(let container, _) = await loading.value else {
            Issue.record("Expected the load to open the store")
            return
        }
        #expect(manager.container === container)
        #expect(try manager.backupURLs().isEmpty)
    }

    @Test
    func `backups made in the same millisecond get distinct folders in order`() throws {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        try writeSentinelStore()
        let first = try #require(try DataStoreFiles.backUpStore(at: storeURL, date: date, keeping: 3))
        try writeSentinelStore()
        let second = try #require(try DataStoreFiles.backUpStore(at: storeURL, date: date, keeping: 3))

        #expect(first != second)
        #expect(try DataStoreFiles.backupURLs(for: storeURL).map(\.lastPathComponent) == [second, first].map(\.lastPathComponent))
    }

    @Test
    func `a missing source model isn't corruption`() {
        #expect(!DataStoreFiles.isCorruption(NSError(domain: NSCocoaErrorDomain, code: NSMigrationMissingSourceModelError)))
    }

    @Test
    func `an unreadable store is retried and loads once readable`() async throws {
        try makeStore(schema: Schema(versionedSchema: TestSchemaV1.self))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: storeURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: storeURL.path) }
        let manager = DataStoreManager(configuration: configuration())

        await manager.load()
        #expect(manager.failure?.recovery == .retry)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: storeURL.path)
        await manager.load()
        #expect(manager.container != nil)
    }

    @Test
    func `a migration that throws is retried, not reset`() async throws {
        try makeStore(schema: Schema(versionedSchema: TestSchemaV1.self))
        let configuration = DataStoreManager.Configuration(
            versionedSchema: TestSchemaV2.self,
            migrationPlan: ThrowingMigrationPlan.self,
            storeURL: storeURL,
            cloudKit: .disabled
        )
        let manager = DataStoreManager(configuration: configuration)

        await manager.load()

        #expect(manager.failure?.recovery == .retry)
    }

    @Test
    func `resetting an open store is refused`() async throws {
        let manager = DataStoreManager(configuration: configuration())
        await manager.load()
        let container = try #require(manager.container)

        await manager.reset()

        #expect(manager.container === container)
        #expect(try manager.backupURLs().isEmpty)
    }

    @Test
    func `concurrent loads share one container`() async throws {
        let manager = DataStoreManager(configuration: configuration())

        async let first = manager.load()
        async let second = manager.load()
        let states = await [first, second]

        let containers = states.compactMap { state -> ModelContainer? in
            guard case .loaded(let container, _) = state else { return nil }
            return container
        }
        #expect(containers.count == 2)
        #expect(containers.first === containers.last)
    }

    @Test
    func `a failed move during backup puts the moved files back`() throws {
        let store = Data("store".utf8)
        let wal = Data("wal".utf8)
        try store.write(to: storeURL)
        try wal.write(to: URL(fileURLWithPath: storeURL.path + "-wal"))
        let shm = URL(fileURLWithPath: storeURL.path + "-shm")
        try FileManager.default.createDirectory(at: shm, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: shm.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shm.path) }

        #expect(throws: (any Error).self) {
            try DataStoreFiles.backUpStore(at: storeURL, keeping: 3)
        }

        #expect(try Data(contentsOf: storeURL) == store)
        #expect(try Data(contentsOf: URL(fileURLWithPath: storeURL.path + "-wal")) == wal)
        #expect(try DataStoreFiles.backupURLs(for: storeURL).isEmpty)
    }

    @Test
    func `backing up keeps at least the new backup`() throws {
        try writeSentinelStore()

        let backupURL = try #require(try DataStoreFiles.backUpStore(at: storeURL, keeping: 0))

        #expect(try DataStoreFiles.backupURLs(for: storeURL).map(\.lastPathComponent) == [backupURL.lastPathComponent])
    }

    @discardableResult
    private func writeSentinelStore() throws -> [(URL, Data)] {
        let files = ["", "-wal", "-shm"].map { suffix in
            (URL(fileURLWithPath: storeURL.path + suffix), Data("sentinel\(suffix)-\(UUID().uuidString)".utf8))
        }
        for (url, contents) in files {
            try contents.write(to: url)
        }
        return files
    }

    private func makeStore(schema: Schema) throws {
        let configuration = ModelConfiguration(schema: schema, url: storeURL, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: configuration)
        try container.mainContext.save()
    }
}

enum TestSchemaV1 : VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)
    static var models: [any PersistentModel.Type] { [TestItem.self] }
}

@Model
final class TestItem {
    var name: String = ""

    init(name: String) {
        self.name = name
    }
}

@Model
final class UnrelatedModel {
    var value: String = ""

    init() {}
}

enum TestSchemaV2 : VersionedSchema {
    static let versionIdentifier = Schema.Version(2, 0, 0)
    static var models: [any PersistentModel.Type] { [TestItem.self] }

    @Model
    final class TestItem {
        var name: String = ""
        var note: String = ""

        init(name: String, note: String) {
            self.name = name
            self.note = note
        }
    }
}

enum TestMigrationPlan : SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [TestSchemaV1.self, TestSchemaV2.self] }
    static var stages: [MigrationStage] { [.lightweight(fromVersion: TestSchemaV1.self, toVersion: TestSchemaV2.self)] }
}

enum ThrowingMigrationPlan : SchemaMigrationPlan {
    struct MigrationFailed : Error {}

    static var schemas: [any VersionedSchema.Type] { [TestSchemaV1.self, TestSchemaV2.self] }
    static var stages: [MigrationStage] {
        [.custom(fromVersion: TestSchemaV1.self, toVersion: TestSchemaV2.self, willMigrate: { _ in throw MigrationFailed() }, didMigrate: nil)]
    }
}

extension DataStoreManager.State {
    var isLoaded: Bool {
        guard case .loaded = self else { return false }
        return true
    }
}

enum TestSchemaV3 : VersionedSchema {
    static let versionIdentifier = Schema.Version(3, 0, 0)
    static var models: [any PersistentModel.Type] { [TestSchemaV2.TestItem.self] }
}
