#!/usr/bin/env python3
"""Reject developer paths in the assembled app, including bundled frameworks."""
import mmap
import os
from pathlib import Path
import re
import sys


def check_bundle(bundle):
    if not (bundle / "Contents/MacOS/Barc").is_file():
        raise SystemExit("Expected a built Barc application")
    # Inspect bytes directly, including NUL-separated strings in Mach-O slices.
    # WebKit and Chromium reference these macOS system mounts.
    # Never print the matched path to a public build log.
    pattern = re.compile(rb'/(?:Users/|Volumes/(?!Preboot/Cryptexes/|Data/private["]|Data/["]))[^/\x00\r\n]{1,255}/')
    failed = False
    for root, _, files in os.walk(bundle, onerror=raise_error):
        for name in files:
            path = Path(root) / name
            if path.is_symlink() or not path.stat().st_size:
                continue
            with path.open("rb") as source, mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ) as data:
                if pattern.search(data):
                    print(f"Local path in {path.relative_to(bundle)}", file=sys.stderr)
                    failed = True
    if failed:
        raise SystemExit("Remove local paths and rebuild before distribution.")


def raise_error(error):
    raise error


if __name__ == "__main__":
    check_bundle(Path(sys.argv[1]))
