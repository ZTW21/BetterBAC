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
    var barcode: DrinkBarcode?
    
    init(id: UUID = UUID(), timestamp: Date = Date(), type: DrinkType, amountOz: Double, abvPercent: Double,
         barcode: DrinkBarcode? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.type = type
        self.amountOz = amountOz
        self.abvPercent = abvPercent
        self.barcode = barcode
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

struct DrinkBarcode: RawRepresentable, Codable, Hashable {
    let rawValue: String

    init?(rawValue: String) {
        let digits = rawValue.utf8
        guard [8, 12, 13].contains(digits.count),
              digits.allSatisfy({ (48...57).contains($0) }),
              digits.contains(where: { $0 != 48 }) else { return nil }

        // The check digit has weight 1, then weights alternate from right to left.
        var sum = 0
        for (index, digit) in digits.reversed().enumerated() {
            sum += Int(digit - 48) * (index.isMultiple(of: 2) ? 1 : 3)
        }
        guard sum.isMultiple(of: 10) else { return nil }

        // VisionKit reads UPC-A as EAN-13 with a leading zero.
        self.rawValue = digits.count == 12 ? "0" + rawValue : rawValue
    }
}

struct DrinkServingInput {
    var amountText: String
    var abvText: String

    mutating func typeChanged(to type: DrinkType, barcode: DrinkBarcode?) {
        guard barcode == nil else { return }
        useDefaults(for: type)
    }

    mutating func useDefaults(for type: DrinkType) {
        amountText = DrinkInputParser.text(type.defaultAmount)
        abvText = DrinkInputParser.text(type.defaultABV)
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
