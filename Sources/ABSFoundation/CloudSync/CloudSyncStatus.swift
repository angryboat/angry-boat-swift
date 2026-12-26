import CloudKit
public import Foundation
public import Observation

/// Tracks whether a SwiftData store is syncing through iCloud, from how the store was opened, the iCloud account, and
/// the CloudKit sync events.
///
/// Run ``observe()`` for as long as the status should stay current, typically from a `.task` modifier:
///
/// ```swift
/// case .loaded(let container, _):
///     ContentView()
///         .modelContainer(container)
///         .environment(cloudSyncStatus)
///         .task { await cloudSyncStatus.observe() }
/// ```
///
/// ``state`` says what, if anything, keeps the store from syncing. ``lastImport``, ``lastExport`` and ``lastFailure``
/// describe the sync activity itself, for a settings screen.
@MainActor
@Observable
public final class CloudSyncStatus {
    public let mode: DataStoreManager.Mode

    /// The iCloud account, or `nil` until the first check answers and again while an account change is rechecked.
    /// Never checked unless ``mode`` is ``DataStoreManager/Mode/cloudKit``.
    public private(set) var account: Account?

    /// When the last successful import finished. Kept in `UserDefaults` because events are process-local, so without
    /// it a relaunch looks like sync never happened. Forgotten when the account changes, since it described the
    /// previous one, including a change made while the app wasn't running.
    public private(set) var lastImport: Date?

    /// When the last successful export finished, kept like ``lastImport``.
    public private(set) var lastExport: Date?

    /// The most recent failed event, cleared by the next event of the same kind that succeeds. A failed setup is also
    /// cleared by an import or export that succeeds.
    public private(set) var lastFailure: Failure?

    private var eventIssues: [Event.Kind: Issue] = [:]

    /// How many times in a row a kind of event has to fail for no known reason before it's an ``Issue/syncFailing``.
    nonisolated static let failingThreshold = 3

    /// Unexplained failures since the last success. Kept in `defaults` so a relaunch doesn't report a sync that never
    /// works as working until it has failed enough times again.
    @ObservationIgnored private var unexplainedFailures: [Event.Kind: Int] = [:]

    @ObservationIgnored private let fetchAccount: @Sendable () async -> Account
    @ObservationIgnored private let fetchUserID: @Sendable () async -> String?
    @ObservationIgnored private let storeURL: URL?
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored let defaultsKey: String

    private var lastImportKey: String { "\(defaultsKey).lastImport" }
    private var lastExportKey: String { "\(defaultsKey).lastExport" }
    private var userIDKey: String { "\(defaultsKey).userID" }

    nonisolated private static func failuresKey(_ kind: Event.Kind, defaultsKey: String) -> String {
        "\(defaultsKey).unexplainedFailures.\(kind.rawValue)"
    }

    /// Creates a status that reads the account with `fetchAccount`, which is only called when `mode` is
    /// ``DataStoreManager/Mode/cloudKit``, so builds without the iCloud entitlement never touch CloudKit.
    ///
    /// - Parameters:
    ///   - mode: How the store was opened.
    ///   - storeURL: The store whose sync events count, or `nil` to count those of every store in the process.
    ///   - defaults: Where ``lastImport``, ``lastExport`` and the count of repeated failures are kept across launches,
    ///     or `nil` to keep them in memory.
    ///   - defaultsKey: Prefixes the keys in `defaults`. Give each store its own so their histories stay apart.
    ///   - fetchUserID: Identifies the signed-in iCloud user, so an account switched while the app wasn't running
    ///     still forgets the previous account's history. Called only once the account is available; `nil` when it
    ///     can't tell.
    ///   - fetchAccount: Reads the current iCloud account.
    public init(
        mode: DataStoreManager.Mode,
        storeURL: URL? = nil,
        defaults: UserDefaults? = .standard,
        defaultsKey: String = "CloudSyncStatus",
        fetchUserID: @escaping @Sendable () async -> String? = { nil },
        fetchAccount: @escaping @Sendable () async -> Account
    ) {
        self.mode = mode
        self.storeURL = storeURL
        self.defaults = defaults
        self.defaultsKey = defaultsKey
        self.fetchUserID = fetchUserID
        self.fetchAccount = fetchAccount
        self.lastImport = defaults?.object(forKey: "\(defaultsKey).lastImport") as? Date
        self.lastExport = defaults?.object(forKey: "\(defaultsKey).lastExport") as? Date
        for kind in Event.Kind.allCases {
            let count = defaults?.integer(forKey: Self.failuresKey(kind, defaultsKey: defaultsKey)) ?? 0
            unexplainedFailures[kind] = count
            if count >= Self.failingThreshold {
                eventIssues[kind] = .syncFailing
            }
        }
    }

    /// Creates a status that reads the account of the container `cloudKit` names.
    public convenience init(
        mode: DataStoreManager.Mode,
        cloudKit: DataStoreManager.Configuration.CloudKit,
        storeURL: URL? = nil,
        defaults: UserDefaults? = .standard,
        defaultsKey: String = "CloudSyncStatus"
    ) {
        let identifier = Self.containerIdentifier(cloudKit)
        self.init(
            mode: cloudKit == .disabled ? .local : mode,
            storeURL: storeURL,
            defaults: defaults,
            defaultsKey: defaultsKey,
            fetchUserID: { await Account.userID(containerIdentifier: identifier) },
            fetchAccount: { await Account.current(containerIdentifier: identifier) }
        )
    }

    /// Creates a status for the store `dataStore` opened, or `nil` until it has loaded one. It counts only that
    /// store's sync events, and keeps its history under the store's path.
    public convenience init?(dataStore: DataStoreManager, defaults: UserDefaults? = .standard) {
        guard let mode = dataStore.mode else { return nil }
        let storeURL = dataStore.configuration.storeURL
        self.init(
            mode: mode,
            cloudKit: dataStore.configuration.cloudKit,
            storeURL: storeURL,
            defaults: defaults,
            defaultsKey: Self.defaultsKey(forStoreAt: storeURL)
        )
    }

    /// Relative to the home directory because on iOS the app container's path changes when the app updates.
    nonisolated static func defaultsKey(forStoreAt storeURL: URL, home: URL = .homeDirectory) -> String {
        let path = storeURL.standardizedFileURL.resolvingSymlinksInPath().path
        let homePath = home.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let key = path.hasPrefix(homePath) ? String(path.dropFirst(homePath.count)) : path
        return "CloudSyncStatus.\(key)"
    }

    nonisolated static func containerIdentifier(_ cloudKit: DataStoreManager.Configuration.CloudKit) -> String? {
        switch cloudKit {
        case .container(let identifier): identifier
        case .automatic, .disabled: nil
        }
    }

    public var state: State {
        State(mode: mode, account: account, eventIssue: Issue.reported(among: eventIssues.values))
    }

    /// Checks the account, then follows account changes and sync events until cancelled. Returns at once unless
    /// ``mode`` is ``DataStoreManager/Mode/cloudKit``.
    public func observe() async {
        guard mode == .cloudKit else { return }
        async let accountChanges: Void = followAccount()
        async let syncEvents: Void = followSyncEvents(Event.stream(storeURL: storeURL))
        _ = await (accountChanges, syncEvents)
    }

    /// Subscribes before the first check so a change while it's in flight isn't lost. A burst of changes collapses into
    /// one recheck.
    private func followAccount() async {
        let changes = Self.notifications(named: .CKAccountChanged, bufferingPolicy: .bufferingNewest(1)) { _ in () }
        await refreshAccount()
        for await _ in changes {
            await accountChanged()
        }
    }

    func followSyncEvents(_ events: AsyncStream<Event>) async {
        for await event in events {
            record(event)
        }
    }

    func refreshAccount() async {
        account = await fetchAccount()
        guard account == .available, let userID = await fetchUserID() else { return }
        if let previous = defaults?.string(forKey: userIDKey), previous != userID {
            forgetHistory()
        }
        defaults?.set(userID, forKey: userIDKey)
    }

    /// History from the previous account says nothing about the new one, and neither does its status until the recheck
    /// answers.
    func accountChanged() async {
        account = nil
        forgetHistory()
        await refreshAccount()
    }

    private func forgetHistory() {
        eventIssues = [:]
        lastFailure = nil
        Event.Kind.allCases.forEach { setUnexplainedFailures(0, for: $0) }
        lastImport = nil
        lastExport = nil
        defaults?.removeObject(forKey: lastImportKey)
        defaults?.removeObject(forKey: lastExportKey)
    }

    private func setUnexplainedFailures(_ count: Int, for kind: Event.Kind) {
        guard unexplainedFailures[kind, default: 0] != count else { return }
        unexplainedFailures[kind] = count
        let key = Self.failuresKey(kind, defaultsKey: defaultsKey)
        if count == 0 {
            defaults?.removeObject(forKey: key)
        } else {
            defaults?.set(count, forKey: key)
        }
    }

    private func setEventIssue(_ issue: Issue?, for kind: Event.Kind) {
        // The dictionary subscript notifies observers even when the value doesn't change.
        guard eventIssues[kind] != issue else { return }
        eventIssues[kind] = issue
    }

    private func recordFailure(_ event: Event) {
        if let issue = event.issue {
            setUnexplainedFailures(0, for: event.kind)
            setEventIssue(issue, for: event.kind)
            return
        }
        guard !event.isTransient else { return }
        let count = min(unexplainedFailures[event.kind, default: 0] + 1, Self.failingThreshold)
        setUnexplainedFailures(count, for: event.kind)
        if count == Self.failingThreshold {
            setEventIssue(.syncFailing, for: event.kind)
        }
    }

    private func clearFailures(of kind: Event.Kind) {
        setUnexplainedFailures(0, for: kind)
        setEventIssue(nil, for: kind)
        if lastFailure?.kind == kind {
            lastFailure = nil
        }
    }

    /// A success clears that kind of event's issue. An import or export that succeeds clears setup's too: it can't
    /// without a working setup, whose own success usually comes while the store loads, before anything observes it.
    ///
    /// A failure with no known reason leaves the last known issue in place until enough of them in a row show that
    /// something else is wrong. Transient failures neither count towards that nor interrupt it.
    func record(_ event: Event) {
        guard let endDate = event.endDate else { return }
        guard event.succeeded else {
            lastFailure = Failure(kind: event.kind, date: endDate, issue: event.issue, message: event.errorDescription)
            recordFailure(event)
            return
        }
        clearFailures(of: event.kind)
        if event.kind != .setup {
            clearFailures(of: .setup)
        }
        switch event.kind {
        case .import:
            lastImport = endDate
            defaults?.set(endDate, forKey: lastImportKey)
        case .export:
            lastExport = endDate
            defaults?.set(endDate, forKey: lastExportKey)
        case .setup:
            break
        }
    }
}

#if DEBUG
extension CloudSyncStatus {
    /// Builds a status frozen in an arbitrary state, for previews.
    public static func fixture(
        mode: DataStoreManager.Mode = .cloudKit,
        account: Account? = .available,
        eventIssue: Issue? = nil,
        lastImport: Date? = nil,
        lastExport: Date? = nil,
        lastFailure: Failure? = nil
    ) -> CloudSyncStatus {
        let status = CloudSyncStatus(mode: mode, defaults: nil) { account ?? .couldNotDetermine }
        status.account = account
        status.eventIssues = eventIssue.map { [.export: $0] } ?? [:]
        status.lastImport = lastImport
        status.lastExport = lastExport
        status.lastFailure = lastFailure
        return status
    }
}
#endif
