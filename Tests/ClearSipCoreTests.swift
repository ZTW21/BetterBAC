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

    func testDrinkBarcodeChecksDigitsAndNormalizesUPCA() throws {
        let upc = try XCTUnwrap(DrinkBarcode(rawValue: "036000291452"))
        XCTAssertEqual(upc.rawValue, "0036000291452")
        XCTAssertEqual(DrinkBarcode(rawValue: "0036000291452"), upc)
        XCTAssertNotNil(DrinkBarcode(rawValue: "96385074"))
        XCTAssertNotNil(DrinkBarcode(rawValue: "4006381333931"))
        for invalid in ["", "00000000", "96385075", "036000291453", "4006381333932", "03600029145X",
                        "００３６０００２９１４５２", "36000291452", " 036000291452"] {
            XCTAssertNil(DrinkBarcode(rawValue: invalid), invalid)
        }
    }

    func testTypeChangesPreserveServingInputWithBarcode() throws {
        let code = try XCTUnwrap(DrinkBarcode(rawValue: "036000291452"))
        for (amount, abv) in [("11.2", "6.25"), ("11.2", "0"), ("", ""), ("11.2", ""), ("", "6.25")] {
            var input = DrinkServingInput(amountText: amount, abvText: abv)
            for type in DrinkType.allCases {
                input.typeChanged(to: type, barcode: code)
                XCTAssertEqual(input.amountText, amount)
                XCTAssertEqual(input.abvText, abv)
            }
        }
    }

    func testTypeChangesWithoutBarcodeAndExplicitDefaultsUseCommonValues() throws {
        var input = DrinkServingInput(amountText: "11.2", abvText: "6.25")
        input.typeChanged(to: .wine, barcode: nil)
        XCTAssertEqual(input.amountText, DrinkInputParser.text(DrinkType.wine.defaultAmount))
        XCTAssertEqual(input.abvText, DrinkInputParser.text(DrinkType.wine.defaultABV))

        let code = try XCTUnwrap(DrinkBarcode(rawValue: "036000291452"))
        input = DrinkServingInput(amountText: "", abvText: "")
        input.typeChanged(to: .liquor, barcode: code)
        input.useDefaults(for: .liquor)
        XCTAssertEqual(input.amountText, DrinkInputParser.text(DrinkType.liquor.defaultAmount))
        XCTAssertEqual(input.abvText, DrinkInputParser.text(DrinkType.liquor.defaultABV))
    }

    func testMetricVolumeConversionAndLocalizedInput() throws {
        let unit = DrinkVolumeUnit.metric
        XCTAssertEqual(unit.amount(fromOunces: 12), 354.882, accuracy: 0.000001)
        XCTAssertEqual(unit.ounces(fromAmount: 355), 355 / 29.5735, accuracy: 0.000001)
        XCTAssertEqual(DrinkVolumeUnit.imperial.amount(fromOunces: 12), 12)
        XCTAssertEqual(DrinkVolumeUnit.imperial.ounces(fromAmount: 12), 12)

        let locale = Locale(identifier: "fr_FR")
        XCTAssertEqual(unit.inputText(forOunces: 12, locale: locale), "354,88")
        let tinyAmount = try XCTUnwrap(DrinkInputParser.number(unit.inputText(forOunces: 0.00001, locale: locale), locale: locale))
        XCTAssertGreaterThan(tinyAmount, 0)
    }

    func testDrinkLogShowsSmallPositiveVolumes() {
        let imperial = DrinkVolumeUnit.imperial
        let metric = DrinkVolumeUnit.metric
        let locale = Locale(identifier: "en_US")
        let oneMilliliter = metric.ounces(fromAmount: 1)
        XCTAssertTrue(drink(now, amount: oneMilliliter).isValid)
        XCTAssertEqual(metric.logText(forOunces: oneMilliliter, locale: locale), "1.0 mL")
        XCTAssertEqual(imperial.logText(forOunces: oneMilliliter, locale: locale), "<0.1 US fl oz")
        XCTAssertEqual(imperial.logText(forOunces: 0.00001, locale: locale), "<0.1 US fl oz")
        XCTAssertEqual(metric.logText(forOunces: 0.00001, locale: locale), "<0.1 mL")
        XCTAssertEqual(imperial.logText(forOunces: 0.1, locale: locale), "0.1 US fl oz")
        XCTAssertEqual(imperial.logText(forOunces: 12.34, locale: locale), "12.3 US fl oz")
        XCTAssertEqual(metric.logText(forOunces: 12, locale: locale), "354.9 mL")
        XCTAssertEqual(imperial.logText(forOunces: 0, locale: locale), "0.0 US fl oz")
        XCTAssertEqual(imperial.logText(forOunces: oneMilliliter, locale: Locale(identifier: "fr_FR")), "<0,1 US fl oz")
    }

    func testMetricFormPreservesExactStoredVolumeUntilEdited() throws {
        let original = drink(now, amount: 12.3456789012345)
        var input = DrinkServingInput(amountOz: original.amountOz, abvPercent: original.abvPercent, unit: .metric)
        XCTAssertEqual(input.amountOz, original.amountOz)
        input.abvText = DrinkInputParser.text(5)
        XCTAssertEqual(input.amountOz, original.amountOz)

        input.amountText = DrinkInputParser.text(500)
        let editedAmount = try XCTUnwrap(input.amountOz)
        XCTAssertEqual(editedAmount, 500 / 29.5735, accuracy: 0.000001)
        let edited = drink(now, abv: 5, amount: editedAmount)
        XCTAssertEqual(edited.alcoholGrams, 500 * 0.05 * 0.789, accuracy: 0.000001)
        let imperialInput = DrinkServingInput(amountOz: editedAmount, abvPercent: 5, unit: .imperial)
        XCTAssertEqual(imperialInput.amountOz, editedAmount)
        input.amountText = "invalid"
        XCTAssertNil(input.amountOz)
        input.amountText = "0"
        XCTAssertFalse(drink(now, amount: try XCTUnwrap(input.amountOz)).isValid)
    }

    func testMetricFormDefaultsAndBarcodeDetailsUseSelectedUnit() throws {
        let code = try XCTUnwrap(DrinkBarcode(rawValue: "036000291452"))
        var input = DrinkServingInput(amountText: "", abvText: "", unit: .metric)
        input.typeChanged(to: .wine, barcode: code)
        XCTAssertTrue(input.amountText.isEmpty)
        input.useDefaults(for: .wine)
        XCTAssertEqual(input.amountText, DrinkInputParser.text(147.87))
        XCTAssertEqual(input.amountOz, DrinkType.wine.defaultAmount)
        input.amountText = DrinkInputParser.text(150)
        input.typeChanged(to: .other, barcode: code)
        XCTAssertEqual(input.amountText, DrinkInputParser.text(150))
        XCTAssertEqual(try XCTUnwrap(input.amountOz), 150 / 29.5735, accuracy: 0.000001)
        input.typeChanged(to: .liquor, barcode: nil)
        XCTAssertEqual(input.amountText, DrinkInputParser.text(44.36))
        XCTAssertEqual(input.amountOz, DrinkType.liquor.defaultAmount)
        XCTAssertEqual(input.abvText, DrinkInputParser.text(DrinkType.liquor.defaultABV))
    }

    #if DEBUG
    func testQAUnitPreferenceUsesFixtureDefaults() throws {
        let key = DrinkVolumeUnit.preferenceKey
        let suite = "com.pourtime.AdaptiveLayoutQA"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let originalFixtureValue = defaults.persistentDomain(forName: suite)?[key]
        defer { defaults.set(originalFixtureValue, forKey: key) }

        let normal = PersistenceManager.qaStore(fixture: nil)
        XCTAssertTrue(normal === PersistenceManager.shared)
        XCTAssertTrue(normal.defaults === UserDefaults.standard)
        let normalValue = normal.defaults.string(forKey: key)
        let fixture = PersistenceManager.qaStore(fixture: "populated")

        for unit in [DrinkVolumeUnit.imperial, .metric] {
            defaults.set(unit.rawValue, forKey: key)
            XCTAssertEqual(fixture.defaults.string(forKey: key), unit.rawValue)
            XCTAssertEqual(PersistenceManager.qaStore(fixture: "empty").defaults.string(forKey: key), unit.rawValue)
            XCTAssertEqual(normal.defaults.string(forKey: key), normalValue)
        }
    }
    #endif

    @MainActor func testNewBarcodeRequiresDetailsThenRescanLogsOneServingAfterRelaunch() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let code = try XCTUnwrap(DrinkBarcode(rawValue: "036000291452"))
        let model = SessionViewModel(persistence: store, at: now)
        XCTAssertEqual(model.logScannedDrink(code, at: now), .needsDetails)
        XCTAssertNil(try store.loadData().activeSessionID)

        let entry = Drink(timestamp: now, type: .other, amountOz: 11.2, abvPercent: 0, barcode: code)
        XCTAssertTrue(model.addDrink(entry, at: now))
        model.endSession(at: now)
        let later = now.addingTimeInterval(60)
        var activity: SessionActivity?
        let reopened = SessionViewModel(persistence: store, at: later) { activity = $0 }
        let other = try XCTUnwrap(DrinkBarcode(rawValue: "4006381333931"))
        XCTAssertEqual(reopened.logScannedDrink(other, at: later), .needsDetails)
        XCTAssertTrue(reopened.drinks.isEmpty)
        let scanned = try XCTUnwrap(DrinkBarcode(rawValue: "0036000291452"))
        XCTAssertEqual(reopened.logScannedDrink(scanned, at: later), .logged)
        let logged = try XCTUnwrap(reopened.drinks.first)
        XCTAssertNotEqual(logged.id, entry.id)
        XCTAssertEqual(logged.timestamp, later)
        XCTAssertEqual(logged.type, entry.type)
        XCTAssertEqual(logged.amountOz, entry.amountOz)
        XCTAssertEqual(logged.abvPercent, 0)
        XCTAssertEqual(logged.barcode, code)
        XCTAssertEqual(try store.loadData().drinks, [logged])
        XCTAssertEqual(reopened.metrics.standardDrinks, 0)
        XCTAssertEqual(activity?.state.drinkCount, 1)
        XCTAssertEqual(activity?.addedDrink, true)
    }

    @MainActor func testScanUsesLatestCorrectionAndRespectsTimeAndDeletion() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionViewModel(persistence: store, at: now)
        let code = try XCTUnwrap(DrinkBarcode(rawValue: "96385074"))
        var entry = Drink(timestamp: now, type: .beer, amountOz: 12, abvPercent: 5, barcode: code)
        XCTAssertTrue(model.addDrink(entry, at: now))
        let later = now.addingTimeInterval(600)
        XCTAssertEqual(model.logScannedDrink(code, consumedAt: later, at: now), .failed)
        XCTAssertEqual(model.drinks, [entry])
        XCTAssertEqual(model.logScannedDrink(code, at: later), .logged)
        entry = try XCTUnwrap(model.drinks.last)
        entry.amountOz = 16
        entry.abvPercent = 6.25
        XCTAssertTrue(model.updateDrink(entry, at: later))
        let backdated = now.addingTimeInterval(300)
        XCTAssertEqual(model.logScannedDrink(code, consumedAt: backdated, at: later), .logged)
        XCTAssertEqual(model.drinks.map(\.timestamp), [now, backdated, later])
        XCTAssertEqual(model.drinks.map(\.amountOz), [12, 16, 16])
        XCTAssertEqual(model.drinks.map(\.abvPercent), [5, 6.25, 6.25])
        model.clearAllDrinks(sessionID: try XCTUnwrap(model.activeSessionID), at: later)
        XCTAssertEqual(model.logScannedDrink(code, at: later), .needsDetails)
        XCTAssertTrue(model.drinks.isEmpty)
    }

    @MainActor func testFailedBarcodeSaveLeavesLogIntact() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionViewModel(persistence: store, at: now)
        let code = try XCTUnwrap(DrinkBarcode(rawValue: "4006381333931"))
        let entry = Drink(timestamp: now, type: .wine, amountOz: 5, abvPercent: 12, barcode: code)
        XCTAssertTrue(model.addDrink(entry, at: now))
        let broken = Data("broken".utf8)
        defaults.set(broken, forKey: PersistenceManager.storageKey)
        XCTAssertEqual(model.logScannedDrink(code, at: now), .failed)
        XCTAssertNotNil(model.storageError)
        XCTAssertEqual(model.drinks, [entry])
        XCTAssertEqual(defaults.data(forKey: PersistenceManager.storageKey), broken)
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

    @MainActor func testEditDeleteClearAndInputValidation() async throws {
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
        model.clearAllDrinks(sessionID: try XCTUnwrap(model.activeSessionID), at: now)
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

    @MainActor func testActivityFollowsSavedDrinksAndFirstDrinkEdits() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        var activity: SessionActivity?
        let model = SessionViewModel(persistence: store, at: now) { activity = $0 }
        XCTAssertNil(activity)
        let first = drink(now.addingTimeInterval(-3600))
        var second = drink(now, abv: 0)
        XCTAssertTrue(model.addDrink(first, at: now))
        let id = try XCTUnwrap(activity?.sessionID)
        XCTAssertEqual(id, try store.loadData().activeSessionID)
        XCTAssertEqual(activity?.state.drinkCount, 1)
        XCTAssertNil(activity?.state.paceTarget)
        XCTAssertTrue(model.addDrink(second, at: now))
        XCTAssertEqual(activity?.state.drinkCount, 2)
        XCTAssertEqual(activity?.state.standardDrinks, first.alcoholGrams / 14)
        second.timestamp = now.addingTimeInterval(-7200)
        second.abvPercent = 20
        XCTAssertTrue(model.updateDrink(second, at: now))
        XCTAssertEqual(activity?.sessionID, id)
        XCTAssertEqual(activity?.state.firstDrinkTime, second.timestamp)
        XCTAssertEqual(activity?.state.pace(at: now), model.metrics.averagePace)
        model.deleteDrink(id: second.id, at: now)
        XCTAssertEqual(activity?.state.firstDrinkTime, first.timestamp)
        XCTAssertEqual(activity?.state.drinkCount, 1)
        model.deleteDrink(id: first.id, at: now)
        XCTAssertNil(activity)
    }

    @MainActor func testMigratedSessionWaitsForANewDrinkBeforeFirstPresentation() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let existing = drink(now.addingTimeInterval(-3600))
        defaults.set(try JSONEncoder().encode([existing]), forKey: "drinks")
        var activity: SessionActivity?
        let model = SessionViewModel(persistence: store, at: now) { activity = $0 }
        let restored = try XCTUnwrap(activity)
        XCTAssertFalse(store.canStartActivity(for: restored))
        model.refresh(at: now)
        XCTAssertFalse(store.canStartActivity(for: try XCTUnwrap(activity)))
        model.setPaceTarget(1, at: now)
        XCTAssertFalse(store.canStartActivity(for: try XCTUnwrap(activity)))
        XCTAssertTrue(model.addDrink(existing, at: now))
        XCTAssertFalse(store.canStartActivity(for: try XCTUnwrap(activity)))

        XCTAssertTrue(model.addDrink(drink(now), at: now))
        let updated = try XCTUnwrap(activity)
        XCTAssertEqual(updated.sessionID, restored.sessionID)
        XCTAssertTrue(store.canStartActivity(for: updated))
    }

    @MainActor func testActivityRestoresTargetAndSessionThenReplacesOrEndsIt() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        var activity: SessionActivity?
        let model = SessionViewModel(persistence: store, at: now) { activity = $0 }
        XCTAssertTrue(model.addDrink(drink(now), at: now))
        model.setPaceTarget(1.25, at: now)
        model.setPaceTarget(.nan, at: now)
        model.setPaceTarget(-1, at: now)
        let initial = try XCTUnwrap(activity)
        XCTAssertEqual(initial.state.paceTarget, 1.25)
        activity = nil
        let later = now.addingTimeInterval(8 * 3600)
        let reopened = SessionViewModel(persistence: store, at: later) { activity = $0 }
        XCTAssertEqual(activity?.sessionID, initial.sessionID)
        XCTAssertEqual(activity?.state.paceTarget, 1.25)
        XCTAssertEqual(activity?.state.updatedAt, later)
        XCTAssertEqual(initial.state.pace(at: later), reopened.metrics.averagePace)
        XCTAssertTrue(reopened.addDrink(drink(later), at: later))
        XCTAssertNotEqual(activity?.sessionID, initial.sessionID)
        XCTAssertTrue(store.canStartActivity(for: try XCTUnwrap(activity)))
        XCTAssertEqual(activity?.state.firstDrinkTime, later)
        XCTAssertEqual(activity?.state.drinkCount, 1)
        reopened.setPaceTarget(nil, at: later)
        XCTAssertNil(activity?.state.paceTarget)
        XCTAssertNil(store.paceTarget)
        reopened.endSession(at: later)
        XCTAssertNil(activity)
        XCTAssertTrue(reopened.addDrink(drink(later), at: later))
        XCTAssertNotNil(activity)
        reopened.clearAllDrinks(sessionID: try XCTUnwrap(reopened.activeSessionID), at: later)
        XCTAssertNil(activity)
    }

    @MainActor func testReenablingLiveActivitiesResumesTheSameSessionWithoutANewDrink() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        var activity: SessionActivity?
        let model = SessionViewModel(persistence: store, at: now) { activity = $0 }
        XCTAssertTrue(model.addDrink(drink(now), at: now))
        let id = try XCTUnwrap(activity).sessionID
        store.recordActivity(.presented, for: id)
        store.recordActivity(.authorizationDisabled, for: id)
        // Ending the activity can also deliver late state updates.
        store.recordActivity(.expired, for: id)
        store.recordActivity(.dismissed, for: id)

        let freshStore = PersistenceManager(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let reopened = SessionViewModel(persistence: freshStore, at: now) { activity = $0 }
        let resumed = try XCTUnwrap(activity)
        XCTAssertEqual(resumed.sessionID, id)
        XCTAssertFalse(resumed.addedDrink)
        XCTAssertTrue(freshStore.canStartActivity(for: resumed))
        freshStore.recordActivity(.presented, for: id)
        reopened.refresh(at: now)
        XCTAssertFalse(freshStore.canStartActivity(for: try XCTUnwrap(activity)))
    }

    @MainActor func testDismissalSurvivesColdRelaunchUntilSessionChanges() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        var activity: SessionActivity?
        let model = SessionViewModel(persistence: store, at: now) { activity = $0 }
        XCTAssertTrue(model.addDrink(drink(now), at: now))
        let initial = try XCTUnwrap(activity)
        XCTAssertTrue(store.canStartActivity(for: initial))
        store.recordActivity(.presented, for: initial.sessionID)
        store.recordActivity(.dismissed, for: initial.sessionID)
        store.recordActivity(.authorizationDisabled, for: initial.sessionID)

        let freshStore = PersistenceManager(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        activity = nil
        let reopened = SessionViewModel(persistence: freshStore, at: now) { activity = $0 }
        XCTAssertFalse(freshStore.canStartActivity(for: try XCTUnwrap(activity)))
        XCTAssertTrue(reopened.addDrink(drink(now), at: now))
        XCTAssertFalse(freshStore.canStartActivity(for: try XCTUnwrap(activity)))
        reopened.endSession(at: now)
        XCTAssertTrue(reopened.addDrink(drink(now), at: now))
        let next = try XCTUnwrap(activity)
        XCTAssertNotEqual(initial.sessionID, next.sessionID)
        XCTAssertTrue(freshStore.canStartActivity(for: next))
    }

    @MainActor func testMissingActivityOnColdLaunchStaysHiddenWithoutDismissalCallback() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        var activity: SessionActivity?
        let model = SessionViewModel(persistence: store, at: now) { activity = $0 }
        XCTAssertTrue(model.addDrink(drink(now), at: now))
        store.recordActivity(.presented, for: try XCTUnwrap(activity).sessionID)

        let freshStore = PersistenceManager(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        activity = nil
        let reopened = SessionViewModel(persistence: freshStore, at: now) { activity = $0 }
        XCTAssertFalse(freshStore.canStartActivity(for: try XCTUnwrap(activity)))
        XCTAssertTrue(reopened.addDrink(drink(now), at: now))
        XCTAssertFalse(freshStore.canStartActivity(for: try XCTUnwrap(activity)))
    }

    @MainActor func testExpiredActivityRequiresANewDrinkInTheSameSession() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        var activity: SessionActivity?
        let model = SessionViewModel(persistence: store, at: now) { activity = $0 }
        XCTAssertTrue(model.addDrink(drink(now), at: now))
        let id = try XCTUnwrap(activity).sessionID
        store.recordActivity(.presented, for: id)
        let last = drink(now.addingTimeInterval(3600))
        XCTAssertTrue(model.addDrink(last, at: last.timestamp))
        store.recordActivity(.expired, for: id)
        store.recordActivity(.dismissed, for: id)
        store.recordActivity(.authorizationDisabled, for: id)

        let later = now.addingTimeInterval(8 * 3600)
        let freshStore = PersistenceManager(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let reopened = SessionViewModel(persistence: freshStore, at: later) { activity = $0 }
        XCTAssertFalse(freshStore.canStartActivity(for: try XCTUnwrap(activity)))
        reopened.refresh(at: later.addingTimeInterval(60))
        XCTAssertFalse(freshStore.canStartActivity(for: try XCTUnwrap(activity)))
        reopened.setPaceTarget(1.5, at: later)
        XCTAssertFalse(freshStore.canStartActivity(for: try XCTUnwrap(activity)))
        XCTAssertTrue(reopened.addDrink(last, at: later))
        XCTAssertFalse(freshStore.canStartActivity(for: try XCTUnwrap(activity)))
        XCTAssertTrue(reopened.addDrink(drink(later, abv: 0), at: later))
        let renewed = try XCTUnwrap(activity)
        XCTAssertEqual(renewed.sessionID, id)
        XCTAssertTrue(freshStore.canStartActivity(for: renewed))
        freshStore.recordActivity(.presented, for: id)
        XCTAssertFalse(freshStore.canStartActivity(for: renewed))
    }

    func testActivityPaceTargetDistinguishesSmallPositiveValuesFromZero() {
        func label(_ target: Double?, locale: String = "en_US") -> String? {
            SessionActivity.State(firstDrinkTime: now, drinkCount: 1, standardDrinks: 1,
                                  paceTarget: target, updatedAt: now)
                .formattedPaceTarget(locale: Locale(identifier: locale))
        }
        XCTAssertNil(label(nil))
        XCTAssertEqual(label(0), "0.0")
        XCTAssertEqual(label(Double.leastNonzeroMagnitude), "<0.001")
        XCTAssertEqual(label(0.0004), "<0.001")
        XCTAssertEqual(label(0.0005, locale: "fr_FR"), "<0,001")
        XCTAssertEqual(label(0.001), "0.001")
        XCTAssertEqual(label(1.25), "1.25")
    }

    @MainActor func testFailedSaveDoesNotDismissActivity() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        var updates: [SessionActivity?] = []
        let model = SessionViewModel(persistence: store, at: now) { updates.append($0) }
        XCTAssertTrue(model.addDrink(drink(now), at: now))
        let saved = updates
        defaults.set(Data("broken".utf8), forKey: PersistenceManager.storageKey)
        model.endSession(at: now)
        model.refresh(at: now.addingTimeInterval(60))
        XCTAssertNotNil(model.storageError)
        XCTAssertEqual(updates, saved)
    }

    @MainActor func testStorageErrorBlocksTargetChangesUntilReloadSucceeds() async throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        var activity: SessionActivity?
        let model = SessionViewModel(persistence: store, at: now) { activity = $0 }
        XCTAssertTrue(model.addDrink(drink(now), at: now))
        model.setPaceTarget(1.25, at: now)
        let saved = try XCTUnwrap(defaults.data(forKey: PersistenceManager.storageKey))
        let beforeError = try XCTUnwrap(activity)
        XCTAssertEqual(beforeError.state.paceTarget, 1.25)
        defaults.set(Data("broken".utf8), forKey: PersistenceManager.storageKey)
        model.endSession(at: now)
        XCTAssertNotNil(model.storageError)
        model.setPaceTarget(nil, at: now)
        model.setPaceTarget(2, at: now)
        XCTAssertEqual(model.paceTarget, 1.25)
        XCTAssertEqual(store.paceTarget, 1.25)
        XCTAssertEqual(activity, beforeError)

        defaults.set(saved, forKey: PersistenceManager.storageKey)
        model.reload(at: now)
        XCTAssertNil(model.storageError)
        model.setPaceTarget(nil, at: now)
        XCTAssertNil(store.paceTarget)
        let updated = try XCTUnwrap(activity)
        XCTAssertEqual(updated.sessionID, beforeError.sessionID)
        XCTAssertNil(updated.state.paceTarget)
        XCTAssertEqual(updated.state.drinkCount, 1)
    }

    func testBackgroundReadDoesNotCreateOrMigrateALog() throws {
        let (store, defaults, suite) = isolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let entries = [drink(now)]
        let legacy = try JSONEncoder().encode(entries)
        defaults.set(legacy, forKey: "drinks")
        XCTAssertNil(try store.loadExistingData())
        XCTAssertNil(defaults.data(forKey: PersistenceManager.storageKey))
        XCTAssertEqual(defaults.data(forKey: "drinks"), legacy)
        let migrated = try store.loadData()
        XCTAssertEqual(try store.loadExistingData(), migrated)
    }

    func testActivityStalenessTracksDisplayedPaceAndMinimumWindow() throws {
        let state = SessionActivity.State(firstDrinkTime: now, drinkCount: 1, standardDrinks: 1,
                                          paceTarget: nil, updatedAt: now)
        XCTAssertEqual(state.pace(at: now.addingTimeInterval(299)), 12)
        let boundary = try XCTUnwrap(state.staleDate)
        XCTAssertGreaterThan(boundary.timeIntervalSince(now), 300)
        XCTAssertGreaterThan(state.pace(at: boundary.addingTimeInterval(-1)), 11.95)
        XCTAssertLessThan(state.pace(at: boundary.addingTimeInterval(1)), 11.95)
        let zero = SessionActivity.State(firstDrinkTime: now, drinkCount: 1, standardDrinks: 0,
                                         paceTarget: nil, updatedAt: now)
        XCTAssertNil(zero.staleDate)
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
        model.clearAllDrinks(sessionID: UUID(), at: now)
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
