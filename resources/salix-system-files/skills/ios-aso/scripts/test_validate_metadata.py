import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import validate_metadata  # noqa: E402


def run(*args):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        code = validate_metadata.main([str(a) for a in args])
    return code, json.loads(out.getvalue())


def codes(result, key="warnings"):
    return {(i["code"], i.get("locale"), i.get("term")) for i in result[key]}


class ValidateMetadataTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, rel, content):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(content) if not isinstance(content, str) else content, encoding="utf-8")
        return path

    def test_over_limit_fields_fail_with_counts(self):
        path = self.write("en.json", {
            "locale": "en-US",
            "name": "N" * 31,
            "keywords": "k" * 100,
            "promotionalText": "p" * 171,
        })
        code, result = run(path)
        self.assertEqual(code, 1)
        self.assertFalse(result["ok"])
        errors = {(e["field"], e["over_by"]) for e in result["errors"] if e["code"] == "field_too_long"}
        self.assertEqual(errors, {("name", 1), ("promotional_text", 1)})
        self.assertEqual(result["locales"]["en-US"]["keywords"]["display"], "100/100")

    def test_limits_count_characters_not_bytes(self):
        path = self.write("zh.json", {"zh-Hans": {"name": "字" * 30, "subtitle": "字" * 31}})
        code, result = run(path)
        self.assertEqual(code, 1)
        self.assertEqual([e["field"] for e in result["errors"]], ["subtitle"])

    def test_keyword_waste_and_claims_are_warnings(self):
        path = self.write("m.json", {"en-US": {
            "name": "Comma: AI Assistant",
            "subtitle": "Best free chat",
            "keywords": "ai, notes,note,app,calendar,calendar",
        }})
        code, result = run(path)
        self.assertEqual(code, 0)
        found = codes(result)
        self.assertIn(("keyword_comma_spaces", "en-US", None), found)
        self.assertIn(("keyword_in_title", "en-US", "ai"), found)
        self.assertIn(("keyword_stopword", "en-US", "app"), found)
        self.assertIn(("keyword_plural", "en-US", "notes"), found)
        self.assertIn(("keyword_repeated", "en-US", "calendar"), found)
        self.assertIn(("price_or_claim_in_title", "en-US", "best"), found)
        self.assertIn(("price_or_claim_in_title", "en-US", "free"), found)
        self.assertEqual(sum(1 for c in found if c[0] == "keyword_plural"), 1)

    def test_cjk_keyword_already_in_name(self):
        path = self.write("m.json", {"zh-Hans": {"name": "逗号 AI 助手", "keywords": "助手,日程"}})
        _, result = run(path)
        self.assertIn(("keyword_in_title", "zh-Hans", "助手"), codes(result))
        self.assertNotIn(("keyword_in_title", "zh-Hans", "日程"), codes(result))

    def test_us_storefront_combines_indexed_locales(self):
        path = self.write("m.json", {
            "en-US": {"keywords": "planner,todo"},
            "es-MX": {"keywords": "agenda,todo"},
            "zh-Hans": {"keywords": "日程"},
        })
        _, result = run(path, "--storefront", "us")
        us = result["storefronts"]["US"]
        self.assertEqual(us["present_locales"], ["en-US", "es-MX", "zh-Hans"])
        self.assertEqual(us["unique_keyword_terms"], 4)
        self.assertEqual(us["keyword_characters_used"], 12 + 11 + 6)
        self.assertEqual(us["cross_locale_duplicates"], [{"term": "todo", "locales": ["en-US", "es-MX"]}])
        self.assertIn(("keyword_cross_locale_duplicate", "es-MX", "todo"), codes(result))

    def test_asc_layout_reads_app_info_and_newest_version(self):
        self.write("metadata/app-info/en-US.json", {"name": "Comma", "subtitle": "AI teammate"})
        self.write("metadata/version/1.9.0/en-US.json", {"keywords": "old", "whatsNew": "x"})
        self.write("metadata/version/1.10.0/en-US.json", {"keywords": "new," + "k" * 99})
        code, result = run(self.root)
        self.assertEqual((result["layout"], result["version"]), ("asc", "1.10.0"))
        self.assertEqual(code, 1)
        self.assertEqual(result["errors"][0]["field"], "keywords")
        self.assertEqual(result["locales"]["en-US"]["name"]["display"], "5/30")

        code, result = run(self.root, "--version", "1.9.0")
        self.assertEqual((code, result["version"]), (0, "1.9.0"))
        self.assertIn("whats_new", result["locales"]["en-US"])

    def test_fastlane_layout(self):
        self.write("fastlane/metadata/en-US/name.txt", "Comma\n")
        self.write("fastlane/metadata/en-US/release_notes.txt", "R" * 4001)
        self.write("fastlane/metadata/review_information/notes.txt", "ignored")
        code, result = run(self.root)
        self.assertEqual((code, result["layout"]), (1, "fastlane"))
        self.assertEqual(list(result["locales"]), ["en-US"])
        self.assertEqual(result["errors"][0]["field"], "whats_new")

    def test_unreadable_input_exits_2(self):
        code, result = run(self.root / "missing")
        self.assertEqual(code, 2)
        self.assertEqual(result["errors"][0]["code"], "input_unreadable")

    def test_keywords_limit_counts_utf8_bytes(self):
        # 34 CJK characters ("界") = 102 UTF-8 bytes > 100 byte limit -> error & exit 1
        over = self.write("over.json", {"zh-Hans": {"keywords": "界" * 34}})
        code, result = run(over)
        self.assertEqual(code, 1)
        self.assertFalse(result["ok"])
        err = result["errors"][0]
        self.assertEqual((err["code"], err["field"], err["length"], err["limit"], err["over_by"]),
                         ("field_too_long", "keywords", 102, 100, 2))
        self.assertIn("byte", err["message"].lower())
        self.assertEqual(result["locales"]["zh-Hans"]["keywords"]["length"], 102)
        self.assertEqual(result["locales"]["zh-Hans"]["keywords"]["unit"], "bytes")

        # 33 CJK characters (99 bytes) + 1 ASCII char = 100 UTF-8 bytes -> pass
        exact = self.write("exact.json", {"zh-Hans": {"keywords": "界" * 33 + "a"}})
        code, result = run(exact)
        self.assertEqual(code, 0)
        self.assertTrue(result["ok"])
        self.assertEqual(result["locales"]["zh-Hans"]["keywords"]["display"], "100/100")

    def test_asc_version_dirs_mix_numeric_and_v_prefixed_without_type_error(self):
        self.write("metadata/app-info/en-US.json", {"name": "Comma"})
        self.write("metadata/version/1.0/en-US.json", {"keywords": "old"})
        self.write("metadata/version/v1.1/en-US.json", {"keywords": "newer"})
        code, result = run(self.root)
        self.assertEqual(code, 0)
        self.assertEqual((result["layout"], result["version"]), ("asc", "v1.1"))

    def test_asc_non_object_json_reports_error_without_crashing(self):
        self.write("metadata/app-info/en-US.json", ["not", "an", "object"])
        code, result = run(self.root)
        self.assertEqual(code, 2)
        self.assertFalse(result["ok"])
        self.assertEqual(result["errors"][0]["code"], "input_unreadable")

        # Also test version/<v>/<locale>.json being a JSON array
        self.write("metadata/app-info/en-US.json", {"name": "Comma"})
        self.write("metadata/version/1.0/en-US.json", ["array"])
        code, result = run(self.root)
        self.assertEqual(code, 2)
        self.assertFalse(result["ok"])
        self.assertEqual(result["errors"][0]["code"], "input_unreadable")


if __name__ == "__main__":
    unittest.main()
