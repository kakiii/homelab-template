#!/usr/bin/env python3
import argparse
from contextlib import closing
import json
from pathlib import Path, PurePosixPath
import shutil
import sqlite3
import sys
import tarfile
import tempfile


def verify_backup(kind, archive):
    with tempfile.TemporaryDirectory(prefix="verify-backup-") as temporary:
        root = Path(temporary).resolve()
        with tarfile.open(archive, "r:gz") as source:
            members = source.getmembers()
            paths = set()
            for member in members:
                path = PurePosixPath(member.name)
                if path.is_absolute() or ".." in path.parts:
                    raise ValueError("archive contains an unsafe path")
                if not member.isdir() and not member.isfile():
                    raise ValueError("archive contains a link or special file")
                if path in paths:
                    raise ValueError("archive contains duplicate paths")
                paths.add(path)
                if kind == "vaultwarden" and path.parts[:1] != ("vw-data",):
                    raise ValueError("archive contains files outside vw-data")
            # Copy only regular files, without archive ownership or permissions.
            for member in members:
                target = root.joinpath(*PurePosixPath(member.name).parts)
                if member.isdir():
                    target.mkdir(parents=True, exist_ok=True, mode=0o700)
                else:
                    target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                    with source.extractfile(member) as incoming, target.open("xb") as outgoing:
                        shutil.copyfileobj(incoming, outgoing)

        if kind == "vaultwarden":
            database = root / "vw-data/db.sqlite3"
            if not database.is_file():
                raise ValueError("Vaultwarden database is missing")
            with closing(sqlite3.connect(database.as_uri() + "?mode=ro", uri=True)) as connection:
                if connection.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
                    raise ValueError("Vaultwarden database integrity check failed")
                for table in ("users", "ciphers", "attachments"):
                    if connection.execute(
                        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
                        (table,),
                    ).fetchone() is None:
                        raise ValueError("Vaultwarden database schema is incomplete")
                for attachment, cipher in connection.execute("SELECT id, cipher_uuid FROM attachments"):
                    if any(
                        not isinstance(value, str) or not value or PurePosixPath(value).name != value
                        for value in (attachment, cipher)
                    ):
                        raise ValueError("a Vaultwarden attachment reference is invalid")
                    path = root / "vw-data/attachments" / cipher / attachment
                    if root / "vw-data/attachments" not in path.resolve().parents or not path.is_file():
                        raise ValueError("a Vaultwarden attachment is missing")
            config = root / "vw-data/config.json"
            if config.exists():
                json.loads(config.read_text())
        else:
            if not (root / "configuration.yaml").is_file():
                raise ValueError("Home Assistant configuration.yaml is missing")
            for name in ("core.config", "core.config_entries"):
                if not (root / ".storage" / name).is_file():
                    raise ValueError("Home Assistant core storage is missing")
            for path in (root / ".storage").iterdir():
                if path.is_file() and path.suffix != ".pem":
                    content = json.loads(path.read_text())
                    if path.name in ("core.config", "core.config_entries") and (
                        not isinstance(content, dict) or "data" not in content
                    ):
                        raise ValueError("Home Assistant storage is invalid")


def main():
    parser = argparse.ArgumentParser(description="Verify a backup offline without touching live data.")
    parser.add_argument("kind", choices=("vaultwarden", "homeassistant"))
    parser.add_argument("archive", type=Path)
    args = parser.parse_args()
    try:
        verify_backup(args.kind, args.archive)
    except (OSError, ValueError, EOFError, tarfile.TarError, sqlite3.Error):
        print("Backup verification failed: unsafe archive, missing data, or invalid contents", file=sys.stderr)
        return 1
    print(f"Backup verified: {args.kind} (offline checks only)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
