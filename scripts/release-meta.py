#!/usr/bin/env python3
"""Write release-meta.json, read by Check for updates (Native/GSUpdater.m)."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True).strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag", help="release tag the assets are published under")
    parser.add_argument("dylib", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    data = args.dylib.read_bytes()
    version = next(
        line.split(":", 1)[1].strip()
        for line in (ROOT / "control").read_text().splitlines()
        if line.startswith("Version:")
    )
    meta = {
        "schema": 1,
        "version": version,
        "releaseTag": args.tag,
        "commit": git("rev-parse", "HEAD"),
        # Same value the Makefile embeds as GS_COMMIT_TIME; newer means update.
        "commitTime": int(git("log", "-1", "--format=%ct")),
        "assets": {
            "dylib": {
                "fileName": args.dylib.name,
                "sizeBytes": len(data),
                "sha256": hashlib.sha256(data).hexdigest(),
            }
        },
    }
    args.output.write_text(json.dumps(meta, indent=2) + "\n")
    print(json.dumps(meta, indent=2))


if __name__ == "__main__":
    main()
