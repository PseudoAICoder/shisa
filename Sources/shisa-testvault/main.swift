import Foundation

#if DEBUG
import CryptoKit
import ShisaApple
import ShisaCore
import ShisaXPC
import XPC

struct Failure: Error, CustomStringConvertible {
    let description: String
}

struct FakeFile {
    let link: String
    let groups: [String]
    let content: String
}

let fakeFiles = [
    FakeFile(link: ".fake-aws/credentials", groups: ["fake-aws"],
             content: "[default]\naws_access_key_id = AKIAFAKE\(randomHex(6).uppercased())\naws_secret_access_key = fake\(randomHex(16))\n"),
    FakeFile(link: ".fake-aws/config", groups: ["fake-aws"], content: "[default]\nregion = eu-fake-1\n# \(randomHex(8))\n"),
    FakeFile(link: ".fake-kube/config", groups: [], content: "apiVersion: v1\nkind: Config\n# token: fake-\(randomHex(24))\n"),
    FakeFile(link: ".fake-netrc", groups: [], content: "machine fake.invalid login m3 password fake-\(randomHex(12))\n"),
    FakeFile(link: ".fake-docker/config.json", groups: [], content: "{\"auths\": {\"fake.invalid\": {\"auth\": \"\(randomHex(16))\"}}}\n"),
]

func randomHex(_ bytes: Int) -> String {
    SymmetricKey(size: SymmetricKeySize(bitCount: bytes * 8)).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
}

func realHome() -> String? {
    guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return nil }
    return String(cString: directory)
}

func checkedHome(_ argument: String) throws -> URL {
    guard let resolved = realpath(argument, nil) else { throw Failure(description: "\(argument) does not exist") }
    let home = String(cString: resolved)
    free(resolved)
    if let real = realHome(), home == real || home.hasPrefix(real + "/") {
        throw Failure(description: "refusing to use \(home): it is inside the real home directory")
    }
    return URL(filePath: home, directoryHint: .isDirectory)
}

func secrets(softwareKeyFile: URL?) -> VaultSecrets {
    let configuration = KeychainConfiguration.current
    if let softwareKeyFile {
        return VaultSecrets(store: FileSecretStore(directory: TestSecretItems.directory(forDeviceKeyFile: softwareKeyFile)),
                            names: configuration.names)
    }
    return VaultSecrets(store: KeychainItemStore(configuration: configuration), names: configuration.names)
}

func create(home: URL, expected: URL, config: Config, softwareKeyFile: URL?) throws {
    let paths = VaultPaths(home: home)
    guard !FileManager.default.fileExists(atPath: paths.databaseFile.path(percentEncoded: false)) else {
        throw Failure(description: "a vault already exists in \(home.path(percentEncoded: false))")
    }
    let recovery = try RecoveryKey.generate()
    let blobs: DeviceKeyBlobs
    let devicePublicKeys: DevicePublicKeys
    if let softwareKeyFile {
        let software = try SoftwareDeviceKey()
        try software.rawRepresentation.write(to: softwareKeyFile)
        chmod(softwareKeyFile.path(percentEncoded: false), 0o600)
        let placeholder = Data("software-self-check".utf8)
        blobs = DeviceKeyBlobs(mlkem: placeholder, p256: placeholder)
        devicePublicKeys = software.publicKeys
    } else {
        let device = try DeviceKey.create()
        blobs = device.blobs
        devicePublicKeys = device.publicKeys
    }
    let integrityKey = try secrets(softwareKeyFile: softwareKeyFile).create(deviceKey: blobs)
    try config.save(to: paths.configFile)
    try FileManager.default.createDirectory(at: expected, withIntermediateDirectories: true)
    let database = try VaultDatabase.create(
        at: paths.databaseFile, integrityKey: integrityKey,
        recipients: RecipientPublicKeys(device: devicePublicKeys, recovery: recovery.publicKeys), epoch: KeychainConfiguration.securityEpoch
    )

    let store = VaultStore(paths: paths, database: database)
    for file in fakeFiles {
        let link = home.appending(path: file.link)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(file.content.utf8).write(to: link)
        chmod(link.path(percentEncoded: false), 0o600)
        let copy = expected.appending(path: file.link.replacingOccurrences(of: "/", with: "_"))
        try Data(file.content.utf8).write(to: copy)
        let entry = try store.protect(link, groups: file.groups)
        print("\(entry.displayPath)\t\(link.path(percentEncoded: false))\t\(copy.path(percentEncoded: false))")
    }
}

func createDebugStore(links: URL, expected: URL, config: Config, softwareKeyFile: URL) throws {
    guard let real = realHome() else { throw Failure(description: "cannot find the home directory") }
    let paths = VaultPaths(home: URL(filePath: real, directoryHint: .isDirectory))
    guard paths.flavor == .debug else { throw Failure(description: "only a Debug build may make a test vault in the home directory") }
    guard !FileManager.default.fileExists(atPath: paths.databaseFile.path(percentEncoded: false)) else {
        throw Failure(description: "a Debug vault already exists in \(paths.tildePath(paths.supportDirectory))")
    }
    guard let resolved = realpath(links.path(percentEncoded: false), nil) else { throw Failure(description: "\(links.path) does not exist") }
    let linkFolder = URL(filePath: String(cString: resolved), directoryHint: .isDirectory)
    free(resolved)
    guard !linkFolder.path(percentEncoded: false).hasPrefix(real + "/") else {
        throw Failure(description: "the link folder must be outside the home directory")
    }
    let software = try SoftwareDeviceKey()
    try software.rawRepresentation.write(to: softwareKeyFile)
    chmod(softwareKeyFile.path(percentEncoded: false), 0o600)
    let placeholder = Data("software-self-check".utf8)
    let integrityKey = try secrets(softwareKeyFile: softwareKeyFile).create(deviceKey: DeviceKeyBlobs(mlkem: placeholder, p256: placeholder))
    let recovery = try RecoveryKey.generate()
    try config.save(to: paths.configFile)
    try FileManager.default.createDirectory(at: expected, withIntermediateDirectories: true)
    let database = try VaultDatabase.create(
        at: paths.databaseFile, integrityKey: integrityKey,
        recipients: RecipientPublicKeys(device: software.publicKeys, recovery: recovery.publicKeys), epoch: KeychainConfiguration.securityEpoch
    )
    let store = VaultStore(paths: paths, database: database)
    for file in fakeFiles.prefix(2) {
        let link = linkFolder.appending(path: file.link.replacingOccurrences(of: "/", with: "_"))
        try Data(file.content.utf8).write(to: link)
        chmod(link.path(percentEncoded: false), 0o600)
        let copy = expected.appending(path: link.lastPathComponent)
        try Data(file.content.utf8).write(to: copy)
        let entry = try store.protect(link)
        print("\(entry.displayPath)\t\(paths.mountedFile(linkID: entry.links[0].id, name: entry.file.name).path(percentEncoded: false))\t\(copy.path(percentEncoded: false))")
    }
}

func checkKey(home: URL) throws {
    let vaultSecrets = secrets(softwareKeyFile: nil)
    let database = try VaultDatabase.open(at: VaultPaths(home: home).databaseFile, integrityKey: vaultSecrets.integrityKey())
    _ = try DeviceKey(blobs: vaultSecrets.deviceKeyBlobs(), expectedPublicKeys: database.recipients.device)
    print("device key blobs load and match the vault's device public keys")
}

func record(_ line: [String: Any], to log: URL) {
    guard var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
    data.append(0x0a)
    if let handle = try? FileHandle(forWritingTo: log) {
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    }
}

func describe(_ message: xpc_object_t) -> [String: Any] {
    guard xpc_get_type(message) == XPC_TYPE_DICTIONARY else {
        return ["type": xpc_get_type(message) == XPC_TYPE_ERROR ? "error" : "other"]
    }
    var keys: [String] = []
    var dataBytes = 0
    xpc_dictionary_apply(message) { key, value in
        keys.append(String(cString: key))
        if xpc_get_type(value) == XPC_TYPE_DATA { dataBytes += xpc_data_get_length(value) }
        return true
    }
    let kind = xpc_dictionary_get_string(message, "kind").map { String(cString: $0) } ?? ""
    return ["type": "message", "kind": kind, "keys": keys.sorted(), "data_bytes": dataBytes]
}

func fakeService(name: String, log: URL) -> Never {
    FileManager.default.createFile(atPath: log.path(percentEncoded: false), contents: nil)
    let listener = xpc_connection_create_mach_service(name, nil, UInt64(XPC_CONNECTION_MACH_SERVICE_LISTENER))
    xpc_connection_set_event_handler(listener) { peer in
        guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else {
            record(["event": "listener_error"], to: log)
            return
        }
        let pid = xpc_connection_get_pid(peer)
        record(["event": "connection", "pid": pid], to: log)
        xpc_connection_set_event_handler(peer) { message in
            var line = describe(message)
            line["event"] = "received"
            line["pid"] = pid
            record(line, to: log)
            guard xpc_get_type(message) == XPC_TYPE_DICTIONARY, let sender = xpc_dictionary_get_remote_connection(message) else { return }
            let reply = xpc_dictionary_create(nil, nil, 0)
            xpc_dictionary_set_string(reply, "kind", "hello")
            xpc_dictionary_set_string(reply, "service", name)
            xpc_dictionary_set_int64(reply, "protocol_min", Int64(controlProtocolVersion))
            xpc_dictionary_set_int64(reply, "protocol_max", Int64(controlProtocolVersion))
            Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.withUnsafeBytes {
                xpc_dictionary_set_data(reply, "share_v1", $0.baseAddress!, $0.count)
            }
            xpc_connection_send_message(sender, reply)
        }
        xpc_connection_activate(peer)
    }
    xpc_connection_activate(listener)
    record(["event": "listening", "service": name], to: log)
    dispatchMain()
}

func connectWithoutCheck(name: String) -> Int32 {
    do {
        let client = try XPCControlClient.connect(to: .machService(name), peerCheck: .off, helloTimeout: 5)
        client.close()
        print("connected: the service answered hello")
        return 0
    } catch {
        print("refused: \(error)")
        return 1
    }
}

let usage = """
    usage: shisa-testvault create HOME EXPECTED_DIR WINDOW HOLD COOLOFF [SOFTWARE_KEY_FILE]
           shisa-testvault check-key HOME
           shisa-testvault create-debug-store LINK_DIR EXPECTED_DIR WINDOW HOLD COOLOFF SOFTWARE_KEY_FILE
           shisa-testvault fake-service SERVICE LOG
           shisa-testvault connect SERVICE
    Debug-only helper for tests and scripts/e2e-debug.sh. HOME must be a temporary directory.
    create-debug-store makes a vault with synthetic files in the Debug store folder of the real home (never the Release
    one), for a test of the Debug app and its FSKit module; the links go into LINK_DIR, outside the home directory.
    Without SOFTWARE_KEY_FILE the device key is a new Secure Enclave key; with it, a software key written to that
    file, for shisad's test mode (the script's --self-check).
    fake-service holds SERVICE as a launchd job would and writes each message it receives to LOG as a JSON line;
    connect sends hello to SERVICE without checking who answers. Both are for the attack tests T5 and T6.
    """

let arguments = Array(CommandLine.arguments.dropFirst())
do {
    switch arguments.first {
    case "create" where arguments.count == 6 || arguments.count == 7:
        guard let window = Int(arguments[3]), let hold = Int(arguments[4]), let coolOff = Int(arguments[5]) else {
            throw Failure(description: usage)
        }
        try create(home: checkedHome(arguments[1]), expected: URL(filePath: arguments[2], directoryHint: .isDirectory),
                   config: Config(gateMode: .hold, windowSeconds: window, holdSeconds: hold, denyCooloffSeconds: coolOff),
                   softwareKeyFile: arguments.count == 7 ? URL(filePath: arguments[6]) : nil)
    case "create-debug-store" where arguments.count == 7:
        guard let window = Int(arguments[3]), let hold = Int(arguments[4]), let coolOff = Int(arguments[5]) else {
            throw Failure(description: usage)
        }
        try createDebugStore(links: URL(filePath: arguments[1], directoryHint: .isDirectory),
                             expected: URL(filePath: arguments[2], directoryHint: .isDirectory),
                             config: Config(gateMode: .hold, windowSeconds: window, holdSeconds: hold, denyCooloffSeconds: coolOff),
                             softwareKeyFile: URL(filePath: arguments[6]))
    case "fake-service" where arguments.count == 3:
        fakeService(name: arguments[1], log: URL(filePath: arguments[2]))
    case "connect" where arguments.count == 2:
        exit(connectWithoutCheck(name: arguments[1]))
    case "check-key" where arguments.count == 2:
        try checkKey(home: checkedHome(arguments[1]))
    default:
        FileHandle.standardError.write(Data((usage + "\n").utf8))
        exit(2)
    }
} catch {
    FileHandle.standardError.write(Data("shisa-testvault: \(error)\n".utf8))
    exit(1)
}
#else
FileHandle.standardError.write(Data("shisa-testvault exists only in debug builds\n".utf8))
exit(1)
#endif
