import Foundation

public enum GroupNameError: Error, Equatable, Sendable, CustomStringConvertible {
    case empty
    case tooLong(String)
    case controlCharacter(String)
    case comma(String)

    public var description: String {
        switch self {
        case .empty: "a group name cannot be empty"
        case .tooLong: "a group name can have at most \(GroupName.maxLength) characters"
        case .controlCharacter: "a group name cannot have control characters"
        case .comma(let name): "a group name cannot have a comma: \(name)"
        }
    }
}

/// The rules for a group name that a person gives: not empty, at most `maxLength` characters, no control or format
/// characters (Unicode Cc and Cf), and no `,` (lists of groups are joined with commas).
public enum GroupName {
    public static let maxLength = 64

    public static func validate(_ name: String) throws {
        guard !name.isEmpty else { throw GroupNameError.empty }
        guard name.count <= maxLength else { throw GroupNameError.tooLong(name) }
        guard !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw GroupNameError.controlCharacter(name)
        }
        guard !name.contains(",") else { throw GroupNameError.comma(name) }
    }

    public static func isValid(_ name: String) -> Bool {
        (try? validate(name)) != nil
    }

    /// The names sorted, each once.
    public static func normalized(_ names: some Sequence<String>) -> [String] {
        Set(names).sorted()
    }
}
