import Foundation
public import SwiftData

extension DataStoreManager {
    /// Describes the SwiftData store a ``DataStoreManager`` opens.
    ///
    /// Apps usually build one in code and then call ``applyingLaunchArguments(_:)`` so UI tests can switch to an
    /// in-memory store, turn off CloudKit, or simulate failures from the launch arguments.
    public struct Configuration : Sendable {
        /// Whether the store syncs through CloudKit.
        public enum CloudKit : Sendable, Equatable {
            case disabled
            /// Uses the first iCloud container in the app's entitlements.
            case automatic
            /// Uses the iCloud container with this identifier, such as `iCloud.com.example.App`.
            case container(String)
        }

        /// Fakes an outcome without touching the store, for exercising failure and fallback UI in tests.
        public enum Simulation : Sendable, Equatable {
            /// Loading fails with a ``DataStoreManager/Recovery/reset`` recovery. ``DataStoreManager/reset()`` clears it.
            case failure
            /// Opens the store without CloudKit and reports ``DataStoreManager/Mode/localFallback``.
            case localFallback
        }

        /// The launch arguments ``applyingLaunchArguments(_:)`` reads.
        public enum LaunchArgument {
            /// Sets ``isStoredInMemoryOnly``.
            public static let inMemory = "--in-memory-database"
            /// Sets ``cloudKit`` to ``CloudKit/disabled``.
            public static let disableCloudKit = "--disable-cloudkit"
            /// Sets ``simulation`` to ``Simulation/failure``. Wins over ``simulateLocalFallback``.
            public static let simulateStoreFailure = "--simulate-store-failure"
            /// Sets ``simulation`` to ``Simulation/localFallback``.
            public static let simulateLocalFallback = "--simulate-local-fallback"
        }

        /// The newest schema, which the store is migrated to on open.
        public var versionedSchema: any VersionedSchema.Type
        /// Migrates older stores to ``versionedSchema``. Its schemas are also what a failed store is checked against:
        /// a store matching none of them gets a ``DataStoreManager/Recovery/reset`` recovery. Without a plan, only
        /// ``versionedSchema`` counts as known.
        public var migrationPlan: (any SchemaMigrationPlan.Type)?
        /// Where the SQLite store lives. Its `-wal` and `-shm` files and ``DataStoreManager/reset()`` backups sit
        /// beside it. Ignored when ``isStoredInMemoryOnly`` is set.
        public var storeURL: URL
        public var cloudKit: CloudKit
        /// Opens a fresh in-memory store on every load, with CloudKit off whatever ``cloudKit`` says.
        public var isStoredInMemoryOnly: Bool
        /// How many backups ``DataStoreManager/reset()`` keeps beside the store. At least one is always kept.
        public var backupsKept: Int
        public var simulation: Simulation?

        /// - Parameters:
        ///   - versionedSchema: The newest schema, which the store is migrated to on open.
        ///   - migrationPlan: Migrates older stores to `versionedSchema`, and lists the schemas a failed store can be
        ///     recovered from without a reset.
        ///   - storeURL: Where the SQLite store lives. Defaults to SwiftData's default location.
        ///   - cloudKit: Whether the store syncs through CloudKit.
        ///   - isStoredInMemoryOnly: Opens an in-memory store instead of the one at `storeURL`.
        ///   - backupsKept: How many backups ``DataStoreManager/reset()`` keeps beside the store.
        ///   - simulation: Fakes a failure or local fallback, for tests.
        public init(
            versionedSchema: any VersionedSchema.Type,
            migrationPlan: (any SchemaMigrationPlan.Type)? = nil,
            storeURL: URL = URL.applicationSupportDirectory.appending(path: "default.store"),
            cloudKit: CloudKit = .automatic,
            isStoredInMemoryOnly: Bool = false,
            backupsKept: Int = 3,
            simulation: Simulation? = nil
        ) {
            self.versionedSchema = versionedSchema
            self.migrationPlan = migrationPlan
            self.storeURL = storeURL
            self.cloudKit = cloudKit
            self.isStoredInMemoryOnly = isStoredInMemoryOnly
            self.backupsKept = backupsKept
            self.simulation = simulation
        }

        /// Applies the ``LaunchArgument`` flags present in `arguments`.
        public func applyingLaunchArguments(_ arguments: [String] = CommandLine.arguments) -> Self {
            var configuration = self
            if arguments.contains(LaunchArgument.inMemory) {
                configuration.isStoredInMemoryOnly = true
            }
            if arguments.contains(LaunchArgument.disableCloudKit) {
                configuration.cloudKit = .disabled
            }
            if arguments.contains(LaunchArgument.simulateStoreFailure) {
                configuration.simulation = .failure
            } else if arguments.contains(LaunchArgument.simulateLocalFallback) {
                configuration.simulation = .localFallback
            }
            return configuration
        }

        var usesCloudKit: Bool {
            !isStoredInMemoryOnly && cloudKit != .disabled
        }

        var knownSchemas: [any VersionedSchema.Type] {
            migrationPlan?.schemas ?? [versionedSchema]
        }

        func makeContainer(cloudKitEnabled: Bool) throws -> ModelContainer {
            let schema = Schema(versionedSchema: versionedSchema)
            let modelConfiguration = if isStoredInMemoryOnly {
                ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
            } else {
                ModelConfiguration(schema: schema, url: storeURL, cloudKitDatabase: cloudKitEnabled ? cloudKit.database : .none)
            }
            return try ModelContainer(for: schema, migrationPlan: migrationPlan, configurations: modelConfiguration)
        }
    }
}

extension DataStoreManager.Configuration.CloudKit {
    var database: ModelConfiguration.CloudKitDatabase {
        switch self {
        case .disabled: .none
        case .automatic: .automatic
        case .container(let identifier): .private(identifier)
        }
    }
}
