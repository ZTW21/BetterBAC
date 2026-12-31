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

struct JournalRevision: Codable, Equatable, Comparable {
    let time: Date
    let nonce: UUID
    let deleted: Bool

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.time != rhs.time { return lhs.time < rhs.time }
        return lhs.nonce.uuidString < rhs.nonce.uuidString
    }

    // Existing unversioned data must never overwrite a newer cloud edit or deletion.
    static let legacy = Self(time: .distantPast, nonce: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!, deleted: false)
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

/// A deleted version is retained so offline devices cannot revive old data.
struct JournalSyncState: Codable, Equatable {
    var account: String?
    var token: Data?
    var versions: [String: JournalRevision] = [:]
    var incomingLatest: [String: JournalRecord.LatestDrink]?
    var pending: Set<String> = []
    var migrationComplete = false
    var itemsMigrated = 0

    init(values: [String: JournalValue], account: String? = nil) {
        self.account = account
        versions = values.mapValues { _ in .legacy }
        pending = Set(values.keys)
    }

    mutating func track(from old: [String: JournalValue], to new: [String: JournalValue], at date: Date) {
        for key in Set(old.keys).union(new.keys) where old[key] != new[key] {
            let previous = versions[key]?.time.timeIntervalSinceReferenceDate ?? 0
            let time = max(date.timeIntervalSinceReferenceDate, previous.nextUp)
            versions[key] = JournalRevision(time: Date(timeIntervalSinceReferenceDate: time),
                                            nonce: UUID(), deleted: new[key] == nil)
            incomingLatest?[key] = nil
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
            let history = JournalValue.History(start: session.startTime, end: session.endTime, name: session.name)
            add(.session(session.id, history))
            for drink in session.drinks { add(.drink(session.id, drink)) }
        }
        return result
    }

    func nextBatch(limit: Int) throws -> [JournalRecord] {
        guard let sync, !sync.pending.isEmpty else { return [] }
        let values = journalValues
        var latest: JournalRecord.LatestDrink?
        if let id = activeSessionID, let last = drinks.max(by: { $0.timestamp < $1.timestamp }) {
            latest = .init(key: JournalValue.drink(id, last).key, timestamp: last.timestamp)
        }
        // Headers precede children. For additions to an already published log
        // there is no new header, so send the newest drink before older entries.
        func priority(_ key: String) -> (Int, String) {
            if key.hasPrefix("session-") { return (0, key) }
            return (key == latest?.key ? 1 : 2, key)
        }
        let keys = sync.pending.sorted { priority($0) < priority($1) }
        return try keys.prefix(limit).map { key in
            guard let revision = sync.versions[key] else { throw PersistenceError.invalidRecords }
            var record = JournalRecord(key: key, revision: revision, value: values[key])
            if case .session(_, nil)? = record.value { record.latestDrink = latest }
            try record.validate()
            return record
        }
    }

    mutating func merge(_ records: [JournalRecord], token: Data, at date: Date) throws {
        guard var state = sync else { throw PersistenceError.invalidRecords }
        state.token = token
        guard !records.isEmpty else {
            sync = state
            return
        }
        var values = journalValues
        var incomingLatest = state.incomingLatest ?? [:]
        var changed = false
        for record in records {
            try record.validate()
            if let local = state.versions[record.key], local > record.revision { continue }
            state.acknowledge(record.key)
            state.versions[record.key] = record.revision
            incomingLatest[record.key] = record.latestDrink
            if values[record.key] != record.value {
                values[record.key] = record.value
                changed = true
            }
        }
        // A header can arrive alone. Retain its timestamp across checkpoints
        // until the referenced drink, its edit or its deletion has arrived.
        incomingLatest = incomingLatest.filter { state.versions[$0.value.key] == nil }
        state.incomingLatest = incomingLatest.isEmpty ? nil : incomingLatest
        if changed {
            // A header can arrive a batch ahead of its first drink. Empty active
            // logs have no local view, but their received version is still known.
            for value in Array(values.values) {
                guard case .drink(let id, _) = value else { continue }
                let key = JournalValue.sessionKey(id)
                if values[key] == nil && state.versions[key]?.deleted == false {
                    values[key] = .session(id, nil)
                }
            }
            try rebuild(from: values, state: state)
            // Queue cascade deletions, adjusted bounds and any automatically closed log.
            var canonical = journalValues
            for (key, value) in values where canonical[key] == nil {
                if case .session(_, nil) = value { canonical[key] = value }
            }
            state.track(from: values, to: canonical, at: date)
        }
        sync = state
    }

    private mutating func rebuild(from values: [String: JournalValue], state: JournalSyncState) throws {
        func recency(_ id: UUID, last: Drink) -> (Date, String) {
            let incoming = state.incomingLatest?[JournalValue.sessionKey(id)]
            return (max(last.timestamp, incoming?.timestamp ?? last.timestamp), id.uuidString)
        }

        var entries: [UUID: [Drink]] = [:]
        var history: [UUID: JournalValue.History] = [:]
        profile = nil
        paceTarget = nil
        for value in values.values {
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
                if !parent.deleted { entries[id, default: []].append(drink) }
            }
        }
        activeSessionID = nil
        drinks = []
        sessions = []
        for id in Set(history.keys).union(entries.keys) {
            let log = (entries[id] ?? []).sorted {
                $0.timestamp == $1.timestamp ? $0.id.uuidString < $1.id.uuidString : $0.timestamp < $1.timestamp
            }
            if let saved = history[id] {
                sessions.append(DrinkingSession(id: id, name: saved.name,
                    startTime: min(saved.start, log.first?.timestamp ?? saved.start),
                    endTime: max(saved.end, log.last?.timestamp ?? saved.end), drinks: log))
            } else if let first = log.first, let last = log.last {
                // Two devices can start distinct logs offline. Keep the most recent
                // one open and preserve the other in history on both devices.
                if let active = activeSessionID, let previous = drinks.last, let start = drinks.first {
                    if recency(id, last: last) < recency(active, last: previous) {
                        sessions.append(DrinkingSession(id: id, startTime: first.timestamp, endTime: last.timestamp, drinks: log))
                        continue
                    }
                    sessions.append(DrinkingSession(id: active, startTime: start.timestamp, endTime: previous.timestamp, drinks: drinks))
                }
                activeSessionID = id
                drinks = log
            }
        }
        sessions.sort { $0.startTime > $1.startTime }
    }
}
