# Changelog

## 0.1.0

First version, for Macs with Apple silicon and macOS 14 or later.

- Encrypted backups of the folders you pick, to another disk, folder or connected server; file names are encrypted too.
- Every backup keeps its own date; unchanged content is stored once; old dates are thinned by a rule you can read and change.
- A recovery sheet with a code, to print or save. Without password and code nobody can open the backup.
- Restore by date or by name, one file or everything, with a look before; nothing is replaced without asking.
- Restore tests of a sample or of everything, after backups and by schedule; damage is named file by file, and the next backup saves again what is still on the Mac.
- By hand, every hour, day or week, or when the disk is connected, while the app is open.
- A second reader in Python, written only from the description of the format.
- Not signed, so macOS blocks it the first time; see the README.
- Not tried on Intel, on other Macs, or with real external disks, servers or iCloud folders yet.
