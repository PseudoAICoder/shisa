import Foundation
import ShisaCore
import Testing
@testable import ShisaDaemonKit

@Suite struct SystemNotificationTests {
    private final class Script {
        let folder: URL
        let file: URL

        init(_ body: String) throws {
            folder = FileManager.default.temporaryDirectory.appending(path: "shisa-notice-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            file = folder.appending(path: "osascript")
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path(percentEncoded: false))
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func notification() -> SystemNotification {
            SystemNotification(message: "m", subtitle: "s", executable: file.path(percentEncoded: false))
        }
    }

    @Test func theLastNotificationIsCompleteBeforeTheDaemonExits() throws {
        let script = try Script("sleep 0.5; touch \"$0.done\"")
        #expect(script.notification().showAndWait())
        #expect(FileManager.default.fileExists(atPath: script.file.path(percentEncoded: false) + ".done"))
    }

    @Test func aCommandThatStartsButFailsDoesNotSubmitTheNotification() async throws {
        let script = try Script("exit 1")
        #expect(await !script.notification().submit())
    }

    @Test func aNotificationThatHangsDoesNotHoldTheDaemon() throws {
        let script = try Script("exec sleep 30")
        let start = Date()
        #expect(!script.notification().showAndWait(limit: 0.3))
        #expect(Date().timeIntervalSince(start) < 10)
    }

    @Test func aTextThatStartsWithADashIsAText() {
        let arguments = SystemNotification(message: "-i", subtitle: "--x").arguments
        let display = SystemNotification.script[1]
        let echo = arguments.map { $0 == display ? "return (item 1 of argv) & \"|\" & (item 2 of argv)" : $0 }
        let result = LimitedCommand(executable: "/usr/bin/osascript", arguments: echo).run()
        #expect(result.status == 0 && result.output == "-i|--x\n")
    }
}
