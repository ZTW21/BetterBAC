import CloudKit
import Foundation

/// One private, app-specific zone gives us incremental reads, atomic batches
/// and a way to remove the journal without touching any other iCloud data.
actor CloudKitJournal: JournalCloud {
    private let zone = CKRecordZone.ID(zoneName: "PourTimeJournal", ownerName: CKCurrentUserDefaultName)
    // The private default zone survives deletion of the journal. This record
    // holds only a random removal ID, never journal content.
    private let removalMarker = CKRecord.ID(recordName: "PourTimeJournalRemoval")
    private lazy var container = CKContainer.default()
    private var database: CKDatabase { container.privateCloudDatabase }
    private var identity: (token: any NSCoding & NSCopying & NSObjectProtocol, archive: Data)?

    func observedIdentity() throws -> Data {
        guard let token = FileManager.default.ubiquityIdentityToken else { throw SyncFailure.unavailable }
        if let identity, identity.token.isEqual(token) { return identity.archive }
        let archive = try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false)
        identity = (token, archive)
        return archive
    }

    func account(for observed: Data) async throws -> String {
        try await perform {
            try checkIdentity()
            guard identity?.archive == observed,
                  FileManager.default.url(forUbiquityContainerIdentifier: nil) != nil else {
                throw SyncFailure.unavailable
            }
            try checkIdentity()
            let status = try await container.accountStatus()
            if status == .temporarilyUnavailable || status == .couldNotDetermine {
                throw SyncFailure.temporary(code: CKError.Code.accountTemporarilyUnavailable.rawValue)
            }
            guard status == .available else { throw SyncFailure.unavailable }
            try checkIdentity()
            let id = try await container.userRecordID()
            try checkIdentity()
            return id.recordName
        }
    }

    private func checkIdentity() throws {
        try Task.checkCancellation()
        guard let identity, identity.token.isEqual(FileManager.default.ubiquityIdentityToken) else {
            throw SyncFailure.unavailable
        }
    }

    private func verify(_ account: String) async throws {
        try checkIdentity()
        let current = try await container.userRecordID()
        try checkIdentity()
        guard current.recordName == account else { throw SyncFailure.differentAccount }
    }

    private func marker() async throws -> CKRecord? {
        do {
            return try await database.record(for: removalMarker)
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    private func verify(_ access: JournalAccess) async throws {
        try await verify(access.account)
        let record = try await marker()
        try checkIdentity()
        let removalID = try record.map { marker -> UUID in
            guard let bytes = marker["payload"] as? Data else { throw PersistenceError.invalidRecords }
            return try JSONDecoder().decode(UUID.self, from: bytes)
        }
        try access.checkRemoval(removalID)
    }

    func changes(for access: JournalAccess, since token: Data?) async throws -> JournalChanges {
        try await perform {
            try await verify(access)
            if token == nil {
                _ = try await database.save(CKRecordZone(zoneID: zone))
                try await verify(access)
            }
            let cursor = token.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }
            do {
                return try await readChanges(from: cursor)
            } catch let error as CKError where error.code == .changeTokenExpired {
                return try await readChanges(from: nil)
            }
        }
    }

    private func readChanges(from cursor: CKServerChangeToken?) async throws -> JournalChanges {
        try checkIdentity()
        let page = try await database.recordZoneChanges(inZoneWith: zone, since: cursor, resultsLimit: 200)
        try checkIdentity()
        var records: [String: JournalRecord] = [:]
        for (id, result) in page.modificationResultsByID {
            records[id.recordName] = try decode(result.get().record)
        }
        for deletion in page.deletions {
            let key = deletion.recordID.recordName
            let revision = JournalRevision(time: Date(), nonce: UUID(), deleted: true)
            records[key] = JournalRecord(key: key, revision: revision, value: nil)
        }
        let token = try NSKeyedArchiver.archivedData(withRootObject: page.changeToken, requiringSecureCoding: true)
        return JournalChanges(records: Array(records.values), token: token, moreComing: page.moreComing)
    }

    func save(_ records: [JournalRecord], for access: JournalAccess) async throws {
        try await perform {
            try await verify(access)
            let changes = Dictionary(uniqueKeysWithValues: records.map { ($0.key, $0) })
            let keys = Set(changes.keys).union(records.compactMap(\.parentKey))
            let ids = keys.map { CKRecord.ID(recordName: $0, zoneID: zone) }
            let existing = try await database.records(for: ids)
            try checkIdentity()
            var writes: [CKRecord] = []
            var files: [URL] = []
            defer { for url in files { try? FileManager.default.removeItem(at: url) } }
            for id in ids {
                guard let result = existing[id] else { throw PersistenceError.verificationFailed }
                let record: CKRecord
                let item: JournalRecord
                do {
                    let fetched = try result.get()
                    let server = try decode(fetched)
                    if let edit = changes[id.recordName], server.revision != edit.revision || server.value != edit.value {
                        // A peer wrote since our pull. Re-pull before accepting its version.
                        guard server.revision < edit.revision else {
                            throw SyncFailure.temporary(code: CKError.Code.serverRecordChanged.rawValue)
                        }
                        item = edit
                    } else if let cleaned = server.clearingStaleHint(for: changes) {
                        // Preserve the current header revision and change tag.
                        // The child and hint cleanup commit atomically.
                        item = cleaned
                    } else {
                        continue
                    }
                    record = fetched
                } catch let error as CKError where error.code == .unknownItem {
                    guard let edit = changes[id.recordName] else { continue }
                    item = edit
                    record = CKRecord(recordType: "JournalItem", recordID: id)
                }
                let bytes = try JSONEncoder().encode(item)
                record["modelVersion"] = NSNumber(value: JournalRecord.modelVersion)
                // Keep even a full batch below the request size limit. Profile
                // photos in particular can exceed CloudKit's inline record limit.
                if bytes.count > 16_384 {
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    files.append(url)
                    try bytes.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    record["asset"] = CKAsset(fileURL: url)
                    record["payload"] = nil
                } else {
                    record["payload"] = bytes as NSData
                    record["asset"] = nil
                }
                writes.append(record)
            }
            guard !writes.isEmpty else { return }
            try await verify(access)
            let result = try await database.modifyRecords(saving: writes, deleting: [],
                                                          savePolicy: .ifServerRecordUnchanged, atomically: true)
            try checkIdentity()
            // CloudKit marks the other records in a failed atomic batch as
            // batchRequestFailed. Prefer the actual error (e.g. quota exhausted).
            var batchError: CKError?
            for record in writes {
                guard let saved = result.saveResults[record.recordID] else { throw PersistenceError.verificationFailed }
                do { _ = try saved.get() }
                catch let error as CKError where error.code == .batchRequestFailed { batchError = error }
            }
            if let batchError { throw batchError }
        }
    }

    private func decode(_ record: CKRecord) throws -> JournalRecord {
        let version = (record["modelVersion"] as? NSNumber)?.intValue ?? 1
        guard record.recordType == "JournalItem", version == JournalRecord.modelVersion else {
            throw PersistenceError.unsupportedVersion
        }
        let data: Data
        if let bytes = record["payload"] as? Data {
            data = bytes
        } else if let url = (record["asset"] as? CKAsset)?.fileURL {
            data = try Data(contentsOf: url)
        } else {
            throw PersistenceError.invalidRecords
        }
        let item = try JSONDecoder().decode(JournalRecord.self, from: data)
        guard item.key == record.recordID.recordName else { throw PersistenceError.invalidRecords }
        try item.validate()
        return item
    }

    func remove(for account: String) async throws -> UUID {
        try await perform {
            try await verify(account)
            let removalID = UUID()
            let record = try await marker() ?? CKRecord(recordType: "JournalItem", recordID: removalMarker)
            try checkIdentity()
            record["modelVersion"] = NSNumber(value: JournalRecord.modelVersion)
            record["payload"] = try JSONEncoder().encode(removalID) as NSData
            _ = try await database.save(record)
            try await verify(account)
            do {
                _ = try await database.deleteRecordZone(withID: zone)
            } catch let error as CKError where [.zoneNotFound, .userDeletedZone].contains(error.code) {
                // The requested state already holds.
            }
            try checkIdentity()
            return removalID
        }
    }

    private func perform<T>(_ operation: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        do {
            return try await operation()
        } catch let failure as CKError {
            let cause = failure.partialErrorsByItemID?.values.compactMap { $0 as? CKError }
                .first { $0.code != .batchRequestFailed } ?? failure
            let code = cause.code.rawValue
            switch cause.code {
            case .notAuthenticated:
                throw SyncFailure.unavailable
            case .zoneNotFound, .userDeletedZone:
                throw SyncFailure.zoneRemoved(nil)
            case .networkUnavailable, .networkFailure, .requestRateLimited, .serviceUnavailable,
                 .zoneBusy, .serverRecordChanged, .batchRequestFailed, .serverResponseLost,
                 .accountTemporarilyUnavailable, .operationCancelled:
                throw SyncFailure.temporary(code: code, retryAfter: cause.retryAfterSeconds)
            case .quotaExceeded:
                throw SyncFailure.permanent(code: code, message: "Free up space in iCloud, then retry.")
            default:
                throw SyncFailure.permanent(code: code, message: "Sync paused. Check iCloud access for Pour Time, then retry.")
            }
        }
    }
}
