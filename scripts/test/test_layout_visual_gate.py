"""Exercise the acceptance gate with invented result trees, never evidence of an iOS run."""
import contextlib
import io
import json
from pathlib import Path
import re
import runpy
import sys
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[2]
TESTS = ROOT / "app/DshIOSTests"
GATE = ROOT / "scripts/test/check-intelligent-layout-xctest.py"


class LayoutVisualGateTests(unittest.TestCase):
    def test_swift_uses_the_same_structured_examples_as_the_engine(self):
        examples = json.loads((ROOT / "engine/test/fixtures/intelligent-layout-examples.json").read_text(encoding="utf-8"))
        swift = (TESTS / "IntelligentLayoutVisualTests.swift").read_text(encoding="utf-8")
        for name in ("quantity", "mortgage", "motion"):
            with self.subTest(name=name):
                cards = [e["card"] for e in examples if e["id"] == name]
                self.assertEqual(len(cards), 1)
                match = re.search(r'private static let ' + name + r' = #"""(.*?)"""#', swift, re.S)
                self.assertIsNotNone(match)
                if match is None:
                    raise AssertionError(f"Missing {name} fixture in visual test")
                self.assertEqual(json.loads(match[1]), cards[0])

    def test_every_layout_case_is_required_exactly_once(self):
        # Derive the positive fixture independently from XCTest declarations. A missing or stale
        # name in the gate must be caught before a hosted Mac is needed.
        files = sorted(TESTS.glob("IntelligentLayout*Tests.swift"))
        files.extend(sorted(TESTS.glob("Markdown*Tests.swift")))
        files.append(TESTS / "ReadAloudTests.swift")
        files.append(TESTS / "ChatTextLayoutTests.swift")
        files.append(TESTS / "LaunchAssetTests.swift")
        files.append(TESTS / "MigrationTests.swift")
        files.append(TESTS / "RoomSearchTests.swift")
        files.append(TESTS / "OfficePreviewTests.swift")
        files.append(TESTS / "FishTurnTimingTests.swift")
        suites = []
        for path in files:
            source = path.read_text(encoding="utf-8")
            self.assertRegex(source, rf'class\s+{path.stem}\s*:\s*XCTestCase')
            names = re.findall(r'\bfunc\s+(test\w+)\s*\(\s*\)', source)
            self.assertTrue(names, path.name)
            cases = [dict(nodeType="Test Case", name=name + "()", result="Passed") for name in names]
            suites.append(dict(nodeType="Test Suite", name=path.stem, children=cases))
        self.assertIn("IntelligentLayoutVisualTests", [suite["name"] for suite in suites])
        tree = {"testNodes": [dict(nodeType="Test Plan", children=suites)]}
        with patch.object(sys, "stdin", io.StringIO(json.dumps(tree))), contextlib.redirect_stdout(io.StringIO()):
            gate = runpy.run_path(str(GATE), run_name="__main__")
        for suite in suites:
            cases = suite["children"]
            for index, case in enumerate(cases):
                with self.subTest(suite=suite["name"], case=case["name"]):
                    for replacements in ([], [case, case], [{**case, "result": "Skipped"}], [{**case, "result": "Failed"}]):
                        suite["children"] = cases[:index] + replacements + cases[index + 1:]
                        with self.assertRaisesRegex(ValueError, re.escape(case["name"].removesuffix("()"))):
                            gate["verify"](tree)
                    suite["children"] = cases


if __name__ == "__main__":
    unittest.main()
