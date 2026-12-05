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
///         .environment(iCloudStatus)
///         .task { await iCloudStatus.observe() }
/// ```
///
/// ``state`` says what, if anything, keeps the store from syncing. ``lastImport``, ``lastExport`` and ``lastFailure``
/// describe the sync activity itself, for a settings screen.
@MainActor
@Observable
public final class ICloudStatus {
    public let mode: DataStoreManager.Mode

    /// The iCloud account, or `nil` until the first check answers. Never checked unless ``mode`` is
    /// ``DataStoreManager/Mode/cloudKit``.
    public private(set) var account: Account?

    /// When the last successful import finished. Kept in `UserDefaults` because events are process-local, so without
    /// it a relaunch looks like sync never happened.
    public private(set) var lastImport: Date?

    /// When the last successful export finished, kept like ``lastImport``.
    public private(set) var lastExport: Date?

    /// The most recent failed event, cleared by the next one that succeeds.
    public private(set) var lastFailure: Failure?

    private var eventIssues: [Event.Kind: Issue] = [:]

    @ObservationIgnored private let fetchAccount: @Sendable () async -> Account
    @ObservationIgnored private let defaults: UserDefaults?

    private static let lastImportKey = "ICloudStatus.lastImport"
    private static let lastExportKey = "ICloudStatus.lastExport"

    /// Creates a status that reads the account with `fetchAccount`, which is only called when `mode` is
    /// ``DataStoreManager/Mode/cloudKit``, so builds without the iCloud entitlement never touch CloudKit.
    ///
    /// - Parameters:
    ///   - mode: How the store was opened.
    ///   - defaults: Where ``lastImport`` and ``lastExport`` are kept across launches, or `nil` to keep them in memory.
    ///   - fetchAccount: Reads the current iCloud account.
    public init(
        mode: DataStoreManager.Mode,
        defaults: UserDefaults? = .standard,
        fetchAccount: @escaping @Sendable () async -> Account
    ) {
        self.mode = mode
        self.defaults = defaults
        self.fetchAccount = fetchAccount
        self.lastImport = defaults?.object(forKey: Self.lastImportKey) as? Date
        self.lastExport = defaults?.object(forKey: Self.lastExportKey) as? Date
    }

    /// Creates a status that reads the account of the container `cloudKit` names.
    public convenience init(
        mode: DataStoreManager.Mode,
        cloudKit: DataStoreManager.Configuration.CloudKit,
        defaults: UserDefaults? = .standard
    ) {
        let identifier: String? = switch cloudKit {
        case .container(let identifier): identifier
        case .automatic, .disabled: nil
        }
        self.init(mode: cloudKit == .disabled ? .local : mode, defaults: defaults) {
            await Account.current(containerIdentifier: identifier)
        }
    }

    /// Creates a status for the store `dataStore` opened, or `nil` until it has loaded one.
    public convenience init?(dataStore: DataStoreManager, defaults: UserDefaults? = .standard) {
        guard let mode = dataStore.mode else { return nil }
        self.init(mode: mode, cloudKit: dataStore.configuration.cloudKit, defaults: defaults)
    }

    public var state: State {
        State(mode: mode, account: account, eventIssue: Issue.reported(among: eventIssues.values))
    }

    /// Checks the account, then follows account changes and sync events until cancelled. Returns at once unless
    /// ``mode`` is ``DataStoreManager/Mode/cloudKit``.
    public func observe() async {
        guard mode == .cloudKit else { return }
        async let accountChanges: Void = followAccount()
        async let syncEvents: Void = followSyncEvents(Event.stream())
        _ = await (accountChanges, syncEvents)
    }

    private func followAccount() async {
        await refreshAccount()
        for await _ in NotificationCenter.default.notifications(named: .CKAccountChanged).map({ _ in () }) {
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
    }

    /// Errors from the previous account say nothing about the new one.
    func accountChanged() async {
        eventIssues = [:]
        lastFailure = nil
        await refreshAccount()
    }

    /// A success clears that kind of event's issue. A failure CloudKit may recover from on its own leaves the last
    /// known issue in place.
    func record(_ event: Event) {
        guard let endDate = event.endDate else { return }
        guard event.succeeded else {
            lastFailure = Failure(kind: event.kind, date: endDate, issue: event.issue, message: event.errorDescription)
            if let issue = event.issue {
                eventIssues[event.kind] = issue
            }
            return
        }
        eventIssues[event.kind] = nil
        lastFailure = nil
        switch event.kind {
        case .import:
            lastImport = endDate
            defaults?.set(endDate, forKey: Self.lastImportKey)
        case .export:
            lastExport = endDate
            defaults?.set(endDate, forKey: Self.lastExportKey)
        case .setup:
            break
        }
    }
}

#if DEBUG
extension ICloudStatus {
    /// Builds a status frozen in an arbitrary state, for previews.
    public static func fixture(
        mode: DataStoreManager.Mode = .cloudKit,
        account: Account? = .available,
        eventIssue: Issue? = nil,
        lastImport: Date? = nil,
        lastExport: Date? = nil,
        lastFailure: Failure? = nil
    ) -> ICloudStatus {
        let status = ICloudStatus(mode: mode, defaults: nil) { account ?? .couldNotDetermine }
        status.account = account
        status.eventIssues = eventIssue.map { [.export: $0] } ?? [:]
        status.lastImport = lastImport
        status.lastExport = lastExport
        status.lastFailure = lastFailure
        return status
    }
}
#endif
