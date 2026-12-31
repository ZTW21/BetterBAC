import Foundation
import Combine

@MainActor
final class SessionViewModel: ObservableObject {
    @Published private(set) var drinks: [Drink] = []
    @Published private(set) var sessions: [DrinkingSession] = []
    @Published private(set) var metrics = SessionMetrics()
    @Published private(set) var liveSession: LiveSession?
    @Published private(set) var evaluationTime: Date
    @Published private(set) var storageError: String?
    @Published private(set) var hydrationNudgeDismissedAtCount = 0

    private let persistence: PersistenceManager
    private var activeSessionID: UUID?
    private var bacSettings: BACSettings?
    static let idleGap: TimeInterval = 8 * 3600

    init(persistence: PersistenceManager = .shared, at time: Date = Date()) {
        self.persistence = persistence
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
        do {
            var data = try persistence.loadData()
            if let end = Self.expiration(of: data, at: time) {
                data = try persistence.update { Self.archive(&$0, at: end, atEstimatedZero: true) }
            }
            apply(data, at: time)
        } catch {
            bacSettings = nil
            liveSession = nil
            storageError = "Unable to refresh your saved log. \(error.localizedDescription)"
        }
    }

    func refresh(at time: Date = Date()) {
        if let liveSession, liveSession.reading.soberTime <= time {
            // Recheck persisted inputs, including after a background refresh.
            reload(at: time)
            return
        }
        recalculate(at: time)
    }

    private func recalculate(at time: Date) {
        evaluationTime = time
        metrics = SessionMetricsCalculator.metrics(drinks: drinks, at: time)
        guard let id = activeSessionID, let reading = bacSettings?.estimate(drinks: drinks, at: time),
              reading.soberTime > time else {
            liveSession = nil
            return
        }
        liveSession = LiveSession(id: id, reading: reading)
    }

    func dismissHydrationNudge() { hydrationNudgeDismissedAtCount = drinks.count }

    @discardableResult
    func addDrink(_ drink: Drink, at time: Date = Date()) -> Bool {
        guard drink.isValid, drink.timestamp <= time else { return false }
        return mutate(at: time) { data in
            guard !data.drinks.contains(where: { $0.id == drink.id }),
                  !data.sessions.contains(where: { $0.drinks.contains(where: { $0.id == drink.id }) }) else { return }
            if let end = Self.expiration(of: data, at: time) {
                Self.archive(&data, at: end, atEstimatedZero: true)
            } else if let last = data.drinks.map(\.timestamp).max(),
                      drink.timestamp.timeIntervalSince(last) >= Self.idleGap,
                      data.profile?.bacSettings == nil || !data.drinks.contains(where: { $0.alcoholGrams > 0 }) {
                Self.archive(&data, at: last)
            }
            Self.insert(drink, into: &data, at: time)
        }
    }

    @discardableResult
    func updateDrink(_ drink: Drink, at time: Date = Date()) -> Bool {
        guard drink.isValid, drink.timestamp <= time else { return false }
        return mutate(at: time) { data in
            guard let index = data.drinks.firstIndex(where: { $0.id == drink.id }) else {
                throw PersistenceError.drinkNoLongerActive
            }
            data.drinks.remove(at: index)
            Self.insert(drink, into: &data, at: time)
        }
    }

    @discardableResult
    func deleteDrink(id: UUID, at time: Date = Date()) -> Bool {
        mutate(at: time) { data in
            guard let index = data.drinks.firstIndex(where: { $0.id == id }) else {
                throw PersistenceError.drinkNoLongerActive
            }
            data.drinks.remove(at: index)
            if data.drinks.isEmpty { data.activeSessionID = nil }
        }
    }

    func clearAllDrinks(at time: Date = Date()) {
        if mutate(at: time, { $0.drinks = []; $0.activeSessionID = nil }) { hydrationNudgeDismissedAtCount = 0 }
    }

    func endSession(at time: Date = Date()) {
        if mutate(at: time, { Self.archive(&$0, at: time) }) { hydrationNudgeDismissedAtCount = 0 }
    }

    func deleteSession(id: UUID) {
        _ = mutate(at: evaluationTime) { $0.sessions.removeAll { $0.id == id } }
    }

    private static func insert(_ drink: Drink, into data: inout StoredAppData, at time: Date) {
        var intake = [drink]
        var restoredID: UUID?
        if drink.alcoholGrams > 0, let settings = data.profile?.bacSettings {
            // Each overlap can move estimated zero past the start of another saved session.
            let candidates = data.sessions.filter { $0.archivedAtEstimatedZero && $0.endTime > drink.timestamp }
                .sorted { $0.startTime < $1.startTime }
            for session in candidates {
                guard let end = settings.estimate(drinks: intake, at: time)?.soberTime,
                      session.startTime < end else { break }
                if restoredID == nil { restoredID = session.id }
                intake.append(contentsOf: session.drinks)
                data.sessions.removeAll { $0.id == session.id }
            }
            // A correction to an older session can still end before the current log.
            if let restoredID, let firstActive = data.drinks.first?.timestamp,
               let end = settings.estimate(drinks: intake, at: time)?.soberTime, end <= firstActive,
               let first = intake.map(\.timestamp).min(), let last = intake.map(\.timestamp).max() {
                data.sessions.insert(DrinkingSession(id: restoredID, startTime: first, endTime: max(end, last),
                                                     drinks: intake, archivedAtEstimatedZero: true), at: 0)
                return
            }
        }
        data.activeSessionID = data.activeSessionID ?? restoredID ?? UUID()
        data.drinks.append(contentsOf: intake)
        data.drinks.sort { $0.timestamp < $1.timestamp }
    }

    private static func expiration(of data: StoredAppData, at time: Date) -> Date? {
        guard let reading = data.profile?.bacSettings?.estimate(drinks: data.drinks, at: time),
              reading.soberTime <= time, data.drinks.allSatisfy({ $0.timestamp <= time }) else { return nil }
        return reading.soberTime
    }

    private static func archive(_ data: inout StoredAppData, at time: Date, atEstimatedZero: Bool = false) {
        guard let id = data.activeSessionID, let first = data.drinks.map(\.timestamp).min(),
              let last = data.drinks.map(\.timestamp).max() else { return }
        let session = DrinkingSession(id: id, startTime: first, endTime: max(time, last), drinks: data.drinks,
                                      archivedAtEstimatedZero: atEstimatedZero)
        data.sessions.insert(session, at: 0)
        data.drinks = []
        data.activeSessionID = nil
    }

    private func mutate(at time: Date, _ mutation: (inout StoredAppData) throws -> Void) -> Bool {
        do {
            let oldCount = drinks.count
            let saved = try persistence.update { data in
                try mutation(&data)
                if let end = Self.expiration(of: data, at: time) {
                    Self.archive(&data, at: end, atEstimatedZero: true)
                }
            }
            apply(saved, at: time)
            if drinks.count < oldCount { hydrationNudgeDismissedAtCount = min(hydrationNudgeDismissedAtCount, drinks.count) }
            return true
        } catch {
            storageError = "Unable to save your log. \(error.localizedDescription)"
            return false
        }
    }

    private func apply(_ data: StoredAppData, at time: Date) {
        if activeSessionID != data.activeSessionID { hydrationNudgeDismissedAtCount = 0 }
        activeSessionID = data.activeSessionID
        bacSettings = data.profile?.bacSettings
        drinks = data.drinks
        sessions = data.sessions.sorted { $0.startTime > $1.startTime }
        storageError = nil
        recalculate(at: time)
    }
}
