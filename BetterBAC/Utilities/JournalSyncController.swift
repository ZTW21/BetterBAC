import Combine
import Foundation
import OSLog

struct JournalChanges {
    let records: [JournalRecord]
    let token: Data
    let moreComing: Bool
    let generation: UUID
}

struct JournalIdentity: Equatable {
    let observed: Data
    let account: String
}

enum JournalRemoval: Codable, Equatable {
    case pending(id: UUID, previous: UUID?)
    case completed(UUID)

    static func decode(_ bytes: Data) throws -> Self {
        let decoder = JSONDecoder()
        // A bare UUID from the earlier protocol was written *before* the
        // delete. Only a confirmed retry can certify that zone is gone.
        if let id = try? decoder.decode(UUID.self, from: bytes) {
            return .pending(id: id, previous: nil)
        }
        return try decoder.decode(Self.self, from: bytes)
    }
}

/// Created separately from journal uploads. The generation survives ordinary
/// writes, while each write must change the fetched record in its atomic batch.
struct JournalFence: Codable, Equatable {
    let generation: UUID
    let writeID: UUID

    init(generation: UUID = UUID()) {
        self.generation = generation
        writeID = UUID()
    }
}

struct JournalAccess {
    let account: String
    let removalID: UUID?
    var generation: UUID?

    // A delayed delete or write must never address a restored journal.
    var zoneName: String { "PourTimeJournal" + (removalID.map { "-\($0.uuidString)" } ?? "") }
    var fenceName: String { "\(zoneName)-fence" }

    func fenceForUpload(_ existing: JournalFence?) throws -> JournalFence {
        guard let existing, existing.generation == generation else { throw SyncFailure.zoneMissing }
        return JournalFence(generation: existing.generation)
    }

    func checkRemoval(_ marker: JournalRemoval?) throws {
        switch marker {
        case .pending: throw SyncFailure.removalPending
        case .completed(let id):
            guard id == removalID else { throw SyncFailure.zoneRemoved(id) }
        case nil:
            guard removalID == nil else { throw PersistenceError.verificationFailed }
        }
    }
}

enum SyncFailure: Error {
    case unavailable, differentAccount, identityChanged(JournalIdentity), removalPending, zoneRemoved(UUID), zoneMissing
    case temporary(code: Int, retryAfter: TimeInterval? = nil)
    case permanent(code: Int, message: String)
}

protocol JournalCloud {
    func observedIdentity() async throws -> Data
    func account(for identity: Data) async throws -> String
    func changes(for access: JournalAccess, since token: Data?) async throws -> JournalChanges
    func save(_ records: [JournalRecord], for access: JournalAccess) async throws
    func removal(for account: String) async throws -> JournalRemoval?
    func replaceRemoval(_ expected: JournalRemoval?, with marker: JournalRemoval, for account: String) async throws
    func deleteZone(for access: JournalAccess) async throws
    func zoneExists(for access: JournalAccess) async throws -> Bool
}

extension JournalCloud {
    /// Only reached from the destructive confirmation. Both marker transitions
    /// use compare-and-swap. A failed step leaves peers blocked until a retry.
    func remove(for original: JournalAccess) async throws -> UUID {
        let account = original.account
        let current = try await removal(for: account)
        // A previous attempt may have completed while its response was lost.
        // Never aim that retry at a newly restored journal.
        let access: JournalAccess
        if case .pending(_, let previous) = current {
            access = JournalAccess(account: account, removalID: previous)
        } else {
            try original.checkRemoval(current)
            access = original
        }
        let id = UUID()
        let pending = JournalRemoval.pending(id: id, previous: access.removalID)
        try await replaceRemoval(current, with: pending, for: account)
        try Task.checkCancellation()
        try await deleteZone(for: access)
        guard try await zoneExists(for: access) == false else { throw PersistenceError.verificationFailed }
        try Task.checkCancellation()
        try await replaceRemoval(pending, with: .completed(id), for: account)
        return id
    }
}

struct SyncDiagnostics: Codable {
    var lastSync: Date?
    var lastErrorCode: Int?
    var retryCount = 0
    var completedRuns = 0
    var totalLatency: TimeInterval = 0
    var averageLatency: TimeInterval { completedRuns == 0 ? 0 : totalLatency / Double(completedRuns) }
}

@MainActor
final class JournalSyncController: ObservableObject {
    @Published private(set) var enabled: Bool
    @Published private(set) var status: String
    @Published private(set) var checkingFirstLaunch: Bool
    @Published private(set) var needsAttention = false
    @Published private(set) var identityToConfirm: JournalIdentity?
    @Published private(set) var recoveryToConfirm: JournalIdentity?
    @Published private(set) var migrating = false
    @Published private(set) var preparingRemoval = false
    @Published private(set) var removing = false
    @Published private(set) var diagnostics: SyncDiagnostics
    @Published private(set) var journalChanged = 0

    private let store: PersistenceManager
    private let cloud: JournalCloud
    private let logger = Logger(subsystem: "PourTime", category: "JournalSync")
    private let enabledKey = "journalSyncEnabled"
    private let diagnosticsKey = "journalSyncDiagnostics"
    private var work: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var failures = 0
    private var requiresManualRetry = false
    private var foreground = false

    init(store: PersistenceManager, cloud: JournalCloud) {
        self.store = store
        self.cloud = cloud
        let enabled = store.defaults.object(forKey: enabledKey) as? Bool ?? true
        self.enabled = enabled
        let local = try? store.loadExistingData()
        checkingFirstLaunch = enabled && local?.sync?.token == nil && local?.profile == nil &&
            local?.paceTarget == nil && store.paceTarget == nil && store.defaults.data(forKey: "userProfile") == nil &&
            local?.sessions.isEmpty != false && local?.drinks.isEmpty != false &&
            store.defaults.data(forKey: "drinks") == nil && store.defaults.data(forKey: "drinkingSessions") == nil
        status = enabled ? "Checking iCloud…" : "Off"
        diagnostics = store.defaults.data(forKey: diagnosticsKey).flatMap {
            try? JSONDecoder().decode(SyncDiagnostics.self, from: $0)
        } ?? SyncDiagnostics()
        store.onJournalChange = { [weak self] in
            guard let self, self.foreground else { return }
            self.requestSync()
        }
    }

    func setEnabled(_ value: Bool) {
        guard !removing else { return }
        cancel()
        enabled = value
        store.defaults.set(value, forKey: enabledKey)
        needsAttention = false
        status = value ? "Checking iCloud…" : "Off"
        if value { requestSync() }
        else { checkingFirstLaunch = false }
    }

    func setForeground(_ active: Bool) {
        foreground = active
        if active { requestSync() }
    }

    func accountChanged() {
        guard enabled || removing else { return }
        cancel()
        removing = false
        status = enabled ? "Checking iCloud…" : "Off"
        if foreground { requestSync() }
    }

    func retryNow() {
        guard enabled, work == nil else { return }
        cancel()
        requestSync()
    }

    private func cancel() {
        retry?.cancel()
        retry = nil
        work?.cancel()
        work = nil
        migrating = false
        identityToConfirm = nil
        recoveryToConfirm = nil
        requiresManualRetry = false
        failures = 0
    }

    func confirmIdentity(_ identity: JournalIdentity) {
        guard identity == identityToConfirm, enabled, work == nil else { return }
        cancel()
        requestSync(confirmedIdentity: identity)
    }

    func confirmRecovery(_ identity: JournalIdentity) {
        guard identity == recoveryToConfirm, enabled, work == nil else { return }
        cancel()
        requestSync(confirmedIdentity: nil, recovery: identity)
    }

    func requestSync() { requestSync(confirmedIdentity: nil) }

    private func requestSync(confirmedIdentity: JournalIdentity?, recovery: JournalIdentity? = nil) {
        guard enabled, work == nil, retry == nil, !requiresManualRetry else { return }
        work = Task {
            await synchronize(confirmedIdentity: confirmedIdentity, recovery: recovery)
            if !Task.isCancelled { work = nil }
        }
    }

    func refreshInBackground() async {
        guard !Task.isCancelled else { return }
        requestSync()
        guard let work else { return }
        if removing {
            // Expiration of an unrelated refresh must not cancel a confirmed removal.
            await work.value
            return
        }
        await withTaskCancellationHandler {
            await work.value
            if self.work?.isCancelled == true {
                self.work = nil
                migrating = false
            }
        } onCancel: {
            work.cancel()
        }
    }

    private func verifiedIdentity() async throws -> JournalIdentity {
        try Task.checkCancellation()
        let observed = try await cloud.observedIdentity()
        try Task.checkCancellation()
        // Account status and userRecordID can fail offline. Pin the local
        // identity before either call, including on the first migration.
        try store.checkpoint { current in
            if current.sync?.account == nil && current.sync?.identity == nil { current.sync?.identity = observed }
        }
        let account = try await cloud.account(for: observed)
        try Task.checkCancellation()
        return JournalIdentity(observed: observed, account: account)
    }

    private func checkedAccount(confirmedIdentity: JournalIdentity? = nil,
                                removal: JournalIdentity? = nil) async throws -> (JournalAccess, JournalSyncState) {
        let identity = try await verifiedIdentity()
        let account = identity.account
        if let removal, identity != removal { throw SyncFailure.differentAccount }
        let data = try store.checkpoint { current in
            guard let state = current.sync else { throw PersistenceError.invalidRecords }
            if let previous = state.account, previous != account { throw SyncFailure.differentAccount }
            // A removal is scoped to its account even before the first sync.
            // Confirming it never authorizes a future upload.
            if state.account == nil && state.unboundRemovalAccount != account {
                current.sync?.removalID = nil
            }
            if removal != nil {
                if state.account == nil { current.sync?.unboundRemovalAccount = account }
                return
            }
            // Observation alone is not ownership. Check again after lookup
            // in case a local edit arrived while the device was offline.
            let unbound = state.account == nil && (!state.versions.isEmpty || !current.journalValues.isEmpty)
            if (unbound || state.identity != identity.observed) && confirmedIdentity != identity {
                throw SyncFailure.identityChanged(identity)
            }
            current.sync?.identity = identity.observed
            current.sync?.account = account
            current.sync?.unboundRemovalAccount = nil
        }
        guard let state = data.sync else { throw PersistenceError.invalidRecords }
        return (JournalAccess(account: account, removalID: state.removalID, generation: state.zoneGeneration), state)
    }

    private func synchronize(confirmedIdentity: JournalIdentity?, recovery: JournalIdentity?) async {
        guard !Task.isCancelled else { return }
        let started = Date()
        var phase = "account"
        needsAttention = false
        identityToConfirm = nil
        status = "Syncing…"
        do {
            let (verified, state) = try await checkedAccount(confirmedIdentity: confirmedIdentity)
            var access = verified
            var cursor = state.token
            if state.needsZoneRecovery == true {
                guard let recovery, recovery.account == access.account, recovery.observed == state.identity else {
                    throw SyncFailure.zoneMissing
                }
                try await checkRemoval(for: access)
                try resetCloudState(removalID: access.removalID)
                access.generation = nil
                cursor = nil
            }
            phase = "pull"
            var received = 0
            var data: StoredAppData
            while true {
                let page = try await cloud.changes(for: access, since: cursor)
                try Task.checkCancellation()
                if let generation = access.generation, generation != page.generation { throw SyncFailure.zoneMissing }
                access.generation = page.generation
                data = try store.checkpoint { current in
                    try current.merge(page.records, token: page.token, moreComing: page.moreComing)
                    current.sync?.zoneGeneration = page.generation
                }
                received += page.records.count
                if !page.records.isEmpty { journalChanged += 1 }
                guard page.moreComing else { break }
                cursor = page.token
            }
            checkingFirstLaunch = false
            phase = "upload"
            while let state = data.sync, !state.pending.isEmpty {
                try Task.checkCancellation()
                migrating = !state.migrationComplete
                if migrating {
                    let done = state.itemsMigrated
                    status = "Migrating \(done)/\(done + state.pending.count) items"
                }
                let batch = try data.nextBatch(limit: 100)
                try await cloud.save(batch, for: access)
                try Task.checkCancellation()
                data = try store.checkpoint { current in
                    for record in batch where current.sync?.versions[record.key] == record.revision {
                        current.sync?.acknowledge(record.key)
                    }
                }
            }
            if data.sync?.migrationComplete == false {
                try store.checkpoint { $0.sync?.migrationComplete = true }
                logger.info("Migration complete, items=\(data.sync?.itemsMigrated ?? 0)")
            }
            failures = 0
            diagnostics.lastSync = Date()
            diagnostics.completedRuns += 1
            diagnostics.totalLatency += Date().timeIntervalSince(started)
            status = "Up to date"
            logger.debug("Sync complete, received=\(received) averageSeconds=\(self.diagnostics.averageLatency)")
        } catch {
            guard !Task.isCancelled else { return }
            var failure = error
            if case .zoneMissing = error as? SyncFailure {
                do { try await prepareRecovery() }
                catch { failure = error }
                guard !Task.isCancelled else { return }
            }
            handle(failure, phase: phase)
        }
        checkingFirstLaunch = false
        migrating = false
        saveDiagnostics()
    }

    // A confirmed app removal takes precedence over external recovery, both
    // when the zone disappears mid-request and when the dialog is confirmed.
    private func checkRemoval(for access: JournalAccess) async throws {
        let marker = try await cloud.removal(for: access.account)
        try Task.checkCancellation()
        try access.checkRemoval(marker)
    }

    private func prepareRecovery() async throws {
        let data = try store.checkpoint { $0.sync?.needsZoneRecovery = true }
        guard let account = data.sync?.account, let observed = data.sync?.identity else {
            throw PersistenceError.invalidRecords
        }
        try await checkRemoval(for: JournalAccess(account: account, removalID: data.sync?.removalID))
        recoveryToConfirm = JournalIdentity(observed: observed, account: account)
    }

    func prepareRemoval() async -> JournalIdentity? {
        guard !removing, !preparingRemoval else { return nil }
        preparingRemoval = true
        defer { preparingRemoval = false }
        do {
            let identity = try await verifiedIdentity()
            if let bound = try store.loadData().sync?.account, bound != identity.account { throw SyncFailure.differentAccount }
            return identity
        } catch {
            status = "Couldn’t verify the iCloud account for removal. Check that you’re signed in to the original account."
            return nil
        }
    }

    /// Deleting the dedicated private zone is a separate, confirmed action.
    /// A failed or interrupted deletion is never repeated without confirmation.
    func removeFromCloud(confirmedIdentity: JournalIdentity) {
        guard !removing else { return }
        setEnabled(false)
        removing = true
        status = "Removing iCloud data…"
        work = Task {
            do {
                let (access, _) = try await checkedAccount(removal: confirmedIdentity)
                let removalID = try await cloud.remove(for: access)
                try Task.checkCancellation()
                try resetCloudState(removalID: removalID)
                status = "Off · iCloud data removed"
            } catch {
                guard !Task.isCancelled else { return }
                handle(error, phase: "remove")
                if case .differentAccount = error as? SyncFailure {
                    status = "The iCloud account changed. Check the account and confirm removal again."
                } else if case .zoneRemoved = error as? SyncFailure {
                    status = "The previous journal was removed. Confirm again to remove the current iCloud journal."
                } else {
                    status = "Couldn’t confirm removal. Check iCloud and try removing again."
                }
            }
            saveDiagnostics()
            removing = false
            work = nil
        }
    }

    private func resetCloudState(removalID: UUID?) throws {
        try store.checkpoint { try $0.prepareForNewZone(removalID) }
        journalChanged += 1
        diagnostics = SyncDiagnostics()
    }

    static func delay(for failures: Int) -> TimeInterval {
        min(300, pow(2.0, Double(min(failures, 9))))
    }

    private func handle(_ error: Error, phase: String) {
        needsAttention = true
        var code = (error as NSError).code
        switch error as? SyncFailure {
        case .unavailable:
            status = "Sync paused. Sign in to iCloud and turn on iCloud Drive."
        case .differentAccount:
            status = "Sync paused. Sign in to the original iCloud account."
        case .identityChanged(let identity):
            identityToConfirm = identity
            requiresManualRetry = true
            status = "Sync paused. Confirm your iCloud account in Profile → Settings before syncing this journal."
        case .zoneMissing:
            requiresManualRetry = true
            status = "The iCloud journal is missing or was replaced. Confirm recovery in Profile → Settings to sync again."
        case .removalPending:
            enabled = false
            store.defaults.set(false, forKey: enabledKey)
            status = "Removal hasn’t finished. Your local log is safe. Confirm removal again to finish."
        case .zoneRemoved(let removalID):
            enabled = false
            store.defaults.set(false, forKey: enabledKey)
            do {
                try resetCloudState(removalID: removalID)
                status = "The previous iCloud journal was removed. Turn sync back on to merge your local copy."
            } catch {
                status = "Sync paused. Retry loading your local log."
            }
        case .temporary(let errorCode, let retryAfter):
            code = errorCode
            status = "Sync paused. Retrying automatically."
            if enabled {
                failures += 1
                diagnostics.retryCount += 1
                let delay = max(Self.delay(for: failures), retryAfter ?? 0)
                retry = Task {
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    retry = nil
                    if foreground { requestSync() }
                }
            }
        case .permanent(let errorCode, let message):
            code = errorCode
            requiresManualRetry = true
            status = message
        case nil:
            requiresManualRetry = true
            status = "Sync paused. Check your saved log and app version, then retry."
        }
        diagnostics.lastErrorCode = code
        logger.error("Sync failed in \(phase, privacy: .public), code=\(code) retries=\(self.diagnostics.retryCount)")
    }

    private func saveDiagnostics() {
        if let bytes = try? JSONEncoder().encode(diagnostics) { store.defaults.set(bytes, forKey: diagnosticsKey) }
    }
}
