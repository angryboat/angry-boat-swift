public import CloudKit
public import CoreData
public import Foundation
import OSLog

private let logger = Logger(subsystem: "ABSFoundation", category: "CloudSyncStatus")

extension CloudSyncStatus {
    /// The iCloud account state, mirroring `CKAccountStatus` so tests can build one without CloudKit.
    public enum Account : Sendable, Equatable {
        case available
        case noAccount
        case restricted
        case temporarilyUnavailable
        case couldNotDetermine

        public init(_ status: CKAccountStatus) {
            switch status {
            case .available: self = .available
            case .noAccount: self = .noAccount
            case .restricted: self = .restricted
            case .temporarilyUnavailable: self = .temporarilyUnavailable
            case .couldNotDetermine: self = .couldNotDetermine
            @unknown default: self = .couldNotDetermine
            }
        }

        /// Reads the account status of the CloudKit container `identifier`, or of the app's default container when
        /// `identifier` is `nil`. A failed check is ``couldNotDetermine``.
        ///
        /// Only call this from a build with the iCloud entitlement: CloudKit traps without it.
        public static func current(containerIdentifier identifier: String?) async -> Account {
            let container = identifier.map(CKContainer.init(identifier:)) ?? .default()
            do {
                return Account(try await container.accountStatus())
            } catch {
                logger.error("Checking the iCloud account failed: \(error.localizedDescription)")
                return .couldNotDetermine
            }
        }

        /// Identifies the iCloud user signed in to the CloudKit container `identifier`, or to the app's default container
        /// when `identifier` is `nil`. `nil` when the check fails, such as while offline.
        ///
        /// Only call this from a build with the iCloud entitlement: CloudKit traps without it.
        public static func userID(containerIdentifier identifier: String?) async -> String? {
            let container = identifier.map(CKContainer.init(identifier:)) ?? .default()
            do {
                return try await container.userRecordID().recordName
            } catch {
                logger.error("Reading the iCloud user failed: \(error.localizedDescription)")
                return nil
            }
        }
    }

    /// Why the store isn't syncing through iCloud. Declared in the order they're reported when several apply.
    public enum Issue : String, Sendable, CaseIterable {
        /// The CloudKit-backed store failed to open, so this session writes to the same file without CloudKit.
        case localFallback
        /// Signed out of iCloud, or iCloud is turned off for the app.
        case noAccount
        /// Screen Time or device management blocks iCloud.
        case restricted
        /// The account is signed in but needs the user's attention, such as re-entering their password.
        case accountNeedsAttention
        /// iCloud storage is full.
        case quotaExceeded
        /// Sync keeps failing for a reason that isn't one of the others, and not because iCloud can't be reached.
        case syncFailing
        /// CloudKit is off by configuration or for an in-memory store.
        case disabled

        /// The issue a CloudKit error points to, or `nil` for errors that are transient or that the user can't act
        /// on, like a dropped connection.
        public init?(cloudKitError error: any Error) {
            let nsError = error as NSError
            if nsError.domain == CKError.errorDomain,
               let issue = Self.issue(for: CKError.Code(rawValue: nsError.code), userInfo: nsError.userInfo) {
                self = issue
                return
            }
            guard let issue = nsError.underlyingErrors.lazy.compactMap(Issue.init(cloudKitError:)).first else {
                return nil
            }
            self = issue
        }

        private static func issue(for code: CKError.Code?, userInfo: [String: Any]) -> Issue? {
            switch code {
            case .quotaExceeded:
                .quotaExceeded
            case .notAuthenticated:
                .noAccount
            case .accountTemporarilyUnavailable:
                .accountNeedsAttention
            case .managedAccountRestricted:
                .restricted
            case .partialFailure:
                reported(among: (userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: any Error] ?? [:])
                    .values.compactMap(Issue.init(cloudKitError:)))
            default:
                nil
            }
        }

        static func reported(among issues: some Collection<Issue>) -> Issue? {
            allCases.first(where: issues.contains)
        }
    }

    /// Whether the store is syncing through iCloud, and if not, why.
    public enum State : Sendable, Equatable {
        /// The account check hasn't answered yet.
        case checking
        case syncing
        /// The account check failed and no sync error explains anything, so there's nothing to tell the user to fix.
        case unknown
        case notSyncing(Issue)

        /// Problems that keep the store or account from syncing outrank errors reported by sync events.
        public init(mode: DataStoreManager.Mode, account: Account?, eventIssue: Issue?) {
            switch (mode, account) {
            case (.local, _):
                self = .notSyncing(.disabled)
            case (.localFallback, _):
                self = .notSyncing(.localFallback)
            case (.cloudKit, nil):
                self = .checking
            case (.cloudKit, .noAccount):
                self = .notSyncing(.noAccount)
            case (.cloudKit, .restricted):
                self = .notSyncing(.restricted)
            case (.cloudKit, .temporarilyUnavailable):
                self = .notSyncing(.accountNeedsAttention)
            case (.cloudKit, .available):
                self = eventIssue.map(State.notSyncing) ?? .syncing
            case (.cloudKit, .couldNotDetermine):
                self = eventIssue.map(State.notSyncing) ?? .unknown
            }
        }

        public var issue: Issue? {
            guard case .notSyncing(let issue) = self else { return nil }
            return issue
        }
    }

    /// One `NSPersistentCloudKitContainer` setup, import or export, as a value that can cross isolation boundaries.
    public struct Event : Sendable, Equatable {
        public enum Kind : String, Sendable, CaseIterable {
            case setup
            case `import`
            case export
        }

        public let kind: Kind
        /// When the event finished, or `nil` while it's in flight.
        public let endDate: Date?
        public let succeeded: Bool
        /// What the user can do about the failure, when there is something.
        public let issue: Issue?
        /// Whether the failure is expected to pass without anyone fixing anything, like being offline.
        public let isTransient: Bool
        public let errorDescription: String?
        /// The store the event belongs to, or `nil` when it couldn't be told.
        public let storeURL: URL?

        public var isFinished: Bool { endDate != nil }

        public init(
            kind: Kind,
            endDate: Date?,
            succeeded: Bool,
            issue: Issue? = nil,
            isTransient: Bool = false,
            errorDescription: String? = nil,
            storeURL: URL? = nil
        ) {
            self.kind = kind
            self.endDate = endDate
            self.succeeded = succeeded
            self.issue = issue
            self.isTransient = isTransient
            self.errorDescription = errorDescription
            self.storeURL = storeURL
        }

        public init?(_ event: NSPersistentCloudKitContainer.Event, storeURL: URL? = nil) {
            let kind: Kind
            switch event.type {
            case .setup: kind = .setup
            case .import: kind = .import
            case .export: kind = .export
            @unknown default: return nil
            }
            if let error = event.error {
                logger.error("CloudKit \(String(describing: kind), privacy: .public) failed: \(error.localizedDescription)")
            }
            self.init(
                kind: kind,
                endDate: event.endDate,
                succeeded: event.succeeded,
                issue: event.error.flatMap(Issue.init(cloudKitError:)),
                isTransient: event.error.map(Self.isTransient) ?? false,
                errorDescription: event.error?.localizedDescription,
                storeURL: storeURL
            )
        }

        /// Whether `error` means CloudKit couldn't be reached, asked the app to slow down, or was interrupted. A partial
        /// failure is transient only when every item that caused it is.
        static func isTransient(_ error: any Error) -> Bool {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain { return true }
            if nsError.domain == CKError.errorDomain {
                switch CKError.Code(rawValue: nsError.code) {
                case .networkUnavailable, .networkFailure, .serviceUnavailable, .serverResponseLost,
                     .requestRateLimited, .zoneBusy, .operationCancelled:
                    return true
                case .partialFailure:
                    let causes = (nsError.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: any Error] ?? [:])
                        .values.filter { ($0 as? CKError)?.code != .batchRequestFailed }
                    return !causes.isEmpty && causes.allSatisfy(isTransient)
                default:
                    break
                }
            }
            return nsError.underlyingErrors.contains(where: isTransient)
        }

        /// The CloudKit events of the store at `storeURL`, or of every store in the process when it's `nil`. SwiftData
        /// mirrors through an internal `NSPersistentCloudKitContainer`, which still posts them.
        ///
        /// The store doesn't need to exist yet, and observing starts when this is called, so an event posted before
        /// the stream is iterated is still delivered. An event whose store can't be told is kept rather than dropped.
        public static func stream(storeURL: URL? = nil) -> AsyncStream<Event> {
            CloudSyncStatus.notifications(named: NSPersistentCloudKitContainer.eventChangedNotification) { notification in
                guard let cloudKitEvent = notification.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                    as? NSPersistentCloudKitContainer.Event else { return nil }
                let eventStoreURL = (notification.object as? NSPersistentCloudKitContainer)?
                    .persistentStoreCoordinator.persistentStores
                    .first { $0.identifier == cloudKitEvent.storeIdentifier }?
                    .url
                guard let event = Event(cloudKitEvent, storeURL: eventStoreURL), event.belongs(toStoreAt: storeURL) else {
                    return nil
                }
                return event
            }
        }

        func belongs(toStoreAt url: URL?) -> Bool {
            guard let url, let storeURL else { return true }
            return url.standardizedFileURL.resolvingSymlinksInPath() == storeURL.standardizedFileURL.resolvingSymlinksInPath()
        }
    }

    /// Observes `name` from the moment it's called rather than from the first iteration, so nothing posted in between
    /// is lost.
    nonisolated static func notifications<Element: Sendable>(
        named name: Notification.Name,
        bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded,
        _ transform: @escaping @Sendable (Notification) -> Element?
    ) -> AsyncStream<Element> {
        AsyncStream(bufferingPolicy: bufferingPolicy) { continuation in
            nonisolated(unsafe) let observer = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: nil
            ) { notification in
                guard let element = transform(notification) else { return }
                continuation.yield(element)
            }
            continuation.onTermination = { _ in
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }

    /// The most recent sync event that failed.
    public struct Failure : Sendable, Equatable {
        public let kind: Event.Kind
        public let date: Date
        public let issue: Issue?
        /// CloudKit's description of the error, when the event carried one.
        public let message: String?

        public init(kind: Event.Kind, date: Date, issue: Issue?, message: String?) {
            self.kind = kind
            self.date = date
            self.issue = issue
            self.message = message
        }
    }
}
