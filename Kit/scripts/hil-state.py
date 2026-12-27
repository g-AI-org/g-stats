#!/usr/bin/env python3
"""Fingerprint the source snapshot and compare the app's launch receipt."""

import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys


def fingerprint(root, snapshot):
    names = subprocess.check_output(
        ["git", "-C", root, "ls-files", "-z", "--cached", "--others", "--exclude-standard"]
    )
    digest = hashlib.sha256()
    for name in sorted(set(names.split(b"\0")) - {b""}):
        path = Path(snapshot, os.fsdecode(name))
        if path.is_symlink():
            contents = os.fsencode(os.readlink(path))
            kind = b"link"
        elif path.is_file():
            contents = path.read_bytes()
            kind = b"file"
        else:
            contents = b""
            kind = b"missing"
        for part in (name, kind, contents):
            digest.update(len(part).to_bytes(8, "big"))
            digest.update(part)
    return digest.hexdigest()


def verify(receipt, launch_id, source, pid, app, page, expected, mode=""):
    metadata = json.loads(Path(receipt).read_text())
    fields = [("launch", launch_id), ("source", source), ("pid", int(pid)), ("bundle", app)]
    if mode != "--identity-only":
        fields.append(("page", page))
    for key, value in fields:
        if metadata.get(key) != value:
            raise ValueError(f"{key}: expected {value!r}, got {metadata.get(key)!r}")
    missing = set(filter(None, map(str.strip, expected.split(",")))) - set(metadata["controls"])
    if missing:
        raise ValueError("Missing visible controls: " + ", ".join(sorted(missing)))
    print(f"Build {source[:12]} verified by PID {pid}")
    if page:
        print(f"Opened {page} · visible controls: {', '.join(metadata['controls']) or 'none reported'}")


def status(receipt, root):
    metadata = json.loads(Path(receipt).read_text())
    pid = metadata["pid"]
    expected = Path(metadata["bundle"], "Contents", "MacOS", Path(metadata["bundle"]).stem)
    result = subprocess.run(
        ["/bin/ps", "-p", str(pid), "-o", "comm="], capture_output=True, text=True
    )
    if result.returncode != 0 or Path(result.stdout.strip()).resolve() != expected.resolve():
        raise ValueError(f"Last verified launch (PID {pid}) is no longer running from {metadata['bundle']}.")
    print(f"Running build {metadata['source'][:12]} (PID {pid}) from {metadata['bundle']}")
    if metadata["page"]:
        print(f"Opened {metadata['page']} with: {', '.join(metadata['controls']) or 'no labeled controls'}")
    if metadata["source"] != fingerprint(root, root):
        raise ValueError("The working tree differs from the running build.")
    print("The working tree matches the running build.")


def stamp_version(plist, identity):
    source = json.loads(Path(identity).read_text())
    path = Path(plist)
    metadata = plistlib.loads(path.read_bytes())
    for key, field in (("Version", "version"), ("Commit", "commit"), ("Dirty", "dirty"), ("Shallow", "shallow")):
        if field in source:
            metadata[f"GStatsSource{key}"] = source[field]
    path.write_bytes(plistlib.dumps(metadata, fmt=plistlib.FMT_BINARY))


if __name__ == "__main__":
    command, *args = sys.argv[1:]
    try:
        if command == "fingerprint":
            print(fingerprint(*args))
        elif command == "verify":
            verify(*args)
        elif command == "status":
            status(*args)
        elif command == "stamp-version":
            stamp_version(*args)
        else:
            raise ValueError(f"Unknown command: {command}")
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
