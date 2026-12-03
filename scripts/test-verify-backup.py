#!/usr/bin/env python3
from contextlib import closing
import importlib.util
import io
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("verify-backup.py")
SPEC = importlib.util.spec_from_file_location("verify_backup", SCRIPT)
VERIFIER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(VERIFIER)


class VerifyBackupTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.archive = self.root / "backup.tar.gz"

    def write_archive(self, files, extra=None):
        with tarfile.open(self.archive, "w:gz") as archive:
            for name, content in files.items():
                member = tarfile.TarInfo(name)
                member.size = len(content)
                archive.addfile(member, io.BytesIO(content))
            if extra is not None:
                archive.addfile(extra)

    def vaultwarden(self, attachment=True):
        database = self.root / "db.sqlite3"
        with closing(sqlite3.connect(database)) as connection:
            connection.executescript(
                "CREATE TABLE users (id TEXT); CREATE TABLE ciphers (id TEXT);"
                "CREATE TABLE attachments (id TEXT, cipher_uuid TEXT);"
                "INSERT INTO attachments VALUES ('file-id', 'cipher-id');"
            )
            connection.commit()
        files = {"vw-data/db.sqlite3": database.read_bytes()}
        if attachment:
            files["vw-data/attachments/cipher-id/file-id"] = b"encrypted attachment"
        return files

    def homeassistant(self):
        storage = json.dumps({"version": 1, "data": {}}).encode()
        return {
            "./configuration.yaml": b"default_config:\n",
            "./.storage/core.config": storage,
            "./.storage/core.config_entries": storage,
        }

    def test_complete_vaultwarden(self):
        self.write_archive(self.vaultwarden())
        VERIFIER.verify_backup("vaultwarden", self.archive)

    def test_missing_attachment(self):
        self.write_archive(self.vaultwarden(attachment=False))
        with self.assertRaisesRegex(ValueError, "attachment is missing"):
            VERIFIER.verify_backup("vaultwarden", self.archive)

    def test_attachment_reference_cannot_escape_attachment_directory(self):
        files = self.vaultwarden()
        database = self.root / "db.sqlite3"
        with closing(sqlite3.connect(database)) as connection:
            connection.execute("UPDATE attachments SET cipher_uuid = '..'")
            connection.commit()
        files["vw-data/db.sqlite3"] = database.read_bytes()
        files["vw-data/file-id"] = b"not an attachment"
        self.write_archive(files)
        with self.assertRaisesRegex(ValueError, "attachment is missing"):
            VERIFIER.verify_backup("vaultwarden", self.archive)

    def test_corrupt_database(self):
        self.write_archive({"vw-data/db.sqlite3": b"not a sqlite database"})
        with self.assertRaises(sqlite3.DatabaseError):
            VERIFIER.verify_backup("vaultwarden", self.archive)

    def test_unrelated_database(self):
        self.write_archive({"vw-data/db.sqlite3": b""})
        with self.assertRaisesRegex(ValueError, "schema is incomplete"):
            VERIFIER.verify_backup("vaultwarden", self.archive)

    def test_complete_homeassistant(self):
        self.write_archive(self.homeassistant())
        VERIFIER.verify_backup("homeassistant", self.archive)

    def test_homeassistant_pem_credentials(self):
        files = self.homeassistant()
        files["./.storage/androidtv_remote_cert.pem"] = (
            b"-----BEGIN CERTIFICATE-----\nfixture\n-----END CERTIFICATE-----\n"
        )
        files["./.storage/androidtv_remote_key.pem"] = (
            b"-----BEGIN PRIVATE KEY-----\nfixture\n-----END PRIVATE KEY-----\n"
        )
        self.write_archive(files)
        VERIFIER.verify_backup("homeassistant", self.archive)

    def test_missing_storage(self):
        files = self.homeassistant()
        del files["./.storage/core.config_entries"]
        self.write_archive(files)
        with self.assertRaisesRegex(ValueError, "storage is missing"):
            VERIFIER.verify_backup("homeassistant", self.archive)

    def test_homekit_state_without_store_envelope(self):
        files = self.homeassistant()
        files["./.storage/homekit.fixture.state"] = b'{"accessories_hash": "fixture", "config_version": 1}'
        self.write_archive(files)
        VERIFIER.verify_backup("homeassistant", self.archive)

    def test_invalid_core_storage_envelope(self):
        files = self.homeassistant()
        files["./.storage/core.config"] = b'{}'
        self.write_archive(files)
        with self.assertRaisesRegex(ValueError, "storage is invalid"):
            VERIFIER.verify_backup("homeassistant", self.archive)

    def test_invalid_storage(self):
        files = self.homeassistant()
        files["./.storage/auth"] = b"invalid secret contents"
        self.write_archive(files)
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "homeassistant", str(self.archive)],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertEqual(
            result.stderr,
            "Backup verification failed: unsafe archive, missing data, or invalid contents\n",
        )

    def test_unsafe_archive_entries(self):
        for name, kind in (
            ("../outside", tarfile.REGTYPE),
            ("/outside", tarfile.REGTYPE),
            ("directory/../../outside", tarfile.REGTYPE),
            ("link", tarfile.SYMTYPE),
            ("link", tarfile.LNKTYPE),
            ("device", tarfile.CHRTYPE),
            ("pipe", tarfile.FIFOTYPE),
            ("./configuration.yaml", tarfile.REGTYPE),
        ):
            with self.subTest(name=name, kind=kind):
                member = tarfile.TarInfo(name)
                member.type = kind
                member.linkname = "../outside"
                self.write_archive(self.homeassistant(), extra=member)
                with self.assertRaises(ValueError):
                    VERIFIER.verify_backup("homeassistant", self.archive)
        self.assertFalse((self.root / "outside").exists())

    def test_reject_vaultwarden_files_outside_data(self):
        self.write_archive({"other/file": b""})
        with self.assertRaisesRegex(ValueError, "outside vw-data"):
            VERIFIER.verify_backup("vaultwarden", self.archive)


if __name__ == "__main__":
    unittest.main()
