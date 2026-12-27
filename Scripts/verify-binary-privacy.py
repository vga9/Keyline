#!/usr/bin/env python3
"""Reject local build-root strings in a distribution executable; never print them."""
import sys
from pathlib import Path


def contains_build_paths(data: bytes) -> bool:
    return any(marker in data for marker in (
        b"/Users/", b"/private/tmp/", b"/tmp/", b"/var/folders/", b"/private/var/folders/",
    ))


def main() -> None:
    if len(sys.argv) < 2:
        raise SystemExit("Expected one or more executables.")
    for argument in sys.argv[1:]:
        path = Path(argument)
        if not path.is_file() or path.is_symlink():
            raise SystemExit("Expected a regular distribution executable.")
        if contains_build_paths(path.read_bytes()):
            raise SystemExit("Distribution executable contains a local build path; refusing publication.")
    print("PASS: no local home/temp build paths in distribution executables.")


if __name__ == "__main__":
    main()
