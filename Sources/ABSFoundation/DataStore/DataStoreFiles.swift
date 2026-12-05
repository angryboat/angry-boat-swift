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
            .compactMap { NSManagedObjectModel.makeManagedObjectModel(for: $0.models) }
            .first { $0.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata) }
        guard let compatibleModel else { return .reset }

        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: compatibleModel)
        do {
            let store = try coordinator.addPersistentStore(type: .sqlite, at: storeURL, options: [
                NSReadOnlyPersistentStoreOption: true,
                NSPersistentHistoryTrackingKey: true,
            ])
            try? coordinator.remove(store)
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
        NSMigrationMissingSourceModelError,
    ]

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

    /// Rolls moves back on failure so a stale WAL never ends up beside a fresh store.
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
        let backupURL = URL(fileURLWithPath: storeURL.path + backupInfix + stamp)
        try fileManager.createDirectory(at: backupURL, withIntermediateDirectories: false)

        var moved: [(from: URL, to: URL)] = []
        do {
            for file in storeFiles {
                let destination = backupURL.appendingPathComponent(file.lastPathComponent)
                try fileManager.moveItem(at: file, to: destination)
                moved.append((file, destination))
            }
        } catch {
            for (from, to) in moved.reversed() {
                try? fileManager.moveItem(at: to, to: from)
            }
            try? fileManager.removeItem(at: backupURL)
            throw error
        }

        logger.notice("Backed up the store to \(backupURL.lastPathComponent, privacy: .public)")

        do {
            for backup in try backupURLs(for: storeURL).dropFirst(kept) {
                try fileManager.removeItem(at: backup)
            }
        } catch {
            logger.error("Pruning store backups failed: \(error.localizedDescription)")
        }

        return backupURL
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
