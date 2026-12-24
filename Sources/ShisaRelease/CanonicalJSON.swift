import Foundation

/// A JSON value of the subset that release manifests use (install spec 12.2): strings, integers, `null`,
/// objects and arrays. For this subset the canonical form below is RFC 8785.
public enum JSONValue: Sendable, Equatable {
    case string(String)
    case integer(Int)
    case null
    case object([String: JSONValue])
    case array([JSONValue])

    public var string: String? {
        if case .string(let value) = self { value } else { nil }
    }

    public var integer: Int? {
        if case .integer(let value) = self { value } else { nil }
    }

    public var object: [String: JSONValue]? {
        if case .object(let value) = self { value } else { nil }
    }

    public var array: [JSONValue]? {
        if case .array(let value) = self { value } else { nil }
    }

    public var isNull: Bool { self == .null }
}

public enum CanonicalJSON {
    /// Parses JSON text. Booleans and numbers that are not integers are refused.
    public static func parse(_ data: Data) throws(ManifestError) -> JSONValue {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw ManifestError.notJSON
        }
        return try value(object)
    }

    public static func encode(_ value: JSONValue) -> Data { Data(text(value).utf8) }

    public static func text(_ value: JSONValue) -> String {
        switch value {
        case .null:
            return "null"
        case .string(let string):
            return quote(string)
        case .integer(let integer):
            return String(integer)
        case .array(let array):
            return "[" + array.map(text).joined(separator: ",") + "]"
        case .object(let object):
            let keys = object.keys.sorted { Array($0.utf16).lexicographicallyPrecedes(Array($1.utf16)) }
            return "{" + keys.map { quote($0) + ":" + text(object[$0]!) }.joined(separator: ",") + "}"
        }
    }

    static func quote(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case let control where control.value < 0x20: out += String(format: "\\u%04x", control.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    private static func value(_ any: Any) throws(ManifestError) -> JSONValue {
        switch any {
        case is NSNull:
            return .null
        case let string as String:
            return .string(string)
        case let number as NSNumber:
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { throw ManifestError.unsupportedValue("boolean") }
            guard !(number is NSDecimalNumber), !CFNumberIsFloatType(number) else {
                throw ManifestError.unsupportedValue("number \(number) is not an integer")
            }
            return .integer(number.intValue)
        case let object as [String: Any]:
            var members: [String: JSONValue] = [:]
            for (key, member) in object {
                members[key] = try value(member)
            }
            return .object(members)
        case let array as [Any]:
            return .array(try array.map(value))
        default:
            throw ManifestError.unsupportedValue(String(describing: type(of: any)))
        }
    }
}
