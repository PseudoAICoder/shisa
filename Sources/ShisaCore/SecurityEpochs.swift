import Foundation

/// The security epochs of a build (install spec 7.4): `current` names the keychain group the daemon uses, and
/// `previous`, set only in a release that changes the epoch, names the group it moves the vault from.
public struct SecurityEpochs: Equatable, Sendable, CustomStringConvertible {
    public static let currentKey = "ShisaSecurityEpoch"
    public static let previousKey = "ShisaPreviousSecurityEpoch"

    public let current: Int
    public let previous: Int?

    public init(current: Int, previous: Int? = nil) {
        self.current = current
        self.previous = previous
    }

    public var description: String {
        previous.map { "\(current) (changes from \($0))" } ?? "\(current)"
    }

    public enum Parsed: Equatable, Sendable {
        case valid(SecurityEpochs)
        case missing
        case invalid(String)
    }

    /// Reads both keys from an `Info.plist` dictionary. `previous` must be empty or exactly `current - 1`.
    public static func parse(info: [String: Any]?) -> Parsed {
        guard let info, let rawCurrent = info[currentKey] else { return .missing }
        guard let current = integer(rawCurrent), current >= 1 else {
            return .invalid("\(currentKey) is not a positive number")
        }
        let rawPrevious = info[previousKey]
        guard let rawPrevious, (rawPrevious as? String)?.isEmpty != true else {
            return .valid(SecurityEpochs(current: current))
        }
        guard let previous = integer(rawPrevious) else { return .invalid("\(previousKey) is not a number") }
        guard previous == current - 1 else {
            return .invalid("\(previousKey) is \(previous); a build may only carry the epoch just before \(current)")
        }
        return .valid(SecurityEpochs(current: current, previous: previous))
    }

    static func integer(_ value: Any) -> Int? {
        switch value {
        case let number as Int: number
        case let text as String: Int(text.trimmingCharacters(in: .whitespaces))
        default: nil
        }
    }

    /// The epochs of the running program: from its bundle's `Info.plist`, or the built-in epoch outside a bundle (a
    /// SwiftPM build or a test). An invalid `Info.plist` gives the built-in epoch; the startup checks report it.
    public static let running: SecurityEpochs = {
        if case .valid(let epochs) = parse(info: Bundle.main.infoDictionary) { return epochs }
        return SecurityEpochs(current: BuildIdentity.builtSecurityEpoch)
    }()

    /// The parse result for the running program's bundle, for the startup checks.
    public static var runningParsed: Parsed { parse(info: Bundle.main.infoDictionary) }

    /// The epochs of the bundle at `bundle` (an `.app` folder).
    public static func of(bundle: String) -> Parsed {
        parse(info: NSDictionary(contentsOfFile: bundle + "/Contents/Info.plist") as? [String: Any])
    }

    /// The copy of the store that an epoch change keeps (7.4, step 5).
    public static func storeCopyName(fromEpoch epoch: Int) -> String {
        "\(VaultDatabase.fileName).e\(epoch)"
    }
}
