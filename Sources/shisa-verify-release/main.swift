import Foundation
import ShisaRelease

func usageError(_ text: String) -> Never {
    FileHandle.standardError.write(Data("shisa-verify-release: \(text)\n\n\(PackageCheck.usage)\n".utf8))
    exit(64)
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--help"] || arguments == ["-h"] {
    print(PackageCheck.usage)
    exit(0)
}

var options: [String: String] = [:]
var index = 0
while index < arguments.count {
    let key = arguments[index]
    guard ["--manifest", "--pkg", "--app", "--authorize-update", "--previous-app", "--trust-store", "--installer-pid"].contains(key) else {
        usageError("unknown argument \(key)")
    }
    guard index + 1 < arguments.count else { usageError("\(key) needs a value") }
    guard options[key] == nil else { usageError("\(key) given twice") }
    options[key] = arguments[index + 1]
    index += 2
}
do {
    if let hash = options["--authorize-update"] {
        guard options.count == 4, let previousApp = options["--previous-app"], let trustStore = options["--trust-store"],
              let pid = options["--installer-pid"].flatMap(Int32.init), pid > 1 else {
            usageError("use --authorize-update with --previous-app, --trust-store and --installer-pid")
        }
        guard getuid() != 0 else { usageError("check update authorization as the console user") }
        try PackageCheck.verifyAuthorization(hash: hash, previousApp: URL(fileURLWithPath: previousApp),
                                             trustStore: TrustStore(directory: URL(fileURLWithPath: trustStore)), installerPID: pid)
        exit(0)
    }
    guard options.count == 3, let manifest = options["--manifest"], let pkg = options["--pkg"], let app = options["--app"] else {
        usageError("--manifest, --pkg and --app are required")
    }
    let checked = try PackageCheck.verify(
        manifest: URL(fileURLWithPath: manifest), pkg: URL(fileURLWithPath: pkg), app: URL(fileURLWithPath: app))
    print("shisa-verify-release: OK build \(checked.build) epoch \(checked.epoch) manifest \(checked.hash)")
    exit(0)
} catch {
    FileHandle.standardError.write(Data("shisa-verify-release: FAILED: \(error.description)\n".utf8))
    exit(error.exitCode)
}
