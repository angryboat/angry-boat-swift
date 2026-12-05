import Foundation

extension ICloudStatus {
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
    /// not the expected path. An account that is temporarily unavailable or couldn't be checked keeps waiting, since
    /// an import may still land.
    ///
    /// - Parameters:
    ///   - timeout: How long to wait before giving up.
    ///   - fetchAccount: Reads the current iCloud account, such as ``Account/current(containerIdentifier:)``.
    ///   - events: The sync events to watch. Subscribed before the account check so an import that lands while it's
    ///     in flight still counts.
    nonisolated public static func waitForInitialImport(
        timeout: Duration = .seconds(30),
        fetchAccount: @escaping @Sendable () async -> Account,
        events: @escaping @Sendable () -> AsyncStream<Event> = Event.stream
    ) async -> InitialImport {
        let events = events()
        return await withTaskGroup(of: InitialImport.self) { group in
            group.addTask {
                async let imported = importCompleted(events)
                switch await fetchAccount() {
                case .noAccount, .restricted:
                    return .noAccount
                case .available, .temporarilyUnavailable, .couldNotDetermine:
                    return await imported ? .imported : .timedOut
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return .timedOut
            }
            let result = await group.next() ?? .timedOut
            group.cancelAll()
            return result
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
