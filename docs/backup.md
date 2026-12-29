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

Open **Settings → Backup → Manage backup…**. When you change a dial, **Done** changes to **Save**. Click **Save** to apply the changes. Click **Restore Defaults** to reset both dials. The new values take effect only after you save and approve them. The same interval and copy limits are available when you turn on backups.

| Setting | Default | Range |
| --- | --- | --- |
| Backup interval | 24 hours | 1 to 48 hours |
| Backups to keep | 14 copies | 1 to 30 copies |

The daemon runs while the app is closed. It checks the vault at the specified interval. If a check is overdue at startup, it runs on the next timer tick. It retries failed saves in the original folder. It never selects a different folder.

Each changed row in a vault data table advances a persistent counter in the same transaction. A rollback also rolls back the counter. The daemon records the counter from the completed snapshot. If the newest managed copy has that version and its contents still match, Shisa skips the backup. This also applies to **Back Up Now**. A missing or replaced copy does not prevent a new backup.

A successful save starts a new interval. A scheduled check that finds no changes starts the next interval. A manual check that finds no changes leaves the schedule alone.

### Retention

Shisa keeps the newest managed copies in the selected folder. After a successful save, it removes excess older copies. Reducing the limit removes excess copies when you approve the change. The limit counts copies, not days.

Each new filename contains the first 128 bits of the SHA-256 digest of the two recovery public keys. This identifier links backups from the same vault. The version number stays out of the filename. Shisa records the folder identity, filenames, versions, and file digests in authenticated settings on this Mac. It checks a file against that record before removing it. A matching filename alone does not authorize removal.

Older backups without records, renamed files, and backups from other vaults remain under your control in Finder. They do not appear in the managed list. Turning off backups preserves the files. Changing folders leaves copies in the previous folder. A local save does not confirm an iCloud upload. Check upload progress in Finder.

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
shisa backup configure --interval-hours 24 --keep 14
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

Shisa always encrypts the complete snapshot. Each archive uses a new random key. The recovery public keys protect that key. The optional recovery key check only confirms that the user has the right key. It does not change how Shisa encrypts the backup. Recovery can also read a standalone SQLite database.

Shisa writes a signed record before publishing a new archive. After an interruption it checks whether the archive matches that record. A completed archive becomes the current copy. An incomplete attempt leaves the previous settings in effect. Shisa saves approved changes to the copy limit before it removes older backups. It retries failed cleanup independently of the next scheduled save.
