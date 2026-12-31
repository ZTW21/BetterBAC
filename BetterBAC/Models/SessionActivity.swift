import Foundation

struct SessionActivity: Equatable {
    let sessionID: UUID
    let state: State

    init?(sessionID: UUID?, metrics: SessionMetrics, paceTarget: Double?, at time: Date) {
        guard let sessionID, let first = metrics.firstDrinkTime, metrics.drinkCount > 0 else { return nil }
        self.sessionID = sessionID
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
