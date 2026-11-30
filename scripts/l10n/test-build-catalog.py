"""Focused checks for refreshing plural shards without extraction."""
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("build_catalog", Path(__file__).with_name("build-catalog.py"))
build = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build)


class RefreshPluralsTests(unittest.TestCase):
    def test_refresh_preserves_other_entries_and_metadata(self):
        with tempfile.TemporaryDirectory() as directory:
            catalog = Path(directory) / "catalog.json"
            original = {"sourceLanguage": "en", "version": "1.0", "strings": {
                "%lld comments": {"comment": "keep", "extractionState": "manual", "localizations": {}},
                "untouched": {"comment": "also keep"}}}
            catalog.write_text(json.dumps(original))
            forms = {"%lld comments": {"en": {"one": "%lld comment", "other": "%lld comments"}}}
            with patch.object(build, "CATALOG", catalog), patch.object(build, "load", return_value=forms):
                build.refresh_plurals(["%lld comments"])
            actual = json.loads(catalog.read_text())
            self.assertEqual(actual["strings"]["untouched"], original["strings"]["untouched"])
            entry = actual["strings"]["%lld comments"]
            self.assertEqual(entry["comment"], "keep")
            self.assertEqual(entry["extractionState"], "manual")
            self.assertEqual(entry["localizations"]["en"]["variations"]["plural"]["one"], build.unit("%lld comment"))

    def test_missing_catalog_or_shard_key_never_writes(self):
        for forms in [{}, {"new": {"en": {"other": "new"}}}]:
            with tempfile.TemporaryDirectory() as directory:
                catalog = Path(directory) / "catalog.json"
                original = '{"sourceLanguage":"en","strings":{},"version":"1.0"}'
                catalog.write_text(original)
                with patch.object(build, "CATALOG", catalog), patch.object(build, "load", return_value=forms):
                    with self.assertRaises(SystemExit):
                        build.refresh_plurals(["new"])
                self.assertEqual(catalog.read_text(), original)


if __name__ == "__main__":
    unittest.main()
