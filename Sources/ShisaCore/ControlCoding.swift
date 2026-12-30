import Foundation

public enum ControlCodingError: Error, Equatable, Sendable {
    case tooLarge(Int)
    case malformed
}

public enum ControlCoding {
    public static let maxMessageBytes = 4 << 20

    public static func encode(_ value: some Encodable) throws -> Data {
        var data = try ShisaJSON.encoder(pretty: false).encode(value)
        guard data.count <= maxMessageBytes else {
            let count = data.count
            data.zeroAndClear()
            throw ControlCodingError.tooLarge(count)
        }
        return data
    }

    public static func decode<T: Codable>(_ type: T.Type, from data: Data) throws -> T {
        guard data.count <= maxMessageBytes else { throw ControlCodingError.tooLarge(data.count) }
        let fields = try fieldCount(in: data)
        let value = try ShisaJSON.decoder().decode(type, from: data)
        var canonical = try ShisaJSON.encoder(pretty: false).encode(value)
        defer { canonical.zeroAndClear() }
        if canonical != data {
            guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let expected = try JSONSerialization.jsonObject(with: canonical) as? NSDictionary,
                  fields == fieldCount(in: object) else { throw ControlCodingError.malformed }
            switch value as? ControlRequest {
            case .approve(_, _, true): object.removeValue(forKey: "end_on_lock")
            case .lease: object["end_on_lock"] = object["end_on_lock"] ?? false
            case .purge: object["all_deleted"] = object["all_deleted"] ?? false
            default: break
            }
            guard expected.isEqual(to: object) else { throw ControlCodingError.malformed }
        }
        return value
    }

    private static func fieldCount(in value: Any) -> Int {
        if let fields = value as? [String: Any] {
            return fields.values.reduce(fields.count) { $0 + fieldCount(in: $1) }
        }
        if let array = value as? [Any] {
            return array.reduce(0) { $0 + fieldCount(in: $1) }
        }
        return 0
    }

    private static func fieldCount(in data: Data) throws -> Int {
        var fields = 0
        var depth = 0
        var quoted = false
        var escaped = false
        var comma = false
        var digit = false
        do {
            _ = try UTF8Span(validating: data.span)
        } catch {
            throw ControlCodingError.malformed
        }
        for byte in data {
            if quoted {
                if escaped { escaped = false }
                else if byte == UInt8(ascii: "\\") { escaped = true }
                else if byte == UInt8(ascii: "\"") { quoted = false }
                continue
            }
            if digit && byte == UInt8(ascii: "e") { throw ControlCodingError.malformed }
            digit = (48...57).contains(byte)
            switch byte {
            case 9, 10, 13, 32: continue
            case UInt8(ascii: "\""): quoted = true
            case UInt8(ascii: ":"): fields += 1
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                depth += 1
                guard depth <= 32 else { throw ControlCodingError.malformed }
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                depth -= 1
                guard !comma else { throw ControlCodingError.malformed }
            case 0, UInt8(ascii: "."), UInt8(ascii: "E"), UInt8(ascii: "n"), 128...255: throw ControlCodingError.malformed
            default: break
            }
            comma = byte == UInt8(ascii: ",")
        }
        return fields
    }
}
