import Foundation
import OSLog
public import SwiftData

/// Opens a SwiftData store and keeps one that won't open from taking the app down with it.
///
/// Loading never throws. A CloudKit-backed store that fails to open is opened again without CloudKit and reported
/// as ``Mode/localFallback``. When that also fails, the manager moves to ``State/failed(_:)`` with a ``Recovery``
/// that says what is safe to offer the user:
///
/// - ``Recovery/retry``: the failure may be temporary, such as a full disk or file protection while the device is
///   locked, so call ``load()`` again. The data is untouched.
/// - ``Recovery/reset``: the store is unreadable or matches no schema in the migration plan, so call ``reset()`` to
///   move it into a backup beside the store and open a fresh one.
/// - ``Recovery/updateApp``: a newer version of the app wrote the store, so ask the user to update. The data is
///   untouched.
///
/// SwiftData reports load failures as an opaque `SwiftDataError`, so the recovery is decided by probing the store
/// file with Core Data rather than by reading the error.
///
/// ```swift
/// @State private var dataStore = DataStoreManager(configuration: .init(
///     versionedSchema: SchemaV2.self,
///     migrationPlan: MigrationPlan.self,
///     storeURL: .documentsDirectory.appending(path: "app.sqlite")
/// ).applyingLaunchArguments())
///
/// var body: some Scene {
///     WindowGroup {
///         switch dataStore.state {
///         case .unloaded:
///             ProgressView().task { await dataStore.load() }
///         case .loaded(let container, _):
///             ContentView().modelContainer(container)
///         case .failed(let failure):
///             FailureView(
///                 failure: failure,
///                 retry: { Task { await dataStore.load() } },
///                 reset: { Task { await dataStore.reset() } }
///             )
///         }
///     }
/// }
/// ```
@MainActor
@Observable
public final class DataStoreManager {
    /// Whether the opened store syncs through CloudKit.
    public enum Mode : Sendable, Equatable {
        /// Opened with CloudKit sync, which runs whenever the iCloud account allows it.
        case cloudKit
        /// The CloudKit-backed store failed to open, so the same file was opened without CloudKit. Changes stay in its
        /// persistent history for CloudKit to export once a later launch opens it with CloudKit again.
        case localFallback
        /// CloudKit is off by configuration: ``Configuration/CloudKit/disabled`` or an in-memory store.
        case local
    }

    /// How to recover from a store that failed to load.
    public enum Recovery : Sendable, Equatable {
        /// The failure may be temporary, so loading again with ``DataStoreManager/load()`` is safe and keeps the data.
        ///
        /// A migration that fails the same way on every load, such as a custom stage that throws, also gets this
        /// recovery: the store itself is readable, so resetting it would throw away good data to work around a bug.
        /// The log says when this is the likely cause.
        case retry
        /// The store is unreadable or matches no known schema, so ``DataStoreManager/reset()`` moves it aside for a
        /// fresh one.
        case reset
        /// A newer version of the app wrote the store, with a schema newer than any this version knows. The data is
        /// untouched: ask the user to update the app rather than offering ``DataStoreManager/reset()``.
        case updateApp
    }

    /// Why the store failed to load, and how to recover.
    public struct Failure : Sendable, Equatable {
        /// The localized description of the error that failed the load. When the CloudKit-backed store and the local
        /// retry both fail, this is the first error, since that one explains what went wrong.
        public let message: String
        public let recovery: Recovery

        public init(message: String, recovery: Recovery) {
            self.message = message
            self.recovery = recovery
        }
    }

    public enum State : Sendable {
        /// Nothing has been loaded yet.
        case unloaded
        case loaded(ModelContainer, Mode)
        case failed(Failure)
    }

    public private(set) var state: State = .unloaded

    /// The configuration the next ``load()`` uses. ``reset()`` clears a ``Configuration/Simulation/failure``
    /// simulation so the fresh store can open.
    public private(set) var configuration: Configuration

    @ObservationIgnored private var loading: Task<State, Never>?

    /// The open container, when ``state`` is ``State/loaded(_:_:)``.
    public var container: ModelContainer? {
        guard case .loaded(let container, _) = state else { return nil }
        return container
    }

    /// How the store was opened, when ``state`` is ``State/loaded(_:_:)``.
    public var mode: Mode? {
        guard case .loaded(_, let mode) = state else { return nil }
        return mode
    }

    /// Why the store failed to load, when ``state`` is ``State/failed(_:)``.
    public var failure: Failure? {
        guard case .failed(let failure) = state else { return nil }
        return failure
    }

    /// Creates a manager in ``State/unloaded``. Call ``load()`` to open the store.
    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    /// Creates a manager that shows `failure` without opening a store, for previews.
    public init(configuration: Configuration, failure: Failure) {
        self.configuration = configuration
        self.state = .failed(failure)
    }

    /// Opens the store off the main actor, migrating it to ``Configuration/versionedSchema``, and returns the new
    /// ``state``.
    ///
    /// Safe to call again after a ``Recovery/retry`` failure. A call made while a load is in flight waits for that
    /// load and returns its result. Once the store is loaded, this returns the current ``state`` without opening it
    /// again: a second container on the same store would compete with the first, so moving from
    /// ``Mode/localFallback`` back to CloudKit takes a relaunch.
    @discardableResult
    public func load() async -> State {
        if case .loaded = state {
            return state
        }
        if let loading {
            return await loading.value
        }
        let configuration = configuration
        let task = Task {
            let state = await Self.open(configuration)
            self.state = state
            loading = nil
            return state
        }
        loading = task
        return await task.value
    }

    /// Moves the store and its WAL/SHM files into a timestamped backup beside it, then opens a fresh store and
    /// returns the new ``state``.
    ///
    /// Only ``Configuration/backupsKept`` backups are kept, newest first. An in-memory store has nothing to back up.
    /// When the backup fails, every file is moved back and the manager fails with a ``Recovery/reset`` recovery.
    ///
    /// Meant for a ``Recovery/reset`` failure. Moving files out from under an open store would leave it writing into
    /// the backup, so a reset while ``state`` is ``State/loaded(_:_:)`` is refused and logged, and one made during a
    /// load waits for that load first. A container from an earlier load must no longer be in use.
    @discardableResult
    public func reset() async -> State {
        if let loading {
            _ = await loading.value
        }
        if case .loaded = state {
            DataStoreFiles.logger.fault("Refused to reset the store while it is open")
            return state
        }
        state = .unloaded
        if !configuration.isStoredInMemoryOnly {
            do {
                try DataStoreFiles.backUpStore(at: configuration.storeURL, keeping: configuration.backupsKept)
            } catch {
                DataStoreFiles.logger.error("Backing up the store failed: \(error.localizedDescription)")
                state = .failed(Failure(message: error.localizedDescription, recovery: .reset))
                return state
            }
        }
        if configuration.simulation == .failure {
            configuration.simulation = nil
        }
        return await load()
    }

    /// The backup folders ``reset()`` made beside ``Configuration/storeURL``, newest first.
    public func backupURLs() throws -> [URL] {
        try DataStoreFiles.backupURLs(for: configuration.storeURL)
    }

    @concurrent
    private nonisolated static func open(_ configuration: Configuration) async -> State {
        let logger = DataStoreFiles.logger
        switch configuration.simulation {
        case .failure:
            return .failed(Failure(message: SimulatedFailure().localizedDescription, recovery: .reset))
        case .localFallback:
            do {
                return .loaded(try configuration.makeContainer(cloudKitEnabled: false), .localFallback)
            } catch {
                return failed(error, configuration)
            }
        case nil:
            break
        }

        do {
            let container = try configuration.makeContainer(cloudKitEnabled: true)
            return .loaded(container, configuration.usesCloudKit ? .cloudKit : .local)
        } catch let primaryError {
            logger.error("Opening the store failed: \(primaryError.localizedDescription)")
            guard configuration.usesCloudKit else {
                return failed(primaryError, configuration)
            }
            do {
                let container = try configuration.makeContainer(cloudKitEnabled: false)
                logger.error("Opened the store with CloudKit disabled")
                return .loaded(container, .localFallback)
            } catch {
                logger.error("Opening the store without CloudKit failed: \(error.localizedDescription)")
                return failed(primaryError, configuration)
            }
        }
    }

    private nonisolated static func failed(_ error: any Error, _ configuration: Configuration) -> State {
        let recovery: Recovery = configuration.isStoredInMemoryOnly
            ? .retry
            : DataStoreFiles.recovery(forStoreAt: configuration.storeURL, knownSchemas: configuration.knownSchemas)
        return .failed(Failure(message: error.localizedDescription, recovery: recovery))
    }
}

private struct SimulatedFailure : LocalizedError {
    var errorDescription: String? {
        "The store was simulated to fail."
    }
}
