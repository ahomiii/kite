#!/usr/bin/env python3
"""Adds localStorage to the synthetic profiles in ./home (run after make_fixtures.py).
Everything here is fake test data, written with the formats' own rules and
independently of Kite's Swift readers:

* Chrome "Default": Local Storage/leveldb with a table file (.ldb: prefix-compressed
  entries in a Snappy-compressed data block, index block, footer) and a write-ahead
  log (.log: WriteBatch records) that overrides, adds and deletes keys.
  Keys are "_<origin>\\0<key>"; strings are 0x00 + UTF-16LE or 0x01 + Latin-1.
* Firefox "default-release": storage/default/https+++www.example.org/ls/data.sqlite
  (LSNG, one Snappy value, one UTF-16 value) and a container copy ("^userContextId=1")
  that must be ignored.

Expected after import (see ImportSelfTest): accounts.example.com gets
{token: tok-123, "ünï": "välue 🔑"} (theme deleted, partitioned key skipped),
unrelated.example nothing (no sign-in), www.example.org {session, big, wide}.

Usage: python3 -I Tests/Fixtures/Import/make_localstorage_fixtures.py
"""
import os, sqlite3, struct

HERE = os.path.dirname(os.path.abspath(__file__))
SUPPORT = os.path.join(HERE, "home", "Library", "Application Support")


def varint(n):
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def snappy(data, repeat=None):
    """Snappy raw format: a literal, optionally followed by one copy (offset, length)."""
    out = bytearray(varint(len(data) + (repeat[1] if repeat else 0)))
    n = len(data) - 1
    if n < 60:
        out.append(n << 2)
    else:
        out.append(61 << 2)          # 2-byte literal length
        out += struct.pack("<H", n)
    out += data
    if repeat:
        offset, length = repeat
        while length:
            chunk = min(length, 64)
            out.append(((chunk - 1) << 2) | 2)   # copy with 2-byte offset
            out += struct.pack("<H", offset)
            length -= chunk
    return bytes(out)


def latin1(s):
    return b"\x01" + s.encode("latin-1")


def utf16(s):
    return b"\x00" + s.encode("utf-16-le")


def ls_key(origin, key_bytes):
    return b"_" + origin.encode() + b"\x00" + key_bytes


# ---------- Chromium LevelDB ----------
def internal_key(user, seq, kind=1):
    return user + struct.pack("<Q", (seq << 8) | kind)


def block(entries, restart_interval=16):
    out = bytearray()
    restarts = []
    last = b""
    for i, (key, value) in enumerate(entries):
        if i % restart_interval == 0:
            restarts.append(len(out))
            shared = 0
        else:
            shared = 0
            while shared < min(len(last), len(key)) and last[shared] == key[shared]:
                shared += 1
        out += varint(shared) + varint(len(key) - shared) + varint(len(value)) + key[shared:] + value
        last = key
    for r in restarts or [0]:
        out += struct.pack("<I", r)
    out += struct.pack("<I", len(restarts or [0]))
    return bytes(out)


def table(path, entries):
    """entries: [(internal_key, value)] sorted. One Snappy data block, a raw index block."""
    data = block(entries)
    compressed = snappy(data)
    out = bytearray()
    data_handle = (len(out), len(compressed))
    out += compressed + b"\x01" + b"\0\0\0\0"             # type 1 = Snappy, CRC not checked by readers here
    meta = block([])
    meta_handle = (len(out), len(meta))
    out += meta + b"\x00" + b"\0\0\0\0"
    index = block([(entries[-1][0], varint(data_handle[0]) + varint(data_handle[1]))])
    index_handle = (len(out), len(index))
    out += index + b"\x00" + b"\0\0\0\0"
    footer = varint(meta_handle[0]) + varint(meta_handle[1]) + varint(index_handle[0]) + varint(index_handle[1])
    footer += b"\0" * (40 - len(footer))
    footer += struct.pack("<Q", 0xdb4775248b80fb57)
    out += footer
    with open(path, "wb") as f:
        f.write(out)


def log(path, batches):
    """batches: [(seq, [(tag, key, value)])] — one FULL record each (all < 32 KB)."""
    out = bytearray()
    for seq, ops in batches:
        body = bytearray(struct.pack("<QI", seq, len(ops)))
        for tag, key, value in ops:
            body.append(tag)
            body += varint(len(key)) + key
            if tag == 1:
                body += varint(len(value)) + value
        block_left = 32768 - (len(out) % 32768)
        if block_left < 7 + len(body):
            out += b"\0" * block_left
        out += b"\0\0\0\0" + struct.pack("<H", len(body)) + b"\x01" + body
    with open(path, "wb") as f:
        f.write(out)


def chrome():
    folder = os.path.join(SUPPORT, "Google", "Chrome", "Default", "Local Storage", "leveldb")
    os.makedirs(folder, exist_ok=True)
    for name in os.listdir(folder):
        os.remove(os.path.join(folder, name))
    acc = "https://accounts.example.com"
    rows = [
        (b"META:" + acc.encode(), 1, b"\x08\x01"),
        (ls_key(acc, latin1("theme")), 3, latin1("dark")),
        (ls_key(acc, latin1("token")), 2, latin1("sst-old-token")),
        (ls_key("https://unrelated.example", latin1("x")), 4, latin1("y")),
        (b"VERSION", 5, b"1"),
    ]
    entries = sorted((internal_key(k, seq), v) for k, seq, v in rows)
    table(os.path.join(folder, "000005.ldb"), entries)
    log(os.path.join(folder, "000003.log"), [
        (10, [(1, ls_key(acc + "/", latin1("token")), latin1("tok-123")),          # newer, origin with "/" (storage key form)
              (1, ls_key(acc, utf16("ünï")), utf16("välue 🔑"))]),
        (12, [(0, ls_key(acc, latin1("theme")), None),                               # deleted
              (1, ls_key(acc + "/^0https://top.example", latin1("p")), latin1("partitioned"))]),
    ])
    with open(os.path.join(folder, "CURRENT"), "w") as f:
        f.write("MANIFEST-000001\n")


# ---------- Firefox LSNG ----------
def firefox():
    base = os.path.join(SUPPORT, "Firefox", "Profiles", "abcd1234.default-release", "storage", "default")
    for name, rows in [
        ("https+++www.example.org", [
            ("session", 1, 0, "ff-ls-1".encode()),
            ("big", 1, 1, snappy(b"abc", repeat=(3, 297))),                       # "abc" * 100, Snappy
            ("wide", 0, 0, "wïde ✓".encode("utf-16-le")),                          # conversion NONE: UTF-16
        ]),
        ("https+++www.example.org^userContextId=1", [("session", 1, 0, b"container")]),
    ]:
        folder = os.path.join(base, name, "ls")
        os.makedirs(folder, exist_ok=True)
        path = os.path.join(folder, "data.sqlite")
        if os.path.exists(path):
            os.remove(path)
        db = sqlite3.connect(path)
        db.execute("PRAGMA page_size=1024")
        db.execute("CREATE TABLE data (key TEXT PRIMARY KEY, utf16_length INTEGER NOT NULL, conversion_type INTEGER NOT NULL,"
                   " compression_type INTEGER NOT NULL, last_access_time INTEGER NOT NULL DEFAULT 0, value BLOB NOT NULL)")
        for key, conversion, compression, value in rows:
            db.execute("INSERT INTO data (key, utf16_length, conversion_type, compression_type, value) VALUES (?, ?, ?, ?, ?)",
                       (key, len(value), conversion, compression, value))
        db.commit()
        db.execute("VACUUM")
        db.close()


if __name__ == "__main__":
    chrome()
    firefox()
    print("localStorage fixtures written")
