import CloudKit
import Foundation

private extension JournalAccess {
    var zone: CKRecordZone.ID { CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName) }
    var fenceID: CKRecord.ID { CKRecord.ID(recordName: fenceName, zoneID: zone) }
}

actor CloudKitJournal: JournalCloud {
    // The private default zone survives journal removal. Only the removal
    // phase and generation IDs live here, never journal content.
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

    private func decodeMarker(_ record: CKRecord) throws -> JournalRemoval {
        guard record.recordType == "JournalItem", let bytes = record["payload"] as? Data else {
            throw PersistenceError.invalidRecords
        }
        return try JournalRemoval.decode(bytes)
    }

    func removal(for account: String) async throws -> JournalRemoval? {
        try await perform {
            try await verify(account)
            let record = try await marker()
            try checkIdentity()
            return try record.map(decodeMarker)
        }
    }

    private func verify(_ access: JournalAccess) async throws {
        let current = try await removal(for: access.account)
        try access.checkRemoval(current)
    }

    private func decodeFence(_ record: CKRecord) throws -> JournalFence {
        guard record.recordType == "JournalItem", record.recordChangeTag != nil,
              let bytes = record["payload"] as? Data else { throw PersistenceError.verificationFailed }
        guard (record["modelVersion"] as? NSNumber)?.intValue == JournalRecord.modelVersion else {
            throw PersistenceError.unsupportedVersion
        }
        return try JSONDecoder().decode(JournalFence.self, from: bytes)
    }

    private func openZone(for access: JournalAccess, create: Bool) async throws -> UUID {
        if create {
            _ = try await database.save(CKRecordZone(zoneID: access.zone))
            try await verify(access)
        }
        let record: CKRecord
        do {
            record = try await database.record(for: access.fenceID)
        } catch let error as CKError where error.code == .unknownItem {
            // First use or an older checkpoint without a fence. Never create a
            // fence with journal data, or repair a previously observed fence.
            guard access.generation == nil else { throw SyncFailure.zoneMissing }
            try await verify(access)
            let initial = CKRecord(recordType: "JournalItem", recordID: access.fenceID)
            initial["modelVersion"] = NSNumber(value: JournalRecord.modelVersion)
            initial["payload"] = try JSONEncoder().encode(JournalFence()) as NSData
            let result = try await database.modifyRecords(saving: [initial], deleting: [],
                                                          savePolicy: .ifServerRecordUnchanged, atomically: true)
            guard let saved = result.saveResults[access.fenceID] else { throw PersistenceError.verificationFailed }
            record = try saved.get()
            try await verify(access)
        }
        try checkIdentity()
        let fence = try decodeFence(record)
        if let generation = access.generation, generation != fence.generation { throw SyncFailure.zoneMissing }
        return fence.generation
    }

    func changes(for access: JournalAccess, since token: Data?) async throws -> JournalChanges {
        try await perform {
            try await verify(access)
            let generation = try await openZone(for: access, create: token == nil && access.generation == nil)
            let cursor = token.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }
            let page: JournalChanges
            do {
                page = try await readChanges(for: access, generation: generation, from: cursor)
            } catch let error as CKError where error.code == .changeTokenExpired {
                page = try await readChanges(for: access, generation: generation, from: nil)
            }
            try await verify(access)
            return page
        }
    }

    private func readChanges(for access: JournalAccess, generation: UUID, from cursor: CKServerChangeToken?) async throws -> JournalChanges {
        try checkIdentity()
        let page = try await database.recordZoneChanges(inZoneWith: access.zone, since: cursor, resultsLimit: 200)
        try checkIdentity()
        var records: [String: JournalRecord] = [:]
        for (id, result) in page.modificationResultsByID {
            if id.recordName == access.fenceName {
                guard try decodeFence(result.get().record).generation == generation else { throw SyncFailure.zoneMissing }
                continue
            }
            records[id.recordName] = try decode(result.get().record)
        }
        for deletion in page.deletions {
            let key = deletion.recordID.recordName
            if key == access.fenceName { continue }
            // Pour Time writes versioned tombstones. A raw CloudKit deletion
            // carries no edit time, so replay must never use the receiver's clock.
            records[key] = JournalRecord(key: key, revision: .legacyDeletion, value: nil)
        }
        let token = try NSKeyedArchiver.archivedData(withRootObject: page.changeToken, requiringSecureCoding: true)
        return JournalChanges(records: Array(records.values), token: token, moreComing: page.moreComing, generation: generation)
    }

    func save(_ records: [JournalRecord], for access: JournalAccess) async throws {
        try await perform {
            try await verify(access)
            let changes = Dictionary(uniqueKeysWithValues: records.map { ($0.key, $0) })
            let liveParents = Set(records.filter { !$0.revision.deleted }.compactMap(\.parentKey))
            let keys = Set(changes.keys).union(records.compactMap(\.parentKey))
            let ids = keys.map { CKRecord.ID(recordName: $0, zoneID: access.zone) }
            let existing = try await database.records(for: ids + [access.fenceID])
            try checkIdentity()
            guard let fenceResult = existing[access.fenceID] else { throw PersistenceError.verificationFailed }
            let fence: CKRecord
            do {
                fence = try fenceResult.get()
            } catch let error as CKError where error.code == .unknownItem {
                throw SyncFailure.zoneMissing
            }
            let nextFence = try access.fenceForUpload(decodeFence(fence))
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
                    if server.revision.deleted && liveParents.contains(id.recordName) {
                        // A clear raced the pull. Merge it before sending another child.
                        throw SyncFailure.temporary(code: CKError.Code.serverRecordChanged.rawValue)
                    }
                    if let edit = changes[id.recordName], server.revision != edit.revision || server.value != edit.value {
                        // A peer wrote since our pull. Re-pull before accepting its version.
                        guard server.revision.precedes(edit.revision, for: edit.key) else {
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
            // The marker lives in another zone. A late zone creation can race
            // its last check, so require the fetched change tag in this commit.
            fence["payload"] = try JSONEncoder().encode(nextFence) as NSData
            writes.append(fence)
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
                catch let error as CKError where record.recordID == access.fenceID && error.code == .unknownItem {
                    throw SyncFailure.zoneMissing
                }
                catch let error as CKError where error.code == .batchRequestFailed { batchError = error }
            }
            if let batchError { throw batchError }
            try await verify(access)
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

    func replaceRemoval(_ expected: JournalRemoval?, with next: JournalRemoval, for account: String) async throws {
        try await perform {
            try await verify(account)
            let existing = try await marker()
            try checkIdentity()
            guard try existing.map(decodeMarker) == expected else { throw PersistenceError.verificationFailed }
            let record = existing ?? CKRecord(recordType: "JournalItem", recordID: removalMarker)
            record["modelVersion"] = NSNumber(value: JournalRecord.modelVersion)
            record["payload"] = try JSONEncoder().encode(next) as NSData
            // The default zone does not support atomic multi-record writes.
            // The fetched record's change tag protects this single transition.
            let result = try await database.modifyRecords(saving: [record], deleting: [],
                                                          savePolicy: .ifServerRecordUnchanged, atomically: false)
            try checkIdentity()
            guard let saved = result.saveResults[removalMarker],
                  try decodeMarker(saved.get()) == next else { throw PersistenceError.verificationFailed }
        }
    }

    func deleteZone(for access: JournalAccess) async throws {
        try await perform {
            try await verify(access.account)
            do {
                _ = try await database.deleteRecordZone(withID: access.zone)
            } catch let error as CKError where [.zoneNotFound, .userDeletedZone].contains(error.code) {
                // A confirmed retry may follow an interrupted completion write.
                // The caller still verifies absence independently.
            }
            try checkIdentity()
        }
    }

    func zoneExists(for access: JournalAccess) async throws -> Bool {
        try await perform {
            try await verify(access.account)
            let zones = try await database.allRecordZones()
            try checkIdentity()
            return zones.contains { $0.zoneID.zoneName == access.zoneName }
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
                throw SyncFailure.zoneMissing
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
