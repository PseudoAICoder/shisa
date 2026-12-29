import Foundation

/// Shell text for the commands that `shisa doctor`, `shisa status` and `shisa uninstall` print for a person or an
/// agent to run. A path that Shisa found on disk or in a listing goes into a command only through `quoted`, and only
/// when `isPlainPath` accepts it.
public enum ShellText {
    /// `text` as one POSIX shell word: in single quotes, with each `'` written as `'\''`.
    public static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// `text` as one shell word: as it is when it has only letters, digits and `_ . / : = @ % + -`, else `quoted`.
    public static func word(_ text: String) -> String {
        let plain = !text.isEmpty && text.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "_./:=@%+-".unicodeScalars.contains(scalar))
        }
        return plain ? text : quoted(text)
    }

    /// A group name as one shell word. Octal byte escapes keep control characters off the command line.
    public static func groupWord(_ name: String) -> String? {
        guard GroupName.isValid(name) else { return nil }
        guard name.unicodeScalars.contains(where: GroupName.needsEscape) else { return word(name) }
        var word = "$'"
        for scalar in name.unicodeScalars {
            switch scalar {
            case "\\", "'": word += "\\\(scalar)"
            case let scalar where GroupName.needsEscape(scalar):
                word += String(scalar).utf8.map { String(format: "\\%03o", $0) }.joined()
            default: word.unicodeScalars.append(scalar)
            }
        }
        return word + "'"
    }

    /// `executable` and its `arguments`, each as one shell word, as one command line.
    public static func command(_ executable: String, _ arguments: [String]) -> String {
        ([executable] + arguments.map(word)).joined(separator: " ")
    }

    /// `path` (absolute, or under `~/`) as one shell word for a command in a fix text, or nil when `isPlainPath` refuses
    /// it. A leading `~/` stays outside the quotes, so that the shell still expands it.
    public static func pathWord(_ path: String) -> String? {
        guard path.hasPrefix("~/") else { return isPlainPath(path) ? word(path) : nil }
        let rest = String(path.dropFirst(2))
        return isPlainPath("/" + rest) ? "~/" + word(rest) : nil
    }

    /// True when `path` is absolute, has no control or format characters, no backtick (fix texts mark commands with
    /// backticks), and no empty, `.` or `..` component.
    public static func isPlainPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.count > 1, !path.contains("`") else { return false }
        guard !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
        return !path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    /// `text` with each control or format character and each backtick written as `\u{…}`, so that a detail line shows
    /// a hostile path without acting on the terminal or looking like a command.
    public static func printable(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) || scalar == "`" {
                result += "\\u{" + String(scalar.value, radix: 16) + "}"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
