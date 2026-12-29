# Automatic vault backups

## Setup

After recovery key confirmation and before Notifications, offer automatic backups. **Set Up Later** skips this step. The setup assistant does not ask for the recovery key again. After setup, open Settings and click **Turn on backup** beside **Backup is not enabled.** Choose a folder and click **Turn On and Back Up Now**.

In the Mac app, open **Choose a folder**.

- **Use suggested iCloud Drive folder** checks whether macOS identifies Documents as an iCloud folder. If it does, suggest `Documents/Shisa Backups`. Otherwise, suggest `Shisa Backups` at the root of iCloud Drive when available.
- **Choose another folder in iCloud Drive…** opens the picker at the root of iCloud Drive. Check that the selected folder is in iCloud Drive before saving. If Shisa cannot confirm availability, show sign-in and sync instructions. Check again when the app becomes active or the user clicks **Check again**.
- **Choose a folder…** opens the standard folder picker. This option works without iCloud Drive.

Create a suggested folder only when the user confirms the destination. Do not change system sync settings. Shisa uses ordinary files and no private iCloud container. The CLI accepts a directory path and does not run this assistant.

Shisa encrypts every backup with the vault recovery public keys. Keep the recovery key separate from the backups. In Settings, you can select **Check that my recovery key matches this vault** and paste the saved key into the secure field. The client derives both public keys and sends only those to the daemon. A mismatch stops the operation before it writes a backup or changes settings. Verification does not prove that a user will still have the key later.

Approve the destination and save the first backup. Show any error and keep setup available for retry.

## Daily use

The daemon works when the app is closed. After a vault change, save after five quiet minutes or one hour of continuous changes. Skip unchanged data. Retry after destination failure. Check for unsaved changes after a restart. Never substitute a different folder. Do not write into a watched folder, the vault folder, or the mount point.

When backup is enabled, show **Backup is enabled.** and **Manage backup…** in one row. In the dialog, show the destination, newest backup in the folder, Show in Finder, Back Up Now, Change Folder, and Turn Off Backups. Changing or disabling the destination preserves existing copies. Users manage their own backup history. A successful local save does not confirm an iCloud upload. Check upload progress in Finder.

## Recovery

The app shows the Terminal command in **Manage backup…** and during vault creation. Recovery does not import files into the active vault. Use the recovery key for the original vault. Keep the output folder private. Its contents and metadata are unencrypted.

Use the first command for a backup archive. Use the second for a vault database. Choose a new output folder inside an existing folder.

```sh
shisa backup restore "$backup" --output ~/Recovered
shisa recover --key - --from "$vault" --to ~/Recovered
```

Both commands use the same layout.

| Relative path | Contents |
| --- | --- |
| `<file-id>` | Latest contents of one file, including a deleted file or a file without links |
| `versions/<file-id>/<version-id>` | Contents of one earlier version |
| `manifest.json` | Format version and file metadata indexed by Shisa ID |

Read `files` in the manifest to find a file by its original name or link paths. Each entry lists the file state, size, mode, groups, dates, and earlier versions. Paths to recovered contents are relative to the output folder. Two files with the same original name have separate IDs. Multiple links to one file share a single copy. Treat names and link paths as reference data. Offline recovery cannot verify the database metadata with the Mac keychain.

If a file cannot be decrypted, `shisa recover` reports the error and keeps the contents it could recover. The backup command publishes the folder only after all files are recovered. Use `shisa recover --key - --verify` to check the current vault without writing files.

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
