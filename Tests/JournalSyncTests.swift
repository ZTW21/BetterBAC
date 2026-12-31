import XCTest
@testable import ClearSipCore

private actor TestCloud: JournalCloud {
    private var user: String? = "first"
    private var changes: [JournalRecord] = []
    private var failure: SyncFailure?
    private var afterSave: (@MainActor () throws -> Void)?
    private(set) var batches: [[String]] = []
    private(set) var reads = 0
    private(set) var items: [String: JournalRecord] = [:]

    func signIn(as user: String?) { self.user = user }
    func failNextSave(_ error: SyncFailure) { failure = error }
    func onNextSave(_ action: @escaping @MainActor () throws -> Void) { afterSave = action }

    func account() throws -> String {
        reads += 1
        guard let user else { throw SyncFailure.unavailable }
        return user
    }

    func changes(for account: String, since token: Data?) throws -> JournalChanges {
        guard user == account else { throw SyncFailure.differentAccount }
        let offset = try token.map { try JSONDecoder().decode(Int.self, from: $0) } ?? 0
        if offset > changes.count { throw SyncFailure.zoneRemoved }
        let delta = changes.dropFirst(offset).reduce(into: [String: JournalRecord]()) { $0[$1.key] = $1 }
        return JournalChanges(records: Array(delta.values), token: try JSONEncoder().encode(changes.count))
    }

    func save(_ records: [JournalRecord], for account: String) async throws {
        guard user == account else { throw SyncFailure.differentAccount }
        if let failure {
            self.failure = nil
            throw failure
        }
        let bytes = try JSONEncoder().encode(records)
        let decoded = try JSONDecoder().decode([JournalRecord].self, from: bytes)
        batches.append(decoded.map(\.key))
        for record in decoded {
            items[record.key] = record
            changes.append(record)
        }
        let hook = afterSave
        afterSave = nil
        try await hook?()
    }

    func remove(for account: String) throws {
        guard user == account else { throw SyncFailure.differentAccount }
        items.removeAll()
        changes.removeAll()
    }
}

final class JournalSyncTests: XCTestCase {
    private func device() -> PersistenceManager {
        let suite = "JournalSyncTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return PersistenceManager(defaults: defaults)
    }

    private func drink(_ seconds: Double = 0) -> Drink {
        Drink(timestamp: Date(timeIntervalSinceReferenceDate: 800_000_000 + seconds),
              type: .beer, amountOz: 12, abvPercent: 5)
    }

    @MainActor func testHydrateEditArchiveRenameAndCascadeAcrossDevices() async throws {
        let cloud = TestCloud()
        let a = device(), b = device()
        let first = drink(), second = drink(60)
        let profile = UserProfile(name: "Test", profilePictureData: Data([1, 2, 3]))
        let modelA = SessionViewModel(persistence: a)
        XCTAssertTrue(modelA.addDrink(first, at: first.timestamp))
        modelA.setPaceTarget(1.25)
        try a.update { $0.profile = profile }
        let syncA = JournalSyncController(store: a, cloud: cloud)
        let syncB = JournalSyncController(store: b, cloud: cloud)
        XCTAssertTrue(syncB.checkingFirstLaunch)
        await syncA.refreshInBackground()
        await syncB.refreshInBackground()
        XCTAssertFalse(syncB.checkingFirstLaunch)
        XCTAssertEqual(try b.loadData().journalValues, try a.loadData().journalValues)
        let modelB = SessionViewModel(persistence: b)
        XCTAssertEqual(modelB.paceTarget, 1.25)
        XCTAssertTrue(modelB.addDrink(second, at: second.timestamp))
        modelB.deleteDrink(id: first.id)
        modelB.setPaceTarget(nil)
        try b.update { $0.profile = nil }
        await syncB.refreshInBackground()
        await syncA.refreshInBackground()
        modelA.reload()
        XCTAssertEqual(modelA.drinks, [second])
        XCTAssertNil(modelA.paceTarget)
        XCTAssertNil(try a.loadData().profile)
        modelB.endSession(at: second.timestamp)
        let id = try XCTUnwrap(modelB.sessions.first?.id)
        modelB.renameSession(id: id, name: " Dinner ")
        await syncB.refreshInBackground()
        await syncA.refreshInBackground()
        let saved = try XCTUnwrap(a.loadData().sessions.first)
        XCTAssertEqual(saved.name, "Dinner")
        XCTAssertEqual(saved.metrics, modelB.sessions.first?.metrics)
        XCTAssertTrue(try a.loadData().drinks.isEmpty)
        modelA.deleteSession(id: id)
        await syncA.refreshInBackground()
        await syncB.refreshInBackground()
        XCTAssertTrue(try b.loadData().journalValues.isEmpty)
        let cloudItems = await cloud.items
        XCTAssertTrue(cloudItems.values.allSatisfy { $0.revision.deleted && $0.value == nil })
    }

    @MainActor func testInterruptedLegacyMigrationResumesWithoutRepeatingBatches() async throws {
        let cloud = TestCloud()
        let original = device()
        let entries = (0..<1001).map { drink(Double($0)) }
        let history = DrinkingSession(startTime: entries[0].timestamp, endTime: entries[0].timestamp, drinks: [entries[0]])
        original.defaults.set(try JSONEncoder().encode(entries), forKey: "drinks")
        original.defaults.set(try JSONEncoder().encode([history]), forKey: "drinkingSessions")
        original.defaults.set(1.5, forKey: "paceTarget")
        let first = JournalSyncController(store: original, cloud: cloud)
        await cloud.onNextSave { first.setEnabled(false) }
        await first.refreshInBackground()
        let interrupted = try XCTUnwrap(original.loadData().sync)
        XCTAssertFalse(interrupted.migrationComplete)
        // The server accepted a batch just before cancellation. Its echo on
        // relaunch must reconcile even though local acknowledgement never ran.
        let reopened = PersistenceManager(defaults: original.defaults)
        let resumed = JournalSyncController(store: reopened, cloud: cloud)
        XCTAssertFalse(resumed.enabled)
        resumed.setEnabled(true)
        await resumed.refreshInBackground()
        let state = try XCTUnwrap(reopened.loadData().sync)
        XCTAssertTrue(state.migrationComplete)
        XCTAssertEqual(state.itemsMigrated, 1005)
        XCTAssertTrue(state.pending.isEmpty)
        await resumed.refreshInBackground()
        let batches = await cloud.batches
        XCTAssertEqual(batches.count, 11)
        XCTAssertTrue(batches.allSatisfy { $0.count <= 100 })
        let keys = batches.flatMap { $0 }
        XCTAssertEqual(keys.count, 1005)
        XCTAssertEqual(Set(keys).count, keys.count)
        let other = device()
        await JournalSyncController(store: other, cloud: cloud).refreshInBackground()
        XCTAssertEqual(try other.loadData().drinks, entries)
        XCTAssertEqual(try other.loadData().sessions, [history])
        XCTAssertEqual(other.paceTarget, 1.5)
    }

    @MainActor func testOfflineEditsSurviveRelaunchAndDifferentAccountsCannotReadOrUpload() async throws {
        let cloud = TestCloud()
        let a = device()
        let sync = JournalSyncController(store: a, cloud: cloud)
        await sync.refreshInBackground()
        await cloud.signIn(as: nil)
        let entry = drink()
        let model = SessionViewModel(persistence: a)
        XCTAssertTrue(model.addDrink(entry, at: entry.timestamp))
        await sync.refreshInBackground()
        XCTAssertTrue(sync.needsAttention)
        XCTAssertEqual(try a.loadData().sync?.pending.count, 2)
        await cloud.signIn(as: "different")
        let relaunched = JournalSyncController(store: a, cloud: cloud)
        await relaunched.refreshInBackground()
        XCTAssertTrue(relaunched.needsAttention)
        let before = await cloud.items
        XCTAssertTrue(before.isEmpty)
        await cloud.signIn(as: "first")
        await cloud.failNextSave(.temporary(code: 4))
        await relaunched.refreshInBackground()
        XCTAssertEqual(relaunched.diagnostics.retryCount, 1)
        XCTAssertEqual(relaunched.diagnostics.lastErrorCode, 4)
        XCTAssertEqual(JournalSyncController.delay(for: 1), 2)
        XCTAssertEqual(JournalSyncController.delay(for: 20), 300)
        relaunched.retryNow()
        await relaunched.refreshInBackground()
        XCTAssertNotNil(relaunched.diagnostics.lastSync)
        XCTAssertEqual(try a.loadData().sync?.pending.count, 0)
        let other = device()
        await JournalSyncController(store: other, cloud: cloud).refreshInBackground()
        XCTAssertEqual(try other.loadData().drinks, [entry])
    }

    @MainActor func testConcurrentOfflineAdditionsAndEditsDuringUploadRemainQueued() async throws {
        let cloud = TestCloud()
        let a = device(), b = device()
        let syncA = JournalSyncController(store: a, cloud: cloud)
        let syncB = JournalSyncController(store: b, cloud: cloud)
        let modelA = SessionViewModel(persistence: a)
        let first = drink(), second = drink(1), third = drink(2)
        XCTAssertTrue(modelA.addDrink(first, at: first.timestamp))
        await syncA.refreshInBackground()
        await syncB.refreshInBackground()
        let modelB = SessionViewModel(persistence: b)
        XCTAssertTrue(modelA.addDrink(second, at: second.timestamp))
        XCTAssertTrue(modelB.addDrink(third, at: third.timestamp))
        var edited = second
        edited.abvPercent = 0
        await cloud.onNextSave { XCTAssertTrue(modelA.updateDrink(edited, at: third.timestamp)) }
        await syncA.refreshInBackground()
        await syncB.refreshInBackground()
        await syncA.refreshInBackground()
        XCTAssertEqual(try a.loadData().drinks, [first, edited, third])
        XCTAssertEqual(try b.loadData().drinks, [first, edited, third])
    }

    @MainActor func testDisableMakesNoRequestsRemovalIsExplicitAndKeepsLocalData() async throws {
        let cloud = TestCloud()
        let store = device()
        let sync = JournalSyncController(store: store, cloud: cloud)
        try store.update { $0.paceTarget = 1 }
        await sync.refreshInBackground()
        sync.setEnabled(false)
        let reads = await cloud.reads
        try store.update { $0.paceTarget = 2 }
        await sync.refreshInBackground()
        let pausedReads = await cloud.reads
        let pausedItems = await cloud.items
        XCTAssertEqual(reads, pausedReads)
        XCTAssertEqual(pausedItems.values.first?.value, .paceTarget(1))
        sync.setEnabled(true)
        await sync.refreshInBackground()
        let updated = await cloud.items
        XCTAssertEqual(updated.count, 1)
        XCTAssertEqual(updated.values.first?.value, .paceTarget(2))
        sync.removeFromCloud()
        await sync.refreshInBackground()
        let after = await cloud.items
        XCTAssertTrue(after.isEmpty)
        XCTAssertFalse(sync.enabled)
        XCTAssertEqual(try store.loadData().paceTarget, 2)
        XCTAssertNil(try store.loadData().sync?.token)
    }

    @MainActor func testPermanentFailureWaitsForManualRetry() async throws {
        let cloud = TestCloud()
        let store = device()
        try store.update { $0.paceTarget = 2 }
        let sync = JournalSyncController(store: store, cloud: cloud)
        await cloud.failNextSave(.permanent(code: 25, message: "Free space"))
        await sync.refreshInBackground()
        await sync.refreshInBackground()
        XCTAssertEqual(sync.status, "Free space")
        XCTAssertEqual(try store.loadData().sync?.pending.count, 1)
        sync.retryNow()
        await sync.refreshInBackground()
        XCTAssertFalse(sync.needsAttention)
        XCTAssertEqual(try store.loadData().sync?.pending.count, 0)
    }

    @MainActor func testInitialLocalLogAndCloudLogBothSurviveFirstPull() async throws {
        let cloud = TestCloud()
        let a = device(), b = device()
        let older = drink(), latest = drink(60)
        let syncA = JournalSyncController(store: a, cloud: cloud)
        let syncB = JournalSyncController(store: b, cloud: cloud)
        XCTAssertTrue(SessionViewModel(persistence: a).addDrink(older, at: older.timestamp))
        XCTAssertTrue(SessionViewModel(persistence: b).addDrink(latest, at: latest.timestamp))
        await syncA.refreshInBackground()
        await syncB.refreshInBackground()
        await syncA.refreshInBackground()
        let result = try a.loadData()
        XCTAssertEqual(result.drinks, [latest])
        XCTAssertEqual(result.sessions.first?.drinks, [older])
        XCTAssertEqual(result.journalValues, try b.loadData().journalValues)
    }

    func testSplitHeaderAndDrinkBatchesAndLateChildOfDeletedSession() throws {
        let store = device()
        let parent = UUID()
        let header = JournalValue.session(parent, nil)
        let entry = drink()
        let child = JournalValue.drink(parent, entry)
        func apply(_ record: JournalRecord) throws -> StoredAppData {
            try store.checkpoint { try $0.merge([record], token: Data([1]), at: Date()) }
        }
        let partial = try apply(JournalRecord(key: header.key, revision: .legacy, value: header))
        XCTAssertNil(partial.activeSessionID)
        let received = try apply(JournalRecord(key: child.key, revision: .legacy, value: child))
        XCTAssertEqual(received.drinks, [entry])
        XCTAssertEqual(received.sync?.pending.count, 0)
        let deletion = JournalRevision(time: Date(), nonce: UUID(), deleted: true)
        let deleted = try apply(JournalRecord(key: header.key, revision: deletion, value: nil))
        XCTAssertTrue(deleted.drinks.isEmpty)
        let late = JournalValue.drink(parent, drink(1))
        let result = try apply(JournalRecord(key: late.key, revision: .legacy, value: late))
        XCTAssertTrue(result.journalValues.isEmpty)
        let pending = try result.nextBatch(limit: 100)
        XCTAssertEqual(Set(pending.map(\.key)), [child.key, late.key])
        XCTAssertTrue(pending.allSatisfy { $0.revision.deleted })
    }

    func testNewerEditWinsAndLegacyCopyCannotRestoreDeletedPreference() throws {
        let store = device()
        let local = try store.update { $0.paceTarget = 2 }
        let existing = try XCTUnwrap(local.nextBatch(limit: 1).first)
        let stale = JournalRecord(key: existing.key, revision: .legacy, value: .paceTarget(3))
        let removed = JournalRevision(time: existing.revision.time.addingTimeInterval(1), nonce: UUID(), deleted: true)
        let deletion = JournalRecord(key: existing.key, revision: removed, value: nil)
        try store.checkpoint { try $0.merge([stale], token: Data([1]), at: Date()) }
        XCTAssertEqual(try store.loadData().paceTarget, 2)
        try store.checkpoint { try $0.merge([deletion], token: Data([2]), at: Date()) }
        try store.checkpoint { try $0.merge([existing], token: Data([3]), at: Date()) }
        XCTAssertNil(try store.loadData().paceTarget)
        XCTAssertEqual(try store.loadData().sync?.pending.count, 0)
    }

    func testInvalidPullPreservesJournalQueueAndCursor() throws {
        let store = device()
        let data = try store.update { $0.paceTarget = 1 }
        let invalid = JournalRecord(key: "bad-key", revision: .legacy, value: .paceTarget(3))
        XCTAssertThrowsError(try store.checkpoint { try $0.merge([invalid], token: Data([1]), at: Date()) })
        XCTAssertEqual(try store.loadData(), data)
    }
}
