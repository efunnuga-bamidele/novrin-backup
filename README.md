# Novrin Backup

Encrypted copies of the folders you pick, on another disk, in another folder or on a server you connected, and tests that they can really be brought back.

- **Every backup keeps its own date.** Go back to any of them. What did not change is stored only once.
- **Encrypted, file names too.** Whoever finds the disk sees neither names nor contents.
- **Restore tests.** After a backup, files are read back from the disk, decrypted and compared with the files on your Mac. You can also test everything. The app says exactly what it tested, and no more.
- **Bring back** one file or everything. Browse by date, search by name, look at a file first. Nothing is replaced without asking.
- **Warns** when the last backup is old, the disk is missing or full, files could not be read, or damage is found, and names the files.
- **By itself** every hour, day or week, or when the disk is connected, while the app is open.

## Without your password nobody can open the backup

Not you, not us. It cannot be reset. That is why the app offers a **recovery sheet**: a page with a code to print or save. Whoever has the code can open the backup, so keep it in a safe place, not beside the disk.

The password is not kept on the Mac. You type it once after each start of the app. If you want backups to start without asking, you can switch on the Keychain in Settings; it is off at first.

## One backup is not enough

Disks break, get lost or are stolen together with the Mac. Keep a second backup in another place. This app saves the folders you pick. It does not replace Time Machine: it does not save macOS or your apps as a whole, and cannot set up a Mac again.

## Your files stay yours

- **Only the folders you pick are read**, and only read, never changed. Before you pick one, nothing is read. The app never asks for Full Disk Access; what macOS does not let it read is named.
- **At the place of the backup** it makes one new folder, "Novrin Backup", and touches nothing else there.
- **No internet.** The app has no code that uses it. A server you connected in the Finder is used like a disk.
- The app's own folder on this Mac (`~/Library/Application Support/Novrin Backup`) holds the paths of your folders and of files with problems in plain text. Only your user account can open it.

## Old dates

At first the app keeps every date of the last 48 hours, then the last one of each day for 30 days, then the last one of each week for 52 weeks, then the last one of each month for ever. You can change every number or switch it off. The newest date always stays, and so does the newest one of every folder.

## Encryption

Only what Apple brings along (CryptoKit and CommonCrypto): AES-256-GCM, keys made with HKDF-SHA256, and the password stretched with PBKDF2 (SHA-512, 1,000,000 rounds). No cipher of our own. The whole format is in [docs/design.md](docs/design.md), and `tools/read_backup.py` is a second reader, written only from that text and in another language. It gets your files out even without the app.

What the encryption does **not** hide: how large the backup is, when it was written, and roughly how much was new. Someone who can write to the disk can delete or damage the backup; the app notices, but cannot prevent it. Someone who copied the backup earlier and knows an old password can still open that copy.

## Keys

| Key | Does |
|---|---|
| ⌘B | back up now |
| ⌘T | test a sample |
| ⌘N, ⌘O | set up a backup, open an existing one |
| ⌘Y | look at the picked file |
| ⌘1 ⌘2 ⌘3 ⌘, | backup, restore, tests, settings |
| ⌘0 | show the window |

## Limits

- Backups are made only while the app is open. It keeps working when its window is closed. Opening at login is a switch in Settings, off at first.
- Files that are only in iCloud are not fetched and not saved; they are named.
- A file that changes while it is read is saved, but may be a mixture; it is marked.
- Saved: contents, folders, links, dates, permissions, Finder tags and other attributes. A hard link comes back as a file of its own. The owner is not brought back: files belong to you.
- One Mac per backup. Two Macs need two backups.
- Not compressed.
- A backup looks at sizes and times to see what changed. "Back Up Thoroughly" in Settings reads everything again.
- It was tried on one Mac with Apple silicon, with invented files and disk images (APFS, Mac OS Extended and exFAT). It was **not** tried with a real external disk, a server, iCloud folders, very large backups, on other Macs, or on Intel. The download is for Apple silicon only.

Speed on that Mac, on its own fast disk: 20,000 small files and one of 800 MB took 2.6 seconds, a second backup without changes 0.7, reading everything back 2.2. An external disk or a server is much slower.

## Install

Needs macOS 14 or later and Apple silicon. The app is not signed with a paid Apple account, so macOS blocks it the first time. Try to open it once, then choose **Open Anyway** in System Settings, Privacy & Security. It does not become the standard app for any file.

## Get files out without the app

```bash
BACKUP_PASSWORD='…' python3 tools/read_backup.py '/Volumes/Disk/Novrin Backup' --states
```

It only reads the backup. It uses nothing but Python itself and is slow.

## Build

- `macos/Sources/BackupCore`: format, encryption, backup, thinning, restore and tests, without the window.
- `macos/Sources/NovrinBackup`: the app. It uses `novrin-kit`, which must be in the folder next to this one.

```bash
cd macos && swift test
```

```bash
macos/package.sh
```

The app and the disk image are then in `macos/dist`. The tests work only with invented files in temporary folders and on disk images they make themselves, and use no real Keychain.

For trying things out, in a debug build only. Without one of these settings a debug build does not start, and it never uses the real Keychain, login items or Trash:

| Setting | Does |
|---|---|
| `NOVRIN_DATA=<folder>` | keeps the list of backups there |
| `NOVRIN_DEMO=1` | keeps everything in a temporary folder of its own, with invented files |
| `NOVRIN_SNAPSHOT=<file.png>` | draws the window into a file and quits; for `NOVRIN_SCENE` see `Demo.swift`; `NOVRIN_SIZE` is `1200x740` or `smallest`, `NOVRIN_LOOK` is `light` or `dark` |
| `NOVRIN_SELFTEST=<empty folder>` | drives the app with invented files through its buttons, fields, menus and keys, damages a backup, quits in the middle of one, and ends with code 0 when all was right. Real mouse clicks are not in it |
| `BACKUP_SPEED=<folder> swift test --filter SpeedTests` | measures the speed with invented files |
