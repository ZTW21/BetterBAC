//
//  Drink.swift
//  BetterBAC
//
//  Created by Zack Wilson on 11/2/24.
//

import Foundation

struct Drink: Identifiable, Codable, Hashable {
    var id: UUID
    var timestamp: Date
    var type: DrinkType
    var amountOz: Double
    var abvPercent: Double
    
    init(id: UUID = UUID(), timestamp: Date = Date(), type: DrinkType, amountOz: Double, abvPercent: Double) {
        self.id = id
        self.timestamp = timestamp
        self.type = type
        self.amountOz = amountOz
        self.abvPercent = abvPercent
    }
    
    // Calculate alcohol in grams
    // Formula: (amount_oz * 29.5735 ml/oz * ABV% * 0.789 g/ml)
    var alcoholGrams: Double {
        let mlPerOz = 29.5735
        let alcoholDensity = 0.789 // g/ml
        return amountOz * mlPerOz * (abvPercent / 100.0) * alcoholDensity
    }
    var isValid: Bool {
        timestamp.timeIntervalSinceReferenceDate.isFinite &&
        amountOz.isFinite && amountOz > 0 &&
        abvPercent.isFinite && (0...100).contains(abvPercent) && alcoholGrams.isFinite
    }
}

enum DrinkInputParser {
    static func number(_ text: String, locale: Locale = .current) -> Double? {
        let value = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: locale.decimalSeparator ?? ".", with: "."))
        return value.flatMap { $0.isFinite ? $0 : nil }
    }

    static func text(_ value: Double, locale: Locale = .current) -> String {
        String(value).replacingOccurrences(of: ".", with: locale.decimalSeparator ?? ".")
    }

    static func refreshedPaceTarget(_ draft: String, from previous: Double?, to current: Double?,
                                    locale: Locale = .current) -> String {
        // A saved "1" and "1.0" are equivalent. Preserve invalid or unsaved input.
        if let previous {
            guard number(draft, locale: locale) == previous else { return draft }
        } else if !draft.isEmpty {
            return draft
        }
        return current.map { text($0, locale: locale) } ?? ""
    }
}
