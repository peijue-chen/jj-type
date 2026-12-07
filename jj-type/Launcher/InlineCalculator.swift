//
//  InlineCalculator.swift
//  jj-type
//
//  Inline calculator + unit converter for the launcher. Typing "2+3*4" or
//  "100km to mi" puts the answer on the first row; Return copies it.
//
//  Deliberately NOT NSExpression: malformed input raises an Objective-C
//  exception that `try?` cannot catch (it crashes the app). This is a small
//  recursive-descent parser with no throwing paths — every bad input simply
//  returns nil, which is also the fast path for ordinary launcher queries.
//
//  No currency conversion: a static rate table goes stale and would silently
//  lie. Only deterministic units (length / mass / data / time / temperature).
//

import Foundation

nonisolated enum InlineCalculator {
    struct Result {
        /// The answer line, e.g. "1,234" or "100 km = 62.1371 mi".
        let display: String
        /// Secondary line under the answer.
        let detail: String
        /// What ⏎ writes to the pasteboard: arithmetic answers are the BARE
        /// number (no thousands separators — "1,234" cannot be pasted back
        /// into a calculator or code), conversions keep the full sentence.
        let copyText: String

        init(display: String, detail: String, copyText: String? = nil) {
            self.display = display
            self.detail = detail
            self.copyText = copyText ?? display
        }
    }

    // MARK: - Entry point

    static func evaluate(_ query: String) -> Result? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 120 else { return nil }
        let normalized = normalize(trimmed)
        if let conversion = convertUnits(normalized) { return conversion }
        return evaluateArithmetic(normalized)
    }

    // MARK: - Normalisation

    /// Full-width digits / operators and typographic symbols → ASCII.
    private static func normalize(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "×", "✕", "✖": result.append("*")
            case "÷": result.append("/")
            case "−", "–", "—": result.append("-")
            case "（": result.append("(")
            case "）": result.append(")")
            case "＋": result.append("+")
            case "＝": result.append("=")
            case "０"..."９":
                if let ascii = character.unicodeScalars.first.map({ $0.value - 0xFF10 + 0x30 }),
                   let scalar = Unicode.Scalar(ascii) {
                    result.append(Character(scalar))
                } else {
                    result.append(character)
                }
            default:
                result.append(character)
            }
        }
        return result
    }

    // MARK: - Arithmetic

    private static let arithmeticCharacters = Set("0123456789.+-*/%^() ")

    private static func evaluateArithmetic(_ text: String) -> Result? {
        // Fast reject: anything outside the arithmetic alphabet is a search.
        guard text.allSatisfy({ arithmeticCharacters.contains($0) }) else { return nil }
        // A bare number is not a calculation ("42" is a search term).
        guard text.contains(where: { "+-*/%^()".contains($0) }) else { return nil }
        // Dates and version-ish strings must never be read as subtraction.
        if isDateLike(text) { return nil }

        var parser = Parser(text)
        guard let value = parser.parseExpression(), parser.atEnd() else { return nil }
        guard value.isFinite else { return nil }
        let formatted = format(value)
        guard !formatted.isEmpty else { return nil }
        return Result(display: formatted,
                      detail: "计算 · 按 ⏎ 复制结果",
                      copyText: formatted.replacingOccurrences(of: ",", with: ""))
    }

    /// "2026-11-30" / "2026-1-5" — a date, not 2026 minus 11 minus 30.
    private static func isDateLike(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return false }
        guard parts[0].count == 4, parts[0].allSatisfy(\.isNumber) else { return false }
        guard (1...2).contains(parts[1].count), parts[1].allSatisfy(\.isNumber) else { return false }
        guard (1...2).contains(parts[2].count), parts[2].allSatisfy(\.isNumber) else { return false }
        return true
    }

    /// Recursive-descent parser over a fixed character array. No exceptions,
    /// no recursion depth risk (input is capped at 120 characters).
    private struct Parser {
        private let characters: [Character]
        private var index = 0

        init(_ text: String) {
            characters = Array(text)
        }

        mutating func atEnd() -> Bool {
            skipSpaces()
            return index >= characters.count
        }

        mutating func parseExpression() -> Double? {
            guard var value = parseTerm() else { return nil }
            while true {
                skipSpaces()
                guard let op = peek(), op == "+" || op == "-" else { return value }
                index += 1
                guard let rhs = parseTerm() else { return nil }
                value = op == "+" ? value + rhs : value - rhs
            }
        }

        private mutating func parseTerm() -> Double? {
            guard var value = parseUnary() else { return nil }
            while true {
                skipSpaces()
                guard let op = peek(), op == "*" || op == "/" || op == "%" else { return value }
                index += 1
                guard let rhs = parseUnary() else { return nil }
                switch op {
                case "*":
                    value *= rhs
                case "/":
                    guard rhs != 0 else { return nil }
                    value /= rhs
                default:
                    guard rhs != 0 else { return nil }
                    value = value.truncatingRemainder(dividingBy: rhs)
                }
            }
        }

        private mutating func parseUnary() -> Double? {
            skipSpaces()
            if let op = peek(), op == "-" || op == "+" {
                index += 1
                guard let value = parseUnary() else { return nil }
                return op == "-" ? -value : value
            }
            return parsePower()
        }

        /// Right-associative: 2^3^2 = 2^(3^2).
        private mutating func parsePower() -> Double? {
            guard let base = parsePrimary() else { return nil }
            skipSpaces()
            guard let op = peek(), op == "^" else { return base }
            index += 1
            guard let exponent = parseUnary() else { return nil }
            return pow(base, exponent)
        }

        private mutating func parsePrimary() -> Double? {
            skipSpaces()
            guard let character = peek() else { return nil }
            if character == "(" {
                index += 1
                guard let value = parseExpression() else { return nil }
                skipSpaces()
                guard peek() == ")" else { return nil }
                index += 1
                return value
            }
            return parseNumber()
        }

        private mutating func parseNumber() -> Double? {
            skipSpaces()
            let start = index
            var sawDigit = false
            var sawDot = false
            while index < characters.count {
                let character = characters[index]
                if character.isNumber {
                    sawDigit = true
                    index += 1
                } else if character == ".", !sawDot {
                    sawDot = true
                    index += 1
                } else {
                    break
                }
            }
            guard sawDigit else {
                index = start
                return nil
            }
            let text = String(characters[start..<index])
            return Double(text)
        }

        private mutating func skipSpaces() {
            while index < characters.count, characters[index] == " " { index += 1 }
        }

        private func peek() -> Character? {
            index < characters.count ? characters[index] : nil
        }
    }

    // MARK: - Unit conversion

    private enum Dimension {
        case length, mass, data, time, temperature
    }

    private struct UnitDef {
        let dimension: Dimension
        /// Multiplier to the dimension's base unit (unused for temperature).
        let factor: Double
        /// Canonical short symbol shown in the answer.
        let symbol: String
    }

    private static let units: [String: UnitDef] = {
        var table: [String: UnitDef] = [:]
        func add(_ names: [String], _ dimension: Dimension, _ factor: Double, _ symbol: String) {
            let def = UnitDef(dimension: dimension, factor: factor, symbol: symbol)
            for name in names { table[name] = def }
        }
        // Length (base: metre)
        add(["mm", "millimeter", "millimeters", "millimetre", "millimetres"], .length, 0.001, "mm")
        add(["cm", "centimeter", "centimeters", "centimetre", "centimetres"], .length, 0.01, "cm")
        add(["m", "meter", "meters", "metre", "metres"], .length, 1, "m")
        add(["km", "kilometer", "kilometers", "kilometre", "kilometres"], .length, 1000, "km")
        add(["in", "inch", "inches"], .length, 0.0254, "in")
        add(["ft", "foot", "feet"], .length, 0.3048, "ft")
        add(["yd", "yard", "yards"], .length, 0.9144, "yd")
        add(["mi", "mile", "miles"], .length, 1609.344, "mi")
        // Mass (base: gram)
        add(["mg", "milligram", "milligrams"], .mass, 0.001, "mg")
        add(["g", "gram", "grams"], .mass, 1, "g")
        add(["kg", "kilogram", "kilograms"], .mass, 1000, "kg")
        add(["t", "ton", "tons", "tonne", "tonnes"], .mass, 1_000_000, "t")
        add(["oz", "ounce", "ounces"], .mass, 28.349523125, "oz")
        add(["lb", "lbs", "pound", "pounds"], .mass, 453.59237, "lb")
        // Data (base: byte, binary multiples — the convention users expect)
        add(["b", "byte", "bytes"], .data, 1, "B")
        add(["kb", "kilobyte", "kilobytes"], .data, 1024, "KB")
        add(["mb", "megabyte", "megabytes"], .data, 1_048_576, "MB")
        add(["gb", "gigabyte", "gigabytes"], .data, 1_073_741_824, "GB")
        add(["tb", "terabyte", "terabytes"], .data, 1_099_511_627_776, "TB")
        // Time (base: second)
        add(["ms", "millisecond", "milliseconds"], .time, 0.001, "ms")
        add(["s", "sec", "secs", "second", "seconds"], .time, 1, "s")
        add(["min", "mins", "minute", "minutes"], .time, 60, "min")
        add(["h", "hr", "hrs", "hour", "hours"], .time, 3600, "h")
        add(["d", "day", "days"], .time, 86_400, "d")
        add(["wk", "week", "weeks"], .time, 604_800, "wk")
        // Temperature (special formulas)
        add(["c", "°c", "celsius", "centigrade"], .temperature, 1, "°C")
        add(["f", "°f", "fahrenheit"], .temperature, 1, "°F")
        add(["k", "kelvin"], .temperature, 1, "K")
        return table
    }()

    private static func convertUnits(_ text: String) -> Result? {
        // Separator order matters: "100 in to cm" must split on " to ", not on
        // the inch unit " in ".
        let separators = [" to ", " in ", "->", "→", "="]
        var left: String?
        var right: String?
        for separator in separators {
            if let range = text.range(of: separator, options: .caseInsensitive) {
                left = String(text[..<range.lowerBound])
                right = String(text[range.upperBound...])
                break
            }
        }
        guard let left, let right else { return nil }

        let leftTrimmed = left.trimmingCharacters(in: .whitespaces)
        let rightTrimmed = right.trimmingCharacters(in: .whitespaces)
        guard !leftTrimmed.isEmpty, !rightTrimmed.isEmpty else { return nil }

        // Split "<number><unit>" — the unit may be separated by a space.
        var numberEnd = leftTrimmed.startIndex
        while numberEnd < leftTrimmed.endIndex,
              leftTrimmed[numberEnd].isNumber || leftTrimmed[numberEnd] == "."
                  || leftTrimmed[numberEnd] == "-" || leftTrimmed[numberEnd] == "+" {
            numberEnd = leftTrimmed.index(after: numberEnd)
        }
        let numberText = String(leftTrimmed[..<numberEnd])
        let fromRaw = String(leftTrimmed[numberEnd...]).trimmingCharacters(in: .whitespaces)
        guard let value = Double(numberText), !fromRaw.isEmpty else { return nil }

        let fromKey = fromRaw.lowercased()
        let toKey = rightTrimmed.lowercased()
        guard let from = units[fromKey], let to = units[toKey],
              from.dimension == to.dimension else { return nil }

        let converted: Double
        if from.dimension == .temperature {
            guard let result = convertTemperature(value, from: fromKey, to: toKey) else { return nil }
            converted = result
        } else {
            converted = value * from.factor / to.factor
        }
        guard converted.isFinite else { return nil }

        let display = "\(format(value)) \(from.symbol) = \(format(converted)) \(to.symbol)"
        return Result(display: display, detail: "换算 · 按 ⏎ 复制结果")
    }

    private static func convertTemperature(_ value: Double, from: String, to: String) -> Double? {
        // Normalise aliases to c / f / k.
        func canonical(_ key: String) -> String? {
            if ["c", "°c", "celsius", "centigrade"].contains(key) { return "c" }
            if ["f", "°f", "fahrenheit"].contains(key) { return "f" }
            if ["k", "kelvin"].contains(key) { return "k" }
            return nil
        }
        guard let source = canonical(from), let target = canonical(to) else { return nil }
        if source == target { return value }
        // To Celsius first.
        let celsius: Double
        switch source {
        case "c": celsius = value
        case "f": celsius = (value - 32) * 5 / 9
        default: celsius = value - 273.15
        }
        switch target {
        case "c": return celsius
        case "f": return celsius * 9 / 5 + 32
        default: return celsius + 273.15
        }
    }

    // MARK: - Formatting

    /// Trims trailing zeros, groups the integer part, and never renders "-0".
    static func format(_ value: Double) -> String {
        guard value.isFinite else { return "" }
        let normalized = abs(value) < 1e-12 ? 0 : value
        if normalized == normalized.rounded(), abs(normalized) < 1e15 {
            return grouped(Int64(normalized))
        }
        if abs(normalized) >= 1e15 || abs(normalized) < 1e-6 {
            return String(format: "%.6g", normalized)
        }
        var text = String(format: "%.6f", normalized)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        // Group the integer part only.
        let negative = text.hasPrefix("-")
        let body = negative ? String(text.dropFirst()) : text
        let parts = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let integer = Int64(parts[0]) ?? 0
        let groupedInteger = grouped(integer)
        let fraction = parts.count > 1 ? "." + String(parts[1]) : ""
        return (negative ? "-" : "") + groupedInteger + fraction
    }

    private static func grouped(_ value: Int64) -> String {
        let negative = value < 0
        var digits = String(value.magnitude)
        var result = ""
        while digits.count > 3 {
            let split = digits.index(digits.endIndex, offsetBy: -3)
            result = "," + digits[split...] + result
            digits = String(digits[..<split])
        }
        result = digits + result
        return negative ? "-" + result : result
    }
}
