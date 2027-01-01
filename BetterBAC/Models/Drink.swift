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
        let alcoholDensity = 0.789 // g/ml
        return DrinkVolumeUnit.metric.amount(fromOunces: amountOz) * (abvPercent / 100.0) * alcoholDensity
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

enum DrinkVolumeUnit: String {
    case imperial, metric

    static let preferenceKey = "drinkVolumeUnit"
    private static let millilitersPerOunce = 29.5735

    var symbol: String { self == .metric ? "mL" : "US fl oz" }
    var name: String { self == .metric ? "milliliters" : "US fluid ounces" }

    func amount(fromOunces ounces: Double) -> Double {
        self == .metric ? ounces * Self.millilitersPerOunce : ounces
    }

    func ounces(fromAmount amount: Double) -> Double {
        self == .metric ? amount / Self.millilitersPerOunce : amount
    }

    func logText(forOunces ounces: Double, locale: Locale = .current) -> String {
        let amount = self.amount(fromOunces: ounces)
        if amount > 0 && amount < 0.1 {
            return "<\(String(format: "%.1f", locale: locale, 0.1)) \(symbol)"
        }
        return "\(String(format: "%.1f", locale: locale, amount)) \(symbol)"
    }

    func inputText(forOunces ounces: Double, locale: Locale = .current) -> String {
        let amount = self.amount(fromOunces: ounces)
        if self == .metric {
            // Keep converted servings readable without rounding tiny servings to zero.
            let rounded = (amount * 100).rounded() / 100
            if rounded.isFinite && rounded > 0 {
                return DrinkInputParser.text(rounded, locale: locale)
            }
        }
        return DrinkInputParser.text(amount, locale: locale)
    }
}

struct DrinkServingInput {
    var amountText: String
    var abvText: String
    let unit: DrinkVolumeUnit
    private var referenceAmountOz: Double?

    init(amountText: String, abvText: String, unit: DrinkVolumeUnit = .imperial) {
        self.amountText = amountText
        self.abvText = abvText
        self.unit = unit
    }

    init(amountOz: Double, abvPercent: Double, unit: DrinkVolumeUnit) {
        self.init(amountText: unit.inputText(forOunces: amountOz),
                  abvText: DrinkInputParser.text(abvPercent), unit: unit)
        referenceAmountOz = amountOz
    }

    var amountOz: Double? {
        guard let amount = DrinkInputParser.number(amountText) else { return nil }
        // Editing another field must preserve the exact stored volume.
        if let referenceAmountOz,
           amount == DrinkInputParser.number(unit.inputText(forOunces: referenceAmountOz)) {
            return referenceAmountOz
        }
        return unit.ounces(fromAmount: amount)
    }

    mutating func typeChanged(to type: DrinkType, barcode: DrinkBarcode?) {
        guard barcode == nil else { return }
        useDefaults(for: type)
    }

    mutating func useDefaults(for type: DrinkType) {
        self = DrinkServingInput(amountOz: type.defaultAmount, abvPercent: type.defaultABV, unit: unit)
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
