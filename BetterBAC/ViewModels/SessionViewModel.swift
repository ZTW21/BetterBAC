import Foundation
import Combine

@MainActor
final class SessionViewModel: ObservableObject {
    @Published private(set) var activeSessionID: UUID?
    @Published private(set) var drinks: [Drink] = []
    @Published private(set) var sessions: [DrinkingSession] = []
    @Published private(set) var metrics = SessionMetrics()
    @Published private(set) var paceTarget: Double?
    @Published private(set) var evaluationTime: Date
    @Published private(set) var storageError: String?
    @Published private(set) var hydrationNudgeDismissedAtCount = 0

    private let persistence: PersistenceManager
    private let onActivityChange: @MainActor (SessionActivity?) -> Void
    private enum Conflict: Error { case staleDrink, replacedSession }
    static let idleGap: TimeInterval = 8 * 3600

    init(persistence: PersistenceManager = .shared, at time: Date = Date(),
         onActivityChange: @escaping @MainActor (SessionActivity?) -> Void = { _ in }) {
        self.persistence = persistence
        self.onActivityChange = onActivityChange
        evaluationTime = time
        reload(at: time)
    }

    var shouldShowHydrationNudge: Bool { drinks.count >= hydrationNudgeDismissedAtCount + 3 }
    var graphData: [PacePoint] { SessionMetricsCalculator.timeline(drinks: drinks, through: evaluationTime) }
    var drinkBreakdown: [(type: DrinkType, count: Int)] {
        DrinkType.allCases.compactMap { type in
            let count = drinks.filter { $0.type == type }.count
            return count == 0 ? nil : (type, count)
        }
    }

    func reload(at time: Date = Date()) {
        do { apply(try persistence.loadData(), at: time) }
        catch { storageError = "Unable to load your saved log. \(error.localizedDescription)" }
    }

    func refresh(at time: Date = Date(), addedDrink: Bool = false) {
        evaluationTime = time
        metrics = SessionMetricsCalculator.metrics(drinks: drinks, at: time)
        guard storageError == nil else { return }
        onActivityChange(SessionActivity(sessionID: activeSessionID, metrics: metrics, paceTarget: paceTarget,
                                         at: time, addedDrink: addedDrink))
    }

    func setPaceTarget(_ target: Double?, at time: Date = Date()) {
        guard storageError == nil else { return }
        if let target, !target.isFinite || target < 0 { return }
        _ = mutate(at: time) { $0.paceTarget = target }
    }

    func dismissHydrationNudge() { hydrationNudgeDismissedAtCount = drinks.count }

    enum BarcodeLogResult: Equatable {
        case logged, needsDetails, failed
    }

    func logScannedDrink(_ barcode: DrinkBarcode, consumedAt: Date? = nil, at time: Date = Date()) -> BarcodeLogResult {
        guard storageError == nil else { return .failed }
        // Use the log itself so corrections and deletions also update future scans.
        let logs = [drinks] + sessions.map(\.drinks)
        let matches = logs.compactMap { log in log.last { $0.barcode == barcode } }
        guard let previous = matches.max(by: { $0.timestamp < $1.timestamp }) else { return .needsDetails }
        let drink = Drink(timestamp: consumedAt ?? time, type: previous.type, amountOz: previous.amountOz,
                          abvPercent: previous.abvPercent, barcode: barcode)
        return addDrink(drink, at: time) ? .logged : .failed
    }

    @discardableResult
    func addDrink(_ drink: Drink, at time: Date = Date()) -> Bool {
        guard drink.isValid, drink.timestamp <= time else { return false }
        return mutate(at: time) { data in
            guard !data.drinks.contains(where: { $0.id == drink.id }) else { return }
            if let last = data.drinks.map(\.timestamp).max(), drink.timestamp > last,
               drink.timestamp.timeIntervalSince(last) >= Self.idleGap {
                Self.archive(&data, at: last)
            }
            if data.activeSessionID == nil { data.activeSessionID = UUID() }
            data.drinks.append(drink)
            data.drinks.sort { $0.timestamp < $1.timestamp }
        }
    }

    func editConflict(for drink: Drink?, sessionID: UUID? = nil) -> String? {
        guard let drink, (sessionID != nil && sessionID != activeSessionID) || !drinks.contains(drink) else { return nil }
        return "This drink or its session changed. Tap Cancel to review your latest log before editing or deleting."
    }

    @discardableResult
    func updateDrink(_ drink: Drink, replacing original: Drink? = nil, sessionID: UUID? = nil, at time: Date = Date()) -> Bool {
        guard drink.isValid, drink.timestamp <= time else { return false }
        return mutate(at: time) { data in
            guard sessionID == nil || data.activeSessionID == sessionID,
                  let index = data.drinks.firstIndex(where: { $0.id == drink.id }),
                  original == nil || original == data.drinks[index] else { throw Conflict.staleDrink }
            data.drinks[index] = drink
            data.drinks.sort { $0.timestamp < $1.timestamp }
        }
    }

    func deleteDrink(id: UUID, at time: Date = Date()) {
        guard let activeSessionID, let original = drinks.first(where: { $0.id == id }) else { return }
        deleteDrink(original, sessionID: activeSessionID, at: time)
    }

    @discardableResult
    func deleteDrink(_ original: Drink, sessionID: UUID, at time: Date = Date()) -> Bool {
        mutate(at: time, intent: .deleteDrink) { data in
            guard data.activeSessionID == sessionID,
                  let index = data.drinks.firstIndex(of: original) else { throw Conflict.staleDrink }
            data.drinks.remove(at: index)
            if data.drinks.isEmpty { data.activeSessionID = nil }
        }
    }

    func clearAllDrinks(sessionID: UUID, at time: Date = Date()) {
        _ = mutate(at: time, intent: .finishLog) { data in
            guard data.activeSessionID == sessionID else { throw Conflict.replacedSession }
            data.drinks = []
            data.activeSessionID = nil
        }
    }

    @discardableResult
    func endSession(sessionID: UUID? = nil, at time: Date = Date()) -> Bool {
        guard let displayedID = sessionID ?? activeSessionID else { return false }
        return mutate(at: time, intent: .finishLog) { data in
            guard data.activeSessionID == displayedID else { throw Conflict.replacedSession }
            Self.archive(&data, at: time)
        }
    }

    func deleteSession(id: UUID) {
        _ = mutate(at: evaluationTime) { $0.sessions.removeAll { $0.id == id } }
    }

    func renameSession(id: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = mutate(at: Date()) { data in
            guard let index = data.sessions.firstIndex(where: { $0.id == id }) else { return }
            data.sessions[index].name = trimmed.isEmpty ? nil : trimmed
        }
    }

    private static func archive(_ data: inout StoredAppData, at time: Date) {
        guard let id = data.activeSessionID, let first = data.drinks.map(\.timestamp).min(),
              let last = data.drinks.map(\.timestamp).max() else { return }
        let session = DrinkingSession(id: id, startTime: first, endTime: max(time, last), drinks: data.drinks)
        data.sessions.insert(session, at: 0)
        data.drinks = []
        data.activeSessionID = nil
    }

    private func mutate(at time: Date, intent: StoredAppData.Edit = .change,
                        _ mutation: (inout StoredAppData) throws -> Void) -> Bool {
        do {
            let oldCount = drinks.count
            var addedDrink = false
            let saved = try persistence.update(intent: intent) { data in
                let sessionID = data.activeSessionID
                let count = data.drinks.count
                try mutation(&data)
                // The first drink after an idle gap replaces the previous log.
                addedDrink = data.drinks.count > count || (data.activeSessionID != sessionID && !data.drinks.isEmpty)
            }
            apply(saved, at: time, addedDrink: addedDrink)
            if drinks.count < oldCount { hydrationNudgeDismissedAtCount = min(hydrationNudgeDismissedAtCount, drinks.count) }
            return true
        } catch is Conflict {
            reload(at: time)
            return false
        } catch {
            storageError = "Unable to save your log. \(error.localizedDescription)"
            return false
        }
    }

    private func apply(_ data: StoredAppData, at time: Date, addedDrink: Bool = false) {
        if activeSessionID != data.activeSessionID { hydrationNudgeDismissedAtCount = 0 }
        activeSessionID = data.activeSessionID
        paceTarget = data.paceTarget
        drinks = data.drinks
        sessions = data.sessions.sorted { $0.startTime > $1.startTime }
        storageError = nil
        refresh(at: time, addedDrink: addedDrink)
    }
}
