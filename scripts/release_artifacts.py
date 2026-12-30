"""Immutable artifact names and latest full download from Kite's Sparkle feed (adapted from Clamshell)."""
import argparse
import json
from pathlib import Path
import re
import xml.etree.ElementTree as ET
from urllib.parse import urlparse


BETA_CHANNEL = "beta"
RETURN_CHANNEL = "return"


def _version_parts(version):
    return tuple(int(part) for part in version.split("."))


def beta_release(selected):
    beta = selected.get("beta")
    if beta is None:
        return {}
    version, build = beta["version"], beta["build"]
    release_filename(version, build)
    if int(build) <= int(selected["build"]):
        raise ValueError("Beta build must be above the public build")
    if _version_parts(version) < _version_parts(selected["version"]):
        raise ValueError("Beta version must not be below the public version")
    back = beta.get("return")
    if back is None:
        raise ValueError("Beta needs a return build (the public version above the beta build)")
    release_filename(back["version"], back["build"])
    if back["version"] != selected["version"]:
        raise ValueError("Return build must carry the public version")
    if int(back["build"]) <= int(build):
        raise ValueError("Return build must be above the beta build")
    return {BETA_CHANNEL: (version, int(build)),
            RETURN_CHANNEL: (back["version"], int(back["build"]))}


def apply_public_release(feed, policy):
    selected = json.loads(Path(policy).read_text())
    version, build = selected["version"], selected["build"]
    release_filename(version, build)
    tagged = {release: name for name, release in beta_release(selected).items()}
    namespace = "http://www.andymatuschak.org/xml-namespaces/sparkle"
    tree = ET.parse(feed)
    channel = tree.getroot().find("channel")
    if channel is None:
        raise ValueError("Release feed lacks a channel")
    found = False
    tagged_found = set()
    selected_version = _version_parts(version)
    for item in list(channel.findall("item")):
        number = int(item.findtext("{" + namespace + "}version", "0"))
        item_version = item.findtext("{" + namespace + "}shortVersionString", "")
        release_filename(item_version)
        found = found or (number == int(build) and item_version == version)
        for tag in item.findall("{" + namespace + "}channel"):
            item.remove(tag)
        name = tagged.get((item_version, number))
        if name is not None:
            tagged_found.add(name)
            ET.SubElement(item, "{" + namespace + "}channel").text = name
            continue
        if number > int(build) or _version_parts(item_version) > selected_version:
            channel.remove(item)
    if not found:
        raise ValueError("Approved public version/build is absent from the feed")
    for name in sorted(set(tagged.values()) - tagged_found):
        raise ValueError(f"Approved {name} version/build is absent from the feed")
    ET.register_namespace("sparkle", namespace)
    tree.write(feed, encoding="utf-8", xml_declaration=True)


def release_filename(version, build=None):
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise ValueError("Invalid release version")
    suffix = ""
    if build is not None:
        if not re.fullmatch(r"[1-9]\d*", str(build)):
            raise ValueError("Invalid release build")
        suffix = f"-{build}"
    return f"Kite-{version}{suffix}.dmg"


def latest_full_download(feed):
    namespace = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
    candidates = []
    for item in ET.parse(feed).findall("./channel/item"):
        enclosure = item.find("enclosure")
        if enclosure is None or item.find(namespace + "channel") is not None:
            continue
        build = item.findtext(namespace + "version")
        if not build or not build.isdecimal():
            raise ValueError("Full feed entry lacks a numeric build")
        url = urlparse(enclosure.get("url", ""))
        if url.scheme not in ("https", "http") or url.query or url.fragment:
            raise ValueError("Unexpected release download URL")
        name = Path(url.path).name
        if not re.fullmatch(r"Kite-(?:Intel-)?\d+\.\d+\.\d+(?:-\d+)?\.dmg", name):
            raise ValueError(f"Unexpected full release filename: {name}")
        candidates.append((int(build), name))
    if not candidates:
        raise ValueError("Feed has no full releases")
    if len({build for build, _ in candidates}) != len(candidates):
        raise ValueError("Feed contains duplicate release builds")
    return max(candidates)[1]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("feed", type=Path)
    parser.add_argument("--apply-policy", type=Path)
    args = parser.parse_args()
    if args.apply_policy:
        apply_public_release(args.feed, args.apply_policy)
    print(latest_full_download(args.feed))
