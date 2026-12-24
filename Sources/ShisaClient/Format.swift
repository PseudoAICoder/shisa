import Foundation

public enum Format {
    public static func bytes(_ count: Int) -> String {
        count == 1 ? "1 byte" : "\(count) bytes"
    }

    public static func clock(_ date: Date) -> String {
        date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second().locale(Locale(identifier: "en_GB")))
    }

    public static func until(_ date: Date, now: Date = Date()) -> String {
        let remaining = max(0, Int(date.timeIntervalSince(now).rounded()))
        let text: String
        switch remaining {
        case ..<120: text = "\(remaining) s"
        case ..<7200: text = "\(remaining / 60) min"
        default: text = "\(remaining / 3600) h \(remaining % 3600 / 60) min"
        }
        return "\(clock(date)) (\(text) left)"
    }

    public static func day(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day())
    }

    public static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
    }
}

public enum Limits {
    public static let anonymousReaders = "Shisa cannot tell programs apart: while a file is approved, any program of this user can read it."
    public static let grantEnd = "When an approval ends, new opens are refused and reads on descriptors that are still open fail."
}
