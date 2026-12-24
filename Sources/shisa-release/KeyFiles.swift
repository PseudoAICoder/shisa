import CryptoKit
import Foundation
import LocalAuthentication
import Security
import ShisaRelease

struct ToolError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// The manifest key in the Secure Enclave: an ML-DSA-87 key and a P-256 key, both with `.userPresence`. The files
/// hold the Secure Enclave's wrapped blobs, which only this Mac's Secure Enclave can use.
struct SecureEnclaveHybridKey: HybridSigner {
    static let fileName = "manifest-key.secure-enclave.json"
    static let fileType = "shisa/v1/secure-enclave-key"

    let mldsa: SecureEnclave.MLDSA87.PrivateKey
    let ecdsa: SecureEnclave.P256.Signing.PrivateKey
    let publicKeys: ManifestPublicKeys

    init(mldsa: SecureEnclave.MLDSA87.PrivateKey, ecdsa: SecureEnclave.P256.Signing.PrivateKey) throws {
        self.mldsa = mldsa
        self.ecdsa = ecdsa
        publicKeys = try ManifestPublicKeys(mldsa: mldsa.publicKey.rawRepresentation, ecdsa: ecdsa.publicKey.x963Representation)
    }

    static func create(userPresence: Bool) throws -> SecureEnclaveHybridKey {
        guard SecureEnclave.isAvailable else { throw ToolError("this Mac has no Secure Enclave") }
        let flags: SecAccessControlCreateFlags = userPresence ? [.privateKeyUsage, .userPresence] : [.privateKeyUsage]
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &error) else {
            throw ToolError("access control: \(error.map { "\($0.takeRetainedValue())" } ?? "unknown error")")
        }
        return try SecureEnclaveHybridKey(
            mldsa: try SecureEnclave.MLDSA87.PrivateKey(accessControl: access),
            ecdsa: try SecureEnclave.P256.Signing.PrivateKey(accessControl: access))
    }

    /// Loads both keys under one `LAContext`, so that one Touch ID covers both signatures.
    static func load(_ data: Data, reason: String) throws -> SecureEnclaveHybridKey {
        guard let object = try CanonicalJSON.parse(data).object, object["t"]?.string == fileType,
              let mldsaBlob = object["mldsa"]?.string.flatMap({ Data(base64Encoded: $0) }),
              let ecdsaBlob = object["ecdsa"]?.string.flatMap({ Data(base64Encoded: $0) })
        else { throw ToolError("\(fileName) is malformed") }
        let context = LAContext()
        context.localizedReason = reason
        try authenticate(context, reason: reason)
        return try SecureEnclaveHybridKey(
            mldsa: try SecureEnclave.MLDSA87.PrivateKey(dataRepresentation: mldsaBlob, authenticationContext: context),
            ecdsa: try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: ecdsaBlob, authenticationContext: context))
    }

    var file: Data {
        CanonicalJSON.encode(.object([
            "t": .string(Self.fileType),
            "mldsa": .string(mldsa.dataRepresentation.base64EncodedString()),
            "ecdsa": .string(ecdsa.dataRepresentation.base64EncodedString()),
        ]))
    }

    func sign(_ message: Data, context: Data) throws -> HybridSignature {
        HybridSignature(
            mldsa: try mldsa.signature(for: message, context: context),
            ecdsa: try ecdsa.signature(for: message).rawRepresentation)
    }

    private static func authenticate(_ context: LAContext, reason: String) throws {
        final class Outcome: @unchecked Sendable { var error: Error? }
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, error in
            if !success { outcome.error = error ?? ToolError("authentication failed") }
            done.signal()
        }
        done.wait()
        if let error = outcome.error { throw ToolError("Touch ID or password: \(error.localizedDescription)") }
    }
}

enum KeyFolder {
    static let publicFileName = "manifest-public-keys.json"
    static let softwareFileName = "manifest-key.software-test.json"

    static func signer(in folder: URL, reason: String) throws -> HybridSigner {
        let enclave = folder.appending(path: SecureEnclaveHybridKey.fileName)
        let software = folder.appending(path: softwareFileName)
        if let data = try? Data(contentsOf: enclave) {
            return try SecureEnclaveHybridKey.load(data, reason: reason)
        }
        if let data = try? Data(contentsOf: software) {
            return try SoftwareHybridKey(privateFile: data)
        }
        throw ToolError("no manifest key in \(folder.path): run `shisa-release create-keys --dir \(folder.path)` first")
    }

    static func publicKeys(in folder: URL) throws -> ManifestPublicKeys {
        try readPublicKeys(folder.appending(path: publicFileName))
    }
}

func readPublicKeys(_ url: URL) throws -> ManifestPublicKeys {
    guard let data = try? Data(contentsOf: url) else { throw ToolError("cannot read \(url.path)") }
    return try JSONDecoder().decode(ManifestPublicKeys.self, from: data)
}

func writePublicKeys(_ keys: ManifestPublicKeys, to url: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
    try (encoder.encode(keys) + Data("\n".utf8)).write(to: url, options: .withoutOverwriting)
}

/// Writes a file that holds private key material: new file only, mode 0600, never on standard output.
func writePrivate(_ data: Data, to url: URL) throws {
    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard descriptor >= 0 else { throw ToolError("cannot create \(url.path): \(String(cString: strerror(errno)))") }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    try handle.write(contentsOf: data)
    try handle.synchronize()
}
