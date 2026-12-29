<img src="assets/images/mascot.svg" alt="Shisa mascot" width="200">

_Image credit: Nathaniel Huynh (IG: [@takeflight262](https://instagram.com/takeflight262))_ 

_(The Okinawa guardian lion-dog)_

## What is Shisa?

`shisa` makes it convenient to protect your sensitive credentials. It works at the file system level, so no additional integration is necessary.

https://github.com/user-attachments/assets/5dd34ca8-cf37-49ba-89dc-49f0f92291f3

## Install Shisa

**[<img src="assets/images/installer-package.svg" width="24" height="24" alt=""> Download the macOS installer](https://github.com/PseudoAICoder/shisa/releases/latest)**

Under **Assets**, download the `.pkg` file. Open it to install Shisa. Shisa requires macOS 27 or later.

## Use Shisa

```
shisa protect production.env
```

From then on, __any program__ accessing that file will require a Touch ID/Password. Your workflow is mostly the same. A malicious program cannot bypass your approval.

Use `shisa groups` to manage groups of protected files. When a group has Unlock Together on, one Touch ID approval can unlock its files.

Install the `shisa` skill for your Coding agent so it protects your credentials automatically:

```
shisa skill setup
```

## Backups

Shisa supports periodic encrypted backups of the vault to an external folder, which can be safely synced to your iCloud Drive, Google Drive, or Dropbox, etc.

## Security

All `shisa` binaries and libraries are notarized and installed as `root`. Cross-process communications (CLI to daemon) are verified by both ends. This hardened runtime ensures `shisa` cannot be tampered with.

Shisa packages and updates are also protected via a chain of signed manifests to protect from being hijacked.

Each `shisa` vault has a *recovery* secret that you keep safely offline.

## What if I'm away from my Mac

Yes, we need that! Remote approval extensions are WIP.

## How it works

![Components at high level](assets/images/highlevel.png)

![Cryptography](assets/images/cryptography.png)
