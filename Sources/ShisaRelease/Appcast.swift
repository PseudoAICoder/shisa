import Foundation

/// A Sparkle appcast with pkg items (install spec 12.1). `sign_update` signs the written file afterwards.
public struct Appcast: Sendable {
    public struct Item: Sendable, Equatable {
        public let build: Int
        public let version: String
        public let url: URL
        public let length: UInt64
        public let edSignature: String
        public let published: Date
        public let minimumSystemVersion: String

        public init(
            build: Int, version: String, url: URL, length: UInt64, edSignature: String, published: Date,
            minimumSystemVersion: String = "27.0"
        ) {
            self.build = build
            self.version = version
            self.url = url
            self.length = length
            self.edSignature = edSignature
            self.published = published
            self.minimumSystemVersion = minimumSystemVersion
        }
    }

    public let title: String
    public let items: [Item]

    public init(title: String, items: [Item]) {
        self.title = title
        self.items = items
    }

    public var xml: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        var lines = [
            #"<?xml version="1.0" encoding="utf-8"?>"#,
            #"<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">"#,
            "<channel>",
            "<title>\(escape(title))</title>",
        ]
        for item in items.sorted(by: { $0.build > $1.build }) {
            lines += [
                "<item>",
                "<title>\(escape(title)) \(escape(item.version))</title>",
                "<pubDate>\(formatter.string(from: item.published))</pubDate>",
                "<sparkle:version>\(item.build)</sparkle:version>",
                "<sparkle:shortVersionString>\(escape(item.version))</sparkle:shortVersionString>",
                "<sparkle:minimumSystemVersion>\(escape(item.minimumSystemVersion))</sparkle:minimumSystemVersion>",
                #"<enclosure url="\#(escape(item.url.absoluteString))" length="\#(item.length)" type="application/octet-stream" sparkle:installationType="package" sparkle:edSignature="\#(escape(item.edSignature))"/>"#,
                "</item>",
            ]
        }
        lines += ["</channel>", "</rss>"]
        return lines.joined(separator: "\n") + "\n"
    }

    private func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
