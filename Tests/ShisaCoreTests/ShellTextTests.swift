import Foundation
import Testing
@testable import ShisaCore

@Suite struct ShellTextTests {
    static func shellEcho(_ word: String) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", "printf '%s' " + word]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    @Test func quotingKeepsEveryHostileCharacterInsideOneWord() throws {
        let hostile = ["it's", "$(touch x)", "`id`", "a\"b", "a\nb", "; rm -rf /", "'", "", "$HOME", "a\\b", "*", "~"]
        for text in hostile {
            #expect(try Self.shellEcho(ShellText.quoted(text)) == text, "\(text.debugDescription)")
            #expect(try Self.shellEcho(ShellText.word(text)) == text, "\(text.debugDescription)")
        }
        #expect(ShellText.quoted("it's") == #"'it'\''s'"#)
        #expect(ShellText.command("pluginkit", ["-r", "/a b"]) == "pluginkit -r '/a b'")
        #expect(ShellText.command("rm", ["/usr/local/libexec/shisad"]) == "rm /usr/local/libexec/shisad")
    }

    @Test func groupWordsKeepEveryCharacterWithoutPuttingControlsInTheCommand() throws {
        let name = "- 中文, '\u{202E}🧑‍💻\n"
        let word = try #require(ShellText.groupWord(name))
        #expect(!word.contains("\n"))
        #expect(!word.contains("\u{202E}"))
        #expect(try Self.shellEcho(word) == name)
        #expect(ShellText.groupWord("a\u{0}b") == nil)
    }

    @Test func onlyPlainAbsolutePathsAreAccepted() {
        #expect(ShellText.isPlainPath("/Users/me/b/Shisa.app"))
        #expect(ShellText.isPlainPath("/Users/me/it's $(x)/Shisa.app"))
        for bad in ["", "/", "relative", "/a\nb", "/a\tb", "/a\u{7}b", "/a\u{202E}b", "/a/../b", "/a/./b", "/a//b", "/a/", "/a/`id`"] {
            #expect(!ShellText.isPlainPath(bad), "\(bad.debugDescription)")
        }
        #expect(ShellText.printable("/a\nb\u{1b}[2J") == "/a\\u{a}b\\u{1b}[2J")
    }

    @Test func onlySafeLibfuseNamesAreFoundAndOnlyARootOnlyFolderGetsSudo() {
        #expect(Phase1Leftovers.isLibraryName("libfuse3.4.dylib"))
        #expect(Phase1Leftovers.isLibraryName("libfuse_2-x.dylib"))
        for bad in ["libz.dylib", "libfuse3 x.dylib", "libfuse$(id)", "libfuse`id`", "libfuse;rm", "libfuse\n.dylib", "libfuse'", "libfuseé"] {
            #expect(!Phase1Leftovers.isLibraryName(bad), "\(bad.debugDescription)")
        }
        let found = Phase1Leftovers.find(fileExists: { _ in false }, libraryNames: { ["libfuse3.dylib", "libfuse$(id).dylib", "libfuse x"] })
        #expect(found == ["/usr/local/lib/libfuse3.dylib"])

        let paths = ["/usr/local/libexec/shisad", "/usr/local/lib/libfuse3.dylib"]
        let root = Phase1Leftovers.removalSteps(paths, libraryFolderStatus: FileStatus(owner: 0, mode: 0o755, kind: .directory))
        #expect(root == "run `sudo rm -rf /usr/local/libexec/shisad /usr/local/lib/libfuse3.dylib`")
        let user = Phase1Leftovers.removalSteps(paths, libraryFolderStatus: FileStatus(owner: 501, mode: 0o755, kind: .directory))
        #expect(user == "run `sudo rm -rf /usr/local/libexec/shisad`, then as the owner of /usr/local/lib, run `rm -f /usr/local/lib/libfuse3.dylib`")
        let writable = Phase1Leftovers.removalSteps(paths, libraryFolderStatus: FileStatus(owner: 0, mode: 0o777, kind: .directory))
        #expect(writable.hasPrefix("run `sudo rm -rf /usr/local/libexec/shisad`, then"))
        let missing = Phase1Leftovers.removalSteps(paths, libraryFolderStatus: nil)
        #expect(!missing.contains("sudo rm -rf /usr/local/libexec/shisad /usr/local/lib"))
        let forged = Phase1Leftovers.removalSteps(["/usr/local/lib/libfuse$(id)", "/tmp/x"],
                                                  libraryFolderStatus: FileStatus(owner: 0, mode: 0o755, kind: .directory))
        #expect(forged.isEmpty)
    }
}
