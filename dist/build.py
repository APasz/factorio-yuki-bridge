#!/usr/bin/env python3
"""Build the Factorio release ZIP alongside this script."""

import json
import re
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import cast
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

MANIFEST = "info.json"
MOD_FILES = (MANIFEST, "control.lua", "thumbnail.png")
MAX_VERSION_PART = 65535


def release_name(info: bytes) -> str:
    """Validate the mod portal name and Factorio's three-part version."""
    match cast(object, json.loads(info)):
        case {"name": str(name), "version": str(version)}:
            pass
        case _:
            raise ValueError("info.json requires a mod name and version as strings")
    if not re.fullmatch(r"[A-Za-z0-9_-]+", name):
        raise ValueError("info.json must specify a valid mod name")
    parts = version.split(".")
    if len(parts) != 3 or any(
        not part.isascii() or not part.isdecimal() or int(part) > MAX_VERSION_PART
        for part in parts
    ):
        raise ValueError("info.json must specify a valid three-part mod version")
    return f"{name}_{version}"


def build(dist: Path) -> Path:
    """Publish a complete archive atomically, even when rebuilding the same version."""
    files = {name: (dist.parent / name).read_bytes() for name in MOD_FILES}
    stem = release_name(files[MANIFEST])
    target = dist / f"{stem}.zip"
    with TemporaryDirectory(dir=dist) as staging:
        archive = Path(staging) / target.name
        with ZipFile(archive, "w") as output:
            for filename, content in files.items():
                # Fixed metadata keeps rebuilds independent of local file timestamps and modes.
                entry = ZipInfo(f"{stem}/{filename}")
                entry.external_attr = 0o100644 << 16
                output.writestr(entry, content, compress_type=ZIP_DEFLATED)
        return archive.replace(target)


if __name__ == "__main__":
    print(build(Path(__file__).resolve().parent))
