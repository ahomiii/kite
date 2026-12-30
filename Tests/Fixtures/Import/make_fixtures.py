#!/usr/bin/env python3
"""Builds the synthetic browser profiles used by Kite's import self-test
(`-KiteImportSelfTest YES`). Everything here is fake test data.

Crypto is done with hashlib + the `openssl` command line tool, independently of
Kite's Swift decoders, so the self-test checks Kite against the real formats:

* Chromium (macOS): "v10" + AES-128-CBC, key = PBKDF2-HMAC-SHA1(Safe Storage
  password, "saltysalt", 1003, 16), IV = 16 spaces. Cookies DB version >= 24
  prepends SHA-256(host_key) to the plaintext.
* Firefox: key4.db (metaData password-check + nssPrivate a11) with PBES2
  (PBKDF2-HMAC-SHA256 + AES-256-CBC) or legacy pbeWithSha1AndTripleDES-CBC;
  logins.json entries are DER {keyId, {des-ede3-cbc | aes256-cbc, iv}, ciphertext}.
* Safari: Cookies.binarycookies, Bookmarks.plist, History.db.

Usage: python3 -I Tests/Fixtures/Import/make_fixtures.py   (rewrites ./home)
"""
import base64, hashlib, hmac, json, os, plistlib, shutil, sqlite3, struct, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
HOME = os.path.join(HERE, "home")
SUPPORT = os.path.join(HOME, "Library", "Application Support")

# Test-only Safe Storage passwords (the self-test injects the same values).
CHROME_KEY = b"kite-test-chrome-safe-storage"
BRAVE_KEY = b"kite-test-brave-safe-storage"
FIREFOX_PRIMARY = b"kite-primary"


def openssl(cipher, key, iv, data):
    out = subprocess.run(["openssl", "enc", "-" + cipher, "-K", key.hex(), "-iv", iv.hex()],
                         input=data, capture_output=True, check=True)
    return out.stdout


# ---------- Chromium ----------
def chromium_time(unix):
    return int((unix + 11644473600) * 1_000_000) if unix else 0


def v10(password, plaintext):
    key = hashlib.pbkdf2_hmac("sha1", password, b"saltysalt", 1003, 16)
    return b"v10" + openssl("aes-128-cbc", key, b" " * 16, plaintext)


def new_db(path, page_size=1024):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    if os.path.exists(path):
        os.remove(path)
    db = sqlite3.connect(path)
    db.execute(f"PRAGMA page_size={page_size}")
    return db


def finish(db):
    db.commit()
    db.execute("VACUUM")
    db.close()


def chromium_bookmarks(path, bar, other, synced=()):
    counter = [0]

    def node(item):
        counter[0] += 1
        if isinstance(item[1], list):
            return {"id": str(counter[0]), "name": item[0], "type": "folder", "children": [node(c) for c in item[1]],
                    "date_added": "13300000000000000"}
        return {"id": str(counter[0]), "name": item[0], "type": "url", "url": item[1], "date_added": "13300000000000000"}

    def root(name, items):
        return {"children": [node(i) for i in items], "name": name, "type": "folder", "id": "0"}

    data = {"checksum": "0", "version": 1, "roots": {
        "bookmark_bar": root("Bookmarks bar", bar), "other": root("Other bookmarks", other),
        "synced": root("Mobile bookmarks", synced)}}
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        json.dump(data, f, indent=1)


def chromium_history(path, rows):
    db = new_db(path)
    db.execute("CREATE TABLE meta(key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR)")
    db.execute("""CREATE TABLE urls(id INTEGER PRIMARY KEY AUTOINCREMENT, url LONGVARCHAR, title LONGVARCHAR,
                  visit_count INTEGER DEFAULT 0 NOT NULL, typed_count INTEGER DEFAULT 0 NOT NULL,
                  last_visit_time INTEGER NOT NULL, hidden INTEGER DEFAULT 0 NOT NULL)""")
    for url, title, count, when, hidden in rows:
        db.execute("INSERT INTO urls(url, title, visit_count, last_visit_time, hidden) VALUES(?,?,?,?,?)",
                   (url, title, count, chromium_time(when), hidden))
    finish(db)


LOGINS_SQL = """CREATE TABLE logins (origin_url VARCHAR NOT NULL, action_url VARCHAR, username_element VARCHAR,
  username_value VARCHAR, password_element VARCHAR, password_value BLOB, submit_element VARCHAR,
  signon_realm VARCHAR NOT NULL, date_created INTEGER NOT NULL, blacklisted_by_user INTEGER NOT NULL,
  scheme INTEGER NOT NULL, password_type INTEGER, times_used INTEGER, form_data BLOB, display_name VARCHAR,
  icon_url VARCHAR, federation_url VARCHAR, skip_zero_click INTEGER, generation_upload_status INTEGER,
  possible_username_pairs BLOB, id INTEGER PRIMARY KEY AUTOINCREMENT, date_last_used INTEGER NOT NULL DEFAULT 0,
  moving_blocked_for BLOB, date_password_modified INTEGER NOT NULL DEFAULT 0,
  UNIQUE (origin_url, username_element, username_value, password_element, signon_realm))"""


def chromium_logins(path, key, rows):
    """rows: (origin, realm, username, password or None, blacklisted, modified unix, federation)"""
    db = new_db(path)
    db.execute("CREATE TABLE meta(key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR)")
    db.execute("INSERT INTO meta VALUES('version', '40')")
    db.execute(LOGINS_SQL)
    for origin, realm, user, password, black, modified, federation in rows:
        blob = v10(key, password.encode()) if password else b""
        db.execute("""INSERT INTO logins(origin_url, action_url, username_element, username_value, password_element,
                      password_value, signon_realm, date_created, blacklisted_by_user, scheme, federation_url,
                      date_password_modified) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)""",
                   (origin, origin, "user", user, "pass", blob, realm, chromium_time(modified), black, 0,
                    federation, chromium_time(modified)))
    finish(db)


def chromium_cookies_v24(path, key, rows):
    """rows: (host, top_frame, name, plaintext_value, encrypted_value_text, path, expires unix or 0, secure, httponly, samesite)"""
    db = new_db(path)
    db.execute("CREATE TABLE meta(key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR)")
    db.execute("INSERT INTO meta VALUES('version', '24')")
    db.execute("""CREATE TABLE cookies(creation_utc INTEGER NOT NULL, host_key TEXT NOT NULL, top_frame_site_key TEXT NOT NULL,
                  name TEXT NOT NULL, value TEXT NOT NULL, encrypted_value BLOB NOT NULL, path TEXT NOT NULL,
                  expires_utc INTEGER NOT NULL, is_secure INTEGER NOT NULL, is_httponly INTEGER NOT NULL,
                  last_access_utc INTEGER NOT NULL, has_expires INTEGER NOT NULL, is_persistent INTEGER NOT NULL,
                  priority INTEGER NOT NULL, samesite INTEGER NOT NULL, source_scheme INTEGER NOT NULL,
                  source_port INTEGER NOT NULL, last_update_utc INTEGER NOT NULL, source_type INTEGER NOT NULL,
                  has_cross_site_ancestor INTEGER NOT NULL)""")
    now = chromium_time(1_700_000_000)
    for host, top, name, plain, secret, cpath, expires, secure, httponly, samesite in rows:
        blob = v10(key, hashlib.sha256(host.encode()).digest() + secret.encode()) if secret is not None else b""
        persistent = 1 if expires else 0
        db.execute("INSERT INTO cookies VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                   (now, host, top, name, plain, blob, cpath, chromium_time(expires), secure, httponly, now,
                    persistent, persistent, 1, samesite, 2, 443, now, 0, 0))
    finish(db)


def chromium_cookies_old(path, key, rows):
    """Pre-v24 schema (no top_frame_site_key, no host hash in the plaintext)."""
    db = new_db(path)
    db.execute("CREATE TABLE meta(key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR)")
    db.execute("INSERT INTO meta VALUES('version', '18')")
    db.execute("""CREATE TABLE cookies(creation_utc INTEGER NOT NULL, host_key TEXT NOT NULL, name TEXT NOT NULL,
                  value TEXT NOT NULL, path TEXT NOT NULL, expires_utc INTEGER NOT NULL, is_secure INTEGER NOT NULL,
                  is_httponly INTEGER NOT NULL, last_access_utc INTEGER NOT NULL, has_expires INTEGER NOT NULL DEFAULT 1,
                  is_persistent INTEGER NOT NULL DEFAULT 1, priority INTEGER NOT NULL DEFAULT 1,
                  encrypted_value BLOB DEFAULT '', samesite INTEGER NOT NULL DEFAULT -1,
                  source_scheme INTEGER NOT NULL DEFAULT 0, UNIQUE (host_key, name, path))""")
    now = chromium_time(1_700_000_000)
    for host, name, secret, cpath, expires, secure, httponly, samesite in rows:
        db.execute("""INSERT INTO cookies(creation_utc, host_key, name, value, path, expires_utc, is_secure, is_httponly,
                      last_access_utc, has_expires, is_persistent, encrypted_value, samesite) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                   (now, host, name, "", cpath, chromium_time(expires), secure, httponly, now, 1, 1,
                    v10(key, secret.encode()), samesite))
    finish(db)


def write_json(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        json.dump(data, f, indent=1, ensure_ascii=False)


# ---------- DER / NSS ----------
def der_len(n):
    if n < 0x80:
        return bytes([n])
    b = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([0x80 | len(b)]) + b


def tlv(tag, content):
    return bytes([tag]) + der_len(len(content)) + content


def seq(*items):
    return tlv(0x30, b"".join(items))


def octet(b):
    return tlv(0x04, b)


def integer(n):
    return tlv(0x02, n.to_bytes(max(1, (n.bit_length() + 8) // 8), "big"))


def null():
    return b"\x05\x00"


def oid(text):
    parts = [int(p) for p in text.split(".")]
    body = bytearray([parts[0] * 40 + parts[1]])
    for p in parts[2:]:
        chunk = [p & 0x7F]
        p >>= 7
        while p:
            chunk.insert(0, 0x80 | (p & 0x7F))
            p >>= 7
        body += bytes(chunk)
    return tlv(0x06, bytes(body))


CKA_ID = bytes.fromhex("f8000000000000000000000000000001")


def pbes2(plaintext, global_salt, password, entry_salt, iterations, iv14):
    k = hashlib.sha1(global_salt + password).digest()
    key = hashlib.pbkdf2_hmac("sha256", k, entry_salt, iterations, 32)
    ct = openssl("aes-256-cbc", key, b"\x04\x0e" + iv14, plaintext)
    return seq(seq(oid("1.2.840.113549.1.5.13"),
                   seq(seq(oid("1.2.840.113549.1.5.12"),
                           seq(octet(entry_salt), integer(iterations), integer(32), seq(oid("1.2.840.113549.2.9"), null()))),
                       seq(oid("2.16.840.1.101.3.4.1.42"), octet(iv14)))),
               octet(ct))


def pbe_3des(plaintext, global_salt, password, entry_salt):
    hp = hashlib.sha1(global_salt + password).digest()
    pes = entry_salt + b"\x00" * (20 - len(entry_salt))
    chp = hashlib.sha1(hp + entry_salt).digest()
    k1 = hmac.new(chp, pes + entry_salt, hashlib.sha1).digest()
    tk = hmac.new(chp, pes, hashlib.sha1).digest()
    k2 = hmac.new(chp, tk + entry_salt, hashlib.sha1).digest()
    k = k1 + k2
    ct = openssl("des-ede3-cbc", k[:24], k[-8:], plaintext)
    return seq(seq(oid("1.2.840.113549.1.12.5.1.3"), seq(octet(entry_salt), integer(1))), octet(ct))


def login_3des(value, key, iv8):
    ct = openssl("des-ede3-cbc", key[:24], iv8, value.encode())
    return base64.b64encode(seq(octet(CKA_ID), seq(oid("1.2.840.113549.3.7"), octet(iv8)), octet(ct))).decode()


def login_aes(value, key, iv16):
    ct = openssl("aes-256-cbc", key[:32], iv16, value.encode())
    return base64.b64encode(seq(octet(CKA_ID), seq(oid("2.16.840.1.101.3.4.1.42"), octet(iv16)), octet(ct))).decode()


def key4(path, global_salt, check_blob, a11_blob):
    db = new_db(path)
    db.execute("CREATE TABLE metaData (id PRIMARY KEY UNIQUE ON CONFLICT REPLACE, item1, item2)")
    db.execute("INSERT INTO metaData VALUES('password', ?, ?)", (global_salt, check_blob))
    db.execute("INSERT INTO metaData VALUES('Version', 1, NULL)")
    db.execute("CREATE TABLE nssPrivate (id PRIMARY KEY UNIQUE ON CONFLICT ABORT, a0, a3, a11, a102)")
    db.execute("INSERT INTO nssPrivate VALUES(1, 3, 'nss', ?, ?)", (a11_blob, CKA_ID))
    finish(db)


def firefox_places(path, bookmarks, history):
    """bookmarks: {root guid: [(title, url) | (title, [children])]}; history: [(url, title, count, unix)]"""
    db = new_db(path)
    db.execute("""CREATE TABLE moz_places (id INTEGER PRIMARY KEY, url LONGVARCHAR, title LONGVARCHAR, rev_host LONGVARCHAR,
                  visit_count INTEGER DEFAULT 0, hidden INTEGER DEFAULT 0 NOT NULL, typed INTEGER DEFAULT 0 NOT NULL,
                  frecency INTEGER DEFAULT -1 NOT NULL, last_visit_date INTEGER, guid TEXT, url_hash INTEGER DEFAULT 0 NOT NULL)""")
    db.execute("""CREATE TABLE moz_bookmarks (id INTEGER PRIMARY KEY, type INTEGER, fk INTEGER DEFAULT NULL, parent INTEGER,
                  position INTEGER, title LONGVARCHAR, keyword_id INTEGER, folder_type TEXT, dateAdded INTEGER,
                  lastModified INTEGER, guid TEXT, syncStatus INTEGER NOT NULL DEFAULT 0, syncChangeCounter INTEGER NOT NULL DEFAULT 1)""")
    roots = [("root________", 0), ("menu________", 1), ("toolbar_____", 1), ("tags________", 1), ("unfiled_____", 1), ("mobile______", 1)]
    ids = {}
    for i, (guid, parent) in enumerate(roots, start=1):
        ids[guid] = i
        db.execute("INSERT INTO moz_bookmarks(id, type, parent, position, title, guid) VALUES(?,?,?,?,?,?)",
                   (i, 2, parent and 1, i - 2, guid.strip("_"), guid))
    next_id = [100]
    places = {}

    def place(url, title=None, count=0, when=None):
        if url in places:
            return places[url]
        next_id[0] += 1
        db.execute("INSERT INTO moz_places(id, url, title, visit_count, last_visit_date, guid) VALUES(?,?,?,?,?,?)",
                   (next_id[0], url, title, count, int(when * 1_000_000) if when else None, "p%d" % next_id[0]))
        places[url] = next_id[0]
        return next_id[0]

    for url, title, count, when in history:
        place(url, title, count, when)

    def add(parent, items):
        for pos, item in enumerate(items):
            next_id[0] += 1
            bid = next_id[0]
            if isinstance(item[1], list):
                db.execute("INSERT INTO moz_bookmarks(id, type, parent, position, title, guid) VALUES(?,?,?,?,?,?)",
                           (bid, 2, parent, pos, item[0], "f%d" % bid))
                add(bid, item[1])
            else:
                fk = place(item[1])
                db.execute("INSERT INTO moz_bookmarks(id, type, fk, parent, position, title, guid) VALUES(?,?,?,?,?,?,?)",
                           (bid, 1, fk, parent, pos, item[0], "b%d" % bid))

    for guid, items in bookmarks.items():
        add(ids[guid], items)
    finish(db)


def firefox_cookies(path, rows):
    """rows: (originAttributes, host, name, value, path, expiry (s or ms), secure, httponly, samesite)"""
    db = new_db(path)
    db.execute("""CREATE TABLE moz_cookies (id INTEGER PRIMARY KEY, originAttributes TEXT NOT NULL DEFAULT '', name TEXT,
                  value TEXT, host TEXT, path TEXT, expiry INTEGER, lastAccessed INTEGER, creationTime INTEGER,
                  isSecure INTEGER, isHttpOnly INTEGER, inBrowserElement INTEGER DEFAULT 0, sameSite INTEGER DEFAULT 0,
                  schemeMap INTEGER DEFAULT 0, isPartitionedAttributeSet INTEGER DEFAULT 0,
                  CONSTRAINT moz_uniqueid UNIQUE (name, host, path, originAttributes))""")
    for attrs, host, name, value, cpath, expiry, secure, httponly, samesite in rows:
        db.execute("""INSERT INTO moz_cookies(originAttributes, name, value, host, path, expiry, lastAccessed, creationTime,
                      isSecure, isHttpOnly, sameSite) VALUES(?,?,?,?,?,?,?,?,?,?,?)""",
                   (attrs, name, value, host, cpath, expiry, 1_700_000_000_000_000, 1_700_000_000_000_000, secure, httponly, samesite))
    finish(db)


def lz4_block(src):
    """Greedy LZ4 block compressor (enough to produce real matches for the decoder)."""
    out = bytearray()

    def length_bytes(n):
        while n >= 255:
            out.append(255)
            n -= 255
        out.append(n)

    def emit(literals, offset=None, match=0):
        lit = len(literals)
        token = (min(lit, 15) << 4) | (min(match - 4, 15) if offset else 0)
        out.append(token)
        if lit >= 15:
            length_bytes(lit - 15)
        out.extend(literals)
        if offset:
            out.extend(struct.pack("<H", offset))
            if match - 4 >= 15:
                length_bytes(match - 4 - 15)

    n, i, anchor, table = len(src), 0, 0, {}
    while i + 12 <= n:
        key = src[i:i + 4]
        cand = table.get(key)
        table[key] = i
        if cand is not None and i - cand <= 65535:
            m = 4
            while i + m < n - 5 and src[cand + m] == src[i + m]:
                m += 1
            emit(src[anchor:i], i - cand, m)
            i += m
            anchor = i
        else:
            i += 1
    emit(src[anchor:])
    return bytes(out)


def mozlz4(path, data):
    raw = json.dumps(data).encode()
    with open(path, "wb") as f:
        f.write(b"mozLz40\0" + struct.pack("<I", len(raw)) + lz4_block(raw))


# ---------- Safari ----------
MAC_EPOCH = 978307200


def binarycookies(path, cookies):
    """cookies: (domain, name, path, value, flags, expiry unix)"""
    records = []
    for domain, name, cpath, value, flags, expiry in cookies:
        strings = b""
        offsets = []
        for s in (domain, name, cpath, value):
            offsets.append(56 + len(strings))
            strings += s.encode() + b"\0"
        size = 56 + len(strings)
        header = struct.pack("<IIII", size, 1, flags, 0) + struct.pack("<IIII", *offsets) + b"\0" * 8
        header += struct.pack("<dd", expiry - MAC_EPOCH, 1_700_000_000 - MAC_EPOCH)
        records.append(header + strings)
    start = 4 + 4 + 4 * len(records) + 4
    offsets, pos = [], start
    for r in records:
        offsets.append(pos)
        pos += len(r)
    page = struct.pack(">I", 0x100) + struct.pack("<I", len(records)) + b"".join(struct.pack("<I", o) for o in offsets)
    page += b"\0\0\0\0" + b"".join(records)
    data = b"cook" + struct.pack(">I", 1) + struct.pack(">I", len(page)) + page
    data += struct.pack(">I", sum(page[::4]) & 0xFFFFFFFF) + bytes.fromhex("071720050000004b")
    data += plistlib.dumps({"NSHTTPCookieAcceptPolicy": 2}, fmt=plistlib.FMT_BINARY)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)


def safari_bookmarks(path, bar, menu, reading):
    def leaf(title, url):
        return {"WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": url, "URIDictionary": {"title": title},
                "WebBookmarkUUID": hashlib.md5(url.encode()).hexdigest().upper()}

    root = {"Title": "", "WebBookmarkType": "WebBookmarkTypeList", "Children": [
        {"Title": "History", "WebBookmarkType": "WebBookmarkTypeProxy"},
        {"Title": "BookmarksBar", "WebBookmarkType": "WebBookmarkTypeList", "Children": [leaf(*b) for b in bar]},
        {"Title": "BookmarksMenu", "WebBookmarkType": "WebBookmarkTypeList", "Children": [leaf(*b) for b in menu]},
        {"Title": "com.apple.ReadingList", "WebBookmarkType": "WebBookmarkTypeList",
         "Children": [dict(leaf(*b), ReadingList={"DateAdded": "2024-01-01"}) for b in reading]},
    ]}
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        plistlib.dump(root, f, fmt=plistlib.FMT_BINARY)


def safari_history(path, rows):
    db = new_db(path)
    db.execute("CREATE TABLE history_items (id INTEGER PRIMARY KEY AUTOINCREMENT, url TEXT NOT NULL UNIQUE, domain_expansion TEXT NULL, visit_count INTEGER NOT NULL)")
    db.execute("CREATE TABLE history_visits (id INTEGER PRIMARY KEY AUTOINCREMENT, history_item INTEGER NOT NULL, visit_time REAL NOT NULL, title TEXT NULL)")
    for url, title, count, when in rows:
        cur = db.execute("INSERT INTO history_items(url, visit_count) VALUES(?,?)", (url, count))
        db.execute("INSERT INTO history_visits(history_item, visit_time, title) VALUES(?,?,?)", (cur.lastrowid, when - MAC_EPOCH, title))
    finish(db)


# ---------- Profiles ----------
def build():
    shutil.rmtree(HOME, ignore_errors=True)
    y2031, y2020 = 1924992000, 1577836800

    # Google Chrome: two profiles ("Work" with everything, "Personal" with bookmarks only).
    chrome = os.path.join(SUPPORT, "Google", "Chrome")
    write_json(os.path.join(chrome, "Local State"), {"profile": {"info_cache": {
        "Default": {"name": "Work"}, "Profile 1": {"name": "Personal"}}}})
    d = os.path.join(chrome, "Default")
    chromium_bookmarks(os.path.join(d, "Bookmarks"),
                       bar=[("Example", "https://example.com/"),
                            ("News", [("News A", "https://news.example/a"), ("News B", "https://news.example/b")]),
                            ("Bookmarklet", "javascript:alert(1)")],
                       other=[("Other", "https://other.example/")])
    chromium_history(os.path.join(d, "History"), [
        ("https://example.com/", "Example Domain", 5, 1_700_000_000, 0),
        ("https://news.example/a#top", "News A", 3, 1_700_000_100, 0),
        ("chrome://settings/", "Settings", 9, 1_700_000_200, 0),
        ("https://hidden.example/", "Hidden", 1, 1_700_000_300, 1)])
    chromium_logins(os.path.join(d, "Login Data"), CHROME_KEY, [
        ("https://accounts.example.com/", "https://accounts.example.com/", "alice", "s3cret-Alice!", 0, 1_717_200_000, ""),
        ("https://shop.example/login", "https://shop.example/", "bob", "pässwörd ü 🔑", 0, 1_700_000_000, ""),
        ("https://never.example/", "https://never.example/", "", None, 1, 1_700_000_000, ""),
        ("android://hash@com.example.app/", "android://hash@com.example.app/", "app", "app-pass", 0, 1_700_000_000, ""),
        ("https://fed.example/", "federation://fed.example/idp.example", "fed", None, 0, 1_700_000_000, "https://idp.example"),
        ("http://legacy.example:8080/", "http://legacy.example:8080/", "eve", "plain-http", 0, 1_700_000_000, "")])
    chromium_logins(os.path.join(d, "Login Data For Account"), CHROME_KEY, [
        ("https://accounts.example.com/", "https://accounts.example.com/", "alice", "s3cret-Alice!", 0, 1_717_200_000, ""),
        ("https://mail.example/", "https://mail.example/", "carol", "c4rol-mail", 0, 1_700_000_000, "")])
    chromium_cookies_v24(os.path.join(d, "Network", "Cookies"), CHROME_KEY, [
        (".example.com", "", "SID", "", "sid-123", "/", y2031, 1, 1, 1),
        ("accounts.example.com", "", "__Host-GAPS", "", "gaps-xyz", "/", y2031, 1, 1, 2),
        (".example.com", "", "pref", "", "dark", "/", 0, 0, 0, -1),
        (".example.com", "", "old", "", "gone", "/", y2020, 0, 0, -1),
        (".partitioned.example", "https://top.example", "chip", "", "p", "/", y2031, 1, 0, 0),
        ("plain.example", "", "legacy", "plain-value", None, "/app", y2031, 1, 0, 0)])
    write_json(os.path.join(d, "Preferences"), {
        "default_search_provider_data": {"template_url_data": {
            "short_name": "DuckDuckGo", "keyword": "duckduckgo.com", "url": "https://duckduckgo.com/?q={searchTerms}"}},
        "session": {"restore_on_startup": 1},
        "bookmark_bar": {"show_on_all_tabs": True},
        "homepage": "https://home.example/", "homepage_is_newtabpage": False,
        "download": {"default_directory": "/Users/test/Desktop"},
        "search": {"suggest_enabled": False},
        "partition": {"default_zoom_level": {"x": 1.0},
                      "per_host_zoom_levels": {"x": {"zoom.example": {"last_modified": "13300000000000000", "zoom_level": 1.0}}}}})
    chromium_bookmarks(os.path.join(chrome, "Profile 1", "Bookmarks"),
                       bar=[("Personal", "https://personal.example/")], other=[])

    # Brave: old cookie schema in Default/Cookies, a login that conflicts with Chrome's (older).
    brave = os.path.join(SUPPORT, "BraveSoftware", "Brave-Browser")
    write_json(os.path.join(brave, "Local State"), {"profile": {"info_cache": {"Default": {"name": "Default"}}}})
    d = os.path.join(brave, "Default")
    chromium_bookmarks(os.path.join(d, "Bookmarks"), bar=[("Brave", "https://brave.example/"),
                                                           ("Example again", "https://example.com/")], other=[])
    chromium_logins(os.path.join(d, "Login Data"), BRAVE_KEY, [
        ("https://accounts.example.com/", "https://accounts.example.com/", "alice", "older-Alice", 0, 1_600_000_000, ""),
        ("https://brave-only.example/", "https://brave-only.example/", "ivan", "iv@n-brave", 0, 1_700_000_000, "")])
    chromium_cookies_old(os.path.join(d, "Cookies"), BRAVE_KEY, [
        (".example.com", "SID", "brave-sid", "/", y2031, 1, 1, 1),
        ("brave-only.example", "b", "brave-cookie", "/", y2031, 1, 0, 2)])
    write_json(os.path.join(d, "Preferences"), {"brave": {"tabs": {"vertical_tabs_enabled": True}},
                                                "bookmark_bar": {"show_on_all_tabs": False}})

    # Arc: sidebar (favorites + spaces with pinned tabs and a folder).
    arc = os.path.join(SUPPORT, "Arc")
    os.makedirs(os.path.join(arc, "User Data", "Default"), exist_ok=True)
    with open(os.path.join(arc, "User Data", "Default", "Preferences"), "w") as f:
        f.write("{}")
    items = [
        "FAV", {"id": "FAV", "childrenIds": ["T0"], "title": None, "data": {"itemContainer": {}}},
        "T0", {"id": "T0", "title": "Mail", "data": {"tab": {"savedURL": "https://mail.arc.example/", "savedTitle": "Inbox"}}, "childrenIds": []},
        "P1", {"id": "P1", "childrenIds": ["T1", "F1"], "title": None, "data": {"itemContainer": {}}},
        "T1", {"id": "T1", "title": None, "data": {"tab": {"savedURL": "https://docs.arc.example/", "savedTitle": "Docs"}}, "childrenIds": []},
        "F1", {"id": "F1", "title": "Projects", "data": {"list": {}}, "childrenIds": ["T2"]},
        "T2", {"id": "T2", "title": "Project 1", "data": {"tab": {"savedURL": "https://proj.arc.example/1", "savedTitle": "P1"}}, "childrenIds": []},
        "P2", {"id": "P2", "childrenIds": ["T3"], "title": None, "data": {"itemContainer": {}}},
        "T3", {"id": "T3", "title": "Home page", "data": {"tab": {"savedURL": "https://home.arc.example/", "savedTitle": "Home"}}, "childrenIds": []},
    ]
    spaces = ["S1", {"id": "S1", "title": "Work", "containerIDs": ["unpinned", "U1", "pinned", "P1"],
                     "customInfo": {"iconType": {"emoji_v2": "💼"}}},
              "S2", {"id": "S2", "title": "Home", "containerIDs": ["unpinned", "U2", "pinned", "P2"]}]
    write_json(os.path.join(arc, "StorableSidebar.json"), {"sidebar": {"containers": [
        {"global": {}}, {"spaces": spaces, "items": items, "topAppsContainerIDs": [{"default": True}, "FAV"]}]}})

    # Firefox: release profile (PBES2/AES, no primary password) + Developer Edition (legacy 3DES, primary password).
    firefox = os.path.join(SUPPORT, "Firefox")
    os.makedirs(firefox, exist_ok=True)
    with open(os.path.join(firefox, "profiles.ini"), "w") as f:
        f.write("[Install4F96D1932A9F858E]\nDefault=Profiles/abcd1234.default-release\nLocked=1\n\n"
                "[Profile1]\nName=dev-edition-default\nIsRelative=1\nPath=Profiles/efgh5678.dev-edition-default\n\n"
                "[Profile0]\nName=default-release\nIsRelative=1\nPath=Profiles/abcd1234.default-release\nDefault=1\n\n"
                "[General]\nStartWithLastProfile=1\nVersion=2\n")
    p = os.path.join(firefox, "Profiles", "abcd1234.default-release")
    firefox_places(os.path.join(p, "places.sqlite"), {
        "toolbar_____": [("Mozilla", "https://www.mozilla.org/")],
        "menu________": [("Dev", [("MDN", "https://developer.mozilla.org/")])],
        "unfiled_____": [("Unfiled", "https://unfiled.example/"), ("Smart", "place:sort=8")]},
        [("https://www.mozilla.org/", "Mozilla", 2, 1_700_000_000), ("https://ff-only.example/page", "FF page", 1, 1_700_000_500),
         ("place:sort=8", None, 0, None)])
    salt, entry = bytes(range(20)), bytes(range(100, 132))
    key = bytes(range(200, 232))   # 32-byte key: AES logins use it whole, 3DES logins its first 24 bytes
    key4(os.path.join(p, "key4.db"), salt,
         pbes2(b"password-check", salt, b"", entry, 10000, bytes(range(14))),
         pbes2(key, salt, b"", bytes(range(50, 82)), 10000, bytes(range(30, 44))))
    write_json(os.path.join(p, "logins.json"), {"nextId": 3, "version": 3, "potentiallyVulnerablePasswords": [],
                                                "dismissedBreachAlertsByLoginGUID": {}, "logins": [
        {"id": 1, "hostname": "https://forum.example.net", "httpRealm": None, "formSubmitURL": "https://forum.example.net",
         "usernameField": "user", "passwordField": "pass", "encryptedUsername": login_aes("frank", key, bytes(range(16))),
         "encryptedPassword": login_aes("Fr4nk!", key, bytes(range(16, 32))), "guid": "{1}", "encType": 1,
         "timeCreated": 1_700_000_000_000, "timeLastUsed": 1_700_000_000_000, "timePasswordChanged": 1_700_000_000_000, "timesUsed": 1},
        {"id": 2, "hostname": "https://wiki.example.org", "httpRealm": None, "formSubmitURL": "",
         "usernameField": "", "passwordField": "", "encryptedUsername": login_3des("grace", key, bytes(range(8))),
         "encryptedPassword": login_3des("gr@ce", key, bytes(range(8, 16))), "guid": "{2}", "encType": 1,
         "timeCreated": 1_700_000_000_000, "timeLastUsed": 1_700_000_000_000, "timePasswordChanged": 1_700_000_000_000, "timesUsed": 1}]})
    firefox_cookies(os.path.join(p, "cookies.sqlite"), [
        ("", ".example.org", "ff_session", "ffs-1", "/", y2031, 1, 1, 1),
        ("", "www.example.org", "ms", "millis", "/docs", y2031 * 1000, 1, 0, 2),
        ("^userContextId=1", ".example.org", "container", "c", "/", y2031, 0, 0, 0),
        ("", ".example.com", "SID", "firefox-sid", "/", y2031, 1, 1, 0),
        ("", ".expired.example", "x", "y", "/", y2020, 0, 0, 0)])
    with open(os.path.join(p, "prefs.js"), "w") as f:
        f.write('// Mozilla User Preferences\n\n'
                'user_pref("browser.startup.page", 3);\n'
                'user_pref("browser.startup.homepage", "https://ff-home.example/");\n'
                'user_pref("browser.toolbars.bookmarks.visibility", "always");\n'
                'user_pref("sidebar.verticalTabs", true);\n'
                'user_pref("browser.search.suggest.enabled", true);\n'
                'user_pref("browser.download.dir", "/Users/test/FF \\"Downloads\\"");\n')
    mozlz4(os.path.join(p, "search.json.mozlz4"), {
        "version": 10, "engines": [{"id": "google", "_name": "Google", "_loadPath": "[app]google", "_metaData": {"order": 1}},
                                   {"id": "bing", "_name": "Bing", "_loadPath": "[app]bing", "_metaData": {"order": 2}},
                                   {"id": "ddg", "_name": "DuckDuckGo", "_loadPath": "[app]ddg", "_metaData": {"order": 3}}],
        "metaData": {"useSavedOrder": False, "defaultEngineId": "bing", "defaultEngineIdHash": "x" * 44}})

    p = os.path.join(firefox, "Profiles", "efgh5678.dev-edition-default")
    firefox_places(os.path.join(p, "places.sqlite"), {"toolbar_____": [("Dev Edition", "https://devedition.example/")]}, [])
    salt2, key2 = bytes(range(60, 80)), bytes(range(1, 25))
    key4(os.path.join(p, "key4.db"), salt2,
         pbe_3des(b"password-check", salt2, FIREFOX_PRIMARY, bytes(range(70, 90))),
         pbe_3des(key2, salt2, FIREFOX_PRIMARY, bytes(range(90, 110))))
    write_json(os.path.join(p, "logins.json"), {"nextId": 2, "version": 3, "logins": [
        {"id": 1, "hostname": "https://dev.example.com", "httpRealm": None, "formSubmitURL": "https://dev.example.com",
         "encryptedUsername": login_3des("heidi", key2, bytes(range(20, 28))),
         "encryptedPassword": login_3des("h31di-dev", key2, bytes(range(28, 36))), "encType": 1,
         "timePasswordChanged": 1_700_000_000_000}]})

    # Zen (Firefox family, own profiles.ini).
    zen = os.path.join(SUPPORT, "zen")
    os.makedirs(zen, exist_ok=True)
    with open(os.path.join(zen, "profiles.ini"), "w") as f:
        f.write("[Profile0]\nName=Default (release)\nIsRelative=1\nPath=Profiles/zzzz.Default (release)\nDefault=1\n")
    firefox_places(os.path.join(zen, "Profiles", "zzzz.Default (release)", "places.sqlite"),
                   {"toolbar_____": [("Zen", "https://zen.example/")]}, [])

    # Safari (+ its container: cookies, preferences) and an exported passwords CSV.
    safari = os.path.join(HOME, "Library", "Safari")
    safari_bookmarks(os.path.join(safari, "Bookmarks.plist"),
                     bar=[("Apple", "https://www.apple.com/"), ("WebKit", "https://webkit.org/")],
                     menu=[("Menu", "https://menu.example/")],
                     reading=[("Read one", "https://read.example/1"), ("Read two", "https://read.example/2")])
    safari_history(os.path.join(safari, "History.db"), [("https://www.apple.com/", "Apple", 4, 1_700_000_000),
                                                         ("https://webkit.org/blog", "Blog", 1, 1_700_000_050)])
    container = os.path.join(HOME, "Library", "Containers", "com.apple.Safari", "Data", "Library")
    binarycookies(os.path.join(container, "Cookies", "Cookies.binarycookies"), [
        (".apple-test.example", "s_sess", "/", "safari-1", 5, y2031),
        ("webkit.example", "wk", "/path", "wk-value", 0, y2031),
        (".old.example", "gone", "/", "x", 0, y2020)])
    os.makedirs(os.path.join(container, "Preferences"), exist_ok=True)
    with open(os.path.join(container, "Preferences", "com.apple.Safari.plist"), "wb") as f:
        plistlib.dump({"SearchProviderShortName": "Ecosia", "AlwaysRestoreSessionAtLaunch": False,
                       "ShowFavoritesBar-v2": False, "HomePage": "https://safari-home.example/",
                       "SuppressSearchSuggestions": True}, f, fmt=plistlib.FMT_BINARY)
    with open(os.path.join(HERE, "Safari Passwords.csv"), "w", newline="") as f:
        f.write('Title,URL,Username,Password,Notes,OTPAuth\r\n'
                'bank.example (dora),https://bank.example/,dora,"Saf,ari""pw",,\r\n'
                'accounts.example.com (alice),https://accounts.example.com/,alice,s3cret-Alice!,,\r\n')


if __name__ == "__main__":
    build()
    print("fixtures written to", HOME)
