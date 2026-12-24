import Foundation

/// Reads durations such as `90s`, `10m`, `8h` and `1h30m`.
public enum DurationParser {
    public static func seconds(_ text: String) throws -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !trimmed.isEmpty else { throw ClientError.usage("empty duration") }
        if let plain = Int(trimmed) {
            guard plain > 0 else { throw ClientError.usage("the duration must be positive: \(text)") }
            return plain
        }
        var total = 0
        var number = ""
        var sawUnit = false
        for character in trimmed {
            if character.isASCII, character.isNumber {
                number.append(character)
                continue
            }
            let factor: Int
            switch character {
            case "s": factor = 1
            case "m": factor = 60
            case "h": factor = 3600
            case "d": factor = 86_400
            default: throw ClientError.usage("cannot read duration \(text); use forms like 90s, 10m, 8h or 1h30m")
            }
            guard let value = Int(number) else { throw ClientError.usage("cannot read duration \(text); use forms like 90s, 10m, 8h or 1h30m") }
            let (product, overflow) = value.multipliedReportingOverflow(by: factor)
            let (sum, sumOverflow) = total.addingReportingOverflow(product)
            guard !overflow, !sumOverflow else { throw ClientError.usage("duration too long: \(text)") }
            total = sum
            number = ""
            sawUnit = true
        }
        guard number.isEmpty, sawUnit, total > 0 else {
            throw ClientError.usage("cannot read duration \(text); use forms like 90s, 10m, 8h or 1h30m")
        }
        return total
    }
}
