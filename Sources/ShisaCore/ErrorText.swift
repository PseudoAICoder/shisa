import Darwin
import Foundation

/// Plain-language text for errors the vault code throws. Never includes file content.
public func describeVaultError(_ error: any Error) -> String {
    switch error {
    case let error as VaultStoreError:
        switch error {
        case .notRegularFile(let path): "\(path) is not a regular file"
        case .tooLarge(let path): "\(path) is larger than \(VaultStore.maxFileSizeText)"
        case .alreadyProtected(let path): "\(path) is already protected"
        case .onMount(let path): "\(path) lies on the vault mount"
        case .notProtected(let path): "\(path) is not protected"
        case .fileChanged(let path): "\(path) changed while it was being read"
        case .verificationFailed: "the encrypted copy failed its check, nothing was changed"
        case .fileDeleted(let id): "file \(id) is deleted; run `shisa undelete \(id)` first"
        case .fileActive(let id): "file \(id) is not deleted; only deleted files can be purged (run `shisa delete \(id)` first)"
        case .noLink(let id): "file \(id) has no link path, so undelete cannot put it back. Protect a plain file with `shisa protect PATH`"
        case .notFolder(let path): "\(path) is not a folder"
        case .folderIsLink(let path): "\(path) is a symbolic link; give the real folder it points to"
        case .folderNotAllowed(let path): "\(path) cannot be watched; Shisa does not watch the home folder, `/`, or its own folders"
        case .alreadyWatched(let path): "\(path) is already a watched folder"
        case .notWatched(let path): "\(path) is not a watched folder"
        case .pathTaken(let path):
            "another file now uses \(path). Move it away" + (ShellText.pathWord(path).map { ". If it is a plain file, run `shisa protect \($0)` to make it the new content of the deleted file" } ?? "")
        case .folderMissing(let path): "the folder of \(path) is missing. Create the folder again, then try again"
        case .hardLinked(let path):
            "\(path) has more than one hard link. Protecting it would overwrite the content that the other links share. Copy it to a new file and protect the copy, or remove the other links"
        }
    case let error as VaultDatabaseError:
        switch error {
        case .exists(let path): "a vault already exists at \(path)"
        case .missing(let path): "no vault at \(path); run `shisa init`"
        case .uncheckpointedOrChanging: "the vault is changing or has pending changes"
        case .unsupportedFormat(let found):
            "the vault is format \(found ?? "unknown"); this version of shisa reads only formats "
                + VaultDatabase.readableFormatVersions.dropLast().map(String.init).joined(separator: ", ") + " and \(VaultDatabase.formatVersion)"
        case .integrity(let failure):
            "the vault's \(failure.table) row \(failure.key) fails its integrity check; it was changed outside shisa"
        case .invalidPublicKey: "the vault holds a public key that cannot be read"
        case .fileNotFound(let id): "no file with id \(id)"
        case .linkNotFound(let id): "no link with id \(id)"
        case .fileActive(let id): "file \(id) is not deleted; only deleted files can be purged"
        case .fileDeleted(let id): "file \(id) is deleted"
        case .malformedRow(let table, let key): "the vault's \(table) row \(key) is damaged"
        case .incompleteFormat(let format, let table):
            "the vault is format \(format) but has no \(table) table: an unreleased build made it. Nothing was changed. Run `shisa uninstall`, then `shisa init`"
        case .versionNotKept(let id): "Shisa could not keep a copy of the old content of \(id), so nothing was changed"
        case .database(let error): "the vault database: \(error.message) (\(error.code))"
        }
    case let error as GroupNameError:
        error.description
    case let error as SecretItemError:
        error.description
    case let error as FileIOError:
        switch error {
        case .posix(let operation, let path, let code): "\(operation) \(path): \(String(cString: strerror(code)))"
        case .tooLarge(let path): "\(path) is too large"
        }
    case let error as StoreCryptoError:
        switch error {
        case .malformedDocument: "the encrypted file is damaged"
        case .unsupportedVersion(let version) where version < StoreDocument.currentVersion:
            "the encrypted file is format v\(version), from an older shisa, which this version does not read"
        case .unsupportedVersion(let version): "unsupported store version \(version)"
        case .idMismatch: "the encrypted file belongs to a different entry"
        case .invalidID: "invalid entry id"
        case .missingRecipient(let type): "no \(type) recipient in the encrypted file"
        case .unwrapFailed: "the key did not open the encrypted file"
        case .decryptionFailed: "the encrypted content failed its integrity check"
        case .encryptionFailed: "encryption failed"
        }
    case let error as RecoveryKeyError:
        error.description
    default:
        String(describing: error)
    }
}
