"""Offline unit tests for pure appstore.py helpers.

No network, no depot writes. Run with:
  PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests -t . -q
"""

from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import appstore  # noqa: E402


class VersionTupleTests(unittest.TestCase):
    def test_orders_numeric_parts(self):
        self.assertLess(appstore.version_tuple("1.2.9"), appstore.version_tuple("1.2.10"))
        self.assertLess(appstore.version_tuple("16.0.17932"), appstore.version_tuple("16.0.18000"))

    def test_v_prefix_and_empty(self):
        self.assertEqual(appstore.version_tuple("v22.11.0"), (22, 11, 0))
        self.assertEqual(appstore.version_tuple(None), ())
        self.assertEqual(appstore.version_tuple(""), ())


class NormalizeTests(unittest.TestCase):
    def test_collapses_whitespace(self):
        self.assertEqual(appstore.normalize_space("  Brave   Software "), "brave software")
        self.assertEqual(appstore.normalize_space(None), "")


class ParseDnTests(unittest.TestCase):
    def test_openssl_subject(self):
        fields = appstore.parse_dn("/C=US/O=Brave Software, Inc./CN=Brave Software, Inc.")
        self.assertEqual(fields["C"], "US")
        self.assertEqual(fields["O"], "Brave Software, Inc.")
        self.assertEqual(fields["CN"], "Brave Software, Inc.")

    def test_escaped_separator(self):
        fields = appstore.parse_dn(r"/O=Acme\, Inc./CN=Acme")
        self.assertEqual(fields["O"], "Acme, Inc.")

    def test_empty_subject(self):
        self.assertEqual(appstore.parse_dn(None), {})
        self.assertEqual(appstore.parse_dn(""), {})


class PublisherTests(unittest.TestCase):
    SUBJECT = "/C=US/O=Brave Software, Inc./CN=Brave Software, Inc."

    def test_org_or_cn_match(self):
        self.assertTrue(appstore.publisher_matches(self.SUBJECT, "Brave Software, Inc."))

    def test_mismatch(self):
        self.assertFalse(appstore.publisher_matches(self.SUBJECT, "Google LLC"))

    def test_no_expectation_allows_any(self):
        self.assertTrue(appstore.publisher_matches(self.SUBJECT, None))
        self.assertTrue(appstore.publisher_matches(None, None))

    def test_expected_list(self):
        self.assertTrue(
            appstore.publisher_matches(self.SUBJECT, ["Other Corp", "Brave Software, Inc."])
        )


class VersionFromUrlTests(unittest.TestCase):
    def test_github(self):
        app = {"Latest": {"Kind": "github"}, "Url": "https://github.com/o/r/releases/download/v1.2.3/setup.exe"}
        self.assertEqual(appstore.version_from_url(app), "v1.2.3")

    def test_node_lts(self):
        app = {"Latest": {"Kind": "node-lts"}, "Url": "https://nodejs.org/dist/v22.11.0/node-v22.11.0-x64.msi"}
        self.assertEqual(appstore.version_from_url(app), "22.11.0")

    def test_python(self):
        app = {"Latest": {"Kind": "python"}, "Url": "https://www.python.org/ftp/python/3.13.1/python-3.13.1-amd64.exe"}
        self.assertEqual(appstore.version_from_url(app), "3.13.1")

    def test_7zip(self):
        app = {"Latest": {"Kind": "7zip"}, "Url": "https://www.7-zip.org/a/7z2408-x64.exe"}
        self.assertEqual(appstore.version_from_url(app), "24.08")

    def test_winrar(self):
        app = {"Latest": {"Kind": "winrar"}, "Url": "https://example.test/winrar-x64-624.exe"}
        self.assertEqual(appstore.version_from_url(app), "6.24")

    def test_vlc(self):
        app = {"Latest": {"Kind": "vlc"}, "Url": "https://example.test/vlc-3.0.21-win64.msi"}
        self.assertEqual(appstore.version_from_url(app), "3.0.21")

    def test_slack(self):
        app = {"Latest": {"Kind": "slack"}, "Url": "https://example.test/x64/4.41.96/app.msi"}
        self.assertEqual(appstore.version_from_url(app), "4.41.96")

    def test_libreoffice(self):
        app = {"Latest": {"Kind": "libreoffice"}, "Url": "https://example.test/LibreOffice_24.8.4_Win_x86-64.msi"}
        self.assertEqual(appstore.version_from_url(app), "24.8.4")

    def test_static_regex(self):
        app = {"Latest": {"Kind": "static", "VersionRegex": r"Setup-([\d.]+)\.exe"}, "Url": "https://example.test/Setup-1.0.5.exe"}
        self.assertEqual(appstore.version_from_url(app), "1.0.5")

    def test_unresolvable(self):
        self.assertIsNone(appstore.version_from_url({"Url": "https://example.test/latest.exe"}))


class MagicTests(unittest.TestCase):
    def _app(self, name: str, head: bytes, size: int = 16) -> Path:
        path = Path(self.tmp.name) / name
        path.write_bytes(head + b"\x00" * max(0, size - len(head)))
        return path

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def test_exe(self):
        self.assertTrue(appstore.magic_ok(self._app("a.exe", b"MZ"), "exe"))

    def test_msi(self):
        self.assertTrue(appstore.magic_ok(self._app("a.msi", b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1"), "msi"))

    def test_zip_container(self):
        self.assertTrue(appstore.magic_ok(self._app("a.msix", b"PK\x03\x04"), "msix"))

    def test_iso_volume_descriptor(self):
        path = Path(self.tmp.name) / "a.iso"
        path.write_bytes(b"\x00" * (0x8001 + 5))
        with path.open("r+b") as handle:
            handle.seek(0x8001)
            handle.write(b"CD001")
        self.assertTrue(appstore.magic_ok(path, "iso"))

    def test_rejects_wrong_magic(self):
        self.assertFalse(appstore.magic_ok(self._app("a.exe", b"PK\x03\x04"), "exe"))


class SelectAppsTests(unittest.TestCase):
    CATALOG = {
        "Browsers": [
            {"Name": "Brave Browser", "File": "Brave.exe", "Type": "exe"},
            {"Name": "Google Chrome", "File": "Chrome.exe", "Type": "exe"},
        ],
        "Utilities": [{"Name": "7-Zip", "File": "7-Zip.exe", "Type": "exe"}],
    }

    def test_all(self):
        self.assertEqual(len(appstore.select_apps(self.CATALOG)), 3)

    def test_by_category(self):
        selected = appstore.select_apps(self.CATALOG, only=["Browsers"])
        self.assertEqual(len(selected), 2)

    def test_by_name_and_stem(self):
        self.assertEqual(len(appstore.select_apps(self.CATALOG, apps=["chrome"])), 1)
        self.assertEqual(len(appstore.select_apps(self.CATALOG, apps=["7-zip"])), 1)

    def test_unknown_raises(self):
        with self.assertRaises(appstore.AppstoreError):
            appstore.select_apps(self.CATALOG, apps=["does-not-exist"])


if __name__ == "__main__":
    unittest.main()
