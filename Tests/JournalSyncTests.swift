import XCTest
@testable import ClearSipCore

private actor TestCloud: JournalCloud {
    static let first = JournalAccess(account: "first", removalID: nil)
    private var user: String? = "first"
    private var changes: [JournalRecord] = []
    private var lookupFailure: SyncFailure?
    private var pullFailure: SyncFailure?
    private var saveFailure: SyncFailure?
    private var pageSize = 200
    private var interruptAt: Int?
    private var removalID: UUID?
    private var afterSave: (@MainActor () throws -> Void)?
    private(set) var batches: [[String]] = []
    private(set) var reads = 0
    private(set) var pulls: [String] = []
    private(set) var offsets: [Int] = []
    private(set) var zoneExists = false
    private(set) var items: [String: JournalRecord] = [:]

    func signIn(as user: String?) { self.user = user }
    func failNextLookup(_ error: SyncFailure) { lookupFailure = error }
    func paginate(limit: Int, interruptAt: Int) {
        pageSize = limit
        self.interruptAt = interruptAt
    }
    func failNextPull(_ error: SyncFailure) { pullFailure = error }
    func failNextSave(_ error: SyncFailure) { saveFailure = error }
    func onNextSave(_ action: @escaping @MainActor () throws -> Void) { afterSave = action }

    func observedIdentity() throws -> Data {
        guard let user else { throw SyncFailure.unavailable }
        return Data(user.utf8)
    }

    func account(for identity: Data) throws -> String {
        reads += 1
        guard let user, try observedIdentity() == identity else { throw SyncFailure.unavailable }
        if let lookupFailure {
            self.lookupFailure = nil
            throw lookupFailure
        }
        return user
    }

    func changes(for access: JournalAccess, since token: Data?) throws -> JournalChanges {
        guard user == access.account else { throw SyncFailure.differentAccount }
        try access.checkRemoval(removalID)
        if token == nil { zoneExists = true }
        pulls.append(access.account)
        if let pullFailure {
            self.pullFailure = nil
            throw pullFailure
        }
        let offset = try token.map { try JSONDecoder().decode(Int.self, from: $0) } ?? 0
        offsets.append(offset)
        if interruptAt == offset {
            interruptAt = nil
            throw SyncFailure.unavailable
        }
        if offset > changes.count { throw SyncFailure.zoneRemoved(removalID) }
        let end = min(offset + pageSize, changes.count)
        let delta = changes[offset..<end].reduce(into: [String: JournalRecord]()) { $0[$1.key] = $1 }
        return JournalChanges(records: Array(delta.values), token: try JSONEncoder().encode(end), moreComing: end < changes.count)
    }

    func save(_ records: [JournalRecord], for access: JournalAccess) async throws {
        guard user == access.account else { throw SyncFailure.differentAccount }
        try access.checkRemoval(removalID)
        if let saveFailure {
            self.saveFailure = nil
            throw saveFailure
        }
        let bytes = try JSONEncoder().encode(records)
        let decoded = try JSONDecoder().decode([JournalRecord].self, from: bytes)
        let edits = Dictionary(uniqueKeysWithValues: decoded.map { ($0.key, $0) })
        for key in Set(decoded.compactMap(\.parentKey)) where edits[key] == nil {
            if let header = items[key]?.clearingStaleHint(for: edits) {
                items[key] = header
                changes.append(header)
            }
        }
        batches.append(decoded.map(\.key))
        for record in decoded {
            items[record.key] = record
            changes.append(record)
        }
        let hook = afterSave
        afterSave = nil
        try await hook?()
    }

    func remove(for account: String) throws -> UUID {
        guard user == account else { throw SyncFailure.differentAccount }
        let id = UUID()
        removalID = id
        zoneExists = false
        items.removeAll()
        changes.removeAll()
        return id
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

    @MainActor func testFailedFirstLookupPinsIdentityAndConfirmationCannotFollowAnotherSwitch() async throws {
        let store = device(), cloud = TestCloud()
        let entry = drink()
        store.defaults.set(try JSONEncoder().encode([entry]), forKey: "drinks")
        await cloud.failNextLookup(.unavailable)
        await JournalSyncController(store: store, cloud: cloud).refreshInBackground()
        let pinned = try XCTUnwrap(store.loadExistingData()?.sync)
        XCTAssertEqual(pinned.identity, Data("first".utf8))
        XCTAssertNil(pinned.account)
        XCTAssertEqual(pinned.pending.count, 2)

        let reopened = PersistenceManager(defaults: store.defaults)
        let sync = JournalSyncController(store: reopened, cloud: cloud)
        await cloud.signIn(as: "second")
        await sync.refreshInBackground()
        let second = try XCTUnwrap(sync.identityToConfirm)
        sync.retryNow()
        await sync.refreshInBackground()
        XCTAssertEqual(try reopened.loadData().sync, pinned)

        await cloud.signIn(as: "third")
        sync.confirmIdentity(second)
        await sync.refreshInBackground()
        let third = try XCTUnwrap(sync.identityToConfirm)
        XCTAssertNotEqual(second, third)
        let pulls = await cloud.pulls
        let batches = await cloud.batches
        XCTAssertTrue(pulls.isEmpty)
        XCTAssertTrue(batches.isEmpty)
        sync.confirmIdentity(third)
        await sync.refreshInBackground()
        let synced = try XCTUnwrap(reopened.loadData().sync)
        XCTAssertEqual(synced.identity, third)
        XCTAssertEqual(synced.account, "third")
        XCTAssertTrue(synced.pending.isEmpty)
        let uploaded = await cloud.items
        XCTAssertEqual(uploaded.count, 2)
    }

    @MainActor func testFailedFirstPullBindsExistingJournalBeforeAccountSwitch() async throws {
        let cloud = TestCloud()
        let store = device()
        let entry = drink()
        store.defaults.set(try JSONEncoder().encode([entry]), forKey: "drinks")
        await cloud.failNextPull(.unavailable)
        await JournalSyncController(store: store, cloud: cloud).refreshInBackground()
        let saved = try XCTUnwrap(store.loadExistingData()?.sync)
        XCTAssertEqual(saved.account, "first")
        XCTAssertNil(saved.token)
        XCTAssertEqual(saved.pending.count, 2)

        await cloud.signIn(as: "second")
        let reopened = PersistenceManager(defaults: store.defaults)
        let sync = JournalSyncController(store: reopened, cloud: cloud)
        await sync.refreshInBackground()
        let pulls = await cloud.pulls
        let batches = await cloud.batches
        XCTAssertTrue(sync.needsAttention)
        XCTAssertEqual(pulls, ["first"])
        XCTAssertTrue(batches.isEmpty)
        XCTAssertEqual(try reopened.loadData().sync, saved)

        await cloud.signIn(as: "first")
        await sync.refreshInBackground()
        XCTAssertEqual(try reopened.loadData().sync?.pending.count, 0)
        let items = await cloud.items
        XCTAssertEqual(items.count, 2)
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

    @MainActor func testDeletingLastDrinkPreservesOfflineAdditionInEitherSyncOrder() async throws {
        for deleteFirst in [true, false] {
            try await checkConcurrentAddition(clearSession: false, deleteFirst: deleteFirst)
        }
    }

    @MainActor func testExplicitClearDeletesOfflineAdditionInEitherSyncOrder() async throws {
        for deleteFirst in [true, false] {
            try await checkConcurrentAddition(clearSession: true, deleteFirst: deleteFirst)
        }
    }

    @MainActor private func checkConcurrentAddition(clearSession: Bool, deleteFirst: Bool) async throws {
        let cloud = TestCloud()
        let a = device(), b = device()
        let syncA = JournalSyncController(store: a, cloud: cloud)
        let syncB = JournalSyncController(store: b, cloud: cloud)
        let modelA = SessionViewModel(persistence: a)
        let first = drink(), second = drink(1)
        XCTAssertTrue(modelA.addDrink(first, at: first.timestamp))
        let id = try XCTUnwrap(modelA.activeSessionID)
        await syncA.refreshInBackground()
        // Consume the original header so only the new drink arrives later.
        await syncA.refreshInBackground()
        await syncB.refreshInBackground()
        let modelB = SessionViewModel(persistence: b)
        if clearSession {
            modelA.clearAllDrinks(sessionID: id)
        } else {
            modelA.deleteDrink(id: first.id)
        }
        XCTAssertTrue(modelA.drinks.isEmpty)
        XCTAssertTrue(modelB.addDrink(second, at: second.timestamp))
        let order = deleteFirst ? [syncA, syncB] : [syncB, syncA]
        for controller in order + order { await controller.refreshInBackground() }

        let items = await cloud.items
        XCTAssertEqual(items[JournalValue.sessionKey(id)]?.revision.deleted, clearSession)
        XCTAssertEqual(items[JournalValue.drink(id, first).key]?.revision.deleted, true)
        XCTAssertEqual(items[JournalValue.drink(id, second).key]?.revision.deleted, clearSession)
        for store in [a, b] {
            let data = try store.loadData()
            XCTAssertEqual(data.activeSessionID, clearSession ? nil : id)
            XCTAssertEqual(data.drinks, clearSession ? [] : [second])
            XCTAssertTrue(data.sessions.isEmpty)
            XCTAssertEqual(data.sync?.pending.count, 0)
        }
    }

    @MainActor func testLegacyCopyDropsPendingHeaderWhenPeerDeletesOnlyDrinkBeforeUpload() async throws {
        let a = device(), b = device(), cloud = TestCloud()
        let entry = drink()
        for store in [a, b] {
            store.defaults.set(try JSONEncoder().encode([entry]), forKey: "drinks")
            XCTAssertEqual(try store.loadData().activeSessionID, entry.id)
        }
        SessionViewModel(persistence: a).deleteDrink(id: entry.id)
        await JournalSyncController(store: a, cloud: cloud).refreshInBackground()
        let sync = JournalSyncController(store: b, cloud: cloud)
        await sync.refreshInBackground()
        let merged = try b.loadData()
        XCTAssertNil(merged.activeSessionID)
        XCTAssertEqual(merged.sync?.versions[JournalValue.sessionKey(entry.id)]?.deleted, false)
        XCTAssertTrue(try merged.nextBatch(limit: 100).isEmpty)
        XCTAssertFalse(sync.needsAttention)
        // Simulate a journal persisted by the previous merge implementation.
        try b.checkpoint { $0.sync?.pending.insert(JournalValue.sessionKey(entry.id)) }
        try b.update { $0.paceTarget = 1.5 }
        await sync.refreshInBackground()
        let items = await cloud.items
        XCTAssertNil(items[JournalValue.sessionKey(entry.id)])
        XCTAssertEqual(items[JournalValue.drink(entry.id, entry).key]?.revision.deleted, true)
        XCTAssertEqual(items[JournalValue.paceTarget(1.5).key]?.value, .paceTarget(1.5))
        XCTAssertEqual(try b.loadData().sync?.pending.count, 0)
    }

    @MainActor func testDeletingOnlyDrinkBeforeFirstUploadLeavesValidQueue() async throws {
        let store = device()
        let model = SessionViewModel(persistence: store)
        let entry = drink()
        XCTAssertTrue(model.addDrink(entry, at: entry.timestamp))
        let id = try XCTUnwrap(model.activeSessionID)
        model.deleteDrink(id: entry.id)
        let batch = try store.loadData().nextBatch(limit: 100)
        XCTAssertEqual(batch.map(\.key), [JournalValue.drink(id, entry).key])
        XCTAssertTrue(try XCTUnwrap(batch.first).revision.deleted)
    }

    @MainActor func testClearConfirmationCannotDeleteReplacementAfterRefresh() async throws {
        let cloud = TestCloud()
        let a = device(), b = device()
        let syncA = JournalSyncController(store: a, cloud: cloud)
        let model = SessionViewModel(persistence: a)
        let first = drink(), replacement = drink(1)
        XCTAssertTrue(model.addDrink(first, at: first.timestamp))
        let confirmedID = try XCTUnwrap(model.activeSessionID)
        await syncA.refreshInBackground()
        XCTAssertTrue(SessionViewModel(persistence: b).addDrink(replacement, at: replacement.timestamp))
        await JournalSyncController(store: b, cloud: cloud).refreshInBackground()
        await syncA.refreshInBackground()
        let refreshed = try a.loadData()
        XCTAssertEqual(refreshed.drinks, [replacement])
        XCTAssertNotEqual(refreshed.activeSessionID, confirmedID)

        // Confirm both before and after SwiftUI observes the refresh.
        model.clearAllDrinks(sessionID: confirmedID)
        model.reload()
        model.clearAllDrinks(sessionID: confirmedID)
        XCTAssertNil(model.storageError)
        XCTAssertEqual(model.drinks, [replacement])
        XCTAssertEqual(try a.loadData(), refreshed)
    }

    @MainActor func testEditFailsWhenSyncDeletesOrArchivesDrink() async throws {
        for archive in [false, true] {
            let cloud = TestCloud()
            let a = device(), b = device()
            let syncA = JournalSyncController(store: a, cloud: cloud)
            let syncB = JournalSyncController(store: b, cloud: cloud)
            let editor = SessionViewModel(persistence: a)
            let entry = drink()
            XCTAssertTrue(editor.addDrink(entry, at: entry.timestamp))
            XCTAssertNil(editor.editConflict(for: entry))
            await syncA.refreshInBackground()
            await syncB.refreshInBackground()
            let other = SessionViewModel(persistence: b)
            if archive { other.endSession(at: entry.timestamp) }
            else { other.deleteDrink(id: entry.id) }
            await syncB.refreshInBackground()
            await syncA.refreshInBackground()

            let refreshed = try a.loadData()
            var draft = entry
            draft.amountOz = 4
            XCTAssertFalse(editor.updateDrink(draft, at: entry.timestamp))
            XCTAssertNotNil(editor.editConflict(for: entry))
            XCTAssertNil(editor.editConflict(for: nil))
            XCTAssertTrue(editor.drinks.isEmpty)
            XCTAssertNil(editor.storageError)
            XCTAssertEqual(editor.sessions.flatMap(\.drinks), archive ? [entry] : [])
            XCTAssertEqual(try a.loadData(), refreshed)
        }
    }

    func testPaceTargetRefreshFollowsSavedNumbersAndPreservesDrafts() {
        let locale = Locale(identifier: "fr_FR")
        func refresh(_ text: String, from previous: Double?, to current: Double?) -> String {
            DrinkInputParser.refreshedPaceTarget(text, from: previous, to: current, locale: locale)
        }
        let saved = refresh("1", from: nil, to: 1)
        XCTAssertEqual(refresh(saved, from: 1, to: 2.5), "2,5")
        XCTAssertEqual(refresh("2,50", from: 2.5, to: nil), "")
        XCTAssertEqual(refresh("", from: nil, to: 1.5), "1,5")
        XCTAssertEqual(refresh("1,25", from: 1, to: 2), "1,25")
        XCTAssertEqual(refresh("", from: 1, to: 2), "")
        XCTAssertEqual(refresh(",", from: nil, to: 2), ",")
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

    @MainActor func testRemovalStopsTokenlessDeviceUntilExplicitReenablement() async throws {
        let a = device(), b = device(), cloud = TestCloud()
        let owner = JournalSyncController(store: a, cloud: cloud)
        try a.update { $0.paceTarget = 1 }
        await owner.refreshInBackground()
        try b.update { $0.paceTarget = 2 }
        await cloud.failNextPull(.unavailable)
        await JournalSyncController(store: b, cloud: cloud).refreshInBackground()
        XCTAssertNil(try b.loadData().sync?.token)
        owner.removeFromCloud()
        await owner.refreshInBackground()
        let removal = try XCTUnwrap(a.loadData().sync?.removalID)

        let interrupted = JournalSyncController(store: b, cloud: cloud)
        await interrupted.refreshInBackground()
        XCTAssertFalse(interrupted.enabled)
        XCTAssertEqual(try b.loadData().sync?.removalID, removal)
        XCTAssertEqual(try b.loadData().paceTarget, 2)
        let reopened = JournalSyncController(store: PersistenceManager(defaults: b.defaults), cloud: cloud)
        reopened.retryNow()
        await reopened.refreshInBackground()
        let exists = await cloud.zoneExists
        let before = await cloud.items
        XCTAssertFalse(exists)
        XCTAssertTrue(before.isEmpty)

        reopened.setEnabled(true)
        await reopened.refreshInBackground()
        let after = await cloud.items
        XCTAssertEqual(after.values.first?.value, .paceTarget(2))
        XCTAssertNotNil(try b.loadData().sync?.token)
        owner.removeFromCloud()
        await owner.refreshInBackground()
        await reopened.refreshInBackground()
        XCTAssertFalse(reopened.enabled)
        XCTAssertNotEqual(try b.loadData().sync?.removalID, removal)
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

    @MainActor func testLateOfflineDrinkReopensOnlyAutomaticallyArchivedLog() async throws {
        for endExplicitly in [false, true] {
            let a = device(), b = device(), cloud = TestCloud()
            let owner = SessionViewModel(persistence: a)
            let peer = SessionViewModel(persistence: b)
            let syncA = JournalSyncController(store: a, cloud: cloud)
            let syncB = JournalSyncController(store: b, cloud: cloud)
            let first = drink(), competing = drink(60), late = drink(120)
            XCTAssertTrue(owner.addDrink(first, at: first.timestamp))
            let id = try XCTUnwrap(owner.activeSessionID)
            await syncA.refreshInBackground()
            XCTAssertTrue(peer.addDrink(competing, at: competing.timestamp))
            await syncB.refreshInBackground()
            let partial = try b.loadData()
            XCTAssertEqual(partial.sessions.map(\.id), [id])
            XCTAssertEqual(partial.sync?.competingSessions, Set([id]))
            XCTAssertEqual(partial.drinks, [competing])
            XCTAssertTrue(owner.addDrink(late, at: late.timestamp))
            if endExplicitly { owner.endSession(at: late.timestamp) }
            await syncA.refreshInBackground()
            let reopened = PersistenceManager(defaults: b.defaults)
            await JournalSyncController(store: reopened, cloud: cloud).refreshInBackground()
            await syncA.refreshInBackground()
            let fresh = device()
            await JournalSyncController(store: fresh, cloud: cloud).refreshInBackground()
            for store in [a, reopened, fresh] {
                let data = try store.loadData()
                XCTAssertEqual(data.drinks, endExplicitly ? [competing] : [first, late])
                XCTAssertEqual(data.sessions.flatMap(\.drinks), endExplicitly ? [first, late] : [competing])
                XCTAssertEqual(data.sync?.pending.count, 0)
            }
            if !endExplicitly {
                owner.deleteDrink(id: late.id)
                XCTAssertEqual(owner.drinks, [competing])
                await syncA.refreshInBackground()
                await syncB.refreshInBackground()
                XCTAssertEqual(try b.loadData().drinks, [competing])
                XCTAssertEqual(try b.loadData().sessions.flatMap(\.drinks), [first])
            }
        }
    }

    @MainActor func testCompetingLogUsesLatestDrinkAcrossSplitBatchesAndRelaunch() async throws {
        let cloud = TestCloud()
        let source = device(), receiver = device()
        let oldest = drink(), local = drink(60), newest = drink(120)
        source.defaults.set(try JSONEncoder().encode([oldest, newest]), forKey: "drinks")
        let outgoing = try source.loadData()
        let incomingID = try XCTUnwrap(outgoing.activeSessionID)
        let records = try outgoing.nextBatch(limit: 100)
        func record(_ value: JournalValue) throws -> JournalRecord {
            try XCTUnwrap(records.first { $0.key == value.key })
        }
        let model = SessionViewModel(persistence: receiver)
        XCTAssertTrue(model.addDrink(local, at: local.timestamp))
        let localID = try XCTUnwrap(model.activeSessionID)

        try await cloud.save([record(.session(incomingID, nil))], for: TestCloud.first)
        await JournalSyncController(store: receiver, cloud: cloud).refreshInBackground()
        XCTAssertEqual(try receiver.loadData().drinks, [local])

        let reopened = PersistenceManager(defaults: receiver.defaults)
        let sync = JournalSyncController(store: reopened, cloud: cloud)
        try await cloud.save([record(.drink(incomingID, oldest))], for: TestCloud.first)
        await sync.refreshInBackground()
        let partial = try reopened.loadData()
        XCTAssertEqual(partial.activeSessionID, incomingID)
        XCTAssertEqual(partial.sessions.map(\.id), [localID])

        try await cloud.save([record(.drink(incomingID, newest))], for: TestCloud.first)
        await sync.refreshInBackground()
        let result = try reopened.loadData()
        XCTAssertEqual(result.drinks, [oldest, newest])
        XCTAssertEqual(result.sessions.first?.drinks, [local])
        XCTAssertNil(result.sync?.incomingLatest)
        await JournalSyncController(store: source, cloud: cloud).refreshInBackground()
        XCTAssertEqual(try source.loadData().journalValues, result.journalValues)
    }

    @MainActor func testEditedOrDeletedLatestDrinkClearsCloudHintWithoutRevisingHeader() async throws {
        for count in [1, 2] {
            for deleting in [false, true] {
                let a = device(), b = device(), cloud = TestCloud()
                let model = SessionViewModel(persistence: a)
                let first = drink(), latest = drink(60)
                if count == 2 { XCTAssertTrue(model.addDrink(first, at: first.timestamp)) }
                XCTAssertTrue(model.addDrink(latest, at: latest.timestamp))
                let id = try XCTUnwrap(model.activeSessionID)
                let header = JournalValue.sessionKey(id)
                await JournalSyncController(store: a, cloud: cloud).refreshInBackground()
                let before = await cloud.items
                let original = try XCTUnwrap(before[header])
                XCTAssertEqual(original.latestDrink?.timestamp, latest.timestamp)

                let peer = JournalSyncController(store: b, cloud: cloud)
                await peer.refreshInBackground()
                let editor = SessionViewModel(persistence: b)
                if deleting {
                    editor.deleteDrink(id: latest.id)
                } else {
                    var edited = latest
                    edited.timestamp = drink(-60).timestamp
                    XCTAssertTrue(editor.updateDrink(edited, at: latest.timestamp))
                }
                await peer.refreshInBackground()
                let after = await cloud.items
                let cleaned = try XCTUnwrap(after[header])
                XCTAssertNil(cleaned.latestDrink)
                XCTAssertEqual(cleaned.revision, original.revision)
                XCTAssertEqual(cleaned.value, .session(id, nil))
                let child = try XCTUnwrap(after[JournalValue.drink(id, latest).key])
                XCTAssertEqual(child.revision.deleted, deleting)
                XCTAssertEqual(try b.loadData().sync?.pending.count, 0)
            }
        }
    }

    @MainActor func testLaterBatchesOfPublishedLogSendNewestAdditionFirst() async throws {
        let cloud = TestCloud()
        let store = device()
        let model = SessionViewModel(persistence: store)
        let first = drink()
        XCTAssertTrue(model.addDrink(first, at: first.timestamp))
        await JournalSyncController(store: store, cloud: cloud).refreshInBackground()
        let id = try XCTUnwrap(model.activeSessionID)
        var older = drink(1), newest = drink(2)
        older.id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        newest.id = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        XCTAssertTrue(model.addDrink(older, at: older.timestamp))
        XCTAssertTrue(model.addDrink(newest, at: newest.timestamp))
        let batch = try store.loadData().nextBatch(limit: 1)
        XCTAssertEqual(batch.first?.value, .drink(id, newest))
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

    @MainActor func testInterruptedPullCheckpointsEachPageBeforeResumingAndUploading() async throws {
        let cloud = TestCloud(), store = device()
        let id = UUID(), entry = drink()
        let target = JournalValue.paceTarget(1.5)
        let child = JournalValue.drink(id, entry)
        let parent = JournalValue.session(id, nil)
        let records = [target, child, parent].map { JournalRecord(key: $0.key, revision: .legacy, value: $0) }
        try await cloud.save(records, for: TestCloud.first)
        await cloud.paginate(limit: 1, interruptAt: 2)
        try store.update { $0.profile = UserProfile(name: "Local") }
        let first = JournalSyncController(store: store, cloud: cloud)
        await first.refreshInBackground()
        XCTAssertTrue(first.needsAttention)
        let partial = try XCTUnwrap(store.loadExistingData())
        XCTAssertEqual(partial.sync?.token, try JSONEncoder().encode(2))
        XCTAssertEqual(partial.paceTarget, 1.5)
        XCTAssertEqual(partial.sync?.waitingForHeader?[child.key]?.value, child)
        XCTAssertEqual(partial.sync?.pending.count, 1)
        let interruptedWrites = await cloud.batches
        XCTAssertEqual(interruptedWrites.count, 1)

        let reopened = PersistenceManager(defaults: store.defaults)
        let resumed = JournalSyncController(store: reopened, cloud: cloud)
        await resumed.refreshInBackground()
        let offsets = await cloud.offsets
        XCTAssertEqual(offsets, [0, 1, 2, 2])
        let complete = try reopened.loadData()
        XCTAssertNil(complete.sync?.waitingForHeader)
        XCTAssertEqual(complete.drinks, [entry])
        XCTAssertEqual(complete.paceTarget, 1.5)
        XCTAssertEqual(complete.sync?.pending.count, 0)
        XCTAssertEqual(complete.sync?.token, try JSONEncoder().encode(3))
        let items = await cloud.items
        XCTAssertEqual(items.count, 4)
    }

    func testPartialPageCannotOverrideSessionDeletionWithDerivedBounds() throws {
        let store = device()
        let id = UUID(), first = drink(), late = drink(60)
        let history = JournalValue.History(start: first.timestamp, end: first.timestamp, name: "Dinner")
        let header = JournalValue.session(id, history)
        let child = JournalValue.drink(id, late)
        let initial = [header, JournalValue.drink(id, first)].map {
            JournalRecord(key: $0.key, revision: .legacy, value: $0)
        }
        try store.checkpoint { try $0.merge(initial, token: Data([1]), at: first.timestamp) }
        let partial = try store.checkpoint {
            try $0.merge([JournalRecord(key: child.key, revision: .legacy, value: child)],
                         token: Data([2]), at: late.timestamp, moreComing: true)
        }
        XCTAssertEqual(partial.sessions.first?.endTime, late.timestamp)
        XCTAssertEqual(partial.sync?.versions[header.key], .legacy)
        let deletion = JournalRevision(time: first.timestamp, nonce: UUID(), deleted: true)
        let resumed = PersistenceManager(defaults: store.defaults)
        let result = try resumed.checkpoint {
            try $0.merge([JournalRecord(key: header.key, revision: deletion, value: nil)],
                         token: Data([3]), at: late.timestamp)
        }
        XCTAssertTrue(result.journalValues.isEmpty)
        XCTAssertEqual(result.sync?.versions[header.key], deletion)
        XCTAssertTrue(try result.nextBatch(limit: 100).allSatisfy { $0.revision.deleted })
    }

    func testInvalidPullPreservesJournalQueueAndCursor() throws {
        let store = device()
        let data = try store.update { $0.paceTarget = 1 }
        let invalid = JournalRecord(key: "bad-key", revision: .legacy, value: .paceTarget(3))
        XCTAssertThrowsError(try store.checkpoint { try $0.merge([invalid], token: Data([1]), at: Date()) })
        XCTAssertEqual(try store.loadData(), data)
    }
}
