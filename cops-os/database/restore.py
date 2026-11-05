#!/usr/bin/env python3
"""Offline SQLite restore to a NEW path; never overwrites an active database."""
import argparse
import hashlib
import os
from pathlib import Path
import tempfile
from service import backup, integrity, readonly


def restore(source, destination, expected_sha256):
    source, destination = Path(source), Path(destination)
    digest = hashlib.sha256()
    with source.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    if digest.hexdigest() != expected_sha256:
        raise ValueError("backup digest mismatch")
    if destination.exists():
        raise FileExistsError("restore target already exists")
    connection = readonly(source)
    try:
        if not integrity(connection):
            raise ValueError("backup integrity check failed")
    finally:
        connection.close()
    # A private temporary directory on the destination filesystem permits an
    # atomic no-overwrite hard link. A racing target creation fails safely.
    with tempfile.TemporaryDirectory(prefix=".restore-", dir=destination.parent) as staging:
        result = backup(source, Path(staging))
        staged = Path(staging) / result["backup_id"]
        os.link(staged, destination)
        directory_fd = os.open(destination.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--sha256", required=True)
    args = parser.parse_args()
    restore(args.source, args.destination, args.sha256)


if __name__ == "__main__":
    main()
