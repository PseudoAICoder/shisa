# Automatic vault backups

## Turn on backups

Use one Settings page. Offer iCloud Drive and Choose Another Folder. Use the system folder picker and suggest Shisa Backups. If iCloud Drive is unavailable, offer Open iCloud Settings. Keep the local option available. Verify that shisad can write after the app closes and after login.

Ask once. Leave both choices unselected until the user picks one. Show the recovery requirements under each choice.

- **File contents only** keeps the existing vault encryption. Names, paths, groups, and timestamps remain readable.
- **Entire backup** also hides internal metadata. Recommend this for iCloud Drive. Show the passphrase and confirmation fields only for this choice. Explain that the outer filename, size, and date remain visible. Losing the passphrase prevents recovery even with the recovery key.

Keep the button disabled until the destination and protection settings are valid. Use **Turn On and Back Up Now**. Keep setup available if the first save fails. Show the cause and a retry action.

## Daily use

Replace setup with the destination, protection, newest backup date in the folder, Show in Finder, and Back Up Now. Label the date “Newest backup in this folder.” For iCloud Drive, put “Check upload in Finder” beside it. Never infer remote availability from a local save. Use separate views for setup, status, and restore. macOS handles sync. Use no private container. Put change folder, protection, and turn off in Settings. Leave existing files alone when settings change.

shisad runs without the GUI. Save after five quiet minutes or one hour of continuous changes. Skip unchanged data. Retry after restart or destination failure. Never substitute another folder. Let users manage files in Finder. Keep all by default to avoid synchronized deletions.

## Recovery

On a new Mac, choose Restore from Backup and select the backup folder in the system picker. Alternatively, open one backup file directly. Show dates and suggest the newest recognized backup for the chosen source when available. Allow an older copy. Use distinct native controls for paths, fields, and actions. Indent the recovery requirements under each protection choice. Wait for download if necessary. Detect the format. For an entire encrypted backup, ask for the backup passphrase first. Both formats require the vault recovery key to recover contents. Validate before import. Preview files and versions and confirm conflicts. Create fresh device credentials. Preserve the original backup.

## Implementation

Use the SQLite online backup API and validate the standalone snapshot. Publish a unique file atomically. Keep plaintext staging outside synced folders. Standard files use .sqlite. For .shisabackup, encrypt the snapshot with a fresh authenticated encryption key. Wrap it with a dedicated public key. Include the passphrase-protected private key and versioned derivation parameters in each file. Retain no passphrase or plaintext private key. Changing a passphrase starts a new backup immediately. Older files still require the old passphrase.

Both clients use the authenticated daemon interface. Support shisa backup enable --destination PATH with an explicit protection choice, status, now, list, disable, and restore FILE. Prompt securely for secrets. Support restore before vault creation.

## CLI flow

Run `shisa backup enable --destination PATH --protection contents` or select `--protection entire`. Explain visible metadata and recovery requirements in help. For entire backups, ask for the passphrase twice without echo. Never accept secrets as command arguments. Save immediately and report the local result. Repeat enable to change settings.

Use `shisa backup status`, `shisa backup now`, `shisa backup list`, and `shisa backup disable`. Disabling stops future saves and preserves files. Use `shisa backup restore FILE --output DIRECTORY` for offline recovery to a new directory. Warn that extracted files are plaintext. Support recovery without a running daemon or an existing vault.
