import Foundation
import ShisaCore
import Synchronization
@testable import ShisaClient

/// A daemon that answers from a script and records each request.
final class FakeDaemon: ControlClient {
    let requests = Mutex<[ControlRequest]>([])
    let closes = Mutex(0)
    let catalogReply: Catalog
    let reply: @Sendable (ControlRequest) -> ControlResponse
    private let queue = Mutex<[ControlResponse]>([])

    init(catalog: Catalog = Catalog(), reply: @escaping @Sendable (ControlRequest) -> ControlResponse = { _ in .ok }) {
        catalogReply = catalog
        self.reply = reply
    }

    func send(_ request: ControlRequest) {
        requests.withLock { $0.append(request) }
        let response: ControlResponse = request == .list
            ? .list(catalogReply.items, folders: catalogReply.folders, groups: catalogReply.groups) : reply(request)
        queue.withLock { $0.append(response) }
    }

    func receive(timeout: TimeInterval?) throws -> ControlResponse {
        let response = queue.withLock { $0.removeFirst() }
        if case .error(let code, let message, let check) = response { throw ClientError(code: code, message: message, check: check) }
        return response
    }

    func subscribe(after: Int?) throws -> any EventStream {
        send(.subscribe(after: after))
        _ = try receive()
        return FakeEventStream()
    }

    func close() {
        closes.withLock { $0 += 1 }
    }

    var sent: [ControlRequest] { requests.withLock { $0 } }
    var changes: [ControlRequest] { sent.filter { $0 != .list } }
}

struct FakeEventStream: EventStream {
    func next() -> Event? { nil }
    func shown(_ id: Int, visible: Bool) {}
    func close() {}
}

final class ClientFixture {
    let home: URL
    var paths: VaultPaths { VaultPaths(home: home) }

    init() throws {
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "shisa-client-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: home)
    }

    func client(_ daemon: FakeDaemon) -> VaultClient {
        VaultClient(paths: paths, connect: { daemon })
    }

    func file(_ name: String, _ text: String = "secret") throws -> URL {
        let url = home.appending(path: name)
        try Data(text.utf8).write(to: url)
        return url
    }
}

enum Sample {
    static let date = Date(timeIntervalSince1970: 1_800_000_000)

    static func entry(_ path: String, id: String = "3f9a0c1d2e4b5a67", state: FileState = .active) -> FileEntry {
        let file = VaultFile(id: id, name: "key", size: 6, mode: 0o600, added: date, state: state, deletedAt: state == .deleted ? date : nil)
        return FileEntry(file: file, links: [VaultLink(id: "aa11bb22cc33dd44", fileID: id, path: path, added: date)])
    }

    static func item(_ path: String, id: String = "3f9a0c1d2e4b5a67", state: FileState = .active, versions: Int = 0) -> ListItem {
        ListItem(entry: entry(path, id: id, state: state), readableUntil: nil, versions: (0..<versions).map {
            VaultVersion(id: "v\($0)", fileID: id, size: 1, stored: date, replaced: date, cause: .update)
        })
    }
}
