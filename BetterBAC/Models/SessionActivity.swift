import Foundation

struct SessionActivity: Equatable {
    let sessionID: UUID
    let state: State
    let addedDrink: Bool

    init?(sessionID: UUID?, metrics: SessionMetrics, paceTarget: Double?, at time: Date, addedDrink: Bool = false) {
        guard let sessionID, let first = metrics.firstDrinkTime, metrics.drinkCount > 0 else { return nil }
        self.sessionID = sessionID
        self.addedDrink = addedDrink
        state = State(firstDrinkTime: first, drinkCount: metrics.drinkCount, standardDrinks: metrics.standardDrinks,
                      paceTarget: paceTarget, updatedAt: time)
    }

    struct State: Codable, Hashable {
        let firstDrinkTime: Date
        let drinkCount: Int
        let standardDrinks: Double
        let paceTarget: Double?
        let updatedAt: Date

        func pace(at time: Date) -> Double {
            SessionPace.average(total: standardDrinks, first: firstDrinkTime, at: time)
        }

        func formattedPaceTarget(locale: Locale = .current) -> String? {
            guard let paceTarget else { return nil }
            let format = FloatingPointFormatStyle<Double>(locale: locale).precision(.fractionLength(1...3))
            let smallestDisplayedTarget = 0.001
            if paceTarget > 0, paceTarget < smallestDisplayedTarget {
                return "<" + smallestDisplayedTarget.formatted(format)
            }
            return paceTarget.formatted(format)
        }

        // The one-decimal display falls by a tenth when the average crosses
        // the midpoint below its current value. A displayed zero cannot fall.
        var staleDate: Date? {
            let displayed = (pace(at: updatedAt) * 10).rounded(.toNearestOrEven) / 10
            guard displayed > 0 else { return nil }
            let seconds = standardDrinks / (displayed - 0.05) * 3600
            return firstDrinkTime.addingTimeInterval(max(seconds, SessionPace.minimumWindow))
        }
    }
}

#if os(iOS)
import ActivityKit

struct SessionActivityAttributes: ActivityAttributes {
    let sessionID: UUID
    typealias ContentState = SessionActivity.State
}
#endif
