#!/usr/bin/env python3
"""Check or bump Tandem's semver version across all 5 canonical manifests.

Synced files:
  - Sources/TandemCore/MCPProtocol.swift (`public static let serverVersion = "..."`)
  - mac/Resources/Info.plist (`CFBundleShortVersionString` & `CFBundleVersion`)
  - plugin.json (`"version"`)
  - plugin/plugin.json (`"version"`)
  - .claude-plugin/plugin.json (`"version"`)
"""

from __future__ import annotations

import argparse
import json
import pathlib
import plistlib
import re
import sys


SEMVER_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
SWIFT_VER_RE = re.compile(r'(public static let serverVersion = ")(\d+\.\d+\.\d+)(")')


def parse_semver(ver: str) -> tuple[int, int, int]:
    m = SEMVER_RE.match(ver.strip())
    if not m:
        raise ValueError(f"Invalid semver '{ver}' (expected X.Y.Z)")
    return int(m.group(1)), int(m.group(2)), int(m.group(3))


def read_versions(repo: pathlib.Path) -> dict[str, str]:
    out: dict[str, str] = {}

    swift_path = repo / "Sources/TandemCore/MCPProtocol.swift"
    swift_text = swift_path.read_text(encoding="utf-8")
    m = SWIFT_VER_RE.search(swift_text)
    if not m:
        raise ValueError(f"Could not find serverVersion in {swift_path}")
    out["MCPProtocol.swift"] = m.group(2)

    plist_path = repo / "mac/Resources/Info.plist"
    with plist_path.open("rb") as fh:
        plist = plistlib.load(fh)
    out["Info.plist:CFBundleShortVersionString"] = str(plist.get("CFBundleShortVersionString", ""))
    out["Info.plist:CFBundleVersion"] = str(plist.get("CFBundleVersion", ""))

    for rel in ("plugin.json", "plugin/plugin.json", ".claude-plugin/plugin.json"):
        p = repo / rel
        obj = json.loads(p.read_text(encoding="utf-8"))
        out[rel] = str(obj.get("version", ""))

    return out


def check_versions(repo: pathlib.Path, min_ver: str = "3.4.0") -> str:
    versions = read_versions(repo)
    unique = set(versions.values())
    if len(unique) != 1:
        details = ", ".join(f"{k}={v}" for k, v in versions.items())
        raise ValueError(f"Version mismatch across manifests: {details}")
    ver = next(iter(unique))
    parsed = parse_semver(ver)
    if parsed < parse_semver(min_ver):
        raise ValueError(f"Version {ver} is older than minimum {min_ver}")
    return ver


def write_version(repo: pathlib.Path, new_ver: str) -> None:
    parse_semver(new_ver)

    swift_path = repo / "Sources/TandemCore/MCPProtocol.swift"
    swift_text = swift_path.read_text(encoding="utf-8")
    new_swift, count = SWIFT_VER_RE.subn(rf"\g<1>{new_ver}\g<3>", swift_text, count=1)
    if count != 1:
        raise ValueError(f"Failed to replace serverVersion in {swift_path}")
    swift_path.write_text(new_swift, encoding="utf-8")

    plist_path = repo / "mac/Resources/Info.plist"
    plist_text = plist_path.read_text(encoding="utf-8")
    new_plist, c1 = re.subn(
        r"(<key>CFBundleShortVersionString</key>\s*<string>)[^<]+(</string>)",
        rf"\g<1>{new_ver}\g<2>",
        plist_text,
        count=1,
    )
    new_plist, c2 = re.subn(
        r"(<key>CFBundleVersion</key>\s*<string>)[^<]+(</string>)",
        rf"\g<1>{new_ver}\g<2>",
        new_plist,
        count=1,
    )
    if c1 != 1 or c2 != 1:
        raise ValueError(f"Failed to replace bundle version keys in {plist_path}")
    plist_path.write_text(new_plist, encoding="utf-8")

    for rel in ("plugin.json", "plugin/plugin.json", ".claude-plugin/plugin.json"):
        p = repo / rel
        obj = json.loads(p.read_text(encoding="utf-8"))
        obj["version"] = new_ver
        p.write_text(json.dumps(obj, indent=2) + "\n", encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(description="Check or bump Tandem version across all 5 manifests.")
    ap.add_argument("--repo", type=pathlib.Path, default=pathlib.Path("/Users/johnsharpe/Work/tandem"))
    mode = ap.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="Verify all manifests match a valid semver >= 3.4.0.")
    mode.add_argument("--next-patch", action="store_true", help="Bump PATCH by 1 across all manifests.")
    mode.add_argument("--set", dest="set_ver", metavar="X.Y.Z", help="Set exact X.Y.Z version across all manifests.")
    args = ap.parse_args()

    try:
        if args.check:
            print(check_versions(args.repo))
        elif args.next_patch:
            cur = check_versions(args.repo)
            maj, minor, patch = parse_semver(cur)
            nxt = f"{maj}.{minor}.{patch + 1}"
            write_version(args.repo, nxt)
            print(check_versions(args.repo))
        else:
            write_version(args.repo, args.set_ver.strip())
            print(check_versions(args.repo))
    except Exception as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
