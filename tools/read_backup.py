#!/usr/bin/python3
"""A second reader for Novrin Backup, format version 1.

Written only from docs/design.md, without looking at the app, so that a
difference between the two shows a mistake in one of them or in the document.
It needs nothing but Python 3.9. It never writes to the backup.

  read_backup.py BACKUP --states
  read_backup.py BACKUP --state NAME|newest --to NEW_FOLDER
  read_backup.py BACKUP --state NAME|newest --describe
  read_backup.py BACKUP --check
  read_backup.py --self-test

The password is taken from BACKUP_PASSWORD, or asked for. With --recovery it is
the code from the recovery sheet.
Exit codes: 0 all right, 1 something is damaged, 2 wrong password or cannot start.
"""

import argparse
import contextlib
import datetime
import functools
import getpass
import hashlib
import hmac
import io
import json
import os
import re
import shutil
import stat
import struct
import sys
import tempfile
import time
import unicodedata
from types import SimpleNamespace

MIB = 1 << 20
FILE, FOLDER, LINK = 1, 2, 3
PASSWORD_SLOT, RECOVERY_SLOT = 1, 2
CONTENTS_PACK, LISTINGS_PACK = 1, 2
PURPOSE = b"novrin-backup/1/"
LETTERS = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"


class Damage(Exception):
    """Something in the backup is not as the document says."""


class Stop(Exception):
    """We cannot go on at all: one line for the user, exit code 2."""


# ---------------------------------------------------------------- AES-256-GCM

def make_sbox():
    # Walk through all non-zero field elements with 3 as generator; q is always
    # the inverse of p.
    box = [0] * 256
    p = q = 1
    while True:
        p ^= (p << 1) ^ (0x11B if p & 0x80 else 0)
        p &= 0xFF
        q ^= q << 1
        q ^= q << 2
        q ^= q << 4
        q &= 0xFF
        if q & 0x80:
            q ^= 0x09
        x = q ^ (q << 1 | q >> 7) ^ (q << 2 | q >> 6) ^ (q << 3 | q >> 5) ^ (q << 4 | q >> 4)
        box[p] = (x ^ 0x63) & 0xFF
        if p == 1:
            break
    box[0] = 0x63
    return bytes(box)


SBOX = make_sbox()
SBOX_TWICE = bytes(((s << 1) ^ (0x11B if s & 0x80 else 0)) & 0xFF for s in SBOX)


def expand_key(key):
    words = [key[i:i + 4] for i in range(0, 32, 4)]
    rcon = 1
    for i in range(8, 60):
        w = words[-1]
        if i % 8 == 0:
            w = (w[1:] + w[:1]).translate(SBOX)
            w = bytes([w[0] ^ rcon]) + w[1:]
            rcon <<= 1
        elif i % 8 == 4:
            w = w.translate(SBOX)
        words.append(bytes(a ^ b for a, b in zip(words[-8], w)))
    return b"".join(words)


def encrypt_planes(round_keys, planes, count):
    """AES on `count` blocks at once.

    planes[i] holds byte i of every block. So each step is one bytes.translate
    or one XOR of two long integers, which Python does in C. That is much faster
    than going block by block.
    """
    number = int.from_bytes
    ones = number(b"\x01" * count, "little")
    keys = [k * ones for k in round_keys]
    state = [(number(planes[i], "little") ^ keys[i]).to_bytes(count, "little") for i in range(16)]
    for r in range(1, 15):
        # ShiftRows: row n of column c comes from column c + n.
        shifted = [state[(i + 4 * (i % 4)) % 16] for i in range(16)]
        once = [number(p.translate(SBOX), "little") for p in shifted]
        k = keys[16 * r:16 * r + 16]
        if r == 14:  # the last round has no MixColumns
            return [(once[i] ^ k[i]).to_bytes(count, "little") for i in range(16)]
        twice = [number(p.translate(SBOX_TWICE), "little") for p in shifted]
        state = []
        for c in range(0, 16, 4):
            whole = once[c] ^ once[c + 1] ^ once[c + 2] ^ once[c + 3]
            for i in range(4):
                a, b = c + i, c + (i + 1) % 4
                # 2a + 3b + the other two
                state.append((whole ^ once[a] ^ twice[a] ^ twice[b] ^ k[a]).to_bytes(count, "little"))


class Gcm:
    """AES-256-GCM with nonces of 12 bytes and the tag behind the ciphertext."""

    def __init__(self, key):
        self.round_keys = expand_key(key)
        zero = encrypt_planes(self.round_keys, [b"\0"] * 16, 1)
        power = int.from_bytes(b"".join(zero), "big")
        # tables[i][b] is byte b at place i, multiplied by the hash key.
        self.tables = []
        for _ in range(16):
            table = [0] * 256
            for bit in range(7, -1, -1):
                table[1 << bit] = power
                power = (power >> 1) ^ (0xE1 << 120 if power & 1 else 0)
            for b in range(1, 256):
                table[b] = table[b & (b - 1)] ^ table[b & -b]
            self.tables.append(table)

    def keystream(self, nonce, count, first=1):
        """First the block that masks the tag, then those for the content."""
        counters = struct.pack(">%dI" % count, *range(first, first + count))
        planes = [bytes([b]) * count for b in nonce] + [counters[i::4] for i in range(4)]
        stream = bytearray(16 * count)
        for i, plane in enumerate(encrypt_planes(self.round_keys, planes, count)):
            stream[i::16] = plane
        return bytes(stream)

    def ghash(self, extra, cipher):
        data = b"".join((extra, bytes(-len(extra) % 16), cipher, bytes(-len(cipher) % 16),
                         struct.pack(">QQ", 8 * len(extra), 8 * len(cipher))))
        t0, t1, t2, t3, t4, t5, t6, t7, t8, t9, ta, tb, tc, td, te, tf = self.tables
        number = int.from_bytes
        y = 0
        for i in range(0, len(data), 16):
            a, b, c, d, e, f, g, h, j, k, l, m, n, o, p, q = (
                y ^ number(data[i:i + 16], "big")).to_bytes(16, "big")
            y = (t0[a] ^ t1[b] ^ t2[c] ^ t3[d] ^ t4[e] ^ t5[f] ^ t6[g] ^ t7[h]
                 ^ t8[j] ^ t9[k] ^ ta[l] ^ tb[m] ^ tc[n] ^ td[o] ^ te[p] ^ tf[q])
        return y

    def _tag(self, stream, extra, cipher):
        return (self.ghash(extra, cipher) ^ int.from_bytes(stream[:16], "big")).to_bytes(16, "big")

    def _xor(self, stream, data):
        a = int.from_bytes(stream[16:16 + len(data)], "little") ^ int.from_bytes(data, "little")
        return a.to_bytes(len(data), "little")

    def seal(self, nonce, plain, extra):  # only the self-test needs this
        stream = self.keystream(nonce, 1 + (len(plain) + 15) // 16)
        cipher = self._xor(stream, plain)
        return cipher + self._tag(stream, extra, cipher)

    def open(self, nonce, sealed, extra):
        if len(sealed) < 16:
            raise Damage("too short for a tag")
        cipher, tag = sealed[:-16], sealed[-16:]
        stream = self.keystream(nonce, 1 + (len(cipher) + 15) // 16)
        if not hmac.compare_digest(tag, self._tag(stream, extra, cipher)):
            raise Damage("does not open with the key (changed or damaged)")
        return self._xor(stream, cipher)


def hkdf(key, salt, info, length=32):
    # An empty salt gives the same as 32 zero bytes, because HMAC pads its key.
    inner = hmac.new(salt, key, hashlib.sha256).digest()
    out = last = b""
    i = 1
    while len(out) < length:
        last = hmac.new(inner, last + info + bytes([i]), hashlib.sha256).digest()
        out += last
        i += 1
    return out[:length]


@functools.lru_cache(maxsize=32)
def file_cipher(purpose_key, salt):
    # Kept for a while, because many blocks in a row come from the same pack.
    return Gcm(hkdf(purpose_key, salt, PURPOSE + b"file"))


# ------------------------------------------------------- reading plain numbers

class Cursor:
    def __init__(self, data):
        self.data, self.at = data, 0

    def take(self, count):
        if count > len(self.data) - self.at:
            raise Damage("ends too early")
        self.at += count
        return self.data[self.at - count:self.at]

    def number(self, form):
        return struct.unpack("<" + form, self.take(struct.calcsize("<" + form)))[0]

    def u8(self): return self.number("B")
    def u32(self): return self.number("I")
    def u64(self): return self.number("Q")
    def i64(self): return self.number("q")
    def bytes(self): return self.take(self.u32())
    def time(self): return [self.i64(), self.u32()]

    def ids(self):
        joined = self.take(32 * self.u32())
        return [joined[i:i + 32] for i in range(0, len(joined), 32)]

    def finish(self):
        if self.at != len(self.data):
            raise Damage("has bytes behind its end")


def parse_entry(cursor):
    c = Cursor(cursor.take(cursor.u32()))
    e = SimpleNamespace()
    e.kind, e.marks, e.name, e.mode = c.u8(), c.u8(), c.bytes(), c.u32()
    if e.kind not in (FILE, FOLDER, LINK):
        raise Damage("has an entry of the unknown kind %d" % e.kind)
    e.owner, e.group, e.flags = c.u32(), c.u32(), c.u32()
    e.changed, e.made, e.properties_changed = c.time(), c.time(), c.time()
    e.number, e.size = c.u64(), c.u64()
    e.content, e.goes_to, e.access_list = c.ids(), c.bytes(), c.bytes()
    e.attributes = []
    for _ in range(c.u32()):
        name, form = c.bytes(), c.u8()
        if form == 0:
            e.attributes.append((name, c.bytes(), None, None))
        elif form == 1:
            e.attributes.append((name, None, c.u64(), c.ids()))
        else:
            raise Damage("has an attribute of the unknown form %d" % form)
    # What is left in c is from a later version of the app; the document says to skip it.
    return e


def bad_name(name):
    return name in (b"", b".", b"..") or b"/" in name or b"\0" in name


def parse_listing(data):
    c = Cursor(data)
    version = c.u8()
    if version != 1:
        raise Damage("has the unknown version %d" % version)
    entries = [parse_entry(c) for _ in range(c.u32())]
    c.finish()
    for e in entries:
        # This is what keeps a made-up backup from writing outside the target.
        if bad_name(e.name):
            raise Damage("has the forbidden name '%s'" % show(e.name))
    return entries


def parse_state(data):
    c = Cursor(data)
    version = c.u8()
    if version != 1:
        raise Damage("has the unknown version %d" % version)
    s = SimpleNamespace()
    s.started, s.finished = c.i64(), c.i64()
    s.files, s.bytes, s.added = c.u64(), c.u64(), c.u64()
    s.folders = [(c.bytes(), parse_entry(c)) for _ in range(c.u32())]
    s.notes_all = c.u32()
    s.notes = [(c.bytes(), c.u8(), c.bytes()) for _ in range(c.u32())]
    c.finish()
    return s


def show(name):
    """Bytes as text that stays on one line and cannot steer the terminal."""
    text = name.decode("utf-8", "backslashreplace")
    return "".join(ch if ch.isprintable() else ascii(ch)[1:-1] for ch in text)


def show_time(seconds):
    try:
        moment = datetime.datetime(1970, 1, 1) + datetime.timedelta(milliseconds=seconds)
        return moment.isoformat() + "Z"
    except OverflowError:
        return "%d milliseconds since 1970" % seconds


def note(text):
    print("note: " + text, file=sys.stderr)


# ----------------------------------------------------------------------- keys

def to_letters(number, count):
    return "".join(LETTERS[number >> 5 * i & 31] for i in range(count - 1, -1, -1))


def check_letters(letters):
    first = int.from_bytes(hashlib.sha256(letters.encode("ascii")).digest()[:3], "big")
    return to_letters(first >> 4, 4)  # the first 20 of these 24 bits


def recovery_secret(code):
    code = re.sub(r"[\s-]", "", code).upper()
    code = code.replace("O", "0").replace("I", "1").replace("L", "1")
    if len(code) != 36 or any(ch not in LETTERS for ch in code):
        raise Stop("a recovery code has 36 letters and digits (never U)")
    if check_letters(code[:32]) != code[32:]:
        raise Stop("the recovery code has a typing error")
    return code[:32].encode("ascii")


def password_secret(password):
    try:
        return unicodedata.normalize("NFC", password).encode("utf-8")
    except UnicodeEncodeError:
        raise Stop("the password is not valid UTF-8")


def parse_keys(data):
    if len(data) < 32 or hashlib.sha256(data[:-32]).digest() != data[-32:]:
        raise Damage("damaged (the checksum is wrong)")
    c = Cursor(data[:-32])
    if c.take(8) != b"NVBKEYS1":
        raise Damage("not a keys file of version 1")
    keys = SimpleNamespace(id=c.take(16), slots=[])
    for _ in range(c.u8()):
        start = c.at
        slot = SimpleNamespace(kind=c.u8(), derivation=c.u32(), rounds=c.u32(), salt=c.take(32))
        slot.extra = b"NVBKEYS1" + keys.id + c.data[start:c.at]
        slot.nonce, slot.wrapped = c.take(12), c.take(48)
        keys.slots.append(slot)
    c.finish()
    return keys


def slot_oddity(slot):
    if slot.kind not in (PASSWORD_SLOT, RECOVERY_SLOT):
        return "has a slot of the unknown kind %d" % slot.kind
    if slot.derivation != 1:
        return "has a slot with the unknown derivation %d" % slot.derivation
    if not 1 <= slot.rounds <= 100000000:
        return "has a slot with %d rounds, refused" % slot.rounds
    return None


@functools.lru_cache(maxsize=8)
def derive(secret, salt, rounds):
    # Kept, because the two copies normally have the same slots and this is slow.
    return hashlib.pbkdf2_hmac("sha512", secret, salt, rounds, 32)


def unwrap(keys, kind, secret):
    for slot in keys.slots:
        if slot.kind == kind and not slot_oddity(slot):
            try:
                return Gcm(derive(secret, slot.salt, slot.rounds)).open(slot.nonce, slot.wrapped, slot.extra)
            except Damage:
                pass  # a wrong password looks the same
    return None


# --------------------------------------------------------------------- backup

def read_file(path, most=-1):
    try:
        with open(path, "rb") as f:
            return f.read(most)
    except OSError as error:
        raise Damage("cannot be read (%s)" % error.strerror)


class Backup:
    def __init__(self, folder, kind, secret, out):
        self.folder, self.out = os.fsencode(folder), out
        self.problems = []
        self.places = {}  # block ID -> every place where it is
        self.main_key = self.unlock(kind, secret)
        if self.main_key:
            self.block_key, self.pack_key, self.state_key = (
                hkdf(self.main_key, b"", PURPOSE + p) for p in (b"block-id", b"pack", b"state"))

    def problem(self, text):
        self.problems.append(text)
        print(text, file=self.out, flush=True)

    def path(self, *parts):
        return os.path.join(self.folder, *parts)

    # --- keys

    def unlock(self, kind, secret):
        names = (b"keys", b"keys-copy")
        if not any(os.path.lexists(self.path(n)) for n in names):
            raise Stop("this is not a Novrin Backup (it has no keys file)")
        whole = {}
        for name in names:
            try:
                keys = whole[name] = parse_keys(read_file(self.path(name), 100000))
            except Damage as error:
                self.problem("%s: %s" % (show(name), error))
                continue
            for oddity in filter(None, map(slot_oddity, keys.slots)):
                self.problem("%s: %s" % (show(name), oddity))
        if not whole:
            return None
        found = {name: unwrap(keys, kind, secret) for name, keys in whole.items()}
        mains = {main for main in found.values() if main}
        if not mains:
            raise Stop("wrong password" if kind == PASSWORD_SLOT else "this recovery code does not open the backup")
        for name, main in found.items():
            # Allowed after a password change that was broken off, but then one
            # of the two copies is of no use to this user.
            if not main:
                self.problem("%s: is whole, but this password does not open it" % show(name))
        if len(mains) > 1:
            raise Stop("the two keys files hold different main keys")
        if len({keys.id for keys in whole.values()}) > 1:
            self.problem("keys and keys-copy name different backups")
        return mains.pop()

    # --- packs

    def listdir(self, *parts):
        try:
            return sorted(os.listdir(self.path(*parts)))
        except (FileNotFoundError, NotADirectoryError):
            return []
        except OSError as error:
            self.problem("%s: cannot be read (%s)" % (show(b"/".join(parts)), error.strerror))
            return []

    def pack_names(self):
        # Anything whose name has not exactly the app's form is not from the app.
        for two in self.listdir(b"packs"):
            if re.fullmatch(rb"[0-9a-f]{2}", two):
                for name in self.listdir(b"packs", two):
                    if re.fullmatch(rb"[0-9a-f]{64}\.pack", name) and name[:2] == two:
                        yield b"packs/" + two + b"/" + name

    def pack_cipher(self, name):
        return file_cipher(self.pack_key, bytes.fromhex(name[-69:-5].decode()))

    def pack_directory(self, name):
        """The blocks of a pack as (ID, place), a place being (pack, number, offset, length)."""
        try:
            with open(self.path(name), "rb") as f:
                size = f.seek(0, os.SEEK_END)
                if size < 40 + 12:
                    raise Damage("too short")
                f.seek(0)
                head = f.read(40)
                f.seek(size - 12)
                tail = f.read(12)
                length = struct.unpack("<I", tail[:4])[0]
                if head[:8] != b"NVBPACK1" or tail[4:] != b"NVBPEND1":
                    raise Damage("the beginning or the end is wrong")
                if head[8:].hex().encode() != name[-69:-5]:
                    raise Damage("the salt is not the one in the name")
                if length > size - 52:
                    raise Damage("the length of the directory is wrong")
                f.seek(size - 12 - length)
                sealed = f.read(length)
        except OSError as error:
            raise Damage("cannot be read (%s)" % error.strerror)
        try:
            c = Cursor(self.pack_cipher(name).open(struct.pack("<IQ", 1, 0), sealed, b"NVBPACK1"))
            kind = c.u8()
            if kind not in (CONTENTS_PACK, LISTINGS_PACK):
                raise Damage("has the unknown kind %d" % kind)
            blocks, offset = [], 40
            for number in range(c.u32()):
                block_id, plain = c.take(32), c.u32()
                if plain > MIB:
                    raise Damage("has a block of more than 1 MiB")
                blocks.append((block_id, (name, number, offset, plain)))
                offset += plain + 16
            c.finish()
        except Damage as error:
            raise Damage("the directory %s" % error)
        if offset != size - 12 - length:
            raise Damage("the size of the file is not the sum of its parts")
        return blocks

    def read_block(self, block_id, place):
        name, number, offset, length = place
        try:
            with open(self.path(name), "rb") as f:
                f.seek(offset)
                sealed = f.read(length + 16)
        except OSError as error:
            raise Damage("cannot be read (%s)" % error.strerror)
        plain = self.pack_cipher(name).open(struct.pack("<IQ", 0, number), sealed, b"NVBPACK1")
        if hmac.new(self.block_key, plain, hashlib.sha256).digest() != block_id:
            raise Damage("does not have the content that its ID says")
        return plain

    def find_blocks(self):
        for name in self.pack_names():
            try:
                for block_id, place in self.pack_directory(name):
                    self.places.setdefault(block_id, []).append(place)
            except Damage as error:
                self.problem("%s: %s" % (show(name), error))

    def content(self, ids, size=None):
        """The blocks one after the other; at the end their sum must be `size`."""
        total = 0
        for block_id in ids:
            reason = "is missing"
            for place in self.places.get(block_id, []):
                try:
                    plain = self.read_block(block_id, place)
                    break
                except Damage as error:
                    reason = str(error)  # the same block may be in another pack too
            else:
                raise Damage("block %s… %s" % (block_id.hex()[:12], reason))
            total += len(plain)
            yield plain
        if size is not None and total != size:
            raise Damage("has %d bytes instead of %d" % (total, size))

    def listing(self, ids):
        try:
            return parse_listing(b"".join(self.content(ids)))
        except Damage as error:
            raise Damage("the listing: %s" % error)

    # --- states

    def state_names(self):
        return [n[:-6].decode() for n in self.listdir(b"states") if re.fullmatch(rb"[0-9a-f]{64}\.state", n)]

    def state(self, name):
        data = read_file(self.path(b"states", name.encode() + b".state"))
        if data[:8] != b"NVBSTAT1":
            raise Damage("the beginning is wrong")
        if data[8:40].hex() != name:
            raise Damage("the salt is not the one in the name")
        return parse_state(file_cipher(self.state_key, data[8:40]).open(bytes(12), data[40:], b"NVBSTAT1"))

    def states(self):
        """All states that can be read, oldest first."""
        found = []
        for name in self.state_names():
            try:
                found.append((name, self.state(name)))
            except Damage as error:
                self.problem("states/%s.state: %s" % (name, error))
        return sorted(found, key=lambda pair: (pair[1].started, pair[1].finished, pair[0]))

    # --- writing out

    def restore(self, e, path, shown):
        """Every problem is named, and the rest is still written."""
        try:
            if e.kind == FILE:
                self.restore_file(e, path)
            elif e.kind == LINK:
                os.symlink(e.goes_to, path)
                if hasattr(os, "lchmod"):
                    os.lchmod(path, e.mode & 0o7777)
            else:
                # mkdir fails if anything has this name already, so we never
                # walk through a link that the backup itself brought.
                os.mkdir(path, 0o700)
                try:
                    for child in self.listing(e.content):
                        self.restore(child, path + b"/" + child.name, shown + b"/" + child.name)
                finally:
                    # Only now: a folder may be closed even for its owner.
                    os.chmod(path, e.mode & 0o7777)
        except Damage as error:
            self.problem("%s: %s" % (show(shown), error))
        except (OSError, ValueError) as error:
            self.problem("%s: not written completely (%s)" % (show(shown), getattr(error, "strerror", None) or error))

    def restore_file(self, e, path):
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        try:
            with open(fd, "wb") as f:
                for block in self.content(e.content, e.size):
                    f.write(block)
                f.flush()
                os.fchmod(f.fileno(), e.mode & 0o7777)  # last, because writing takes away setuid
        except Damage:
            os.unlink(path)  # half a file would look like a whole one
            raise
        except OSError:
            if os.lstat(path).st_size != e.size:
                os.unlink(path)
            raise

    # --- describing

    def digest(self, ids, size, shown):
        total = hashlib.sha256()
        try:
            for block in self.content(ids, size):
                total.update(block)
            return total.hexdigest()
        except Damage as error:
            self.problem("%s: %s" % (show(shown), error))
            return None

    def describe(self, e, shown):
        d = {"kind": e.kind, "marks": e.marks, "name": e.name.hex(), "mode": e.mode,
             "owner": e.owner, "group": e.group, "flags": e.flags,
             "changed": e.changed, "made": e.made, "properties_changed": e.properties_changed,
             "number": e.number, "size": e.size,
             "access_list": e.access_list.decode("utf-8", "backslashreplace"), "attributes": {}}
        for name, value, size, ids in e.attributes:
            d["attributes"][name.decode("utf-8", "backslashreplace")] = (
                hashlib.sha256(value).hexdigest() if ids is None
                else self.digest(ids, size, shown + b", attribute " + name))
        if e.kind == FILE:
            d["sha256"] = self.digest(e.content, e.size, shown)
        elif e.kind == LINK:
            d["goes_to"] = e.goes_to.hex()
        else:
            try:
                d["children"] = [self.describe(c, shown + b"/" + c.name) for c in self.listing(e.content)]
            except Damage as error:
                self.problem("%s: %s" % (show(shown), error))
                d["children"] = None
        return d

    def describe_state(self, s):
        return {
            "started": s.started, "finished": s.finished,
            "files": s.files, "bytes": s.bytes, "added": s.added,
            "notes_all": s.notes_all,
            "notes": [{"path": path.hex(), "reason": reason, "words": words.decode("utf-8", "backslashreplace")}
                      for path, reason, words in s.notes],
            "folders": [dict(self.describe(e, path), path=path.hex()) for path, e in s.folders]}

    # --- checking

    def check(self):
        """Opens every block of every pack, then follows every state to its blocks."""
        if not self.main_key:
            return
        for name in self.pack_names():
            try:
                blocks = self.pack_directory(name)
            except Damage as error:
                self.problem("%s: %s" % (show(name), error))
                continue
            for block_id, place in blocks:
                try:
                    self.read_block(block_id, place)
                    # Only good blocks are remembered, so a file that needs a
                    # damaged one is named below.
                    self.places.setdefault(block_id, []).append(place)
                except Damage as error:
                    self.problem("%s: block %d %s" % (show(name), place[1], error))
        self.seen = {}  # folders found right already; most are the same in many states
        for name, s in self.states():
            before = len(self.problems)
            if s.notes_all < len(s.notes):
                self.problem("state %s: lists more notes than it counts" % name)
            for path, reason, _ in s.notes:
                if not 1 <= reason <= 7:
                    self.problem("state %s: unknown reason %d for %s" % (name, reason, show(path)))
            files = size = 0
            for path, e in s.folders:
                shown = b"state " + name[:12].encode() + b": " + path
                if e.kind != FOLDER:
                    self.problem("%s: is not a folder" % show(shown))
                if bad_name(e.name):
                    self.problem("%s: has the forbidden name '%s'" % (show(shown), show(e.name)))
                f, b = self.check_entry(e, shown)
                files, size = files + f, size + b
            # The document does not say what exactly is counted, so this is no problem.
            if len(self.problems) == before and (files, size) != (s.files, s.bytes):
                note("state %s says %d files with %d bytes; its listings have %d with %d"
                     % (name[:12], s.files, s.bytes, files, size))

    def check_blocks(self, ids, size, shown):
        missing = [i for i in ids if i not in self.places]
        if missing:
            self.problem("%s: needs block %s…, which is missing or damaged" % (show(shown), missing[0].hex()[:12]))
        elif sum(self.places[i][0][3] for i in ids) != size:
            self.problem("%s: its blocks do not add up to its size" % show(shown))

    def check_entry(self, e, shown):
        """Gives the number of files and their bytes."""
        def expect(right, text):
            if not right:
                self.problem("%s: %s" % (show(shown), text))
        expect(e.marks <= 3, "unknown marks")
        expect(e.mode <= 0o7777, "the mode has more than 12 bits")
        expect(all(t[1] < 10 ** 9 for t in (e.changed, e.made, e.properties_changed)), "a time has too many nanoseconds")
        expect(e.kind == LINK or not e.goes_to, "goes somewhere, but is not a link")
        expect(len({a[0] for a in e.attributes}) == len(e.attributes), "has an attribute twice")
        for name, _, size, ids in e.attributes:
            if ids is not None:
                self.check_blocks(ids, size, shown + b", attribute " + name)
        if e.kind == FILE:
            self.check_blocks(e.content, e.size, shown)
            return 1, e.size
        expect(e.size == 0, "has a size, but is not a file")
        if e.kind == LINK:
            expect(not e.content, "is a link, but has content")
            expect(e.goes_to and b"\0" not in e.goes_to, "is a link that goes nowhere")
            return 0, 0
        expect(e.number == 0 and e.properties_changed == [0, 0], "is a folder, but has a number or a time of property change")
        key = tuple(e.content)
        if key in self.seen:
            return self.seen[key]
        before = len(self.problems)
        files = size = 0
        try:
            children = self.listing(e.content)
        except Damage as error:
            self.problem("%s: %s" % (show(shown), error))
            return 0, 0
        names = [c.name for c in children]
        expect(names == sorted(set(names)), "its entries are not sorted, or a name is there twice")
        for c in children:
            f, b = self.check_entry(c, shown + b"/" + c.name)
            files, size = files + f, size + b
        if len(self.problems) == before:
            self.seen[key] = files, size
        return files, size


# ------------------------------------------------------------------- commands

def run(args):
    target = os.fsencode(args.to) if args.to is not None else None
    if target is not None:
        if os.path.lexists(target):
            raise Stop("the target folder exists already")
        inside = os.path.realpath(os.fsencode(args.backup))
        if os.path.commonpath([inside, os.path.realpath(target)]) == inside:
            raise Stop("the target folder must not be inside the backup")
    secret = os.environ.get("BACKUP_PASSWORD")
    if secret is None:
        secret = getpass.getpass("Recovery code: " if args.recovery else "Password: ")
    if args.recovery:
        kind, secret = RECOVERY_SLOT, recovery_secret(secret)
    else:
        kind, secret = PASSWORD_SLOT, password_secret(secret)

    backup = Backup(args.backup, kind, secret, sys.stdout if args.check else sys.stderr)
    if args.check:
        if os.path.lexists(backup.path(b"lock")):
            note("there is a lock; if the app is writing now, check again afterwards")
        backup.check()
        if not backup.problems:
            print("all right")
        return 1 if backup.problems else 0
    if not backup.main_key:
        raise Stop("both copies of the keys are damaged")
    if args.states:
        for name, s in backup.states():
            print(name, show_time(s.started), s.files, s.bytes, sep="\t")
        return 1 if backup.problems else 0

    if args.state == "newest":
        states = backup.states()
        if not states:
            raise Stop("there is no state that can be read")
        s = states[-1][1]
    elif args.state in backup.state_names():
        s = backup.state(args.state)
    else:
        raise Stop("there is no state with this name (see --states)")
    backup.find_blocks()
    if args.describe:
        print(json.dumps(backup.describe_state(s), indent=1))
    else:
        os.mkdir(target, 0o700)
        for i, (path, e) in enumerate(s.folders):
            backup.restore(e, target + b"/%d" % i, path)
    return 1 if backup.problems else 0


def main(argv):
    parser = argparse.ArgumentParser(description="Independent reader for Novrin Backup, format version 1.")
    parser.add_argument("backup", nargs="?", help="the backup folder")
    what = parser.add_mutually_exclusive_group(required=True)
    what.add_argument("--states", action="store_true", help="list the states, oldest first")
    what.add_argument("--state", metavar="NAME", help='a name from --states, or "newest"')
    what.add_argument("--check", action="store_true", help="verify every byte")
    what.add_argument("--self-test", action="store_true", help="test this program itself")
    how = parser.add_mutually_exclusive_group()
    how.add_argument("--to", metavar="FOLDER", help="write the state into this new folder")
    how.add_argument("--describe", action="store_true", help="print the state as JSON")
    parser.add_argument("--recovery", action="store_true", help="use the code from the recovery sheet")
    args = parser.parse_args(argv)
    if args.self_test:
        return self_test()
    if args.backup is None:
        parser.error("which backup folder?")
    if (args.state is not None) != (args.to is not None or args.describe):
        parser.error("--state goes with --to or --describe")
    try:
        return run(args)
    except Damage as error:
        print("error: the state %s" % error, file=sys.stderr)
        return 1
    except Stop as error:
        print("error: %s" % error, file=sys.stderr)
        return 2
    except OSError as error:
        print("error: %s" % error, file=sys.stderr)
        return 2


# ------------------------------------------------------------------ self-test

def expect(right, what):
    # Not `assert`, which python -O leaves out.
    if not right:
        raise SystemExit("self-test FAILED: " + what)


def test_ciphers():
    unhex = bytes.fromhex
    planes = [bytes([17 * i]) for i in range(16)]
    expect(b"".join(encrypt_planes(expand_key(bytes(range(32))), planes, 1))
           == unhex("8ea2b7ca516745bfeafc49904b496089"), "AES-256, FIPS 197 C.3")

    # McGrew and Viega, "The Galois/Counter Mode of Operation", test cases 13 to 16.
    key = unhex("feffe9928665731c6d6a8f9467308308") * 2
    nonce = unhex("cafebabefacedbaddecaf888")
    plain = unhex("d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72"
                  "1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b391aafd255")
    cipher = unhex("522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa"
                   "8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f662898015ad")
    extra = unhex("feedfacedeadbeeffeedfacedeadbeefabaddad2")
    cases = [
        (bytes(32), bytes(12), b"", b"", b"", "530f8afbc74536b9a963b4f1c4cb738b"),
        (bytes(32), bytes(12), bytes(16), b"", unhex("cea7403d4d606b6e074ec5d3baf39d18"),
         "d0d1c8a799996bf0265b98b5d48ab919"),
        (key, nonce, plain, b"", cipher, "b094dac5d93471bdec1a502270e3cc6c"),
        (key, nonce, plain[:60], extra, cipher[:60], "76fc6ece0f4e1768cddf8853bb2d551b")]
    for number, (k, n, p, a, c, tag) in enumerate(cases, 13):
        gcm = Gcm(k)
        expect(gcm.seal(n, p, a) == c + unhex(tag), "GCM test case %d, closing" % number)
        expect(gcm.open(n, c + unhex(tag), a) == p, "GCM test case %d, opening" % number)
        for sealed, more in ((c + bytes(16), a), (c + unhex(tag), a + b"x")):
            try:
                gcm.open(n, sealed, more)
            except Damage:
                continue
            expect(False, "GCM test case %d opened with a wrong tag" % number)
    print("AES-256-GCM: FIPS 197 C.3 and GCM test cases 13 to 16 right")

    # The vectors are short; here the counter goes over one and two bytes.
    gcm = Gcm(key)
    long = gcm.keystream(nonce, 65537)
    for i in (0, 254, 255, 256, 65534, 65535, 65536):
        expect(long[16 * i:16 * i + 16] == gcm.keystream(nonce, 1, 1 + i), "long key stream at block %d" % i)

    okm = unhex("3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")
    expect(hkdf(b"\x0b" * 22, bytes(range(13)), bytes(range(0xF0, 0xFA)), 42) == okm, "HKDF, RFC 5869 case 1")
    print("HKDF-SHA256: RFC 5869 case 1 right")

    sealed = gcm.seal(nonce, bytes(MIB), b"NVBPACK1")
    start = time.perf_counter()
    expect(gcm.open(nonce, sealed, b"NVBPACK1") == bytes(MIB), "a block of 1 MiB")
    print("speed: %d KB/s for a block of 1 MiB" % (MIB / 1000 / (time.perf_counter() - start)))


def u32(n): return struct.pack("<I", n)
def u64(n): return struct.pack("<Q", n)
def with_length(data): return u32(len(data)) + data
def with_count(ids): return u32(len(ids)) + b"".join(ids)


def made_entry(kind, name, mode, content=(), size=0, goes_to=b"", access=b"", attributes=(), behind=b""):
    number = 0 if kind == FOLDER else 4242
    times = struct.pack("<qI", 1700000000, 123456789) + struct.pack("<qI", -5, 7)
    times += struct.pack("<qI", 0, 0) if kind == FOLDER else struct.pack("<qI", 1700000001, 1)
    return with_length(
        bytes([kind, 0]) + with_length(name) + u32(mode) + u32(501) + u32(20) + u32(0) + times
        + u64(number) + u64(size) + with_count(content) + with_length(goes_to) + with_length(access)
        + u32(len(attributes)) + b"".join(attributes) + behind)


class MadeBackup:
    """Writes a small backup straight from the document. Not for real use:
    keys and salts are fixed, so that every run tests the same bytes."""

    PASSWORD = "p\u00e4sswort".encode("utf-8")
    RECOVERY = to_letters(int.from_bytes(bytes(range(7, 27)), "big"), 32)

    def __init__(self, folder):
        self.folder = folder
        self.main_key = bytes(range(100, 132))
        self.salts = 0
        os.makedirs(folder + "/states")
        slots = b"".join(self.slot(kind, secret) for kind, secret in
                         ((PASSWORD_SLOT, self.PASSWORD), (RECOVERY_SLOT, self.RECOVERY.encode())))
        body = b"NVBKEYS1" + b"0123456789abcdef" + bytes([2]) + slots
        for name in ("keys", "keys-copy"):
            self.write(name, body + hashlib.sha256(body).digest())
        self.write("READ ME.txt", b"plain words")

    def write(self, name, data):
        os.makedirs(os.path.dirname(self.folder + "/" + name), exist_ok=True)
        with open(self.folder + "/" + name, "wb") as f:
            f.write(data)

    def salt(self):
        self.salts += 1
        return hashlib.sha256(b"salt %d" % self.salts).digest()

    def key(self, purpose):
        return hkdf(self.main_key, b"", b"novrin-backup/1/" + purpose)

    def slot(self, kind, secret):
        front = bytes([kind]) + u32(1) + u32(3) + self.salt()
        wrap = hashlib.pbkdf2_hmac("sha512", secret, front[-32:], 3, 32)
        nonce = self.salt()[:12]
        return front + nonce + Gcm(wrap).seal(nonce, self.main_key, b"NVBKEYS1" + b"0123456789abcdef" + front)

    def pack(self, kind, blocks):
        salt = self.salt()
        gcm = Gcm(hkdf(self.key(b"pack"), salt, b"novrin-backup/1/file"))
        ids = [hmac.new(self.key(b"block-id"), b, hashlib.sha256).digest() for b in blocks]
        directory = bytes([kind]) + u32(len(blocks)) + b"".join(i + u32(len(b)) for i, b in zip(ids, blocks))
        directory = gcm.seal(u32(1) + u64(0), directory, b"NVBPACK1")
        body = b"".join(gcm.seal(u32(0) + u64(n), b, b"NVBPACK1") for n, b in enumerate(blocks))
        name = "packs/%s/%s.pack" % (salt.hex()[:2], salt.hex())
        self.write(name, b"NVBPACK1" + salt + body + directory + u32(len(directory)) + b"NVBPEND1")
        return name, ids

    def folder_entry(self, name, mode, *entries):
        """A folder whose listing is cut into two blocks, in a pack of its own."""
        listing = b"\x01" + u32(len(entries)) + b"".join(entries)
        parts = [listing[:40], listing[40:]] if entries else [listing]
        return made_entry(FOLDER, name, mode, self.pack(LISTINGS_PACK, parts)[1])

    def state(self, started, files, size, folders, notes=()):
        salt = self.salt()
        gcm = Gcm(hkdf(self.key(b"state"), salt, b"novrin-backup/1/file"))
        plain = b"\x01" + struct.pack("<qqQQQ", started, started + 9, files, size, size) + u32(len(folders))
        plain += b"".join(with_length(path) + e for path, e in folders)
        plain += u32(len(notes) + 1) + u32(len(notes))
        plain += b"".join(with_length(p) + bytes([r]) + with_length(w) for p, r, w in notes)
        self.write("states/%s.state" % salt.hex(), b"NVBSTAT1" + salt + gcm.seal(bytes(12), plain, b"NVBSTAT1"))
        return salt.hex()


def call(*argv, password="pa\u0308sswort"):
    """Runs a command as from the shell; gives (exit code, output, errors)."""
    out, err = io.StringIO(), io.StringIO()
    before = os.environ.get("BACKUP_PASSWORD")
    os.environ["BACKUP_PASSWORD"] = password
    try:
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = main(list(argv))
    finally:
        if before is None:
            del os.environ["BACKUP_PASSWORD"]
        else:
            os.environ["BACKUP_PASSWORD"] = before
    return code, out.getvalue(), err.getvalue()


def all_files(folder):
    for path, _, names in sorted(os.walk(folder)):
        for name in sorted(names):
            yield os.path.join(path, name)


def fingerprint(folder):
    return [(p, os.stat(p).st_mtime_ns, open(p, "rb").read()) for p in all_files(folder)]


def test_reading(top):
    made = MadeBackup(top + "/backup")
    first, second, value = b"first block, ", b"second", b"a long attribute"
    pack, ids = made.pack(CONTENTS_PACK, [first, second, value])
    made.pack(CONTENTS_PACK, [first])  # the same block may be in two packs
    umlaut = "\u00fc.txt".encode()
    size = len(first + second)
    documents = made.folder_entry(
        b"Documents", 0o755,
        made_entry(LINK, b"link", 0o755, goes_to=b"../../nowhere"),
        made.folder_entry(b"sub", 0o500, made_entry(FILE, b"empty", 0o4711)),
        made_entry(FILE, umlaut, 0o640, ids[:2], size, access=b"!#acl 1\n", behind=b"from a later version", attributes=[
            with_length(b"small") + b"\0" + with_length(b"value"),
            with_length(b"large") + b"\x01" + u64(len(value)) + with_count(ids[2:])]))
    empty = made.folder_entry(b"Empty", 0o700)
    # The newer state is written first, so that sorting by name or by age of the file is noticed.
    new = made.state(1700000100, 2, size, [(b"/x/Documents", documents), (b"/x/Empty", empty)],
                     [(b"/x/pipe", 6, b"a pipe")])
    old = made.state(1700000000, 0, 0, [(b"/x/Empty", empty)])
    backup = made.folder
    made.write("states/unfinished.part", b"x")
    made.write("packs/ab/.DS_Store", b"x")
    untouched = fingerprint(backup)

    expect(call(backup, "--check") == (0, "all right\n", ""), "--check of a good backup")
    code, out, _ = call(backup, "--states")
    expect(code == 0 and out == "%s\t2023-11-14T22:13:20Z\t0\t0\n%s\t2023-11-14T22:15:00Z\t2\t%d\n" % (old, new, size), "--states")

    code, out, err = call(backup, "--state", "newest", "--describe")
    d = json.loads(out)
    expect((code, err) == (0, ""), "--describe")
    expect((d["started"], d["finished"], d["files"], d["bytes"], d["added"]) == (1700000100, 1700000109, 2, size, size)
           and d["notes"] == [{"path": b"/x/pipe".hex(), "reason": 6, "words": "a pipe"}] and d["notes_all"] == 2, "--describe, state")
    link, sub, text = d["folders"][0]["children"]
    expect(link["goes_to"] == b"../../nowhere".hex() and d["folders"][1]["children"] == [], "--describe, link and empty folder")
    expect(sub["children"][0]["sha256"] == hashlib.sha256().hexdigest(), "--describe, empty file")
    sha = lambda data: hashlib.sha256(data).hexdigest()
    expect(text == {"kind": 1, "marks": 0, "name": umlaut.hex(), "mode": 0o640, "owner": 501, "group": 20, "flags": 0,
                    "changed": [1700000000, 123456789], "made": [-5, 7], "properties_changed": [1700000001, 1],
                    "number": 4242, "size": size, "sha256": sha(first + second), "access_list": "!#acl 1\n",
                    "attributes": {"small": sha(b"value"), "large": sha(value)}}, "--describe, file")

    def restored(name):
        folder = top + "/" + name
        with open(os.fsencode(folder) + b"/0/" + umlaut, "rb") as f:
            expect(f.read() == first + second, "restored content")
        for path, mode in (("/0", 0o755), ("/0/sub", 0o500), ("/0/sub/empty", 0o4711), ("/1", 0o700)):
            expect(stat.S_IMODE(os.lstat(folder + path).st_mode) == mode, "restored mode of " + path)
        expect(os.readlink(folder + "/0/link") == "../../nowhere", "restored link")
        expect(os.listdir(folder + "/1") == [] and os.path.getsize(folder + "/0/sub/empty") == 0, "restored empty things")

    expect(call(backup, "--state", new, "--to", top + "/out") == (0, "", ""), "--to")
    restored("out")
    expect(call(backup, "--state", new, "--to", top + "/out")[0] == 2, "a target that exists")
    expect(call(backup, "--state", new, "--to", backup + "/new")[0] == 2, "a target inside the backup")
    expect(call(backup, "--states", password="wrong") == (2, "", "error: wrong password\n"), "wrong password")
    expect(call(top, "--states")[0] == 2, "a folder that is no backup")

    code = made.RECOVERY + check_letters(made.RECOVERY)
    typed = "-".join(code[i:i + 4] for i in range(0, 36, 4)).lower().replace("0", "o").replace("1", "l") + " "
    expect(call(backup, "--check", "--recovery", password=typed) == (0, "all right\n", ""), "recovery code")
    wrong = ("2" if code[5] != "2" else "3").join((code[:5], code[6:]))
    expect("typing error" in call(backup, "--check", "--recovery", password=wrong)[2], "typing error in a recovery code")
    expect(call(backup, "--states", password=made.RECOVERY)[0] == 2, "a recovery code as a password")
    expect(fingerprint(backup) == untouched, "the backup was changed by reading")
    print("made-up backup: states, describe, restore, recovery code right")

    # A block that is damaged in one pack is taken from the other; one that is
    # nowhere else costs the file, and only the file.
    whole = open(backup + "/" + pack, "rb").read()
    made.write(pack, whole[:40] + b"?" + whole[41:])
    expect(call(backup, "--state", new, "--to", top + "/out2") == (0, "", ""), "a block from the second pack")
    restored("out2")
    second_at = 40 + len(first) + 16
    made.write(pack, whole[:second_at] + b"?" + whole[second_at + 1:])
    code, _, err = call(backup, "--state", new, "--to", top + "/out3")
    expect(code == 1 and "/x/Documents/\u00fc.txt" in err and sorted(os.listdir(top + "/out3/0")) == ["link", "sub"], "a damaged file")
    made.write(pack, whole)
    return backup


def test_damage(backup):
    """Changes every byte of every file, one at a time."""
    def problems():
        b = Backup(backup, PASSWORD_SLOT, MadeBackup.PASSWORD, io.StringIO())
        b.check()
        return b.problems

    expect(problems() == [], "the made-up backup is not whole any more")
    count = files = 0
    for path in all_files(backup):
        name = os.path.basename(path)
        if name in ("READ ME.txt", ".DS_Store") or name.endswith(".part"):
            continue  # nothing in the format covers these
        files += 1
        whole = open(path, "rb").read()
        with open(path, "r+b") as f:
            for i in range(len(whole)):
                f.seek(i)
                f.write(bytes([whole[i] ^ 1 << i % 8]))
                f.flush()
                expect(problems(), "byte %d of %s changed, not noticed" % (i, path))
                f.seek(i)
                f.write(whole[i:i + 1])
                f.flush()
                count += 1
            f.truncate(len(whole) - 1)
            expect(problems(), "%s cut, not noticed" % path)
            f.seek(0)
            f.write(whole + b"\0")
            f.flush()
            expect(problems(), "%s made longer, not noticed" % path)
            f.truncate(len(whole))
    expect(problems() == [], "the made-up backup was not put back")
    print("damage: each of %d bytes in %d files changed in turn, all noticed" % (count, files))

    # Somebody who also puts the checksum right must still not get through.
    path = backup + "/keys"
    whole = open(path, "rb").read()
    for i in range(25 + 101):
        if 30 <= i < 34:
            continue  # the rounds: millions of them would only take long
        body = whole[:i] + bytes([whole[i] ^ 1]) + whole[i + 1:-32]
        with open(path, "wb") as f:
            f.write(body + hashlib.sha256(body).digest())
        expect(problems(), "byte %d of keys changed with a right checksum, not noticed" % i)
    with open(path, "wb") as f:
        f.write(whole)


def test_bad_names(top):
    """A made-up backup must not write outside the target."""
    outside = top + "/outside"
    os.mkdir(outside)
    for i, name in enumerate((b"", b".", b"..", b"../evil", b"/evil", b"a\0b")):
        made = MadeBackup(top + "/bad%d" % i)
        made.state(1, 1, 0, [(b"/x", made.folder_entry(b"x", 0o755, made_entry(FILE, name, 0o644)))])
        code, _, err = call(made.folder, "--state", "newest", "--to", "%s/to%d" % (outside, i))
        expect(code == 1 and "forbidden name" in err and os.listdir("%s/to%d/0" % (outside, i)) == [], "name %r" % name)
        expect(call(made.folder, "--check")[0] == 1, "name %r in --check" % name)
    # First a link that leads out, then a folder of the same name.
    os.mkdir(outside + "/goal")
    made = MadeBackup(top + "/twice")
    made.state(1, 1, 0, [(b"/x", made.folder_entry(
        b"x", 0o755, made_entry(LINK, b"a", 0o755, goes_to=os.fsencode(outside + "/goal")),
        made.folder_entry(b"a", 0o755, made_entry(FILE, b"evil", 0o644))))])
    expect(call(made.folder, "--state", "newest", "--to", outside + "/twice")[0] == 1, "a name twice")
    expect(call(made.folder, "--check")[0] == 1, "a name twice in --check")
    expect(sorted(os.listdir(outside)) == ["goal"] + ["to%d" % i for i in range(6)] + ["twice"]
           and os.listdir(outside + "/goal") == [], "something was written outside the target")
    print("names: forbidden and double names refused, nothing written outside")


def self_test():
    test_ciphers()
    top = tempfile.mkdtemp(prefix="read-backup-test-")
    try:
        test_damage(test_reading(top))
        test_bad_names(top)
    finally:
        for path, folders, _ in os.walk(top):
            for name in folders:
                if not os.path.islink(os.path.join(path, name)):
                    os.chmod(os.path.join(path, name), 0o700)  # one of them is closed on purpose
        shutil.rmtree(top)
    print("self-test all right")
    return 0


if __name__ == "__main__":
    sys.setrecursionlimit(10000)  # folders can lie deep in each other
    sys.stdout.reconfigure(errors="backslashreplace")
    sys.stderr.reconfigure(errors="backslashreplace")
    sys.exit(main(sys.argv[1:]))
