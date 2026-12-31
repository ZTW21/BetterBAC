import Foundation

/// The only dynamic data sent to the widget. Percent units, e.g. 0.05 means 0.05%.
struct BACReading: Codable, Hashable {
    struct Point: Codable, Hashable {
        let time: Date
        let percent: Double
    }

    enum Band { case low, medium, high }

    let asOf: Date
    let soberTime: Date
    let history: [Point]

    static let eliminationPerHour = 0.015

    static func percent(at time: Date, until zero: Date) -> Double {
        max(0, zero.timeIntervalSince(time)) / 3600 * eliminationPerHour
    }

    var percent: Double { Self.percent(at: asOf, until: soberTime) }

    // Never show 0.000 while the model still has alcohol remaining.
    var displayPercent: Double {
        percent > 0 ? max(0.001, (percent * 1000).rounded() / 1000) : 0
    }

    /// Cross the next rounding boundary before refreshing the three-digit display.
    var nextRefresh: Date {
        guard displayPercent > 0.001 else { return soberTime }
        let remaining = (displayPercent - 0.0005) / Self.eliminationPerHour * 3600
        return soberTime.addingTimeInterval(1 - remaining)
    }

    var band: Band {
        if displayPercent >= 0.08 { return .high }
        if displayPercent >= 0.05 { return .medium }
        return .low
    }
}
