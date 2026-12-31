import Foundation

struct SessionMetrics: Equatable {
    var drinkCount: Int = 0
    var standardDrinks: Double = 0
    var pastHourStandardDrinks: Double = 0
    var averagePace: Double = 0
    var estimatedCalories: Int = 0
    var firstDrinkTime: Date?
}

enum SessionPace {
    static let minimumWindow: TimeInterval = 5 * 60

    static func average(total: Double, first: Date, at time: Date) -> Double {
        total / (max(time.timeIntervalSince(first), minimumWindow) / 3600)
    }
}
