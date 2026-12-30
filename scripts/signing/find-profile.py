"""Helpers for scripts/build-app.sh and scripts/kite-provision.sh (iCloud signing of Kite).

  find-profile.py <direct|development> <TEAM.bundle.id> <container>
      newest valid macOS profile of that kind for the app and iCloud container (path), exit 1 if none
  find-profile.py identity <profile> <name prefix>
      SHA-1 of a code signing identity in the keychain that the profile authorizes
  find-profile.py entitlements <profile> <base.entitlements> <out> <release|dev> <container>
      Kite's entitlements plus the iCloud ones the profile permits (fails if it doesn't)
"""
import datetime
import glob
import hashlib
import os
import plistlib
import re
import subprocess
import sys

DIRS = [os.path.expanduser("~/Library/Developer/Xcode/UserData/Provisioning Profiles"),
        os.path.expanduser("~/Library/MobileDevice/Provisioning Profiles")]


def decode(path):
    data = subprocess.run(["security", "cms", "-D", "-i", path], capture_output=True, check=True).stdout
    return plistlib.loads(data)


def this_mac_udid():
    out = subprocess.run(["system_profiler", "SPHardwareDataType"], capture_output=True, text=True).stdout
    m = re.search(r"Provisioning UDID:\s*(\S+)", out)
    return m.group(1) if m else None


def permits(pattern, identifier):
    return pattern == identifier or (pattern.endswith(".*") and identifier.startswith(pattern[:-1]))


def valid(p, app_id, container, kind):
    now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    e = p.get("Entitlements", {})
    if p["ExpirationDate"] <= now or "OSX" not in p.get("Platform", []):
        return False
    if not permits(e.get("com.apple.application-identifier", ""), app_id):
        return False
    if container not in e.get("com.apple.developer.icloud-container-identifiers", []):
        return False
    if kind == "direct":
        return p.get("ProvisionsAllDevices") is True
    udid = this_mac_udid()
    return udid is not None and udid in p.get("ProvisionedDevices", [])


def find(kind, app_id, container):
    best = None
    for d in DIRS:
        for path in glob.glob(os.path.join(d, "*.provisionprofile")):
            try:
                p = decode(path)
            except Exception:
                continue
            if valid(p, app_id, container, kind) and (best is None or p["CreationDate"] > best[0]):
                best = (p["CreationDate"], path)
    return best[1] if best else None


def identity(profile, prefix):
    p = decode(profile)
    allowed = {hashlib.sha1(c).hexdigest().upper() for c in p.get("DeveloperCertificates", [])}
    out = subprocess.run(["security", "find-identity", "-v", "-p", "codesigning"], capture_output=True, text=True).stdout
    for line in out.splitlines():
        m = re.match(r'\s*\d+\)\s+([0-9A-F]{40})\s+"(.*)"', line)
        if m and m.group(1) in allowed and m.group(2).startswith(prefix):
            return m.group(1)
    return None


def entitlements(profile, base, out, mode, container):
    p = decode(profile)
    allowed = p["Entitlements"]
    team, = p["TeamIdentifier"]
    prefix, = p["ApplicationIdentifierPrefix"]
    app_id = prefix + ".com.arturberkovics.kite"
    environment = "Production" if mode == "release" else "Development"
    aps = "production" if mode == "release" else "development"
    envs = allowed.get("com.apple.developer.icloud-container-environment", [])
    envs = [envs] if isinstance(envs, str) else envs
    services = allowed.get("com.apple.developer.icloud-services", [])
    if (not permits(allowed.get("com.apple.application-identifier", ""), app_id)
            or container not in allowed.get("com.apple.developer.icloud-container-identifiers", [])
            or environment not in envs
            or not (services == "*" or "CloudKit" in services)
            or allowed.get("com.apple.developer.aps-environment") != aps):
        sys.exit("The profile does not authorize Kite's iCloud entitlements (%s)." % environment)
    with open(base, "rb") as f:
        ent = plistlib.load(f)
    ent.update({
        "com.apple.application-identifier": app_id,
        "com.apple.developer.team-identifier": team,
        "com.apple.developer.icloud-container-identifiers": [container],
        "com.apple.developer.icloud-services": ["CloudKit"],
        "com.apple.developer.icloud-container-environment": environment,
        "com.apple.developer.aps-environment": aps,
    })
    # Kite's own keychain group (docs/passwords.md, Storage): website logins under Touch ID,
    # readable by every later signed build without macOS asking per login.
    if any(permits(g, app_id) for g in allowed.get("keychain-access-groups", [])):
        ent["keychain-access-groups"] = [app_id]
    with open(out, "wb") as f:
        plistlib.dump(ent, f)


if __name__ == "__main__":
    a = sys.argv[1:]
    if a[0] in ("direct", "development"):
        path = find(a[0], a[1], a[2])
        if not path:
            sys.exit(1)
        print(path)
    elif a[0] == "identity":
        sha = identity(a[1], a[2])
        if not sha:
            sys.exit(1)
        print(sha)
    elif a[0] == "entitlements":
        entitlements(a[1], a[2], a[3], a[4], a[5])
    else:
        sys.exit(__doc__)
