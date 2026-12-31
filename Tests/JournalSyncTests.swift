import XCTest
@testable import ClearSipCore

private actor TestCloud: JournalCloud {
    static let first = JournalAccess(account: "first", removalID: nil)
    private var user: String? = "first"
    private var token: String?
    private var changes: [JournalRecord] = []
    private var lookupFailure: SyncFailure?
    private var pullFailure: SyncFailure?
    private var saveFailure: SyncFailure?
    private var pageSize = 200
    private var interruptAt: Int?
    enum Interruption { case beforeDelete, zoneStillPresent, beforeCompletion }
    private var interruption: Interruption?
    private(set) var marker: JournalRemoval?
    private var zoneName: String?
    private(set) var fence: JournalFence?
    private var afterLookup: (@MainActor () throws -> Void)?
    private var beforeCommit: (@MainActor () async throws -> Void)?
    private var afterSave: (@MainActor () throws -> Void)?
    private(set) var batches: [[String]] = []
    private(set) var reads = 0
    private(set) var pulls: [String] = []
    private(set) var offsets: [Int] = []
    var hasZone: Bool { zoneName != nil }
    private(set) var items: [String: JournalRecord] = [:]

    func signIn(as user: String?, token: String? = nil) {
        self.user = user
        self.token = token
    }
    func interruptRemoval(at step: Interruption) { interruption = step }
    func onNextLookup(_ action: @escaping @MainActor () throws -> Void) { afterLookup = action }
    func failNextLookup(_ error: SyncFailure) { lookupFailure = error }
    func paginate(limit: Int, interruptAt: Int) {
        pageSize = limit
        self.interruptAt = interruptAt
    }
    func failNextPull(_ error: SyncFailure) { pullFailure = error }
    func failNextSave(_ error: SyncFailure) { saveFailure = error }
    func onNextCommit(_ action: @escaping @MainActor () async throws -> Void) { beforeCommit = action }
    func onNextSave(_ action: @escaping @MainActor () throws -> Void) { afterSave = action }

    func observedIdentity() throws -> Data {
        guard let user else { throw SyncFailure.unavailable }
        return Data((token ?? user).utf8)
    }

    func account(for identity: Data) async throws -> String {
        reads += 1
        guard let user, try observedIdentity() == identity else { throw SyncFailure.unavailable }
        if let lookupFailure {
            self.lookupFailure = nil
            throw lookupFailure
        }
        let hook = afterLookup
        afterLookup = nil
        try await hook?()
        return user
    }

    func changes(for access: JournalAccess, since token: Data?) throws -> JournalChanges {
        guard user == access.account else { throw SyncFailure.differentAccount }
        try access.checkRemoval(marker)
        if token == nil && access.generation == nil { zoneName = access.zoneName }
        guard zoneName == access.zoneName else { throw SyncFailure.zoneMissing }
        if fence == nil && access.generation == nil { fence = JournalFence() }
        guard let fence else { throw SyncFailure.zoneMissing }
        if let generation = access.generation, generation != fence.generation { throw SyncFailure.zoneMissing }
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
        guard offset <= changes.count else { throw PersistenceError.invalidRecords }
        let end = min(offset + pageSize, changes.count)
        let delta = changes[offset..<end].reduce(into: [String: JournalRecord]()) { $0[$1.key] = $1 }
        return JournalChanges(records: Array(delta.values), token: try JSONEncoder().encode(end),
                              moreComing: end < changes.count, generation: fence.generation)
    }

    func finishDelayedCreation(withFence: Bool) {
        zoneName = Self.first.zoneName
        if withFence { fence = JournalFence() }
    }

    func seed(_ records: [JournalRecord]) async throws {
        if zoneName == nil { finishDelayedCreation(withFence: true) }
        var access = Self.first
        access.generation = fence?.generation
        try await save(records, for: access)
    }

    func save(_ records: [JournalRecord], for access: JournalAccess) async throws {
        guard user == access.account else { throw SyncFailure.differentAccount }
        try access.checkRemoval(marker)
        if let saveFailure {
            self.saveFailure = nil
            throw saveFailure
        }
        let fetched = fence
        let next = try access.fenceForUpload(fetched)
        let before = beforeCommit
        beforeCommit = nil
        try await before?()
        // Model the server's conditional, atomic save after the last marker read.
        guard zoneName == access.zoneName, fence == fetched else { throw SyncFailure.zoneMissing }
        fence = next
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

    func removal(for account: String) throws -> JournalRemoval? {
        guard user == account else { throw SyncFailure.differentAccount }
        return marker
    }

    func replaceRemoval(_ expected: JournalRemoval?, with next: JournalRemoval, for account: String) throws {
        guard user == account, marker == expected else { throw PersistenceError.verificationFailed }
        if case .completed = next, interruption == .beforeCompletion {
            interruption = nil
            throw SyncFailure.unavailable
        }
        marker = try JournalRemoval.decode(JSONEncoder().encode(next))
    }

    func deleteZone(for access: JournalAccess) throws {
        guard user == access.account else { throw SyncFailure.differentAccount }
        if interruption == .beforeDelete {
            interruption = nil
            throw SyncFailure.unavailable
        }
        if interruption == .zoneStillPresent {
            interruption = nil
            return
        }
        guard access.zoneName == zoneName else { return }
        zoneName = nil
        fence = nil
        items.removeAll()
        changes.removeAll()
    }

    func zoneExists(for access: JournalAccess) throws -> Bool {
        guard user == access.account else { throw SyncFailure.differentAccount }
        return zoneName == access.zoneName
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

    @MainActor private func confirmFirstSync(_ sync: JournalSyncController) async throws {
        await sync.refreshInBackground()
        let identity = try XCTUnwrap(sync.identityToConfirm)
        sync.confirmIdentity(identity)
        await sync.refreshInBackground()
    }

    @MainActor private func confirmRemoval(_ sync: JournalSyncController) async throws {
        let identity = await sync.prepareRemoval()
        sync.removeFromCloud(confirmedIdentity: try XCTUnwrap(identity))
        await sync.refreshInBackground()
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
        try await confirmFirstSync(syncA)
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
        try await confirmFirstSync(first)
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
        XCTAssertEqual(synced.identity, third.observed)
        XCTAssertEqual(synced.account, "third")
        XCTAssertTrue(synced.pending.isEmpty)
        let uploaded = await cloud.items
        XCTAssertEqual(uploaded.count, 2)
    }

    @MainActor func testUnverifiedUpgradeCannotUploadHistoryPhotoOrTargetInBackground() async throws {
        let entry = drink()
        let session = DrinkingSession(startTime: entry.timestamp, endTime: entry.timestamp, drinks: [entry])
        let profile = UserProfile(name: "Local", profilePictureData: Data([1, 2]))
        for original in [StoredAppData(profile: profile), StoredAppData(sessions: [session]), StoredAppData(paceTarget: 1)] {
            let store = device(), cloud = TestCloud()
            store.defaults.set(try JSONEncoder().encode(original), forKey: PersistenceManager.storageKey)
            await cloud.signIn(as: "new")
            let first = JournalSyncController(store: store, cloud: cloud)
            await first.refreshInBackground()
            XCTAssertEqual(first.identityToConfirm?.observed, Data("new".utf8))
            XCTAssertNil(try store.loadData().sync?.account)
            first.setEnabled(false)
            let reopened = JournalSyncController(store: PersistenceManager(defaults: store.defaults), cloud: cloud)
            reopened.setEnabled(true)
            await reopened.refreshInBackground()
            reopened.retryNow()
            await reopened.refreshInBackground()
            let pulls = await cloud.pulls
            let writes = await cloud.batches
            XCTAssertTrue(pulls.isEmpty)
            XCTAssertTrue(writes.isEmpty)
            XCTAssertEqual(try store.loadData().journalValues, original.journalValues)
            reopened.confirmIdentity(try XCTUnwrap(reopened.identityToConfirm))
            await reopened.refreshInBackground()
            let uploaded = await cloud.items
            XCTAssertEqual(uploaded.compactMapValues(\.value), original.journalValues)
            XCTAssertEqual(try store.loadData().sync?.account, "new")
        }
    }

    @MainActor func testEditDuringInitialLookupAndRemovalNeverGrantUploadConsent() async throws {
        let store = device(), cloud = TestCloud()
        let sync = JournalSyncController(store: store, cloud: cloud)
        await cloud.onNextLookup {
            XCTAssertEqual(try store.loadData().sync?.identity, Data("first".utf8))
            try store.update { $0.paceTarget = 2 }
        }
        await sync.refreshInBackground()
        XCTAssertNotNil(sync.identityToConfirm)
        try store.update { $0.paceTarget = nil }
        try await confirmRemoval(sync)
        XCTAssertNil(try store.loadData().sync?.account)
        sync.setEnabled(true)
        await sync.refreshInBackground()
        XCTAssertNotNil(sync.identityToConfirm)
        let batches = await cloud.batches
        XCTAssertTrue(batches.isEmpty)
        let pending = try store.loadData().nextBatch(limit: 10)
        XCTAssertEqual(pending.count, 1)
        XCTAssertTrue(try XCTUnwrap(pending.first).revision.deleted)
    }

    @MainActor func testConfirmationRequiresBothObservedTokenAndVerifiedAccount() async throws {
        let store = device(), cloud = TestCloud()
        try store.update { $0.paceTarget = 2 }
        let sync = JournalSyncController(store: store, cloud: cloud)
        await sync.refreshInBackground()
        let original = try XCTUnwrap(sync.identityToConfirm)
        await cloud.signIn(as: "second", token: "first")
        sync.confirmIdentity(original)
        await sync.refreshInBackground()
        let replacement = try XCTUnwrap(sync.identityToConfirm)
        XCTAssertEqual(original.observed, replacement.observed)
        XCTAssertNotEqual(original.account, replacement.account)
        XCTAssertNil(try store.loadData().sync?.account)
        let writes = await cloud.batches
        XCTAssertTrue(writes.isEmpty)
        sync.confirmIdentity(replacement)
        await sync.refreshInBackground()
        XCTAssertEqual(try store.loadData().sync?.account, "second")
        await cloud.signIn(as: "second", token: "rotated")
        await sync.refreshInBackground()
        XCTAssertNotNil(sync.identityToConfirm)
    }

    @MainActor func testUnboundRemovalRejectsIdentityChangeWhileDialogIsOpen() async throws {
        for (user, token) in [("second", "second"), ("second", "first"), ("first", "rotated")] {
            let store = device(), cloud = TestCloud()
            try store.update { $0.paceTarget = 1 }
            let sync = JournalSyncController(store: store, cloud: cloud)
            sync.setEnabled(false)
            let verified = await sync.prepareRemoval()
            let original = try XCTUnwrap(verified)
            let before = try store.loadData()
            XCTAssertNil(before.sync?.account)
            XCTAssertNil(before.sync?.unboundRemovalAccount)

            await cloud.signIn(as: user, token: token)
            let other = device()
            try other.update { $0.paceTarget = 2 }
            try await confirmFirstSync(JournalSyncController(store: other, cloud: cloud))
            sync.removeFromCloud(confirmedIdentity: original)
            await sync.refreshInBackground()

            let marker = await cloud.marker
            let items = await cloud.items
            XCTAssertNil(marker)
            XCTAssertEqual(items.values.first?.value, .paceTarget(2))
            XCTAssertTrue(sync.needsAttention)
            XCTAssertEqual(try store.loadData(), before)
        }
    }

    @MainActor func testUnboundRemovalDoesNotSelectAnotherAccountsZone() async throws {
        let store = device(), first = TestCloud(), second = TestCloud()
        try store.update { $0.paceTarget = 1 }
        let original = JournalSyncController(store: store, cloud: first)
        try await confirmRemoval(original)
        XCTAssertNotNil(try store.loadData().sync?.removalID)
        XCTAssertNil(try store.loadData().sync?.account)
        await second.signIn(as: "second")
        let next = JournalSyncController(store: store, cloud: second)
        next.setEnabled(true)
        try await confirmFirstSync(next)
        let state = try XCTUnwrap(store.loadData().sync)
        XCTAssertEqual(state.account, "second")
        XCTAssertNil(state.removalID)
        XCTAssertNil(state.unboundRemovalAccount)
        XCTAssertTrue(state.pending.isEmpty)
        let uploaded = await second.items
        XCTAssertEqual(uploaded.values.first?.value, .paceTarget(1))
    }

    @MainActor func testFailedFirstPullBindsExistingJournalBeforeAccountSwitch() async throws {
        let cloud = TestCloud()
        let store = device()
        let entry = drink()
        store.defaults.set(try JSONEncoder().encode([entry]), forKey: "drinks")
        await cloud.failNextPull(.unavailable)
        try await confirmFirstSync(JournalSyncController(store: store, cloud: cloud))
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
        try await confirmFirstSync(syncA)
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
        try await confirmFirstSync(syncA)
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
        if clearSession {
            let deletion = try XCTUnwrap(items[JournalValue.sessionKey(id)]?.revision)
            XCTAssertEqual(items[JournalValue.drink(id, first).key]?.revision, deletion)
            XCTAssertEqual(items[JournalValue.drink(id, second).key]?.revision, deletion)
        }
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
        try await confirmFirstSync(JournalSyncController(store: a, cloud: cloud))
        let sync = JournalSyncController(store: b, cloud: cloud)
        try await confirmFirstSync(sync)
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

    @MainActor func testLegacyDeletionAlsoWinsWhenIntactCopyUploadsFirst() async throws {
        let a = device(), b = device(), cloud = TestCloud()
        let entry = drink()
        for store in [a, b] { store.defaults.set(try JSONEncoder().encode([entry]), forKey: "drinks") }
        SessionViewModel(persistence: a).deleteDrink(id: entry.id)
        let intact = JournalSyncController(store: b, cloud: cloud)
        try await confirmFirstSync(intact)
        try await confirmFirstSync(JournalSyncController(store: a, cloud: cloud))
        await intact.refreshInBackground()
        for store in [a, b] {
            let result = try store.loadData()
            XCTAssertNil(result.activeSessionID)
            XCTAssertTrue(try result.nextBatch(limit: 10).isEmpty)
        }
        let items = await cloud.items
        let header = try XCTUnwrap(items[JournalValue.sessionKey(entry.id)])
        XCTAssertEqual(header.revision, .legacy)
        XCTAssertNil(header.latestDrink)
        XCTAssertEqual(items[JournalValue.drink(entry.id, entry).key]?.revision.deleted, true)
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
        try await confirmFirstSync(syncA)
        XCTAssertTrue(SessionViewModel(persistence: b).addDrink(replacement, at: replacement.timestamp))
        try await confirmFirstSync(JournalSyncController(store: b, cloud: cloud))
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

    @MainActor func testDeleteConfirmationRejectsRemoteEditOrReplacementSession() async throws {
        for replaceSession in [false, true] {
            let store = device(), entry = drink()
            let model = SessionViewModel(persistence: store)
            XCTAssertTrue(model.addDrink(entry, at: entry.timestamp))
            let displayed = try XCTUnwrap(model.activeSessionID)
            let replacement = UUID()
            var edited = entry
            edited.barcode = try XCTUnwrap(DrinkBarcode(rawValue: "036000291452"))
            // A legacy copy may contain an identical drink under another parent.
            let changes: [JournalValue] = replaceSession
                ? [.session(replacement, nil), .drink(replacement, entry), .drink(replacement, drink(60))]
                : [.drink(displayed, edited)]
            let records = changes.map {
                JournalRecord(key: $0.key, revision: .init(time: .distantFuture, nonce: UUID(), deleted: false), value: $0)
            }
            let refreshed = try store.checkpoint { try $0.merge(records, token: Data([1])) }
            XCTAssertNil(model.editConflict(for: entry, sessionID: displayed))
            XCTAssertFalse(model.deleteDrink(entry, sessionID: displayed))
            XCTAssertNotNil(model.editConflict(for: entry, sessionID: displayed))
            XCTAssertFalse(model.deleteDrink(entry, sessionID: displayed))
            XCTAssertNil(model.storageError)
            XCTAssertEqual(try store.loadData(), refreshed)
        }
    }

    @MainActor func testEndAndSaveRejectsReplacementBeforeViewRefresh() async throws {
        let store = device(), entry = drink(), replacement = UUID()
        let model = SessionViewModel(persistence: store)
        XCTAssertTrue(model.addDrink(entry, at: entry.timestamp))
        let displayed = try XCTUnwrap(model.activeSessionID)
        let values: [JournalValue] = [.session(replacement, nil), .drink(replacement, drink(60))]
        let records = values.map { JournalRecord(key: $0.key, revision: .legacy, value: $0) }
        let refreshed = try store.checkpoint { try $0.merge(records, token: Data([1])) }
        XCTAssertEqual(refreshed.activeSessionID, replacement)
        XCTAssertEqual(model.activeSessionID, displayed)
        XCTAssertFalse(model.endSession(sessionID: displayed))
        XCTAssertEqual(model.activeSessionID, replacement)
        XCTAssertFalse(model.endSession(sessionID: displayed))
        XCTAssertNil(model.storageError)
        XCTAssertEqual(try store.loadData(), refreshed)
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
            try await confirmFirstSync(syncA)
            await syncB.refreshInBackground()
            let other = SessionViewModel(persistence: b)
            if archive { other.endSession(at: entry.timestamp) }
            else { other.deleteDrink(id: entry.id) }
            await syncB.refreshInBackground()
            await syncA.refreshInBackground()

            let refreshed = try a.loadData()
            var draft = entry
            draft.amountOz = 4
            XCTAssertFalse(editor.updateDrink(draft, replacing: entry, at: entry.timestamp))
            XCTAssertNotNil(editor.editConflict(for: entry))
            XCTAssertNil(editor.editConflict(for: nil))
            XCTAssertTrue(editor.drinks.isEmpty)
            XCTAssertNil(editor.storageError)
            XCTAssertEqual(editor.sessions.flatMap(\.drinks), archive ? [entry] : [])
            XCTAssertEqual(try a.loadData(), refreshed)
        }
    }

    @MainActor func testStaleDraftCannotOverwriteRemoteEditBeforeViewRefresh() async throws {
        let store = device()
        let editor = SessionViewModel(persistence: store)
        let entry = drink()
        XCTAssertTrue(editor.addDrink(entry, at: entry.timestamp))
        let id = try XCTUnwrap(editor.activeSessionID)
        var changed = entry
        changed.amountOz = 6
        let value = JournalValue.drink(id, changed)
        let revision = JournalRevision(time: .distantFuture, nonce: UUID(), deleted: false)
        let synced = try store.checkpoint {
            try $0.merge([JournalRecord(key: value.key, revision: revision, value: value)], token: Data([1]))
        }
        var draft = entry
        draft.amountOz = 8
        XCTAssertFalse(editor.updateDrink(draft, replacing: entry, at: entry.timestamp))
        XCTAssertNotNil(editor.editConflict(for: entry))
        XCTAssertEqual(editor.drinks, [changed])
        XCTAssertEqual(try store.loadData(), synced)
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
        try await confirmFirstSync(sync)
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
        try await confirmRemoval(sync)
        let after = await cloud.items
        XCTAssertTrue(after.isEmpty)
        XCTAssertFalse(sync.enabled)
        XCTAssertEqual(try store.loadData().paceTarget, 2)
        XCTAssertNil(try store.loadData().sync?.token)
    }

    @MainActor func testDelayedZoneCreationCannotAcceptAnAuthorizedUploadAfterRemoval() async throws {
        for recreateFence in [false, true] {
            let cloud = TestCloud(), store = device()
            let sync = JournalSyncController(store: store, cloud: cloud)
            await sync.refreshInBackground()
            let generation = try XCTUnwrap(store.loadData().sync?.zoneGeneration)
            let access = JournalAccess(account: "first", removalID: nil, generation: generation)
            let original = await cloud.fence
            let next = try access.fenceForUpload(original)
            XCTAssertEqual(next.generation, generation)
            XCTAssertNotEqual(next.writeID, original?.writeID)
            try store.update { $0.paceTarget = 2 }
            await cloud.onNextCommit {
                _ = try await cloud.remove(for: TestCloud.first)
                // A tokenless request already past its marker check arrives
                // after verified deletion but before the authorized batch.
                await cloud.finishDelayedCreation(withFence: recreateFence)
            }
            await sync.refreshInBackground()
            let marker = await cloud.marker
            guard case .completed = marker else { return XCTFail("Removal did not complete") }
            let replacement = await cloud.fence
            XCTAssertThrowsError(try access.fenceForUpload(replacement))
            let items = await cloud.items
            let batches = await cloud.batches
            XCTAssertTrue(items.isEmpty)
            XCTAssertTrue(batches.isEmpty)
            XCTAssertEqual(try store.loadData().sync?.pending, Set([JournalValue.paceTarget(2).key]))
            XCTAssertFalse(sync.enabled)
            XCTAssertNil(sync.recoveryToConfirm)
            XCTAssertTrue(sync.needsAttention)
        }
    }

    @MainActor func testExternalZoneDeletionRequiresRecoveryAndReconcilesRevisions() async throws {
        for restoredByPeer in [false, true] {
            let cloud = TestCloud(), store = device()
            let sync = JournalSyncController(store: store, cloud: cloud)
            let model = SessionViewModel(persistence: store)
            let first = drink(), second = drink(1)
            XCTAssertTrue(model.addDrink(first, at: first.timestamp))
            XCTAssertTrue(model.addDrink(second, at: second.timestamp))
            let id = try XCTUnwrap(model.activeSessionID)
            try await confirmFirstSync(sync)
            let original = await cloud.items
            model.deleteDrink(id: second.id)
            await sync.refreshInBackground()
            await sync.refreshInBackground()
            let before = try XCTUnwrap(store.loadData().sync)
            XCTAssertNotNil(before.token)
            XCTAssertTrue(before.pending.isEmpty)
            try await cloud.deleteZone(for: TestCloud.first)
            if restoredByPeer {
                let target = JournalValue.paceTarget(1.5)
                try await cloud.seed(Array(original.values) + [JournalRecord(key: target.key, revision: .legacy, value: target)])
            }
            await sync.refreshInBackground()
            XCTAssertNotNil(sync.recoveryToConfirm)
            XCTAssertEqual(sync.diagnostics.retryCount, 0)
            let reads = await cloud.reads
            await sync.refreshInBackground()
            let pausedReads = await cloud.reads
            XCTAssertEqual(pausedReads, reads)

            try store.update { $0.profile = UserProfile(name: "Offline") }
            let local = try store.loadData()
            XCTAssertEqual(local.sync?.token, before.token)
            let reopened = JournalSyncController(store: store, cloud: cloud)
            reopened.retryNow()
            await reopened.refreshInBackground()
            XCTAssertEqual(try store.loadData(), local)
            let exists = await cloud.hasZone
            XCTAssertEqual(exists, restoredByPeer)
            reopened.confirmRecovery(try XCTUnwrap(reopened.recoveryToConfirm))
            await reopened.refreshInBackground()

            let offsets = await cloud.offsets
            XCTAssertEqual(offsets.last, 0)
            let recovered = try store.loadData()
            XCTAssertFalse(reopened.needsAttention)
            XCTAssertNil(reopened.recoveryToConfirm)
            XCTAssertNil(recovered.sync?.needsZoneRecovery)
            XCTAssertNotEqual(recovered.sync?.zoneGeneration, before.zoneGeneration)
            XCTAssertEqual(recovered.sync?.pending.count, 0)
            XCTAssertEqual(recovered.drinks, [first])
            XCTAssertEqual(recovered.paceTarget, restoredByPeer ? 1.5 : nil)
            let marker = await cloud.marker
            XCTAssertNil(marker)
            let items = await cloud.items
            XCTAssertEqual(items.compactMapValues(\.value), recovered.journalValues)
            XCTAssertEqual(items[JournalValue.drink(id, second).key]?.revision.deleted, true)
            for (key, revision) in try XCTUnwrap(local.sync).versions {
                XCTAssertEqual(items[key]?.revision, revision)
            }
        }
    }

    @MainActor func testRecoveryCannotOverrideRemovalWhileDialogIsOpen() async throws {
        let cloud = TestCloud(), store = device()
        try store.update { $0.paceTarget = 1 }
        let sync = JournalSyncController(store: store, cloud: cloud)
        try await confirmFirstSync(sync)
        try await cloud.deleteZone(for: TestCloud.first)
        await sync.refreshInBackground()
        let identity = try XCTUnwrap(sync.recoveryToConfirm)
        let completed = try await cloud.remove(for: TestCloud.first)
        sync.confirmRecovery(identity)
        await sync.refreshInBackground()
        XCTAssertFalse(sync.enabled)
        XCTAssertEqual(try store.loadData().sync?.removalID, completed)
        let exists = await cloud.hasZone
        XCTAssertFalse(exists)
    }

    @MainActor func testRecoveryRechecksIdentityAndKeepsTheCompletedRemovalID() async throws {
        let cloud = TestCloud(), store = device()
        let sync = JournalSyncController(store: store, cloud: cloud)
        try store.update { $0.paceTarget = 2 }
        try await confirmFirstSync(sync)
        try await confirmRemoval(sync)
        let removalID = try XCTUnwrap(store.loadData().sync?.removalID)
        sync.setEnabled(true)
        await sync.refreshInBackground()
        let zone = JournalAccess(account: "first", removalID: removalID)
        try await cloud.deleteZone(for: zone)
        await sync.refreshInBackground()
        let identity = try XCTUnwrap(sync.recoveryToConfirm)
        let paused = try store.loadData()
        await cloud.signIn(as: "first", token: "rotated")
        sync.confirmRecovery(identity)
        await sync.refreshInBackground()
        XCTAssertEqual(try store.loadData(), paused)
        XCTAssertNotNil(sync.identityToConfirm)
        let exists = await cloud.hasZone
        XCTAssertFalse(exists)

        await cloud.signIn(as: "first")
        sync.retryNow()
        await sync.refreshInBackground()
        sync.confirmRecovery(try XCTUnwrap(sync.recoveryToConfirm))
        await sync.refreshInBackground()
        let restored = try await cloud.zoneExists(for: zone)
        let marker = await cloud.marker
        XCTAssertTrue(restored)
        XCTAssertEqual(marker, .completed(removalID))
        XCTAssertEqual(try store.loadData().sync?.removalID, removalID)
        XCTAssertEqual(try store.loadData().sync?.pending.count, 0)
    }

    @MainActor func testRemovalStopsTokenlessDeviceUntilExplicitReenablement() async throws {
        let a = device(), b = device(), cloud = TestCloud()
        let owner = JournalSyncController(store: a, cloud: cloud)
        try a.update { $0.paceTarget = 1 }
        try await confirmFirstSync(owner)
        try b.update { $0.paceTarget = 2 }
        await cloud.failNextPull(.unavailable)
        try await confirmFirstSync(JournalSyncController(store: b, cloud: cloud))
        XCTAssertNil(try b.loadData().sync?.token)
        try await confirmRemoval(owner)
        let removal = try XCTUnwrap(a.loadData().sync?.removalID)

        let interrupted = JournalSyncController(store: b, cloud: cloud)
        await interrupted.refreshInBackground()
        XCTAssertFalse(interrupted.enabled)
        XCTAssertEqual(try b.loadData().sync?.removalID, removal)
        XCTAssertEqual(try b.loadData().paceTarget, 2)
        let reopened = JournalSyncController(store: PersistenceManager(defaults: b.defaults), cloud: cloud)
        reopened.retryNow()
        await reopened.refreshInBackground()
        let exists = await cloud.hasZone
        let before = await cloud.items
        XCTAssertFalse(exists)
        XCTAssertTrue(before.isEmpty)

        reopened.setEnabled(true)
        await reopened.refreshInBackground()
        let after = await cloud.items
        XCTAssertEqual(after.values.first?.value, .paceTarget(2))
        XCTAssertNotNil(try b.loadData().sync?.token)
        try await confirmRemoval(owner)
        await reopened.refreshInBackground()
        XCTAssertFalse(reopened.enabled)
        XCTAssertNotEqual(try b.loadData().sync?.removalID, removal)
    }

    @MainActor func testIncompleteRemovalBlocksReadsAndWritesUntilVerifiedRetry() async throws {
        for step in [TestCloud.Interruption.beforeDelete, .zoneStillPresent, .beforeCompletion] {
            let a = device(), b = device(), cloud = TestCloud()
            let owner = JournalSyncController(store: a, cloud: cloud)
            let peer = JournalSyncController(store: b, cloud: cloud)
            try a.update { $0.profile = UserProfile(name: "Local", profilePictureData: Data([5])) }
            try await confirmFirstSync(owner)
            await peer.refreshInBackground()
            try b.update { $0.paceTarget = 2 }
            let before = try b.loadData()
            let pulls = await cloud.pulls
            let batches = await cloud.batches
            await cloud.interruptRemoval(at: step)
            try await confirmRemoval(owner)
            XCTAssertTrue(owner.needsAttention)
            XCTAssertNil(try a.loadData().sync?.removalID)
            let interrupted = await cloud.marker
            guard case .pending = interrupted else { return XCTFail("An unverified removal must remain pending") }
            let remains = await cloud.hasZone
            XCTAssertEqual(remains, step != .beforeCompletion)

            await peer.refreshInBackground()
            XCTAssertFalse(peer.enabled)
            XCTAssertTrue(peer.needsAttention)
            let relaunched = JournalSyncController(store: PersistenceManager(defaults: b.defaults), cloud: cloud)
            relaunched.setEnabled(true)
            await relaunched.refreshInBackground()
            XCTAssertFalse(relaunched.enabled)
            XCTAssertEqual(try b.loadData(), before)
            let blockedPulls = await cloud.pulls
            let blockedBatches = await cloud.batches
            XCTAssertEqual(blockedPulls, pulls)
            XCTAssertEqual(blockedBatches, batches)

            try await confirmRemoval(relaunched)
            let id = try XCTUnwrap(b.loadData().sync?.removalID)
            let complete = await cloud.marker
            XCTAssertEqual(complete, .completed(id))
            let removed = await cloud.items
            XCTAssertTrue(removed.isEmpty)
            XCTAssertFalse(relaunched.enabled)
            XCTAssertFalse(relaunched.needsAttention)
            relaunched.setEnabled(true)
            await relaunched.refreshInBackground()
            // A late request from the old generation cannot delete the new one.
            try await cloud.deleteZone(for: TestCloud.first)
            try await confirmRemoval(owner)
            XCTAssertEqual(try a.loadData().sync?.removalID, id)
            XCTAssertTrue(owner.needsAttention)
            let restored = await cloud.items
            XCTAssertEqual(restored.compactMapValues(\.value), before.journalValues)
        }
    }

    func testLegacyMarkerIsNotProofOfDeletion() throws {
        let id = UUID()
        let legacy = try JournalRemoval.decode(JSONEncoder().encode(id))
        let access = JournalAccess(account: "first", removalID: id)
        XCTAssertThrowsError(try access.checkRemoval(legacy))
        XCTAssertThrowsError(try TestCloud.first.checkRemoval(legacy))
        XCTAssertThrowsError(try access.checkRemoval(nil))
        XCTAssertNoThrow(try access.checkRemoval(.completed(id)))
        XCTAssertNotEqual(access.zoneName, TestCloud.first.zoneName)
    }

    @MainActor func testRemovalPreservesPendingRevisionsAndTombstonesInEitherRestorationOrder() async throws {
        for restoreOldCopyFirst in [false, true] {
            let a = device(), b = device(), cloud = TestCloud()
            let owner = JournalSyncController(store: a, cloud: cloud)
            let peer = JournalSyncController(store: b, cloud: cloud)
            let first = drink(), second = drink(1)
            let original = SessionViewModel(persistence: a)
            XCTAssertTrue(original.addDrink(first, at: first.timestamp))
            XCTAssertTrue(original.addDrink(second, at: second.timestamp))
            try a.update { $0.profile = UserProfile(name: "Local") }
            try await confirmFirstSync(owner)
            await peer.refreshInBackground()
            let offline = SessionViewModel(persistence: b)
            var edited = first
            edited.amountOz = 4
            XCTAssertTrue(offline.updateDrink(edited, at: second.timestamp))
            offline.deleteDrink(id: second.id)
            try b.update { $0.profile = nil }
            let before = try b.loadData()
            let state = try XCTUnwrap(before.sync)
            XCTAssertEqual(state.pending.count, 3)
            try await confirmRemoval(owner)
            if restoreOldCopyFirst {
                owner.setEnabled(true)
                await owner.refreshInBackground()
            }
            await peer.refreshInBackground()
            XCTAssertFalse(peer.enabled)
            let reset = try XCTUnwrap(b.loadData().sync)
            XCTAssertNil(reset.token)
            XCTAssertEqual(reset.versions, state.versions)
            XCTAssertTrue(state.pending.isSubset(of: reset.pending))
            let reopened = JournalSyncController(store: PersistenceManager(defaults: b.defaults), cloud: cloud)
            reopened.setEnabled(true)
            await reopened.refreshInBackground()
            if !restoreOldCopyFirst { owner.setEnabled(true) }
            await owner.refreshInBackground()
            await reopened.refreshInBackground()
            let items = await cloud.items
            XCTAssertEqual(items.mapValues(\.revision), state.versions)
            for store in [a, b] {
                let data = try store.loadData()
                XCTAssertEqual(data.journalValues, before.journalValues)
                XCTAssertEqual(data.drinks, [edited])
                XCTAssertNil(data.profile)
                XCTAssertEqual(data.sync?.pending.count, 0)
            }
        }
    }

    @MainActor func testPermanentFailureWaitsForManualRetry() async throws {
        let cloud = TestCloud()
        let store = device()
        try store.update { $0.paceTarget = 2 }
        let sync = JournalSyncController(store: store, cloud: cloud)
        await cloud.failNextSave(.permanent(code: 25, message: "Free space"))
        try await confirmFirstSync(sync)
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
        try await confirmFirstSync(syncA)
        try await confirmFirstSync(syncB)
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
            try await confirmFirstSync(syncA)
            XCTAssertTrue(peer.addDrink(competing, at: competing.timestamp))
            try await confirmFirstSync(syncB)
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

    @MainActor func testEmptyingWinnerReranksAllOpenLogsWithoutRevisingTheirHeaders() async throws {
        let first = UUID(), second = UUID(), winner = UUID()
        let a = drink(), b = drink(60), c = drink(120), late = drink(180)
        let values: [JournalValue] = [.session(first, nil), .session(second, nil), .session(winner, nil),
                                      .drink(first, a), .drink(second, b), .drink(winner, c)]
        let initial = values.map { JournalRecord(key: $0.key, revision: .legacy, value: $0) }
        let store = device()
        try store.checkpoint { try $0.merge(initial, token: Data([1])) }
        let model = SessionViewModel(persistence: store)
        XCTAssertEqual(model.activeSessionID, winner)
        model.deleteDrink(id: c.id)
        XCTAssertEqual(model.activeSessionID, second)
        XCTAssertEqual(model.sessions.map(\.id), [first])
        let emptied = try store.loadData()
        let deleted = try emptied.nextBatch(limit: 10)
        XCTAssertEqual(deleted.map(\.key), [JournalValue.drink(winner, c).key])
        XCTAssertEqual(emptied.sync?.competingSessions, Set([first]))
        let addition = JournalValue.drink(first, late)
        let record = JournalRecord(key: addition.key, revision: .legacy, value: addition)
        let reopened = PersistenceManager(defaults: store.defaults)
        let final = try reopened.checkpoint { try $0.merge([record], token: Data([2])) }
        XCTAssertEqual(final.drinks, [a, late])
        XCTAssertEqual(final.sessions.flatMap(\.drinks), [b])
        for id in [first, second, winner] {
            XCTAssertEqual(final.sync?.versions[JournalValue.sessionKey(id)], .legacy)
        }
        for pages in [[deleted, [record]], [[record], deleted]] {
            let reader = device()
            try reader.checkpoint { try $0.merge(initial, token: Data([1])) }
            for page in pages { try reader.checkpoint { try $0.merge(page, token: Data([2])) } }
            let received = try reader.loadData()
            XCTAssertEqual(received.journalValues, final.journalValues)
            XCTAssertEqual(received.activeSessionID, first)
            XCTAssertEqual(received.sync?.pending.count, 0)
        }
    }

    @MainActor func testExplicitFinishSettlesVisibleCompetitorsAndClearDeletesOnlyWinner() async throws {
        for clear in [true, false] {
            let store = device(), id = UUID(), winner = UUID()
            let a = drink(), b = drink(60), late = drink(120)
            let values: [JournalValue] = [.session(id, nil), .drink(id, a), .session(winner, nil), .drink(winner, b)]
            let initial = values.map { JournalRecord(key: $0.key, revision: .legacy, value: $0) }
            try store.checkpoint { try $0.merge(initial, token: Data([1])) }
            let model = SessionViewModel(persistence: store)
            if clear { model.clearAllDrinks(sessionID: winner) }
            else { model.endSession(at: b.timestamp) }
            let addition = JournalValue.drink(id, late)
            let data = try store.checkpoint {
                try $0.merge([JournalRecord(key: addition.key, revision: .legacy, value: addition)], token: Data([2]))
            }
            XCTAssertNil(data.activeSessionID)
            XCTAssertEqual(data.sessions.first(where: { $0.id == id })?.drinks, [a, late])
            XCTAssertEqual(data.sync?.versions[JournalValue.sessionKey(winner)]?.deleted, clear)
            XCTAssertEqual(data.sync?.versions[JournalValue.sessionKey(id)]?.deleted, false)
            XCTAssertNil(data.sync?.competingSessions)
        }
    }

    func testEqualTimestampRankingAndReplayAreIndependentOfPageOrder() throws {
        let low = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let high = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let values: [JournalValue] = [.session(low, nil), .session(high, nil), .drink(low, drink()), .drink(high, drink())]
        let records = values.map { JournalRecord(key: $0.key, revision: .legacy, value: $0) }
        for first in records.indices {
            for second in records.indices where second != first {
                let rest = records.indices.filter { $0 != first && $0 != second }
                for tail in [rest, Array(rest.reversed())] {
                    var data = StoredAppData(sync: JournalSyncState(values: [:]))
                    for (index, key) in ([first, second] + tail).enumerated() {
                        try data.merge([records[key]], token: Data([UInt8(index)]), moreComing: index < 3)
                        data = try JSONDecoder().decode(StoredAppData.self, from: JSONEncoder().encode(data))
                    }
                    XCTAssertEqual(data.activeSessionID, high)
                    XCTAssertEqual(data.sessions.map(\.id), [low])
                    XCTAssertTrue(try data.nextBatch(limit: 10).isEmpty)
                    let original = data
                    try data.merge(records, token: Data([3]))
                    XCTAssertEqual(data, original)
                }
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
        let headerOnly = try XCTUnwrap(outgoing.nextBatch(limit: 1).first)
        XCTAssertNil(headerOnly.latestDrink)
        let records = try outgoing.nextBatch(limit: 100)
        func record(_ value: JournalValue) throws -> JournalRecord {
            try XCTUnwrap(records.first { $0.key == value.key })
        }
        let model = SessionViewModel(persistence: receiver)
        XCTAssertTrue(model.addDrink(local, at: local.timestamp))
        let localID = try XCTUnwrap(model.activeSessionID)

        try await cloud.seed([record(.session(incomingID, nil))])
        try await confirmFirstSync(JournalSyncController(store: receiver, cloud: cloud))
        XCTAssertEqual(try receiver.loadData().drinks, [local])

        let reopened = PersistenceManager(defaults: receiver.defaults)
        let sync = JournalSyncController(store: reopened, cloud: cloud)
        try await cloud.seed([record(.drink(incomingID, oldest))])
        await sync.refreshInBackground()
        let partial = try reopened.loadData()
        XCTAssertEqual(partial.activeSessionID, incomingID)
        XCTAssertEqual(partial.sessions.map(\.id), [localID])

        try await cloud.seed([record(.drink(incomingID, newest))])
        await sync.refreshInBackground()
        let result = try reopened.loadData()
        XCTAssertEqual(result.drinks, [oldest, newest])
        XCTAssertEqual(result.sessions.first?.drinks, [local])
        XCTAssertNil(result.sync?.incomingLatest)
        try await confirmFirstSync(JournalSyncController(store: source, cloud: cloud))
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
                try await confirmFirstSync(JournalSyncController(store: a, cloud: cloud))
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
        try await confirmFirstSync(JournalSyncController(store: store, cloud: cloud))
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
            try store.checkpoint { try $0.merge([record], token: Data([1])) }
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
        try store.checkpoint { try $0.merge([stale], token: Data([1])) }
        XCTAssertEqual(try store.loadData().paceTarget, 2)
        try store.checkpoint { try $0.merge([deletion], token: Data([2])) }
        try store.checkpoint { try $0.merge([existing], token: Data([3])) }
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
        try await cloud.seed(records)
        await cloud.paginate(limit: 1, interruptAt: 2)
        try store.update { $0.profile = UserProfile(name: "Local") }
        let first = JournalSyncController(store: store, cloud: cloud)
        try await confirmFirstSync(first)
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
        try store.checkpoint { try $0.merge(initial, token: Data([1])) }
        let partial = try store.checkpoint {
            try $0.merge([JournalRecord(key: child.key, revision: .legacy, value: child)],
                         token: Data([2]), moreComing: true)
        }
        XCTAssertEqual(partial.sessions.first?.endTime, late.timestamp)
        XCTAssertEqual(partial.sync?.versions[header.key], .legacy)
        let deletion = JournalRevision(time: first.timestamp, nonce: UUID(), deleted: true)
        let resumed = PersistenceManager(defaults: store.defaults)
        let result = try resumed.checkpoint {
            try $0.merge([JournalRecord(key: header.key, revision: deletion, value: nil)],
                         token: Data([3]))
        }
        XCTAssertTrue(result.journalValues.isEmpty)
        XCTAssertEqual(result.sync?.versions[header.key], deletion)
        XCTAssertTrue(try result.nextBatch(limit: 100).allSatisfy { $0.revision.deleted })
    }

    @MainActor func testCompletePullOfLateDrinkCannotOutvoteOfflineRenameOrDeleteInEitherOrder() async throws {
        let id = UUID(), first = drink(), late = drink(60)
        let original = JournalValue.History(start: first.timestamp, end: first.timestamp, name: "Dinner")
        let header = JournalValue.session(id, original)
        let initial = [header, JournalValue.drink(id, first)].map {
            JournalRecord(key: $0.key, revision: .legacy, value: $0)
        }
        let child = JournalValue.drink(id, late)
        let addition = JournalRecord(key: child.key, revision: .legacy, value: child)
        for delete in [true, false] {
            let offline = device()
            try offline.checkpoint { try $0.merge(initial, token: Data([1])) }
            let editor = SessionViewModel(persistence: offline)
            if delete { editor.deleteSession(id: id) }
            else { editor.renameSession(id: id, name: "Renamed") }
            let edits = try offline.loadData().nextBatch(limit: 10)
            let revision = try XCTUnwrap(edits.first(where: { $0.key == header.key })?.revision)
            for childFirst in [true, false] {
                let reader = device()
                try reader.checkpoint { try $0.merge(initial, token: Data([1])) }
                let afterFirst = try reader.checkpoint {
                    try $0.merge(childFirst ? [addition] : edits, token: Data([2]))
                }
                if childFirst {
                    XCTAssertEqual(afterFirst.sessions.first?.endTime, late.timestamp)
                    XCTAssertEqual(afterFirst.journalValues[header.key], header)
                    XCTAssertEqual(afterFirst.sync?.versions[header.key], .legacy)
                    XCTAssertTrue(try afterFirst.nextBatch(limit: 10).isEmpty)
                }
                let reopened = PersistenceManager(defaults: reader.defaults)
                try reopened.update { $0.paceTarget = 1 }
                let result = try reopened.checkpoint {
                    try $0.merge(childFirst ? edits : [addition], token: Data([3]))
                }
                XCTAssertEqual(result.sync?.versions[header.key], revision)
                XCTAssertFalse(try result.nextBatch(limit: 10).contains { $0.key == header.key })
                if delete {
                    XCTAssertTrue(result.sessions.isEmpty)
                    XCTAssertEqual(result.sync?.versions[child.key], revision)
                } else {
                    XCTAssertEqual(result.sessions.first?.name, "Renamed")
                    XCTAssertEqual(result.sessions.first?.endTime, late.timestamp)
                    SessionViewModel(persistence: reopened).renameSession(id: id, name: "Local")
                    let renamed = JournalValue.History(start: original.start, end: original.end, name: "Local")
                    let batch = try reopened.loadData().nextBatch(limit: 10)
                    XCTAssertEqual(batch.first?.value, .session(id, renamed))
                }
            }
        }
    }

    func testDeletedIDsStayDeletedButPreferencesCanBeCreatedAgain() throws {
        let id = UUID()
        let header = JournalValue.session(id, nil)
        let child = JournalValue.drink(id, drink())
        let oldDelete = JournalRevision(time: Date(timeIntervalSince1970: 1), nonce: UUID(), deleted: true)
        let newEdit = JournalRevision(time: Date(timeIntervalSince1970: 2), nonce: UUID(), deleted: false)
        for value in [header, child, .paceTarget(2)] {
            let deleted = JournalRecord(key: value.key, revision: oldDelete, value: nil)
            let edited = JournalRecord(key: value.key, revision: newEdit, value: value)
            for records in [[edited, deleted], [deleted, edited]] {
                let store = device()
                let result = try store.checkpoint {
                    try $0.merge([JournalRecord(key: header.key, revision: .legacy, value: header)], token: Data([1]))
                    for record in records { try $0.merge([record], token: Data([2])) }
                }
                XCTAssertEqual(result.journalValues[value.key], value == .paceTarget(2) ? value : nil)
                XCTAssertEqual(result.sync?.versions[value.key], value == .paceTarget(2) ? newEdit : oldDelete)
            }
        }
    }

    func testRevisionTiesAreDeterministicAndLegacyDeletesCannotOverwriteExplicitTargets() throws {
        let first = JournalValue.paceTarget(1)
        let second = JournalValue.paceTarget(2)
        let time = Date(timeIntervalSince1970: 1)
        let low = JournalRevision(time: time, nonce: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, deleted: false)
        let high = JournalRevision(time: time, nonce: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, deleted: false)
        let a = JournalRecord(key: first.key, revision: low, value: first)
        let b = JournalRecord(key: second.key, revision: high, value: second)
        let deletion = JournalRecord(key: first.key, revision: .legacyDeletion, value: nil)
        for records in [[a, b, deletion], [deletion, b, a], [b, deletion, a]] {
            let store = device()
            let result = try store.checkpoint { try $0.merge(records, token: Data([1])) }
            XCTAssertEqual(result.paceTarget, 2)
            XCTAssertEqual(result.sync?.versions[first.key], high)
        }
    }

    func testInvalidPullPreservesJournalQueueAndCursor() throws {
        let store = device()
        let data = try store.update { $0.paceTarget = 1 }
        let invalid = JournalRecord(key: "bad-key", revision: .legacy, value: .paceTarget(3))
        XCTAssertThrowsError(try store.checkpoint { try $0.merge([invalid], token: Data([1])) })
        XCTAssertEqual(try store.loadData(), data)
    }
}
