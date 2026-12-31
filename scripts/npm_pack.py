#!/usr/bin/env python3
"""Assemble the npm package from the release archives.

usage: npm_pack.py DIST OUT

DIST holds cinnamon-PLATFORM.tar.gz for every platform. OUT must not exist.
The version comes from build.zig.zon.
"""
import json
import re
import shutil
import sys
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PLATFORMS = ("linux-x64", "linux-arm64")


def version():
    return re.search(r'\.version = "([^"]+)"', (ROOT / "build.zig.zon").read_text())[1]


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    dist, out = map(Path, sys.argv[1:])
    package = json.loads((ROOT / "npm/package.json").read_text())
    package["version"] = version()
    # The binary's own version string is separate; don't ship a mismatch.
    marker = f"cinnamon {package['version']}\n".encode()

    out.mkdir(parents=True)
    for platform in PLATFORMS:
        with tarfile.open(dist / f"cinnamon-{platform}.tar.gz") as archive:
            binary = archive.extractfile("cinnamon").read()
            notices = archive.extractfile("THIRD_PARTY_NOTICES.md").read()
        if marker not in binary:
            sys.exit(f"{platform}: binary doesn't report {package['version']}; "
                     "update version_string in src/main.zig")
        target = out / "vendor" / platform / "cinnamon"
        target.parent.mkdir(parents=True)
        target.write_bytes(binary)
        target.chmod(0o755)
    (out / "package.json").write_text(json.dumps(package, indent=2) + "\n")
    shutil.copy(ROOT / "npm/cmn.sh", out)
    shutil.copy(ROOT / "README.md", out)
    shutil.copy(ROOT / "LICENSE", out)
    (out / "THIRD_PARTY_NOTICES.md").write_bytes(notices)
    print(f"{package['name']}@{package['version']}")


main()
