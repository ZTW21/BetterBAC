import Foundation

/// A session header and its drinks change independently. History charts are derived
/// from the archived times and entries, just as they are for a local journal.
enum JournalValue: Codable, Equatable {
    struct History: Codable, Equatable {
        let start: Date
        let end: Date
        let name: String?
    }

    case session(UUID, History?)
    case drink(UUID, Drink)
    case profile(UserProfile)
    case paceTarget(Double)

    static func sessionKey(_ id: UUID) -> String { "session-\(id.uuidString)" }

    var key: String {
        switch self {
        case .session(let id, _): return Self.sessionKey(id)
        // A legacy entry can appear in both an active log and saved history.
        case .drink(let parent, let drink): return "drink-\(parent.uuidString)-\(drink.id.uuidString)"
        case .profile: return "profile-0940DA6E-49CC-4756-BB67-C7B0840AB722"
        case .paceTarget: return "target-DF43A031-ECC4-46D8-B78C-7D5546BC8692"
        }
    }
}

struct JournalRevision: Codable, Equatable {
    let time: Date
    let nonce: UUID
    let deleted: Bool

    // Session and drink IDs are never reused. A deleted ID cannot be
    // resurrected by an offline rename or edit, even with a faster clock.
    func precedes(_ other: Self, for key: String) -> Bool {
        if deleted != other.deleted && (key.hasPrefix("session-") || key.hasPrefix("drink-")) {
            return other.deleted
        }
        if time != other.time { return time < other.time }
        if nonce != other.nonce { return nonce.uuidString < other.nonce.uuidString }
        return !deleted && other.deleted
    }

    // Existing unversioned data must never overwrite a newer cloud edit or deletion.
    static let legacy = Self(time: .distantPast, nonce: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!, deleted: false)
    static let legacyDeletion = Self(time: legacy.time, nonce: legacy.nonce, deleted: true)
}

struct JournalRecord: Codable, Equatable {
    struct LatestDrink: Codable, Equatable {
        let key: String
        let timestamp: Date
    }

    static let modelVersion = 1
    let key: String
    let revision: JournalRevision
    let value: JournalValue?
    // Transfer metadata only. Adding a drink must not revise its parent and
    // compete with an explicit session deletion or archive on another device.
    var latestDrink: LatestDrink?

    // A drink tombstone has only its composite key. Read the parent in the
    // same save so we can retire a stale hint without revising the session.
    var parentKey: String? {
        guard key.hasPrefix("drink-"),
              let id = UUID(uuidString: String(key.dropFirst("drink-".count).prefix(36))) else { return nil }
        return JournalValue.sessionKey(id)
    }

    func clearingStaleHint(for changes: [String: JournalRecord]) -> JournalRecord? {
        guard let latestDrink, let record = changes[latestDrink.key] else { return nil }
        if case .drink(_, let drink)? = record.value, drink.timestamp == latestDrink.timestamp { return nil }
        var header = self
        header.latestDrink = nil
        return header
    }

    func validate() throws {
        guard revision.deleted == (value == nil), value == nil || value?.key == key,
              revision.time.timeIntervalSinceReferenceDate.isFinite else { throw PersistenceError.invalidRecords }
        if let latestDrink {
            guard case .session(let id, nil)? = value,
                  latestDrink.key.hasPrefix("drink-\(id.uuidString)-"),
                  latestDrink.timestamp.timeIntervalSinceReferenceDate.isFinite else { throw PersistenceError.invalidRecords }
        }
    }
}

/// Only local actions create revisions. A deleted session also supplies the
/// tombstone for any late children. Every pending key has a value or a tombstone.
/// The log and history are projections. Neither competition nor display bounds
/// can change a header, even across checkpoints, relaunches or zone removal.
struct JournalSyncState: Codable, Equatable {
    var identity: Data?
    var account: String?
    var removalID: UUID?
    // A removal can be confirmed before consenting to the first sync.
    var unboundRemovalAccount: String?
    var token: Data?
    var zoneGeneration: UUID?
    var needsZoneRecovery: Bool?
    var versions: [String: JournalRevision] = [:]
    var incomingLatest: [String: JournalRecord.LatestDrink]?
    var waitingForHeader: [String: JournalRecord]?
    // Preserve the exact archive when its displayed time range differs.
    // Older checkpoints used this same field only between download pages.
    var archiveHeaders: [String: JournalValue]?
    var competingSessions: Set<UUID>?
    var pending: Set<String> = []
    var migrationComplete = false
    var itemsMigrated = 0

    private enum CodingKeys: String, CodingKey {
        case identity, account, removalID, unboundRemovalAccount, token, zoneGeneration, needsZoneRecovery
        case versions, incomingLatest, waitingForHeader
        case archiveHeaders = "deferredHeaders"
        case competingSessions, pending, migrationComplete, itemsMigrated
    }

    init(values: [String: JournalValue]) {
        versions = values.mapValues { _ in .legacy }
        pending = Set(values.keys)
    }

    mutating func track(from old: [String: JournalValue], to new: [String: JournalValue], at date: Date) throws {
        var cascades: [String: String] = [:]
        for key in Set(old.keys).union(new.keys) where old[key] != new[key] {
            if case .drink(let id, _)? = old[key], new[key] == nil {
                let parent = JournalValue.sessionKey(id)
                if old[parent] != nil && new[parent] == nil {
                    cascades[key] = parent
                    continue
                }
            }
            let previous = versions[key]?.time.timeIntervalSinceReferenceDate ?? 0
            let time = max(date.timeIntervalSinceReferenceDate, previous.nextUp)
            let revision = JournalRevision(time: Date(timeIntervalSinceReferenceDate: time),
                                           nonce: UUID(), deleted: new[key] == nil)
            if let existing = versions[key], !existing.precedes(revision, for: key) {
                throw PersistenceError.invalidRecords
            }
            versions[key] = revision
            incomingLatest?[key] = nil
            pending.insert(key)
        }
        // Use exactly the same deletion for known and late children.
        for (key, parent) in cascades {
            guard let deletion = versions[parent], deletion.deleted else { throw PersistenceError.invalidRecords }
            versions[key] = deletion
            pending.insert(key)
        }
    }

    mutating func acknowledge(_ key: String) {
        if pending.remove(key) != nil && !migrationComplete { itemsMigrated += 1 }
    }
}

extension StoredAppData {
    var journalValues: [String: JournalValue] {
        var result: [String: JournalValue] = [:]
        func add(_ value: JournalValue) { result[value.key] = value }
        if let profile { add(.profile(profile)) }
        if let paceTarget { add(.paceTarget(paceTarget)) }
        if let id = activeSessionID {
            add(.session(id, nil))
            for drink in drinks { add(.drink(id, drink)) }
        }
        for session in sessions {
            let key = JournalValue.sessionKey(session.id)
            let history: JournalValue.History?
            if sync?.competingSessions?.contains(session.id) == true && session.name == nil {
                history = nil
            } else if case .session(_, let saved?)? = sync?.archiveHeaders?[key] {
                history = .init(start: saved.start, end: saved.end, name: session.name)
            } else {
                history = .init(start: session.startTime, end: session.endTime, name: session.name)
            }
            add(.session(session.id, history))
            for drink in session.drinks { add(.drink(session.id, drink)) }
        }
        return result
    }

    func nextBatch(limit: Int) throws -> [JournalRecord] {
        guard let sync, !sync.pending.isEmpty else { return [] }
        let values = journalValues
        func latestDrink(_ id: UUID, in log: [Drink]) -> JournalRecord.LatestDrink? {
            guard let last = log.max(by: { $0.timestamp < $1.timestamp }) else { return nil }
            return .init(key: JournalValue.drink(id, last).key, timestamp: last.timestamp)
        }
        let latest = activeSessionID.flatMap { latestDrink($0, in: drinks) }
        // Headers precede children. For additions to an already published log
        // there is no new header, so send the newest drink before older entries.
        func priority(_ key: String) -> (Int, String) {
            if key.hasPrefix("session-") { return (0, key) }
            return (key == latest?.key ? 1 : 2, key)
        }
        let keys = sync.pending.sorted { priority($0) < priority($1) }.prefix(limit)
        let included = Set(keys)
        return try keys.map { key in
            guard let revision = sync.versions[key] else { throw PersistenceError.invalidRecords }
            var record = JournalRecord(key: key, revision: revision, value: values[key])
            if case .session(let id, nil)? = record.value {
                let hint = id == activeSessionID ? latest : sessions.first { $0.id == id }.flatMap {
                    latestDrink(id, in: $0.drinks)
                }
                // Never publish a timestamp ahead of its atomic child write.
                // The receiver may still see the header on an earlier page.
                if let hint, included.contains(hint.key) { record.latestDrink = hint }
            }
            try record.validate()
            return record
        }
    }

    enum Edit {
        case change, deleteDrink, finishLog
    }

    mutating func recordEdit(_ edit: Edit, from previous: StoredAppData, at date: Date) throws {
        guard var state = sync else { throw PersistenceError.invalidRecords }
        let before = previous.journalValues
        var values = journalValues
        switch edit {
        case .deleteDrink:
            // The last drink disappearing hides an open header. It does not
            // express a deletion of that header or any other open session.
            if let id = previous.activeSessionID, activeSessionID == nil {
                values[JournalValue.sessionKey(id)] = .session(id, nil)
            }
        case .finishLog:
            // Only End & Save and Clear All settle the other visible logs.
            if previous.activeSessionID != nil {
                for session in sessions where state.competingSessions?.contains(session.id) == true {
                    let archive = JournalValue.History(start: session.startTime, end: session.endTime, name: session.name)
                    values[JournalValue.sessionKey(session.id)] = .session(session.id, archive)
                }
            }
        case .change:
            break
        }
        try state.track(from: before, to: values, at: date)
        try rebuild(from: values, state: &state)
        sync = state
    }

    mutating func merge(_ records: [JournalRecord], token: Data, moreComing: Bool = false) throws {
        guard var state = sync else { throw PersistenceError.invalidRecords }
        state.token = token
        if records.isEmpty && state.waitingForHeader == nil && state.pending.isEmpty {
            sync = state
            return
        }
        var values = journalValues
        // Children can precede their header. Retain just those unresolved
        // records with the cursor and retry them against each subsequent page.
        var waiting = state.waitingForHeader ?? [:]
        func apply(_ record: JournalRecord) throws {
            try record.validate()
            let key = record.key
            if let local = state.versions[key], record.revision.precedes(local, for: key) { return }
            if let earlier = waiting[key], record.revision.precedes(earlier.revision, for: key) { return }
            if case .drink(let id, _)? = record.value, state.versions[JournalValue.sessionKey(id)] == nil {
                waiting[key] = record
                return
            }
            waiting[key] = nil
            state.acknowledge(key)
            state.versions[key] = record.revision
            if let hint = record.latestDrink {
                if state.incomingLatest == nil { state.incomingLatest = [:] }
                state.incomingLatest?[key] = hint
            } else {
                state.incomingLatest?[key] = nil
            }
            values[key] = record.value
        }
        for record in records { try apply(record) }
        for record in waiting.values { try apply(record) }
        guard moreComing || waiting.isEmpty else { throw PersistenceError.invalidRecords }
        state.waitingForHeader = waiting.isEmpty ? nil : waiting
        try rebuild(from: values, state: &state)
        sync = state
    }

    mutating func prepareForNewZone(_ removalID: UUID?) throws {
        guard var state = sync else { throw PersistenceError.invalidRecords }
        // Reset transport progress only. A peer may already have restored an
        // older copy. Reconcile it against the same live revisions and deletions.
        state.removalID = removalID
        state.token = nil
        state.zoneGeneration = nil
        state.needsZoneRecovery = nil
        state.incomingLatest = nil
        state.waitingForHeader = nil
        state.migrationComplete = false
        state.itemsMigrated = 0
        let values = journalValues
        state.pending = Set(values.keys).union(state.versions.compactMap { $0.value.deleted ? $0.key : nil })
        try rebuild(from: values, state: &state)
        sync = state
    }

    private mutating func rebuild(from values: [String: JournalValue], state: inout JournalSyncState) throws {
        // A transfer hint expires on receipt of the child, edit or tombstone.
        let hints = (state.incomingLatest ?? [:]).filter { state.versions[$0.value.key] == nil }
        state.incomingLatest = hints.isEmpty ? nil : hints
        var entries: [UUID: [Drink]] = [:]
        var latest: [UUID: Date] = [:]
        var history: [UUID: JournalValue.History] = [:]
        profile = nil
        paceTarget = nil
        for (key, value) in values {
            switch value {
            case .profile(let user): profile = user
            case .paceTarget(let target): paceTarget = target
            case .session(let id, let saved):
                if let saved {
                    guard saved.start <= saved.end else { throw PersistenceError.invalidRecords }
                    history[id] = saved
                }
            case .drink(let id, let drink):
                guard let parent = state.versions[JournalValue.sessionKey(id)] else { throw PersistenceError.invalidRecords }
                if parent.deleted {
                    state.versions[key] = parent
                    state.pending.insert(key)
                } else {
                    entries[id, default: []].append(drink)
                    let hint = hints[JournalValue.sessionKey(id)]?.timestamp ?? drink.timestamp
                    latest[id] = max(latest[id] ?? hint, drink.timestamp)
                }
            }
        }

        let open = Set(entries.keys).subtracting(history.keys)
        activeSessionID = open.max {
            (latest[$0] ?? .distantPast, $0.uuidString) < (latest[$1] ?? .distantPast, $1.uuidString)
        }
        let competing = open.filter { $0 != activeSessionID }
        state.competingSessions = competing.isEmpty ? nil : competing
        drinks = []
        sessions = []
        var originals: [String: JournalValue] = [:]
        let visible = Set(history.keys).union(entries.keys)
        for id in visible {
            let log = (entries[id] ?? []).sorted {
                $0.timestamp == $1.timestamp ? $0.id.uuidString < $1.id.uuidString : $0.timestamp < $1.timestamp
            }
            if id == activeSessionID {
                drinks = log
            } else if let saved = history[id] {
                let start = min(saved.start, log.first?.timestamp ?? saved.start)
                let end = max(saved.end, log.last?.timestamp ?? saved.end)
                if start != saved.start || end != saved.end {
                    originals[JournalValue.sessionKey(id)] = .session(id, saved)
                }
                sessions.append(DrinkingSession(id: id, name: saved.name, startTime: start, endTime: end, drinks: log))
            } else if let first = log.first, let last = log.last {
                sessions.append(DrinkingSession(id: id, startTime: first.timestamp, endTime: last.timestamp, drinks: log))
            }
        }
        state.archiveHeaders = originals.isEmpty ? nil : originals
        sessions.sort {
            $0.startTime == $1.startTime ? $0.id.uuidString > $1.id.uuidString : $0.startTime > $1.startTime
        }

        // Keep the version of a hidden open header for an offline child, but
        // never queue a live header that has no local value to serialize.
        let headers = Set(visible.map(JournalValue.sessionKey))
        state.pending = state.pending.filter {
            !$0.hasPrefix("session-") || state.versions[$0]?.deleted == true || headers.contains($0)
        }
    }
}
