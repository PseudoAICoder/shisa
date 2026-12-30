import Foundation

public enum GroupNameError: Error, Equatable, Sendable, CustomStringConvertible {
    case empty
    case nullCharacter

    public var description: String {
        switch self {
        case .empty: "a group name cannot be empty"
        case .nullCharacter: "a group name cannot have a null character"
        }
    }
}

public enum GroupName {
    public static func validate(_ name: String) throws {
        guard !name.isEmpty else { throw GroupNameError.empty }
        guard !name.utf8.contains(0) else { throw GroupNameError.nullCharacter }
    }

    public static func isValid(_ name: String) -> Bool {
        (try? validate(name)) != nil
    }

    /// The names sorted, each once.
    public static func normalized(_ names: some Sequence<String>) -> [String] {
        Set(names).sorted()
    }

    /// The label for a group in text. Quotes distinguish spaces and delimiters from the surrounding text.
    public static func display(_ name: String) -> String {
        guard name == "-" || name.first?.isWhitespace == true || name.last?.isWhitespace == true
                || name.unicodeScalars.contains(where: { ",*\"\\".unicodeScalars.contains($0) || needsEscape($0) })
        else { return name }
        var label = "\""
        for scalar in name.unicodeScalars {
            switch scalar {
            case "\\", "\"": label += "\\\(scalar)"
            case let scalar where needsEscape(scalar): label += "\\u{\(String(scalar.value, radix: 16))}"
            default: label.unicodeScalars.append(scalar)
            }
        }
        return label + "\""
    }

    static func needsEscape(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "\u{200C}", "\u{200D}": return false
        default:
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return true
            default: return false
            }
        }
    }
}
