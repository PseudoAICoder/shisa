import CryptoKit
import Foundation

/// The row MAC of spec 4.4a: HMAC-SHA-256 under the integrity key over `RowMAC.domain`, the table name and the row's
/// columns in table order, each written as `RowMAC.Tag` followed by its payload.
enum RowMAC {
    static let domain = Data("shisa/v3/row".utf8)

    enum Tag: UInt8 {
        case null = 0
        case integer = 1
        case text = 2
        case blob = 3
    }

    static func compute(table: String, columns: [SQLiteValue], key: SymmetricKey) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message(table: table, columns: columns), using: key))
    }

    static func verify(_ mac: Data, table: String, columns: [SQLiteValue], key: SymmetricKey) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: message(table: table, columns: columns), using: key)
    }

    static func message(table: String, columns: [SQLiteValue]) -> Data {
        var data = encode(.blob(domain))
        data.append(encode(.text(table)))
        data.append(bigEndian(UInt64(columns.count)))
        for column in columns { data.append(encode(column)) }
        return data
    }

    static func encode(_ value: SQLiteValue) -> Data {
        switch value {
        case .null:
            return Data([Tag.null.rawValue])
        case .integer(let number):
            return Data([Tag.integer.rawValue]) + bigEndian(UInt64(bitPattern: number))
        case .text(let text):
            let bytes = Data(text.utf8)
            return Data([Tag.text.rawValue]) + bigEndian(UInt64(bytes.count)) + bytes
        case .blob(let bytes):
            return Data([Tag.blob.rawValue]) + bigEndian(UInt64(bytes.count)) + bytes
        }
    }

    private static func bigEndian(_ value: UInt64) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
