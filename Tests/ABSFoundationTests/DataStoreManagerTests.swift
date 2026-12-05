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
    func `loading a new store opens it locally`() throws {
        let manager = DataStoreManager(configuration: configuration())

        manager.load()

        let container = try #require(manager.container)
        container.mainContext.insert(TestItem(name: "one"))
        try container.mainContext.save()
        #expect(manager.mode == .local)
        #expect(manager.failure == nil)
    }

    @Test
    func `a store that isn't a database fails with a reset that opens a fresh store`() throws {
        try Data(repeating: 0x41, count: 8_192).write(to: storeURL)
        let manager = DataStoreManager(configuration: configuration())

        manager.load()
        #expect(manager.failure?.recovery == .reset)

        manager.reset()
        #expect(manager.container != nil)
        #expect(try manager.backupURLs().count == 1)
    }

    @Test
    func `a store matching no known schema is reset`() throws {
        try makeStore(schema: Schema([UnrelatedModel.self]))

        #expect(DataStoreFiles.recovery(forStoreAt: storeURL, knownSchemas: [TestSchemaV1.self]) == .reset)
    }

    @Test
    func `a simulated failure resets into a working store`() throws {
        let manager = DataStoreManager(configuration: configuration(simulation: .failure))

        manager.load()
        #expect(manager.failure?.recovery == .reset)

        manager.reset()
        #expect(manager.container != nil)
        #expect(manager.configuration.simulation == nil)
    }

    @Test
    func `a simulated local fallback reports it`() {
        let manager = DataStoreManager(configuration: configuration(simulation: .localFallback))

        manager.load()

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
    func `saved data is there on the next load`() throws {
        do {
            let manager = DataStoreManager(configuration: configuration())
            manager.load()
            let container = try #require(manager.container)
            container.mainContext.insert(TestItem(name: "kept"))
            try container.mainContext.save()
        }

        let reopened = DataStoreManager(configuration: configuration())
        reopened.load()
        let container = try #require(reopened.container)

        #expect(try container.mainContext.fetch(FetchDescriptor<TestItem>()).map(\.name) == ["kept"])
    }

    @Test
    func `an in-memory store is local and leaves the store file alone`() {
        var configuration = configuration()
        configuration.cloudKit = .automatic
        configuration.isStoredInMemoryOnly = true
        let manager = DataStoreManager(configuration: configuration)

        manager.load()

        #expect(manager.mode == .local)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
    }

    @Test
    func `an older store is migrated by the migration plan`() throws {
        try makeStore(schema: Schema(versionedSchema: TestSchemaV1.self))
        let configuration = DataStoreManager.Configuration(
            versionedSchema: TestSchemaV2.self,
            migrationPlan: TestMigrationPlan.self,
            storeURL: storeURL,
            cloudKit: .disabled
        )
        let manager = DataStoreManager(configuration: configuration)

        manager.load()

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
    func `resetting keeps only the configured number of backups`() throws {
        var configuration = configuration()
        configuration.backupsKept = 2
        for _ in 0..<3 {
            try Data(repeating: 0x41, count: 8_192).write(to: storeURL)
            let manager = DataStoreManager(configuration: configuration)
            manager.load()
            #expect(manager.failure?.recovery == .reset)
            manager.reset()
            #expect(manager.container != nil)
            try FileManager.default.removeItem(at: storeURL)
        }

        #expect(try DataStoreManager(configuration: configuration).backupURLs().count == 2)
    }

    @Test
    func `a failed backup leaves the store in place and asks for a reset again`() throws {
        try Data(repeating: 0x41, count: 8_192).write(to: storeURL)
        let directory = storeURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        let manager = DataStoreManager(configuration: configuration())

        manager.reset()

        #expect(manager.failure?.recovery == .reset)
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        #expect(try manager.backupURLs().isEmpty)
    }

    @Test
    func `resetting an in-memory store makes no backup`() throws {
        var configuration = configuration()
        configuration.isStoredInMemoryOnly = true
        let manager = DataStoreManager(configuration: configuration)

        manager.reset()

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
