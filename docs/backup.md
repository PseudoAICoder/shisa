# Automatic vault backups

## Setup

After recovery key confirmation and before Notifications, offer automatic backups. **Set Up Later** skips this step. The same controls are available in Settings. Existing users can use Settings without repeating setup.

Choose a folder in iCloud Drive or another existing folder. Suggest Shisa Backups. If iCloud Drive is unavailable, offer Open iCloud Settings. Shisa uses ordinary files and no private iCloud container.

Shisa encrypts every backup with the vault recovery public keys. Keep the recovery key separate from the backups. Optionally paste the saved key into a hidden field to verify it. The client derives both public keys and sends only those to the daemon. A mismatch stops setup before it writes a backup or changes settings. Verification does not prove that a user will still have the key later.

Approve the destination and save the first backup. Show any error and keep setup available for retry.

## Daily use

The daemon works when the app is closed. After a vault change, save after five quiet minutes or one hour of continuous changes. Skip unchanged data. Retry after destination failure. Check for unsaved changes after a restart. Never substitute a different folder. Do not write into a watched folder, the vault folder, or the mount point.

Show the destination, newest backup in the folder, Show in Finder, Back Up Now, Change Folder, and Turn Off Backups. Changing or disabling the destination preserves existing copies. Users manage their own backup history. A successful local save does not confirm an iCloud upload. Check upload progress in Finder.

## Recovery

Open **Restore from Backup** in Settings or during vault creation. Select a backup or a folder and choose the dated copy. Enter the original vault recovery key. Preview names and version counts. Restore to a new, private folder. Existing files and the active vault stay unchanged.

The output contains ordinary unencrypted files. Deleted files, previous versions, and files without links have separate directories. Use Create Vault to make new device credentials on a replacement Mac. Protect the recovered files that you want in the new vault. Recovery does not recreate approvals or file links automatically.

## CLI

Run these commands in a terminal. The destination folder must exist. Omit `--verify-key` to enable backups without entering a key.

```sh
shisa backup enable --destination ~/Backups --verify-key
shisa backup status
shisa backup now
shisa backup list
shisa backup restore "$backup" --output ~/Recovered
shisa backup disable
```

Set `backup` to the path of the selected file. Restore works offline, without a running daemon or an existing vault. Enter secrets only at the hidden prompt.

## File format and security

The daemon copies the live database with the SQLite online backup API. It checks the copy, verifies the recipient records with the vault integrity key, and compares them with the open vault. It stages the database outside the destination. It publishes each completed file with an exclusive rename.

Each version 2 archive contains the SHISABACKUP marker, version byte, ML-KEM-1024 encapsulation, ephemeral X25519 public key, wrapped random 256-bit key, and AES-GCM encrypted database. Shisa uses its existing recovery wrapping method with a separate backup context. The complete header is authenticated. The file name, size, and date remain visible.

The recovery key unlocks both layers. An independent passphrase would provide an additional barrier if the recovery key leaked. It would also prevent recovery if the user lost either secret. This design favors one offline recovery key. The unreleased passphrase prototype is incompatible. Standalone SQLite recovery remains available.
