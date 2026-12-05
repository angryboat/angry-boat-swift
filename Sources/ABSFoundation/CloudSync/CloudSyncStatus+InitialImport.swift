import Foundation
import Synchronization

extension CloudSyncStatus {
    /// How waiting for the first CloudKit import ended.
    public enum InitialImport : Sendable, Equatable {
        /// An import finished successfully: the one case where an empty store really means an empty account.
        case imported
        /// The account is signed out or restricted, so nothing will ever be imported and the local store is all
        /// there is.
        case noAccount
        /// Neither an import nor a verdict on the account arrived in time, so an empty store proves nothing.
        case timedOut
    }

    /// Waits for the first CloudKit import to finish, so a caller can tell an empty account from one that hasn't
    /// synced yet, such as before seeding onboarding data.
    ///
    /// Nothing guarantees an event ever arrives (a device with no network stays silent), so `timeout` is the floor,
    /// not the expected path. It holds even if `fetchAccount` never returns. An account that is temporarily
    /// unavailable or couldn't be checked keeps waiting, since an import may still land.
    ///
    /// Only events posted after `events` was created count. Create it before loading the store so an import that
    /// finishes during the load isn't missed:
    ///
    /// ```swift
    /// let events = CloudSyncStatus.Event.stream(storeURL: dataStore.configuration.storeURL)
    /// await dataStore.load()
    /// let initialImport = await CloudSyncStatus.waitForInitialImport(fetchAccount: fetch, events: events)
    /// ```
    ///
    /// - Parameters:
    ///   - timeout: How long to wait before giving up.
    ///   - fetchAccount: Reads the current iCloud account, such as ``Account/current(containerIdentifier:)``.
    ///   - events: The sync events to watch. Scope them to the store with ``Event/stream(storeURL:)`` when the app
    ///     has more than one, or another store's import ends the wait.
    nonisolated public static func waitForInitialImport(
        timeout: Duration = .seconds(30),
        fetchAccount: @escaping @Sendable () async -> Account,
        events: AsyncStream<Event> = Event.stream()
    ) async -> InitialImport {
        let outcome = FirstOutcome()
        let racers = [
            Task { outcome.resolve(await initialImport(events: events, fetchAccount: fetchAccount)) },
            Task {
                try? await Task.sleep(for: timeout)
                outcome.resolve(.timedOut)
            },
        ]
        let result = await withTaskCancellationHandler {
            await outcome.value
        } onCancel: {
            outcome.resolve(.timedOut)
        }
        racers.forEach { $0.cancel() }
        return result
    }

    nonisolated private static func initialImport(
        events: AsyncStream<Event>,
        fetchAccount: @Sendable () async -> Account
    ) async -> InitialImport {
        async let imported = importCompleted(events)
        switch await fetchAccount() {
        case .noAccount, .restricted:
            return .noAccount
        case .available, .temporarilyUnavailable, .couldNotDetermine:
            return await imported ? .imported : .timedOut
        }
    }

    /// An import that ended in failure never read the account, so it proves nothing about it being empty.
    nonisolated static func importCompleted(_ events: AsyncStream<Event>) async -> Bool {
        for await event in events where event.kind == .import && event.isFinished && event.succeeded {
            return true
        }
        return false
    }
}

/// Hands back the first result resolved, without waiting for whatever produces the others to finish.
private final class FirstOutcome : Sendable {
    private enum State {
        case waiting(CheckedContinuation<CloudSyncStatus.InitialImport, Never>?)
        case resolved(CloudSyncStatus.InitialImport)
    }

    private let state = Mutex(State.waiting(nil))

    var value: CloudSyncStatus.InitialImport {
        get async {
            await withCheckedContinuation { continuation in
                let resolved: CloudSyncStatus.InitialImport? = state.withLock { state in
                    switch state {
                    case .waiting:
                        state = .waiting(continuation)
                        return nil
                    case .resolved(let result):
                        return result
                    }
                }
                if let resolved {
                    continuation.resume(returning: resolved)
                }
            }
        }
    }

    func resolve(_ result: CloudSyncStatus.InitialImport) {
        let continuation = state.withLock { state -> CheckedContinuation<CloudSyncStatus.InitialImport, Never>? in
            guard case .waiting(let continuation) = state else { return nil }
            state = .resolved(result)
            return continuation
        }
        continuation?.resume(returning: result)
    }
}
