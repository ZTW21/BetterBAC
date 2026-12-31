import XCTest
@testable import ClearSipCore

final class ClearSipCoreTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func drink(_ time: Date, abv: Double = 40, amount: Double = 1.5) -> Drink {
        Drink(timestamp: time, type: .liquor, amountOz: amount, abvPercent: abv)
    }

    private func isolatedStore() -> (PersistenceManager, UserDefaults, String) {
        let suite = "ClearSipTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (PersistenceManager(defaults: defaults), defaults, suite)
    }

    func testStandardDrinkUsesVolumeAndABV() {
        let value = drink(now)
        let expected = 1.5 * 29.5735 * 0.40 * 0.789 / 14
        XCTAssertEqual(SessionMetricsCalculator.metrics(drinks: [value], at: now).standardDrinks, expected, accuracy: 0.000001)
        XCTAssertEqual(SessionMetricsCalculator.metrics(drinks: [drink(now, amount: 3)], at: now).standardDrinks, expected * 2, accuracy: 0.000001)
    }

    func testPaceFallsWhileWaitingAndRisesWithAnotherDrink() {
        let first = drink(now.addingTimeInterval(-3600))
        let initial = SessionMetricsCalculator.metrics(drinks: [first], at: now)
        let later = SessionMetricsCalculator.metrics(drinks: [first], at: now.addingTimeInterval(3600))
        XCTAssertEqual(later.averagePace, initial.averagePace / 2, accuracy: 0.000001)
        let added = SessionMetricsCalculator.metrics(drinks: [first, drink(now)], at: now)
        XCTAssertEqual(added.averagePace, initial.averagePace * 2, accuracy: 0.000001)
    }

    func testSpacedDrinksDifferFromTogether() {
        let spaced = [drink(now.addingTimeInterval(-7200)), drink(now.addingTimeInterval(-1200))]
        let together = [drink(now.addingTimeInterval(-1200)), drink(now.addingTimeInterval(-1200))]
        let a = SessionMetricsCalculator.metrics(drinks: spaced, at: now)
        let b = SessionMetricsCalculator.metrics(drinks: together, at: now)
        XCTAssertEqual(a.standardDrinks, b.standardDrinks)
        XCTAssertLessThan(a.averagePace, b.averagePace)
        XCTAssertLessThan(a.pastHourStandardDrinks, b.pastHourStandardDrinks)
    }

    func testFiveMinuteFloorAndPastHourExactBoundary() {
        let entry = drink(now)
        let grams = entry.alcoholGrams / 14
        XCTAssertEqual(SessionMetricsCalculator.metrics(drinks: [entry], at: now).averagePace, grams * 12, accuracy: 0.000001)
        XCTAssertEqual(SessionMetricsCalculator.metrics(drinks: [entry], at: now.addingTimeInterval(299)).averagePace, grams * 12, accuracy: 0.000001)
        XCTAssertGreaterThan(SessionMetricsCalculator.metrics(drinks: [entry], at: now.addingTimeInterval(3599)).pastHourStandardDrinks, 0)
        XCTAssertEqual(SessionMetricsCalculator.metrics(drinks: [entry], at: now.addingTimeInterval(3600)).pastHourStandardDrinks, 0)
    }

    func testEmptyZeroABVAndFutureEntries() {
        XCTAssertEqual(SessionMetricsCalculator.metrics(drinks: [], at: now), SessionMetrics())
        let zero = SessionMetricsCalculator.metrics(drinks: [drink(now, abv: 0)], at: now)
        XCTAssertEqual(zero.averagePace, 0)
        XCTAssertNotNil(zero.firstDrinkTime)
        XCTAssertEqual(SessionMetricsCalculator.metrics(drinks: [drink(now.addingTimeInterval(1))], at: now), SessionMetrics())
        XCTAssertFalse(drink(now, amount: .nan).isValid)
        XCTAssertFalse(drink(now, amount: .infinity).isValid)
        XCTAssertFalse(drink(now, amount: 0).isValid)
        XCTAssertFalse(drink(now, abv: -1).isValid)
        XCTAssertFalse(drink(now, abv: 101).isValid)
    }

    func testNumericEntryRejectsClearedAndMalformedValues() {
        let locale = Locale(identifier: "en_US")
        for text in ["", " ", ".", "12oz", "nan", "inf", "1e999"] {
            XCTAssertNil(DrinkInputParser.number(text, locale: locale), text)
        }
        XCTAssertEqual(DrinkInputParser.number("0", locale: locale), 0)
        XCTAssertEqual(DrinkInputParser.number(" 1.5 ", locale: locale), 1.5)
    }

    func testNumericEntrySupportsLocaleAndRetainsPrecisionWhenEditing() {
        let value = 12.3456789012345
        for identifier in ["en_US", "fr_FR", "de_DE"] {
            let locale = Locale(identifier: identifier)
            XCTAssertEqual(DrinkInputParser.number(DrinkInputParser.text(value, locale: locale), locale: locale), value)
        }
        XCTAssertEqual(DrinkInputParser.number("1,5", locale: Locale(identifier: "fr_FR")), 1.5)
    }

    func testTimelineIncludesLateDrinksAfterZeroAndExactJumps() {
        let first = drink(now.addingTimeInterval(-7200), abv: 0)
        let second = drink(now.addingTimeInterval(-63))
        let points = SessionMetricsCalculator.timeline(drinks: [second, first], through: now)
        XCTAssertEqual(points.first?.time, first.timestamp)
        XCTAssertEqual(points.last?.time, now)
        XCTAssertTrue(points.contains { $0.time == second.timestamp && $0.drinkCount == 1 })
        let jump = points.filter { $0.time == second.timestamp }
        XCTAssertEqual(jump.count, 2)
        XCTAssertEqual(jump.first?.pace, 0)
        XCTAssertGreaterThan(jump.last!.pace, 0)
        XCTAssertEqual(points.last!.pace, SessionMetricsCalculator.metrics(drinks: [first, second], at: now).averagePace, accuracy: 0.000001)
        XCTAssertTrue(points.allSatisfy { $0.pace.isFinite && $0.pace >= 0 })
    }

    func testSingleTimestampAndLongTimelinesAreBounded() {
        XCTAssertEqual(SessionMetricsCalculator.timeline(drinks: [drink(now)], through: now).count, 1)
        let first = drink(now.addingTimeInterval(-365 * 24 * 3600))
        let points = SessionMetricsCalculator.timeline(drinks: [first], through: now)
        XCTAssertLessThanOrEqual(points.count, 603)
        XCTAssertEqual(points.last?.time, now)
    }

    @MainActor func testManualCompletionIsIdempotentAndPersists() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionViewModel(persistence: store, at: now)
        let entry = drink(now.addingTimeInterval(-3600))
        XCTAssertTrue(model.addDrink(entry, at: now))
        let activeID = try store.loadData().activeSessionID
        model.endSession(at: now)
        model.endSession(at: now)
        XCTAssertNil(model.storageError)
        XCTAssertTrue(model.drinks.isEmpty)
        XCTAssertEqual(model.sessions.count, 1)
        XCTAssertEqual(model.sessions[0].id, activeID)
        XCTAssertEqual(model.sessions[0].drinks, [entry])
        XCTAssertEqual(model.sessions[0].endTime, now)
        XCTAssertEqual(try store.loadData().sessions, model.sessions)
    }

    @MainActor func testIdleSplitAtExactlyEightHours() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionViewModel(persistence: store, at: now)
        let old = drink(now.addingTimeInterval(-8 * 3600))
        XCTAssertTrue(model.addDrink(old, at: now))
        let oldID = try store.loadData().activeSessionID
        let next = drink(now)
        XCTAssertTrue(model.addDrink(next, at: now))
        XCTAssertEqual(model.drinks, [next])
        XCTAssertEqual(model.sessions.count, 1)
        XCTAssertEqual(model.sessions[0].id, oldID)
        XCTAssertEqual(model.sessions[0].endTime, old.timestamp)
        XCTAssertNotEqual(try store.loadData().activeSessionID, oldID)
        XCTAssertTrue(model.addDrink(next, at: now))
        XCTAssertEqual(model.drinks.count, 1)
        XCTAssertEqual(model.sessions.count, 1)
    }

    @MainActor func testUnderEightHoursAndBackdatingDoNotSplit() async {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionViewModel(persistence: store, at: now)
        XCTAssertTrue(model.addDrink(drink(now.addingTimeInterval(-8 * 3600 + 1)), at: now))
        XCTAssertTrue(model.addDrink(drink(now), at: now))
        XCTAssertTrue(model.addDrink(drink(now.addingTimeInterval(-24 * 3600)), at: now))
        XCTAssertTrue(model.sessions.isEmpty)
        XCTAssertEqual(model.drinks.count, 3)
        XCTAssertEqual(model.metrics.firstDrinkTime, now.addingTimeInterval(-24 * 3600))
    }

    @MainActor func testEditDeleteClearAndInputValidation() async {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionViewModel(persistence: store, at: now)
        var entry = drink(now)
        XCTAssertTrue(model.addDrink(entry, at: now))
        entry.timestamp = now.addingTimeInterval(-3600)
        entry.abvPercent = 0
        XCTAssertTrue(model.updateDrink(entry, at: now))
        XCTAssertEqual(model.drinks, [entry])
        XCTAssertEqual(model.metrics.averagePace, 0)
        XCTAssertFalse(model.addDrink(drink(now.addingTimeInterval(1)), at: now))
        XCTAssertFalse(model.updateDrink(drink(now, amount: -1), at: now))
        model.deleteDrink(id: entry.id, at: now)
        XCTAssertNil(model.metrics.firstDrinkTime)
        XCTAssertTrue(model.drinks.isEmpty)
        XCTAssertTrue(model.addDrink(drink(now), at: now))
        model.clearAllDrinks(at: now)
        XCTAssertTrue(model.drinks.isEmpty)
        XCTAssertTrue(model.sessions.isEmpty)
    }

    @MainActor func testSuspensionAndRelaunchRecomputeWithoutArchiving() async {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionViewModel(persistence: store, at: now)
        XCTAssertTrue(model.addDrink(drink(now.addingTimeInterval(-3600)), at: now))
        let later = now.addingTimeInterval(12 * 3600)
        model.refresh(at: later)
        let reopened = SessionViewModel(persistence: store, at: later)
        XCTAssertEqual(reopened.metrics, model.metrics)
        XCTAssertEqual(reopened.drinks, model.drinks)
        XCTAssertTrue(reopened.sessions.isEmpty)
    }

    func testEstimateDistinguishesAlcoholFromPaceAndResetsAfterGaps() throws {
        let settings = BACSettings(kilograms: 70, distribution: .male)
        let shot = drink(now)
        let old = drink(now.addingTimeInterval(-8 * 3600))
        let entries = [shot, old, drink(now, abv: 0), drink(now.addingTimeInterval(4000))]
        let initial = shot.alcoholGrams / (70_000 * 0.68) * 100
        let later = now.addingTimeInterval(3600)
        let reading = try XCTUnwrap(settings.estimate(drinks: entries, at: later))
        XCTAssertEqual(reading.percent, initial - 0.015, accuracy: 0.000001)
        XCTAssertEqual(reading.soberTime.timeIntervalSince(now), initial / 0.015 * 3600, accuracy: 0.001)
        let jump = reading.history.filter { $0.time == now }
        XCTAssertEqual(jump.count, 2)
        XCTAssertEqual(jump.first?.percent, 0)
        XCTAssertEqual(try XCTUnwrap(jump.last).percent, initial, accuracy: 0.000001)
        XCTAssertNil(settings.estimate(drinks: [drink(now, abv: 0)], at: now))
        XCTAssertNil(BACSettings(kilograms: 0, distribution: .male).estimate(drinks: [shot], at: now))
    }

    func testReadingBandsAndNoPrematureZero() {
        func reading(_ remaining: TimeInterval) -> BACReading {
            BACReading(asOf: now, soberTime: now.addingTimeInterval(remaining), history: [])
        }
        XCTAssertEqual(reading(0).displayPercent, 0)
        XCTAssertEqual(reading(1).displayPercent, 0.001)
        XCTAssertEqual(reading(1).nextRefresh, reading(1).soberTime)
        let next = reading(3600).nextRefresh
        XCTAssertGreaterThan(next, now)
        XCTAssertEqual(reading(3600 - next.timeIntervalSince(now)).displayPercent, 0.014)
        XCTAssertEqual(reading(3600).band, .low)
        XCTAssertEqual(reading(12000).band, .medium)
        XCTAssertEqual(reading(19200).band, .high)
    }

    func testLongLogFitsActivityBudgetWithoutLosingIntake() throws {
        let settings = BACSettings(kilograms: 60, distribution: .female)
        let entries = (0..<100).map { _ in drink(now) }
        let reading = try XCTUnwrap(settings.estimate(drinks: entries, at: now))
        XCTAssertEqual(reading.percent, entries[0].alcoholGrams * 100 / (60_000 * 0.55) * 100, accuracy: 0.000001)
        XCTAssertLessThan(try JSONEncoder().encode(reading).count, 4000)
        let spaced = (0..<100).map { drink(now.addingTimeInterval(-Double($0) * 24 * 3600)) }
        let history = try XCTUnwrap(settings.estimate(drinks: spaced, at: now))
        XCTAssertLessThan(try JSONEncoder().encode(history).count, 4000)
    }

    @MainActor func testLiveSessionTracksEditsAndManualEnd() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionViewModel(persistence: store, at: now)
        let first = drink(now)
        XCTAssertTrue(model.addDrink(first, at: now))
        XCTAssertNil(model.liveSession)
        try store.update { $0.profile = UserProfile(bacSettings: BACSettings(kilograms: 75, distribution: .male)) }
        model.reload(at: now)
        let initial = try XCTUnwrap(model.liveSession)
        var second = drink(now)
        XCTAssertTrue(model.addDrink(second, at: now))
        let added = try XCTUnwrap(model.liveSession)
        XCTAssertEqual(added.id, initial.id)
        XCTAssertGreaterThan(added.reading.soberTime, initial.reading.soberTime)
        second.amountOz *= 2
        XCTAssertTrue(model.updateDrink(second, at: now))
        XCTAssertGreaterThan(try XCTUnwrap(model.liveSession).reading.percent, added.reading.percent)
        model.deleteDrink(id: second.id, at: now)
        XCTAssertEqual(model.liveSession, initial)
        model.endSession(at: now)
        XCTAssertNil(model.liveSession)
        XCTAssertEqual(model.sessions.map(\.id), [initial.id])
        XCTAssertTrue(model.addDrink(drink(now, abv: 0), at: now))
        XCTAssertNil(model.liveSession)
        XCTAssertTrue(model.addDrink(drink(now), at: now))
        XCTAssertNotNil(model.liveSession)
        model.clearAllDrinks(at: now)
        XCTAssertNil(model.liveSession)
        XCTAssertEqual(model.sessions.count, 1)
    }

    @MainActor func testLiveSessionArchivesExactlyOnceAtZeroAcrossRelaunch() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        try store.update { $0.profile = UserProfile(bacSettings: BACSettings(kilograms: 70, distribution: .female)) }
        let model = SessionViewModel(persistence: store, at: now)
        XCTAssertTrue(model.addDrink(drink(now), at: now))
        let initial = try XCTUnwrap(model.liveSession)
        let end = initial.reading.soberTime
        let reopened = SessionViewModel(persistence: store, at: end.addingTimeInterval(-1))
        XCTAssertEqual(reopened.liveSession?.id, initial.id)
        reopened.refresh(at: end)
        XCTAssertNil(reopened.liveSession)
        XCTAssertTrue(reopened.drinks.isEmpty)
        XCTAssertEqual(reopened.sessions.first?.endTime, end)
        model.refresh(at: end.addingTimeInterval(60))
        XCTAssertEqual(model.sessions.map(\.id), [initial.id])
        XCTAssertTrue(model.addDrink(drink(end), at: end))
        let next = try XCTUnwrap(model.liveSession)
        let delayed = SessionViewModel(persistence: store, at: next.reading.soberTime.addingTimeInterval(3600))
        XCTAssertNil(delayed.liveSession)
        XCTAssertEqual(delayed.sessions.map(\.id), [next.id, initial.id])
        XCTAssertEqual(try store.loadData().sessions.first?.endTime, next.reading.soberTime)
    }

    @MainActor func testDisablingEstimatesLeavesTheLogIntact() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        try store.update { $0.profile = UserProfile(bacSettings: BACSettings(kilograms: 70, distribution: .female)) }
        let model = SessionViewModel(persistence: store, at: now)
        let entry = drink(now)
        XCTAssertTrue(model.addDrink(entry, at: now))
        let end = try XCTUnwrap(model.liveSession).reading.soberTime
        try store.update { $0.profile?.bacSettings = nil }
        model.reload(at: now)
        XCTAssertNil(model.liveSession)
        model.refresh(at: end)
        XCTAssertEqual(model.drinks, [entry])
        XCTAssertTrue(model.sessions.isEmpty)
    }

    @MainActor func testOverlappingBackdatedDrinksRestoreCumulativeBACAcrossRelaunch() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = BACSettings(kilograms: 70, distribution: .male)
        try store.update { $0.profile = UserProfile(bacSettings: settings) }
        let first = drink(now.addingTimeInterval(-3 * 3600))
        let second = drink(first.timestamp)
        let model = SessionViewModel(persistence: store, at: now)
        XCTAssertTrue(model.addDrink(first, at: now))
        XCTAssertNil(model.liveSession)
        let archivedID = try XCTUnwrap(model.sessions.first).id

        let reopened = SessionViewModel(persistence: store, at: now)
        XCTAssertTrue(reopened.addDrink(second, at: now))
        XCTAssertTrue(reopened.addDrink(second, at: now))
        let live = try XCTUnwrap(reopened.liveSession)
        XCTAssertEqual(live.id, archivedID)
        XCTAssertEqual(live.reading, settings.estimate(drinks: [first, second], at: now))
        XCTAssertGreaterThan(live.reading.percent, 0)
        XCTAssertLessThan(live.reading.nextRefresh, live.reading.soberTime)
        XCTAssertTrue(reopened.sessions.isEmpty)
        XCTAssertEqual(Set(try store.loadData().drinks), Set([first, second]))

        reopened.refresh(at: live.reading.soberTime)
        XCTAssertEqual(reopened.sessions.map(\.id), [archivedID])
        XCTAssertEqual(reopened.sessions.first?.drinks.count, 2)
    }

    @MainActor func testExpiredBackdateDoesNotAbsorbANewerLiveSession() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        try store.update { $0.profile = UserProfile(bacSettings: BACSettings(kilograms: 70, distribution: .male)) }
        let model = SessionViewModel(persistence: store, at: now)
        let first = drink(now.addingTimeInterval(-6 * 3600))
        let second = drink(first.timestamp.addingTimeInterval(60))
        let current = drink(now)
        XCTAssertTrue(model.addDrink(first, at: now))
        XCTAssertTrue(model.addDrink(current, at: now))
        let live = try XCTUnwrap(model.liveSession)
        XCTAssertTrue(model.addDrink(second, at: now))
        XCTAssertEqual(model.drinks, [current])
        XCTAssertEqual(model.liveSession, live)
        XCTAssertEqual(model.sessions.map(\.drinks), [[first, second]])
    }

    @MainActor func testEarlierDrinkCanBridgeAutomaticArchivesButLeavesManualHistoryAlone() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        try store.update { $0.profile = UserProfile(bacSettings: BACSettings(kilograms: 70, distribution: .male)) }
        let model = SessionViewModel(persistence: store, at: now)
        let manual = drink(now.addingTimeInterval(-6 * 3600))
        XCTAssertTrue(model.addDrink(manual, at: manual.timestamp))
        model.endSession(at: now.addingTimeInterval(-5 * 3600))

        let first = drink(now.addingTimeInterval(-4 * 3600))
        let later = drink(now.addingTimeInterval(-2 * 3600))
        let earlier = drink(now.addingTimeInterval(-5 * 3600 - 60))
        XCTAssertTrue(model.addDrink(first, at: now))
        XCTAssertTrue(model.addDrink(later, at: now))
        XCTAssertEqual(model.sessions.count, 3)
        XCTAssertTrue(model.addDrink(earlier, at: now))
        XCTAssertEqual(model.drinks, [earlier, first, later])
        XCTAssertNotNil(model.liveSession)
        XCTAssertEqual(model.sessions.map(\.drinks), [[manual]])
    }

    @MainActor func testExpiryDuringEditingRejectsSaveAndDeleteWithoutChangingHistory() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        try store.update { $0.profile = UserProfile(bacSettings: BACSettings(kilograms: 70, distribution: .male)) }
        let model = SessionViewModel(persistence: store, at: now)
        let original = drink(now)
        XCTAssertTrue(model.addDrink(original, at: now))
        var draft = original
        draft.amountOz *= 2
        let end = try XCTUnwrap(model.liveSession).reading.soberTime

        // A background refresh can archive the session before the editor sees it.
        let background = SessionViewModel(persistence: store, at: end)
        XCTAssertEqual(background.sessions.first?.drinks, [original])
        XCTAssertFalse(model.updateDrink(draft, at: end))
        XCTAssertTrue(model.storageError?.contains("no longer in the active log") == true)
        model.refresh(at: end)
        XCTAssertNil(model.storageError)
        XCTAssertFalse(model.deleteDrink(id: original.id, at: end))
        XCTAssertTrue(model.storageError?.contains("no longer in the active log") == true)
        let saved = try store.loadData()
        XCTAssertEqual(saved.sessions, background.sessions)
        XCTAssertTrue(saved.drinks.isEmpty)
    }

    @MainActor func testActivityPublicationSurvivesRelaunchUntilSessionEnds() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        try store.update { $0.profile = UserProfile(bacSettings: BACSettings(kilograms: 70, distribution: .male)) }
        let model = SessionViewModel(persistence: store, at: now)
        XCTAssertTrue(model.addDrink(drink(now), at: now))
        let session = try XCTUnwrap(model.liveSession)
        store.publishedActivitySessionID = session.id

        let reopened = PersistenceManager(defaults: defaults)
        XCTAssertEqual(reopened.publishedActivitySessionID, session.id)
        XCTAssertTrue(model.addDrink(drink(now), at: now))
        XCTAssertEqual(reopened.publishedActivitySessionID, session.id)
        model.endSession(at: now)
        XCTAssertNil(reopened.publishedActivitySessionID)

        XCTAssertTrue(model.addDrink(drink(now), at: now))
        let next = try XCTUnwrap(model.liveSession)
        XCTAssertNotEqual(next.id, session.id)
        reopened.publishedActivitySessionID = next.id
        model.refresh(at: next.reading.soberTime)
        XCTAssertNil(store.publishedActivitySessionID)
    }

    @MainActor func testAddAfterMissedDeadlineAndBackdatedRetry() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        try store.update { $0.profile = UserProfile(bacSettings: BACSettings(kilograms: 70, distribution: .male)) }
        let model = SessionViewModel(persistence: store, at: now)
        let expired = drink(now.addingTimeInterval(-8 * 3600))
        XCTAssertTrue(model.addDrink(expired, at: now))
        XCTAssertTrue(model.addDrink(expired, at: now))
        XCTAssertNil(model.liveSession)
        XCTAssertEqual(model.sessions.count, 1)
        XCTAssertTrue(model.addDrink(drink(now), at: now))
        let first = try XCTUnwrap(model.liveSession)
        let later = first.reading.soberTime.addingTimeInterval(1)
        let next = drink(later)
        XCTAssertTrue(model.addDrink(next, at: later))
        XCTAssertEqual(model.drinks, [next])
        XCTAssertNotEqual(model.liveSession?.id, first.id)
        XCTAssertEqual(model.sessions.first?.endTime, first.reading.soberTime)
    }

    func testLegacyMigrationRetainsRecordsAndDropsDerivedFields() throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let entry = drink(now.addingTimeInterval(-3600))
        let id = UUID()
        let encoder = JSONEncoder()
        let drinkObject = try JSONSerialization.jsonObject(with: encoder.encode([entry]))
        let legacy: [[String: Any]] = [[
            "id": id.uuidString, "startTime": entry.timestamp.timeIntervalSinceReferenceDate,
            "endTime": now.timeIntervalSinceReferenceDate, "drinks": drinkObject,
            "peakBAC": 0.08, "profileSnapshot": ["weight": 170, "sex": "Male", "weightUnit": "lbs"]
        ]]
        defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "drinkingSessions")
        defaults.set(try encoder.encode([entry]), forKey: "drinks")
        defaults.set(try JSONSerialization.data(withJSONObject: ["name": "Alex", "profilePictureData": Data([1,2,3]).base64EncodedString(), "weight": 170, "sex": "Male", "weightUnit": "lbs"]), forKey: "userProfile")
        let result = try store.loadData()
        XCTAssertEqual(result.drinks, [entry])
        XCTAssertEqual(result.sessions.first?.id, id)
        XCTAssertEqual(result.sessions.first?.endTime, entry.timestamp)
        XCTAssertEqual(result.profile?.name, "Alex")
        XCTAssertEqual(result.profile?.profilePictureData, Data([1,2,3]))
        XCTAssertEqual(try store.loadData(), result)
        let saved = String(data: defaults.data(forKey: PersistenceManager.storageKey)!, encoding: .utf8)!
        for field in ["peakBAC", "profileSnapshot", "weight", "sex", "weightUnit"] { XCTAssertFalse(saved.contains(field)) }
        for key in ["drinks", "drinkingSessions", "userProfile"] { XCTAssertNil(defaults.object(forKey: key)) }
    }

    @MainActor func testCorruptLegacyDataCannotBeOverwritten() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let invalid = Data("broken history".utf8)
        let originalDrinks = try JSONEncoder().encode([drink(now)])
        defaults.set(invalid, forKey: "drinkingSessions")
        defaults.set(originalDrinks, forKey: "drinks")
        XCTAssertThrowsError(try store.loadData())
        let model = SessionViewModel(persistence: store, at: now)
        XCTAssertNotNil(model.storageError)
        XCTAssertFalse(model.addDrink(drink(now), at: now))
        model.clearAllDrinks(at: now)
        XCTAssertEqual(defaults.data(forKey: "drinkingSessions"), invalid)
        XCTAssertEqual(defaults.data(forKey: "drinks"), originalDrinks)
        XCTAssertNil(defaults.object(forKey: PersistenceManager.storageKey))
    }

    func testCorruptCurrentDataAndFutureSchemaArePreserved() throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        for bytes in [Data("invalid".utf8), try JSONEncoder().encode(StoredAppData(schemaVersion: 3))] {
            defaults.set(bytes, forKey: PersistenceManager.storageKey)
            XCTAssertThrowsError(try store.update { $0.profile = UserProfile(name: "changed") })
            XCTAssertEqual(defaults.data(forKey: PersistenceManager.storageKey), bytes)
        }
    }
}
