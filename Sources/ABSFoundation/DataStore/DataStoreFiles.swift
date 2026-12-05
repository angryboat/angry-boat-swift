import CoreData
import Foundation
import OSLog
import SwiftData

enum DataStoreFiles {
    static let logger = Logger(subsystem: "com.angryboat.ABSFoundation", category: "DataStore")

    static let backupInfix = ".corrupt-"

    /// SwiftData hides the underlying Core Data error behind an opaque `SwiftDataError`, so the store is probed directly.
    static func recovery(forStoreAt storeURL: URL, knownSchemas: [any VersionedSchema.Type]) -> DataStoreManager.Recovery {
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return .retry }

        let metadata: [String: Any]
        do {
            metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(type: .sqlite, at: storeURL)
        } catch {
            return isCorruption(error) ? .reset : .retry
        }

        let compatibleModel = knownSchemas.lazy
            .compactMap { NSManagedObjectModel.makeManagedObjectModel(for: Schema(versionedSchema: $0)) }
            .first { $0.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata) }
        guard let compatibleModel else {
            return isWrittenByNewerSchema(metadata, knownSchemas: knownSchemas) ? .updateApp : .reset
        }

        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: compatibleModel)
        do {
            let store = try coordinator.addPersistentStore(type: .sqlite, at: storeURL, options: [
                NSReadOnlyPersistentStoreOption: true,
                NSPersistentHistoryTrackingKey: true,
            ])
            try? coordinator.remove(store)
            let version = compatibleModel.versionIdentifiers.map { "\($0)" }.joined(separator: ", ")
            logger.error("The store opens with schema \(version, privacy: .public) yet failed to load, so its migration is likely failing")
            return .retry
        } catch {
            return isCorruption(error) ? .reset : .retry
        }
    }

    private static let corruptSQLiteCodes: Set<Int> = [11, 26]

    private static let corruptCocoaCodes: Set<Int> = [
        NSFileReadCorruptFileError,
        NSPersistentStoreIncompatibleVersionHashError,
        NSPersistentStoreIncompatibleSchemaError,
    ]

    private static func isWrittenByNewerSchema(_ metadata: [String: Any], knownSchemas: [any VersionedSchema.Type]) -> Bool {
        guard let newestKnown = knownSchemas.map({ $0.versionIdentifier }).max() else { return false }
        return storeVersions(in: metadata).contains { $0 > newestKnown }
    }

    static func storeVersions(in metadata: [String: Any]) -> [Schema.Version] {
        let identifiers: [Any] = switch metadata[NSStoreModelVersionIdentifiersKey] {
        case let array as [Any]: array
        case let set as Set<AnyHashable>: Array(set)
        default: []
        }
        return identifiers.compactMap { identifier in
            let parts = "\(identifier)".split(separator: ".").compactMap { Int($0) }
            guard parts.count == 3 else { return nil }
            return Schema.Version(parts[0], parts[1], parts[2])
        }
    }

    static func isCorruption(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSSQLiteErrorDomain, corruptSQLiteCodes.contains(nsError.code) {
            return true
        }
        if let sqliteCode = nsError.userInfo[NSSQLiteErrorDomain] as? Int, corruptSQLiteCodes.contains(sqliteCode) {
            return true
        }
        if nsError.domain == NSCocoaErrorDomain, corruptCocoaCodes.contains(nsError.code) {
            return true
        }
        return nsError.underlyingErrors.contains(where: isCorruption)
    }

    /// Rolls moves back on failure so a stale WAL never ends up beside a fresh store. Always keeps at least the new
    /// backup, whatever `kept` says.
    @discardableResult
    static func backUpStore(at storeURL: URL, date: Date = .now, keeping kept: Int) throws -> URL? {
        let fileManager = FileManager.default
        let storeFiles = fileURLs(for: storeURL).filter { fileManager.fileExists(atPath: $0.path) }
        guard !storeFiles.isEmpty else { return nil }

        let stamp = date.formatted(
            .iso8601.year().month().day().dateSeparator(.omitted)
                .dateTimeSeparator(.standard)
                .time(includingFractionalSeconds: true).timeSeparator(.omitted)
                .timeZone(separator: .omitted)
        )
        let backupURL = try makeBackupDirectory(named: storeURL.path + backupInfix + stamp)

        var moved: [(from: URL, to: URL)] = []
        do {
            for file in storeFiles {
                let destination = backupURL.appendingPathComponent(file.lastPathComponent)
                try fileManager.moveItem(at: file, to: destination)
                moved.append((file, destination))
            }
        } catch {
            var stranded = false
            for (from, to) in moved.reversed() {
                do {
                    try fileManager.moveItem(at: to, to: from)
                } catch {
                    stranded = true
                    logger.fault("Moving \(to.lastPathComponent, privacy: .public) back failed, so it is left in \(backupURL.lastPathComponent, privacy: .public): \(error.localizedDescription)")
                }
            }
            if !stranded {
                try? fileManager.removeItem(at: backupURL)
            }
            throw error
        }

        logger.notice("Backed up the store to \(backupURL.lastPathComponent, privacy: .public)")

        do {
            for backup in try backupURLs(for: storeURL).dropFirst(max(kept, 1)) {
                try fileManager.removeItem(at: backup)
            }
        } catch {
            logger.error("Pruning store backups failed: \(error.localizedDescription)")
        }

        return backupURL
    }

    /// A fixed-width numeric suffix sorts after the bare name and in numeric order, so backups made in the same
    /// millisecond keep their order.
    private static func makeBackupDirectory(named name: String) throws -> URL {
        var candidate = URL(fileURLWithPath: name)
        var attempt = 1
        while true {
            do {
                try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: false)
                return candidate
            } catch CocoaError.fileWriteFileExists {
                attempt += 1
                candidate = URL(fileURLWithPath: name + String(format: "-%04d", attempt))
            }
        }
    }

    static func backupURLs(for storeURL: URL) throws -> [URL] {
        let prefix = storeURL.lastPathComponent + backupInfix
        return try FileManager.default
            .contentsOfDirectory(at: storeURL.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private static func fileURLs(for storeURL: URL) -> [URL] {
        ["", "-wal", "-shm"].map { URL(fileURLWithPath: storeURL.path + $0) }
    }
}
