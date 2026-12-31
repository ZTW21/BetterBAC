import Combine
import Foundation
import OSLog

struct JournalChanges {
    let records: [JournalRecord]
    let token: Data
    let moreComing: Bool
}

struct JournalAccess {
    let account: String
    let removalID: UUID?

    func checkRemoval(_ current: UUID?) throws {
        guard current == removalID else { throw SyncFailure.zoneRemoved(current) }
    }
}

enum SyncFailure: Error {
    case unavailable, differentAccount, identityChanged(Data), zoneRemoved(UUID?)
    case temporary(code: Int, retryAfter: TimeInterval? = nil)
    case permanent(code: Int, message: String)
}

protocol JournalCloud {
    func observedIdentity() async throws -> Data
    func account(for identity: Data) async throws -> String
    func changes(for access: JournalAccess, since token: Data?) async throws -> JournalChanges
    func save(_ records: [JournalRecord], for access: JournalAccess) async throws
    func remove(for account: String) async throws -> UUID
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
    @Published private(set) var identityToConfirm: Data?
    @Published private(set) var migrating = false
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
        requiresManualRetry = false
        failures = 0
    }

    func confirmIdentity(_ identity: Data) {
        guard identity == identityToConfirm, enabled, work == nil else { return }
        cancel()
        requestSync(confirmedIdentity: identity)
    }

    func requestSync() { requestSync(confirmedIdentity: nil) }

    private func requestSync(confirmedIdentity: Data?) {
        guard enabled, work == nil, retry == nil, !requiresManualRetry else { return }
        work = Task {
            await synchronize(confirmedIdentity: confirmedIdentity)
            if !Task.isCancelled { work = nil }
        }
    }

    func refreshInBackground() async {
        guard !Task.isCancelled else { return }
        requestSync()
        guard let work else { return }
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

    private func checkedAccount(confirmedIdentity: Data? = nil) async throws -> (JournalAccess, Data?) {
        try Task.checkCancellation()
        let observed = try await cloud.observedIdentity()
        try Task.checkCancellation()
        // Account status and userRecordID can fail offline. Pin the local
        // identity before either call, including on the first migration.
        let pinned = try store.checkpoint { current in
            if current.sync?.identity == nil { current.sync?.identity = observed }
        }
        let mismatch = pinned.sync?.identity != observed && confirmedIdentity != observed
        if mismatch && pinned.sync?.account == nil { throw SyncFailure.identityChanged(observed) }
        let account = try await cloud.account(for: observed)
        try Task.checkCancellation()
        let data = try store.checkpoint { current in
            if let previous = current.sync?.account, previous != account {
                throw SyncFailure.differentAccount
            }
            if mismatch { throw SyncFailure.identityChanged(observed) }
            current.sync?.identity = observed
            current.sync?.account = account
        }
        return (JournalAccess(account: account, removalID: data.sync?.removalID), data.sync?.token)
    }

    private func synchronize(confirmedIdentity: Data?) async {
        guard !Task.isCancelled else { return }
        let started = Date()
        var phase = "account"
        needsAttention = false
        identityToConfirm = nil
        status = "Syncing…"
        do {
            let (access, token) = try await checkedAccount(confirmedIdentity: confirmedIdentity)
            phase = "pull"
            var cursor = token
            var received = 0
            var data: StoredAppData
            while true {
                let page = try await cloud.changes(for: access, since: cursor)
                try Task.checkCancellation()
                data = try store.checkpoint { current in
                    try current.merge(page.records, token: page.token, at: Date(), moreComing: page.moreComing)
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
            handle(error, phase: phase)
        }
        checkingFirstLaunch = false
        migrating = false
        saveDiagnostics()
    }

    /// Deleting the dedicated private zone is a separate, confirmed action.
    /// A failed or interrupted deletion is never repeated without confirmation.
    func removeFromCloud() {
        guard !removing else { return }
        setEnabled(false)
        removing = true
        status = "Removing iCloud data…"
        work = Task {
            do {
                let (access, _) = try await checkedAccount()
                let removalID = try await cloud.remove(for: access.account)
                try Task.checkCancellation()
                try resetCloudState(removalID: removalID)
                status = "Off · iCloud data removed"
            } catch {
                guard !Task.isCancelled else { return }
                handle(error, phase: "remove")
                status = "Couldn’t confirm removal. Check iCloud and try removing again."
            }
            saveDiagnostics()
            removing = false
            work = nil
        }
    }

    private func resetCloudState(removalID: UUID?) throws {
        try store.checkpoint { data in
            var reset = JournalSyncState(values: data.journalValues, account: data.sync?.account)
            reset.identity = data.sync?.identity
            reset.competingSessions = data.sync?.competingSessions
            reset.removalID = removalID
            data.sync = reset
        }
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
            status = "Sync paused. Confirm the iCloud account in Settings or sign back in to the original account."
        case .zoneRemoved(let removalID):
            enabled = false
            store.defaults.set(false, forKey: enabledKey)
            do {
                try resetCloudState(removalID: removalID)
                status = "iCloud data was removed. Your local log is safe. Turn sync back on to upload it again."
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
