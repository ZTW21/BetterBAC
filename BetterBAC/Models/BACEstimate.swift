import Foundation

struct BACSettings: Codable, Hashable {
    enum Distribution: String, Codable {
        case female, male

        var factor: Double { self == .female ? 0.55 : 0.68 }
    }

    let kilograms: Double
    let distribution: Distribution

    static let weightRange = 20.0...500.0
    var isValid: Bool { Self.weightRange.contains(kilograms) }

    func estimate(drinks: [Drink], at time: Date) -> BACReading? {
        guard isValid else { return nil }
        let entries = drinks.filter { $0.isValid && $0.alcoholGrams > 0 && $0.timestamp <= time }
            .sorted { $0.timestamp < $1.timestamp }
        guard var zero = entries.first?.timestamp else { return nil }
        var history: [BACReading.Point] = []
        // Keep the last 12 events (up to three points each) within ActivityKit's
        // 4 KB limit. Every entry still contributes to the calculation.
        for (index, drink) in entries.enumerated() {
            let record = index >= entries.count - 12
            if record {
                if !history.isEmpty && zero < drink.timestamp {
                    history.append(.init(time: zero, percent: 0))
                }
                history.append(.init(time: drink.timestamp, percent: BACReading.percent(at: drink.timestamp, until: zero)))
            }

            // Widmark increment in percentage points. A gap after zero must
            // never subtract alcohol from the next drink.
            let increment = drink.alcoholGrams / (kilograms * 1000 * distribution.factor) * 100
            zero = max(zero, drink.timestamp).addingTimeInterval(increment / BACReading.eliminationPerHour * 3600)
            guard zero <= Date.distantFuture else { return nil }
            if record {
                history.append(.init(time: drink.timestamp, percent: BACReading.percent(at: drink.timestamp, until: zero)))
            }
        }
        return BACReading(asOf: time, soberTime: zero, history: history)
    }
}

struct LiveSession: Equatable {
    let id: UUID
    let reading: BACReading
}
