# Novrin Backup: design

Copies the folders you pick, encrypted, to another disk, folder or server folder; keeps earlier states; brings files back; and tests that this works. Mac first. The format is written down here so that anybody can write a second reader.

**What it is not.** One backup is not enough, and this app does not replace Time Machine: it saves the folders you pick, not macOS, not apps and settings as a whole, and it cannot set up a Mac again.

## Words

| Word | Meaning |
|---|---|
| backup | the folder at the target that this app made, for example `Novrin Backup` on a disk |
| plan | what the app remembers about one backup: folders, place, times, rule |
| state | everything the picked folders held at one time |
| block | up to 1 MiB (1,048,576 bytes) of content; the unit that is stored once |
| pack | a file at the target with many blocks |
| listing | the encoded content of one folder: names, properties and which blocks |

## What the encryption protects, and what not

Protected against somebody who has the disk, or can read and change the server folder, but does not know the password:

- They cannot read contents, names, sizes of single files, dates, folder structure, or the paths of the picked folders.
- They cannot change anything without it being noticed when it is read. A block moved to another place does not open.
- They cannot find out whether a file they know is in the backup by comparing fingerprints: fingerprints are keyed, and are inside the encrypted part.

Not protected:

- **They can see** that this is a Novrin Backup, how much is in it, when something was written, how many states there are, and how much each backup added.
- **They can delete or destroy it**, or put back an older copy of the whole folder. Encryption does not prevent that. The app remembers which states it made and says so when one is missing.
- **A weak password can be guessed** by trying. Each try costs 1,000,000 rounds of PBKDF2, which makes it slow, not impossible.
- **Changing the password** does not help against somebody who copied the backup earlier and knows the old one: the key inside stays the same.
- **This Mac.** Whoever can use your account while the app is open can read your originals anyway. The app's own folder (only for your account) holds the paths of folders and of files with problems in plain text. While a file is looked at, it lies there too, until the view is closed.
- Whoever has the recovery sheet can open the backup.
- **Without the password and without a recovery sheet nobody can open it**, also not the makers of the app.

## Encryption

Only Apple's CryptoKit and CommonCrypto. Nothing of our own.

1. A new backup gets a random **main key** of 32 bytes. It never changes.
2. The password (Unicode NFC, UTF-8) goes through PBKDF2-HMAC-SHA512 with a random salt of 32 bytes and a stored number of rounds (1,000,000 for new backups; more than 100,000,000 is refused). The result, 32 bytes, wraps the main key with AES-256-GCM. PBKDF2 is the only slow derivation Apple offers; it costs an attacker with graphics cards less than Argon2 would.
3. From the main key HKDF-SHA256 makes separate keys, each 32 bytes, with an empty salt and as info the ASCII text `novrin-backup/1/` and the purpose: `block-id`, `pack`, `state`.
4. Every pack and every state has a random **salt** of 32 bytes and with it a **key of its own**: HKDF-SHA256 with the `pack` or `state` key as input, the salt as salt and the info `novrin-backup/1/file`. Inside one file nonces are counted, so that no nonce is ever used twice with one key. The name of the file is its salt in hex.
5. A block's **ID** is HMAC-SHA256 with the `block-id` key over its plain content. After opening a block the reader works its ID out again.

Recovery sheet: 20 random bytes as 32 letters of Crockford's base 32 (`0123456789ABCDEFGHJKMNPQRSTVWXYZ`, first bit first), and 4 more to notice typing errors: the first 20 bits of SHA-256 of the 32 letters as ASCII. The 32 letters (without the 4) are used just like a password, in a slot of their own. A new sheet makes the old one useless, for this folder and not for earlier copies of it, but only once the user has said that the new one is printed or saved: until then both slots are there.

## Format, version 1

All numbers are little-endian. `bytes` means u32 length, then that many bytes. `ids` means u32 count, then 32 bytes each. AES-256-GCM everywhere, tag of 16 bytes behind the ciphertext.

```
Novrin Backup/
  READ ME.txt              plain words, not needed for reading
  keys                     the wrapped main key
  keys-copy                the same once more
  packs/ab/ab12….pack      ab are the first two letters of the name
  states/cd34….state
  lock                     only while something is written
```

The letters of a hex name are small. A name that ends in `.part` is unfinished and has no meaning. Anything else that is there is not from the app and is left alone.

### keys

```
"NVBKEYS1"                 8 bytes
id                         16 bytes, random, names this backup
count of slots             u8
each slot:
  kind                     u8   1 password, 2 recovery sheet
  derivation               u32  1 = PBKDF2-HMAC-SHA512
  rounds                   u32
  salt                     32 bytes
  nonce                    12 bytes, random
  wrapped main key         32 + 16 bytes; additional data: "NVBKEYS1", id, and this slot from kind to salt
SHA-256 of all before      32 bytes; only to tell damage from a wrong password
```

Each writing of a slot has a new salt, so its key is used once. There can be several slots of one kind: a new password or code is first added to both copies, and only then is the old one taken out. If that breaks off, the old one still works. If the two copies differ and both are whole, a password that opens either of them is right.

### Pack

```
"NVBPACK1"                 8 bytes
salt                       32 bytes
blocks                     each: ciphertext and tag, one after the other
directory                  ciphertext and tag
length of the directory    u32, with its tag
"NVBPEND1"                 8 bytes
```

Nonce: u32 0, u64 number of the block in the pack, from 0. For the directory: u32 1, u64 0. Additional data: `NVBPACK1`. The plain directory:

```
kind                       u8   1 contents, 2 listings
count                      u32
each block:  ID            32 bytes
             length        u32, plain (without tag)
```

The size of the file must be exactly the sum of its parts. So every byte is covered: by a comparison, by a tag, or by the key that depends on it. The same block may be in two packs; both are right. A pack is closed when it has 32 MiB or 20,000 blocks, so it can be one block larger than 32 MiB. The kind only keeps listings together for speed; a block may be found in a pack of either kind.

### State

```
"NVBSTAT1"                 8 bytes
salt                       32 bytes
ciphertext and tag         nonce 12 zero bytes; additional data "NVBSTAT1"
```

Plain:

```
version                    u8   1
started, finished          i64 each, milliseconds since 1970
files, bytes, added        u64 each: files and links; bytes in files, without attributes;
                           plain bytes of new blocks, those of listings too
count of folders           u32
each folder:  path         bytes, where it was on the Mac
              entry        as in a listing, with its length; always a folder
count of notes, all        u32; can be more than are listed
count of notes, listed     u32
each note:    path         bytes
              reason       u8
              words        bytes
```

Reasons: 1 not allowed, 2 only in iCloud, 3 changed while it was read (it is saved, but may be a mixture), 4 could not be read, 5 another disk, 6 not a file, folder or link, 7 the picked folder was not there.

### Listing

The content of a folder, cut into blocks like the content of a file:

```
version                    u8   1
count                      u32
each entry:  length        u32 of what follows
  kind                     u8   1 file, 2 folder, 3 link
  marks                    u8   bits: 1 = changed while read, 2 = was just changed (see “Unchanged”)
  name                     bytes, as on the disk
  mode                     u32  the 12 permission bits
  owner, group             u32 each
  flags                    u32  macOS's bits, only: 1 no dump, 2 locked, 4 append only, 8 opaque, 0x8000 hidden
  changed                  i64 seconds, u32 nanoseconds
  made                     i64 seconds, u32 nanoseconds
  properties changed       i64 seconds, u32 nanoseconds; 0 for folders
  number of the file       u64; 0 for folders
  size                     u64  of the content; 0 for folders and links
  content                  ids  of a file, or of the listing of a folder
  goes to                  bytes, for a link
  access list              bytes, macOS's text form, or empty
  count of attributes      u32
  each:  name              bytes
         form              u8   0: the value follows as bytes; 1: u64 size and ids
```

Every field is there for every kind, empty or 0 where it has no meaning. An empty folder has a listing with the count 0; a folder without a listing is damaged. A reader skips what is behind the known fields of an entry; behind a listing or a state there must be nothing. Entries are sorted by the bytes of their names. No name is empty, `.` or `..`, or has a `/` or a zero in it; a reader refuses such a listing.

## Making a backup

The originals are opened for reading only. The app asks macOS not to change their “last opened” time and not to fetch files that are only in iCloud. Links are saved as links and never followed. Folders are opened step by step from the picked folder (`openat`, no links), so a folder that is swapped meanwhile leads nowhere else.

**Not saved, and named in the state**: what may not be read, files that are only in iCloud, other disks inside a folder, pipes, sockets and devices. Left out without a note: what the user chose to leave out, the backup itself, and macOS's own folders `.Trashes`, `.Spotlight-V100`, `.fseventsd`, `.DocumentRevisions-V100`, `.TemporaryItems`. The attributes `com.apple.provenance` and `com.apple.macl` belong to macOS and are not saved.

**Changed while read.** Size, time of change and time of property change are compared before and after. If they differ, the file is read again, three times in all. After that the last reading is kept, marked and named: it may be a mixture.

**Unchanged.** A file whose content is not read again must have the same size, both times and number as in the last state, must not be marked, and all its blocks must be there. A file that had been changed less than 3 seconds before it was read is marked and read again the next time, because some disks count time in steps of 2 seconds. “Read every file again” ignores all this.

**A picked folder that is not there** (or goes away meanwhile) is named, and is not in the state; the others are saved. If none is there, no state is made.

**Order of writing.** Every file is written as `.part`, flushed to the disk itself (`F_FULLFSYNC`, where the server or disk cannot do that `fsync`), then renamed, then its folder is flushed.

1. Take the lock. Delete `.part` files that have the app's names.
2. Write packs. Nothing points to them yet.
3. Look whether all packs are still there and the lock is still ours.
4. Write the state.

So a state that is there is whole. A backup that was broken off leaves packs that no state needs; the next backup finds the blocks in them and goes on from there.

All work at the target goes through the one folder that was opened at the start, never again by its path. If the disk is pulled out, writing fails; it cannot land in a folder of the same name on another disk.

**Lock.** The file `lock` names the app that writes and is renewed every minute. An app takes over its own old lock at once, and a foreign one after an hour without a sign of life, measured by the clock of the target. Before the state is written and before anything is deleted the app looks whether the lock is still its own. Two Macs on one server folder that take over at the very same moment are not fully excluded; use a folder for each Mac.

## Thinning

The rule: keep every state of the last *48 hours*, then the last one of each day for *30 days*, of each week for *52 weeks*, and of each month *for ever* (or a number of months). The user can change all four numbers or switch thinning off. Always kept: the newest state, and for every folder the newest state that has it, so that a folder that is missing for a while does not vanish from the backup.

Order:

1. Take the lock. Delete the states that the rule does not keep; flush.
2. Read all remaining states and all their listings from the disk, and note every block they need. **If one of them cannot be read, stop here and delete no pack.**
3. Of packs that are needed only in part (less than half), write the needed blocks into new packs; flush.
4. Delete the packs that nothing needs and those that were rewritten.

A crash at any point leaves states that are whole; what is left over goes the next time. Only files whose names have exactly the app's form are ever deleted, and a pack only when its directory opened with the key of this backup.

If a state is missing that the app did not delete, also one that went away while the backup was running, nothing is deleted until the user has said that they know: the state may come back. A pack that is about to go does not count as the other copy of a block.

A backup that is opened anew (another Mac, or taken out of the list) starts with thinning off, because the rule is not written in the backup.

## Restoring

- Into a folder the user picks. Each file is written under a temporary name, and gets its real name only when all its blocks were right, and only if nothing has that name (`RENAME_EXCL`).
- If something is there, the app asks: keep both (the restored one gets “(restored)” in its name), leave it, or, only for files, replace; the replaced file goes to the Trash, and only if it is still the one that was there at the start. Without a Trash nothing is replaced.
- A file with a damaged block is not written at all, but named.
- Times, permissions, access lists, attributes, flags are put back. Owner and group only as far as macOS allows a normal user; if the owner cannot be put back, the marks “run as owner/group” are dropped. Files with several names (hard links) come back as separate files. Holes in sparse files come back as holes where possible.
- Names that differ only in capitals, on a disk that takes them as equal, get a number.

## Restore tests

- *Sample*: after a backup up to 200 files chosen by chance, half of them from what is new, up to 512 MB; on schedule from any state. For each file the way from the state through all listings to its blocks is read from the target again, opened, and compared: with the file on the Mac, byte for byte, if that has not changed since; otherwise with the fingerprint made when it was saved. The result says how many of each. Larger files are only in the full test, and the result says so.
- *Everything*: every byte of every pack, both copies of the keys, every state and every listing.
- The app asks macOS to read from the disk and not from memory (`F_NOCACHE`); what a disk or server has in a memory of its own cannot be ruled out.
- The word “checked” is only used for what was read back. A backup by itself is called “saved”.

**Damage.** The app names every file in every state that needs a block that is damaged or missing. Such a block counts as not there: if the file is still on the Mac, the next backup reads it again and stores the block anew, and the old states are whole again too. A damaged folder listing is different: an old state gets it back only if it comes out exactly the same, otherwise that folder stays lost in the old state and is named. Damaged packs are not deleted.

## In the app's own folder

`~/Library/Application Support/Novrin Backup`: the plans, the last results, and for each backup a copy of the directories of all packs and of the list of states, encrypted with a key made from the main key (`cache`). It only saves time: whether a pack is there and has the right size is looked up each time, and its content is checked when read. If it is damaged or gone it is made again.

The password is kept only in memory, as the main key, while the app is open. With the switch “Keep the password in the Keychain”, off at first, it is put in the login Keychain.

## Times

Hourly, daily or weekly at a time, or when the disk is connected; only while the app is open. A time that was missed is made up for when the app is open again and the place is there. After a try that failed or was stopped it waits 30 minutes; after a test that failed or was stopped, 6 hours. When something is due the app first looks whether the place is there; a place that is not connected is a warning, not a failure. Nothing starts by itself while a sheet about the password or the recovery code is open, or while the backup is locked; a disk that was connected meanwhile is remembered, and the backup starts afterwards. A last backup dated in the future (a wrong clock) counts as none.

Quitting stops a running backup, test or restore between two blocks and waits for it. What a stopped backup had already written is used by the next one or cleaned up by the thinning.

A damaged pack is written anew by the thinning once everything damaged in it is whole elsewhere or no longer needed; one whose directory does not open is never deleted, so it stays named. Damage stays named until it is over, not only until the next good sample. A block marked as damaged is tried again when nothing else has it, and a full test takes back marks that are no longer true (a bad cable).

Warnings: last backup older than the user's limit (7 days at first), or dated in the future, place missing, disk full or nearly full, files not saved, states missing, damage.

## The window

- **Backup**: each plan with its last state, warnings, last test, folders and what was not saved. **Restore**: dates, folders, search, look at a file, bring back. **Tests**. **Settings**.
- What is brought back is taken from the list as it is on the screen now: after choosing another date the old list is emptied at once, so that a file of the date before cannot be brought back by mistake.
- While something is brought back, nothing is thinned out.
- Keychain, Trash, login item and file dialogs are behind one small type (`Outside`), so that trials and tests use invented ones. A debug build does not start without a folder of its own.

## Later

Compression; blocks cut by content, so that a change at the start of a file does not store all of it again; hard links; a second Mac on the same backup; other systems; notices outside the window.
