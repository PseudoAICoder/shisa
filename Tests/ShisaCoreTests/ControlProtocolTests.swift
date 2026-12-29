import Foundation
import Testing
@testable import ShisaCore

@Suite struct ControlProtocolTests {
    static let entry = FileEntry(
        file: VaultFile(id: "9f2c41d07ab3e655", name: "credentials", size: 116, mode: 0o600, groups: ["aws"],
                        added: Date(timeIntervalSince1970: 1_796_466_660)),
        links: [VaultLink(id: "0123456789abcdef", fileID: "9f2c41d07ab3e655", path: "~/.aws/credentials", device: 16777234,
                          inode: 99, added: Date(timeIntervalSince1970: 1_796_466_660), seen: Date(timeIntervalSince1970: 1_796_466_700))]
    )
    static let deletedEntry = FileEntry(
        file: VaultFile(id: "1111111111111111", name: "token", size: 3, mode: 0o400, added: Date(timeIntervalSince1970: 1),
                        state: .deleted, deletedAt: Date(timeIntervalSince1970: 2)),
        links: []
    )
    static let until = Date(timeIntervalSince1970: 1_796_470_000)
    static let folder = VaultFolder(id: "aaaaaaaaaaaaaaaa", path: "~/.aws", groups: ["aws"], added: Date(timeIntervalSince1970: 1_796_466_000))
    static let version = VaultVersion(id: "cccccccccccccccc", fileID: "9f2c41d07ab3e655", size: 42, stored: Date(timeIntervalSince1970: 1_796_000_000),
                                      replaced: Date(timeIntervalSince1970: 1_796_466_000), cause: .reimport)
    static let grant = GrantInfo(fileID: "9f2c41d07ab3e655", source: .run, until: until, leaseID: UUID(), endOnLock: true)

    static let requests: [ControlRequest] = [
        .status, .list,
        .protect(path: "~/.aws/credentials", groups: ["aws"], content: fakeContent(116)),
        .protect(path: "~/x", groups: [], content: Data()),
        .update(path: "~/.aws/credentials", content: fakeContent(10)),
        .protectFolder(path: "~/.aws", groups: ["aws", "deploy"]),
        .protectFolder(path: "~/.kube", groups: []),
        .unprotect(selection: FileSelection(folders: ["~/.aws"])),
        .approve(selection: FileSelection(paths: ["~/a"], folders: ["~/.aws", "~/.kube"]), seconds: 60),
        .delete(.id("9f2c41d07ab3e655")),
        .delete(.path("~/x")),
        .undelete(.id("9f2c41d07ab3e655")),
        .undelete(.path("~/.aws/credentials")),
        .purgeVersions(fileIDs: ["9f2c41d07ab3e655"]),
        .purgeVersions(fileIDs: []),
        .purge(fileIDs: ["9f2c41d07ab3e655"], allDeleted: false),
        .purge(fileIDs: [], allDeleted: true),
        .unprotect(selection: FileSelection(paths: ["~/.aws/credentials"])),
        .unprotect(selection: FileSelection(all: true)),
        .approve(selection: FileSelection(paths: ["~/a"], groups: ["aws"]), seconds: 600),
        .approve(selection: FileSelection(all: true), seconds: nil),
        .approve(selection: FileSelection(paths: ["~/a"]), seconds: 60, endOnLock: false),
        .lease(selection: FileSelection(groups: ["aws"]), seconds: 3600, endOnLock: true, command: ["terraform", "apply", "a\nb"]),
        .lock, .reload,
        .initialize(replaceKeys: false), .initialize(replaceKeys: true),
        .backup(.enable(destination: "/tmp/backups", verification: nil)), .backup(.status), .groupList,
        .groupAdd(group: "aws", paths: ["~/.aws/config", "~/.aws/credentials"]),
        .groupRemove(group: "aws", paths: ["~/.aws/config"]),
        .groupDelete(group: "aws"), .groupSet(group: "aws", unlockTogether: true),
        .groupSet(group: "aws", unlockTogether: false),
        .subscribe(after: nil), .subscribe(after: 7),
        .shown(id: 7, visible: true), .shown(id: 7, visible: false),
    ]

    static let responses: [ControlResponse] = [
        .status(StatusReport(mounted: true, gateMode: .hold, grants: [grant],
                             problems: [LinkProblem(linkID: "0123456789abcdef", fileID: "9f2c41d07ab3e655", path: "~/.aws/credentials", kind: .replaced),
                                        LinkProblem(linkID: "0123456789abcdee", fileID: "9f2c41d07ab3e656", path: "/Volumes/X/key", kind: .volumeMissing),
                                        LinkProblem(linkID: "0123456789abcded", fileID: "9f2c41d07ab3e657", path: "~/gone/key", kind: .folderMissing)])),
        .status(StatusReport(mounted: false, gateMode: .hold, grants: [], problems: [], missingFolders: ["~/.aws", "~/gone"],
                             groups: [GroupInfo(name: "aws", unlockTogether: true, files: 2)])),
        .list([ListItem(entry: entry, readableUntil: until, versions: [version]), ListItem(entry: deletedEntry, readableUntil: nil)],
              folders: [folder], groups: [GroupInfo(name: "aws", unlockTogether: true, files: 1), GroupInfo(name: "gcp", unlockTogether: false, files: 0)]),
        .list([], folders: [], groups: []),
        .folder(FolderReport(folder: folder, protected: [entry],
                             skipped: [FolderSkip(path: "~/.aws/big", reason: .tooLarge, detail: "~/.aws/big is larger than 2 MB"),
                                       FolderSkip(path: "~/.aws/locked", reason: .unreadable, detail: "x"),
                                       FolderSkip(path: "~/.aws/odd", reason: .failed, detail: "y")])),
        .group(GroupReport(group: GroupInfo(name: "aws", unlockTogether: true, files: 3), changed: ["~/.aws/config"])),
        .groups([GroupInfo(name: "aws", unlockTogether: false, files: 0)]),
        .backup(BackupReport()), .entry(entry),
        .unprotected([entry, entry]),
        .purged([deletedEntry]),
        .purgedVersions([version]),
        .granted([grant]),
        .leaseEnded(reason: .leaseEnded),
        .initialized(recoveryKey: "synthetic-recovery-text"),
        .status(StatusReport(mounted: true, fileSystemOff: true, gateMode: .hold, grants: [], problems: [])),
        .status(StatusReport(closed: .none)),
        .status(StatusReport(closed: .closed(RuntimeCheck(id: .securityEpoch, outcome: .doNotMount, detail: "too old", fix: "Update")))),
        .status(StatusReport(mounted: true, gateMode: .hold, grants: [], problems: [], holdReasons: ["a reason"])),
        .subscribed,
        .event(Event(id: 13, time: Date(timeIntervalSince1970: 1_796_466_660), .grantStarted(["~/a", "~/b"], until: until, source: .approve))),
        .event(Event(id: 14, time: Date(timeIntervalSince1970: 1_796_466_660), .epochChange("x", from: 1, to: 2))),
        .ok,
        .error(code: .denied, message: "denied by user"),
        .error(code: .failure, message: "Vault integrity check failed.", check: CheckReference(.integrity)),
    ]

    @Test(arguments: requests)
    func requestRoundTrip(_ request: ControlRequest) throws {
        let data = try ControlCoding.encode(request)
        #expect(try ControlCoding.decode(ControlRequest.self, from: data) == request)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["v"] == nil)
    }

    @Test(arguments: responses)
    func responseRoundTrip(_ response: ControlResponse) throws {
        let data = try ControlCoding.encode(response)
        #expect(try ControlCoding.decode(ControlResponse.self, from: data) == response)
    }

    @Test func folderRequestsUseTheirWireNames() throws {
        let data = try ControlCoding.encode(ControlRequest.protectFolder(path: "~/.aws", groups: []))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["op"] as? String == "protect_folder")
        #expect(object["groups"] as? [String] == [])
        let set = try #require(JSONSerialization.jsonObject(
            with: ControlCoding.encode(ControlRequest.groupSet(group: "aws", unlockTogether: true))) as? [String: Any])
        #expect(set["op"] as? String == "group_set" && set["group"] as? String == "aws" && set["unlock_together"] as? Bool == true)
        let add = try #require(JSONSerialization.jsonObject(
            with: ControlCoding.encode(ControlRequest.groupAdd(group: "aws", paths: ["~/a"]))) as? [String: Any])
        #expect(add["op"] as? String == "group_add" && add["paths"] as? [String] == ["~/a"])
        let selection = try #require(JSONSerialization.jsonObject(
            with: ControlCoding.encode(ControlRequest.unprotect(selection: FileSelection(folders: ["~/.aws"])))) as? [String: Any])
        #expect((selection["selection"] as? [String: Any])?["folders"] as? [String] == ["~/.aws"])
        let skip = try #require(JSONSerialization.jsonObject(with: ShisaJSON.encoder().encode(
            FolderSkip(path: "~/a", reason: .tooLarge, detail: ""))) as? [String: Any])
        #expect(skip["reason"] as? String == "too_large")
    }

    @Test func initUsesItsWireNames() throws {
        let object = try #require(JSONSerialization.jsonObject(with: ControlCoding.encode(ControlRequest.initialize(replaceKeys: true))) as? [String: Any])
        #expect(object["op"] as? String == "init")
        #expect(object["replace_keys"] as? Bool == true)
        #expect(throws: (any Error).self) {
            try ControlCoding.decode(ControlRequest.self, from: Data(#"{"op":"init"}"#.utf8))
        }
    }

    @Test func helloNegotiatesOneVersion() throws {
        for version in [5, 6, 7] {
            let hello = try ControlCoding.decode(ControlHello.self, from: Data(#"{"op":"hello","v":\#(version)}"#.utf8))
            let reply = hello.reply(supported: 6...6)
            #expect(reply.accepts(hello) == (version == 6))
            #expect(reply.min == 6 && reply.max == 6)
            #expect(reply.code == (version == 6 ? nil : .unsupportedVersion))
            let data = try ControlCoding.encode(reply)
            #expect(try ControlCoding.decode(ControlHelloReply.self, from: data) == reply)
        }
        for json in [#"{"op":"hello","v":true}"#, #"{"op":"hello","v":0}"#, #"{"op":"hello","v":6.0}"#,
                     #"{"op":"hello","v":6,"role":"cli"}"#, #"{"op":"hello","v":6,"v":6}"#, #"{"op":"hello"}"#] {
            #expect(throws: (any Error).self) { try ControlCoding.decode(ControlHello.self, from: Data(json.utf8)) }
        }
        for json in [#"{"kind":"hello","min":0,"max":6}"#, #"{"kind":"hello","min":7,"max":6}"#,
                     #"{"kind":"error","code":"unsupported_version","message":"Unsupported."}"#] {
            #expect(throws: (any Error).self) { try ControlCoding.decode(ControlHelloReply.self, from: Data(json.utf8)) }
        }
    }

    @Test func rejectsInvalidRequests() {
        for json in [#"{"v":6,"op":"status"}"#, #"{"op":"explode"}"#, #"{"op":"status",}"#,
                     #"{"op":"list","o\u0070":"status"}"#, #"{"op":"subscribe","after":null}"#,
                     #"{"op":"subscribe","after":1e0}"#, #"{"op":"subscribe","after":1.0}"#,
                     #"{"op":"subscribe","after":-1}"#, #"{"op":"subscribe","after":9007199254740992}"#,
                     #"{"op":"shown","id":0,"visible":true}"#, #"{"op":"shown","id":1}"#,
                     #"{"op":"shown","id":1,"visible":1}"#, #"{"op":"delete","target":{"id":"a","path":"b"}}"#,
                     #"{"op":"delete","target":{"id":"a","id":"a"}}"#, #"{"op":"delete","target":{"id":"a","unknown":1}}"#,
                     #"{"op":"update","path":"x","content":"YQ"}"#, #"{"op":"update","path":"x","content":"YR=="}"#] {
            #expect(ControlAdmission.evaluate(Data(json.utf8), role: .app) == .invalid, "\(json)")
        }
    }

    @Test func acceptsFieldOrderWhitespaceAndOptionalBooleans() {
        let data = Data(#"{ "file_ids" : ["x"], "op" : "purge" }"#.utf8)
        #expect(ControlAdmission.evaluate(data, role: .app) == .allowed(.purge(fileIDs: ["x"], allDeleted: false)))
        let lease = Data(#"{"op":"lease","selection":{"paths":[],"folders":[],"groups":[],"all":true},"command":["a:\"b"]}"#.utf8)
        let request = ControlRequest.lease(selection: FileSelection(all: true), seconds: nil, endOnLock: false, command: ["a:\"b"])
        #expect(ControlAdmission.evaluate(lease, role: .cli) == .allowed(request))
        #expect(ControlAdmission.evaluate(lease, role: .app) == .denied(.lease))
    }

    @Test func approvalDefaultsToEndingOnLockOnTheWire() throws {
        let selection = FileSelection(all: true)
        let request = ControlRequest.approve(selection: selection, seconds: nil)
        for policy in ["", #","end_on_lock":true"#] {
            let data = Data(#"{"op":"approve","selection":{"paths":[],"folders":[],"groups":[],"all":true}\#(policy)}"#.utf8)
            #expect(ControlAdmission.evaluate(data, role: .cli) == .allowed(request))
        }
        let encoded = try ControlCoding.encode(request)
        let fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(fields["end_on_lock"] == nil)
    }

    @Test func rejectsInvalidResponses() {
        for json in [#"{"kind":"subscribed","latest":1}"#, #"{"kind":"ok","v":6}"#,
                     #"{"kind":"error","code":"usage","message":"bad","min":6}"#,
                     #"{"kind":"error","code":"failure","message":"bad","check":{"group":"vault","id":"x","fix":"x"}}"#,
                     #"{"kind":"status","status":{"vault":{"state":"locked"},"checks":[],"hold_reasons":[],"mounted":false}}"#] {
            #expect(throws: (any Error).self) { try ControlCoding.decode(ControlResponse.self, from: Data(json.utf8)) }
        }
    }

    @Test func rejectsOversizedMessages() throws {
        let oversized = Data(repeating: 0x20, count: ControlCoding.maxMessageBytes + 1)
        #expect(throws: ControlCodingError.tooLarge(oversized.count)) { try ControlCoding.decode(ControlRequest.self, from: oversized) }
        #expect(throws: ControlCodingError.self) {
            try ControlCoding.encode(ControlRequest.protect(path: "~/x", groups: [], content: Data(count: ControlCoding.maxMessageBytes)))
        }
    }

    @Test func aDeeplyNestedMessageIsRefusedWithoutACrash() {
        let nested = Data((String(repeating: "[", count: 200_000) + String(repeating: "]", count: 200_000)).utf8)
        #expect(throws: (any Error).self) { try ControlCoding.decode(ControlRequest.self, from: nested) }
    }

    @Test func approvalTypesRoundTrip() async throws {
        let request = ApprovalRequest(files: [FileRef(id: "9f2c41d07ab3e655", path: "~/.aws/credentials")],
                                      companions: Companions(files: [FileRef(id: "9f2c41d07ab3e656", path: "~/.aws/config", groups: ["aws"])],
                                                             groups: ["aws"]),
                                      reason: .run(commandLine: ["aws", "s3", "ls"]), requestedSeconds: 600, created: Self.until)
        let data = try ShisaJSON.encoder().encode(request)
        #expect(try ShisaJSON.decoder().decode(ApprovalRequest.self, from: data) == request)
        let groupChanges: [Reason] = [.addToGroup(group: "aws"), .removeFromGroup(group: "aws"), .markGroup(group: "aws"),
                                      .unmarkGroup(group: "aws"), .protectFile(path: "~/key", groups: ["aws", "gcp"]),
                                      .watch(folder: "~/deploy", groups: ["aws"], plainFiles: 2),
                                      .watch(folder: "~/deploy", groups: ["aws"], plainFiles: 1, plainPaths: ["~/deploy/a"]), .replaceEmptyVault,
                                      .undelete(groups: ["aws"]),
                                      .protectNewFiles(folder: "~/deploy", paths: ["~/deploy/a"], groups: [])]
        for reason in groupChanges {
            let changed = ApprovalRequest(files: [], reason: reason, requestedSeconds: 0, created: Self.until)
            #expect(try ShisaJSON.decoder().decode(ApprovalRequest.self, from: ShisaJSON.encoder().encode(changed)) == changed)
        }
        let unprotect = ApprovalRequest(files: request.files, reason: .unprotect, requestedSeconds: 1, created: Self.until,
                                       foldersToUnwatch: ["~/.aws"])
        #expect(try ShisaJSON.decoder().decode(ApprovalRequest.self, from: ShisaJSON.encoder().encode(unprotect)) == unprotect)

        struct Stub: Approver {
            func approve(_ request: ApprovalRequest) async -> ApprovalResult {
                request.reason == .open ? .approved : .denied
            }
        }
        let stub: any Approver = Stub()
        #expect(await stub.approve(ApprovalRequest(files: [], reason: .open, requestedSeconds: 60, created: Self.until)) == .approved)
        #expect(await stub.approve(request) == .denied)
    }
}

extension ControlRequest: CustomTestStringConvertible {
    public var testDescription: String { operation.rawValue }
}

extension ControlResponse: CustomTestStringConvertible {
    public var testDescription: String {
        switch self {
        case .backup: "backup"
        case .status: "status"
        case .list: "list"
        case .folder: "folder"
        case .group: "group"
        case .groups: "groups"
        case .entry: "entry"
        case .unprotected: "unprotected"
        case .purged: "purged"
        case .purgedVersions: "purgedVersions"
        case .granted: "granted"
        case .leaseEnded: "leaseEnded"
        case .initialized: "initialized"
        case .subscribed: "subscribed"
        case .event: "event"
        case .ok: "ok"
        case .error: "error"
        }
    }
}
