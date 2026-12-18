"""Synthetic xcresulttool fixtures exercise the exporter, never substitute for hosted tests."""
import copy
import json
from pathlib import Path
import re
import runpy
import struct
import tempfile
import textwrap
import unittest
from unittest.mock import patch
import zlib


SCRIPT = Path(__file__).with_name("export-layout-evidence.py")
SWIFT = SCRIPT.parents[2] / "app/DshIOSTests/IntelligentLayoutVisualTests.swift"
EXPORT = runpy.run_path(str(SCRIPT))
PHONES = [f"{width}-{style}-{size}" for style in ("light", "dark")
          for width, size in ((320, "large"), (430, "large"), (320, "ax1"))]


def png(width=640, height=800):
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    pixels = zlib.compress((b"\0" + b"\xf0\x80\x22" * width) * height, 1)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", pixels) + chunk(b"IEND", b"")


def fixtures(mode):
    # Extract independent input sizes from the literal Swift fixtures (no emoji or composed accents).
    source = SWIFT.read_text(encoding="utf-8")
    prose, appendix, quantity, *_ = [textwrap.dedent(s) for s in re.findall(r'#"""\n(.*?)\n    """#', source, re.S)]
    whole = "\n\n".join([prose] * 4)
    prefix = [whole[:n] for n in range(16, len(whole), 16)] + [whole]
    fence = chr(96) * 3
    card = "每件 5 元，拖动滑杆试试不同的件数。\n\n" + fence + "firefly-view\n" + quantity + "\n" + fence + "\n\n合计会随件数变化。"
    names = re.findall(r"func (test\w+)\(\)", source)
    cases = {n: {} for n in names[:2 if mode == "baseline" else 6]}

    def row(text, viewport, phase="first-layout", repeat=1):
        return {"pass": repeat, "phase": phase, "utf8Bytes": len(text.encode()),
                "heightPt": 400, "layoutMs": 0.4, "viewport": viewport}

    def images(i, labels, phones):
        for label in labels:
            for phone in phones:
                cases[names[i]]["firefly-layout-" + label + "-" + phone] = int(phone[:3]) * 2

    for i, (label, text) in enumerate((("a-markdown", prose + "\n\n" + appendix), ("c-quantity", card))):
        images(i, [label], PHONES)
        cases[names[i]]["firefly-metrics-" + label] = [row(text, p) for p in PHONES]
    cases[names[0]]["firefly-metrics-a-stream"] = [
        row(t, "390-light-large", phase, p) for p in (1, 2, 3)
        for phase, texts in (("stream", prefix), ("final", [whole])) for t in texts]
    if mode == "candidate":
        images(2, ["a-stream", "a-final"], [PHONES[0], PHONES[2]])
        images(3, ["c-mortgage-partial", "c-mortgage-tail", "c-mortgage-final"], [PHONES[1], PHONES[5]])
        images(4, ["c-rejected", "c-rejected-alternate", "c-malformed"], [PHONES[3]])
        images(5, ["c-motion-initial", "c-motion-edited", "c-motion-restored", "c-motion-reset"], ["390-light-large"])
    return cases


class LayoutExportTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.input = self.root / "attachments"
        self.input.mkdir()
        self.out = self.root / "review"

    def prepare(self, mode):
        cases = fixtures(mode)
        self.tree = {"testNodes": [{"nodeType": "Test Suite", "name": "IntelligentLayoutVisualTests",
                                   "children": [{"nodeType": "Test Case", "name": name + "()", "result": "Passed"}
                                                for name in cases]}]}
        self.manifest = [{"testIdentifier": "OtherTests/testFoo()", "attachments": [
            {"suggestedHumanReadableName": "Unrelated_0_AA.txt", "exportedFileName": "private.txt"}]}]
        images = {w: png(w) for w in (640, 780, 860)}
        for i, (name, items) in enumerate(cases.items()):
            group = {"testIdentifier": f"IntelligentLayoutVisualTests/{name}()", "attachments": []}
            for j, (label, value) in enumerate(items.items()):
                ext = "png" if isinstance(value, int) else "txt"
                file = f"{i}-{j}.{ext}"
                (self.input / file).write_bytes(images[value] if ext == "png" else json.dumps(value).encode())
                group["attachments"].append(dict(exportedFileName=file, isAssociatedWithFailure=False,
                                                  suggestedHumanReadableName=f"{label}_0_5FCA-A8E2.{ext}"))
            self.manifest.append(group)

    def export(self, mode="candidate", **options):
        (self.input / "manifest.json").write_text(json.dumps(self.manifest), encoding="utf-8")
        provenance = dict(candidateCommit="a" * 40, runId="123", runAttempt="1", fixtureSHA256="b" * 64)
        EXPORT["export"](mode, self.input, self.out, self.tree, provenance, **options)

    def test_candidate_exports_only_named_pngs_and_validated_json(self):
        self.prepare("candidate")
        self.export()
        self.assertEqual(len(list(self.out.glob("*.png"))), 29)
        self.assertEqual(len(list(self.out.glob("firefly-metrics-*.json"))), 3)
        self.assertEqual(len(json.loads((self.out / "firefly-metrics-a-stream.json").read_bytes())), 135)
        self.assertNotIn("private", (self.out / "manifest.json").read_text())
        self.assertEqual((self.out / "index.html").read_text(encoding="utf-8").count("<img "), 29)
        with self.assertRaises(FileExistsError):
            self.export()

    def test_baseline_has_only_the_two_reference_tests(self):
        self.prepare("baseline")
        self.export("baseline")
        self.assertEqual(len(list(self.out.glob("*.png"))), 12)
        self.assertEqual(len(list(self.out.glob("firefly-metrics-*.json"))), 3)
        self.assertEqual(json.loads((self.out / "manifest.json").read_bytes())["sourceCommit"], EXPORT["BASELINE"])
        self.assertIn(EXPORT["BASELINE"], SCRIPT.with_name("run-layout-baseline.sh").read_text())

    def test_comparison_requires_complete_candidate_and_all_links_resolve(self):
        self.prepare("baseline")
        self.out = self.root / "baseline"
        with self.assertRaises(ValueError):
            self.export("baseline", require_candidate=True)
        self.assertFalse(self.out.exists())
        self.assertIn("--require-candidate", SCRIPT.with_name("run-layout-baseline.sh").read_text())
        self.out = self.root / "candidate"
        self.prepare("candidate")
        self.export()
        self.out = self.root / "baseline"
        self.prepare("baseline")
        self.export("baseline", require_candidate=True)
        page = (self.out / "index.html").read_text(encoding="utf-8")
        images = re.findall(r'<img [^>]*src="([^"]+)"', page)
        self.assertEqual(len(images), 24)
        self.assertEqual(sum(name.startswith("../candidate/") for name in images), 12)
        self.assertTrue(all((self.out / name).is_file() for name in images))

    def test_comparison_rejects_missing_corrupt_or_unlisted_candidate_evidence(self):
        self.out = candidate = self.root / "candidate"
        self.prepare("candidate")
        self.export()
        self.prepare("baseline")
        self.out = self.root / "baseline"
        manifest = candidate / "manifest.json"
        original = json.loads(manifest.read_bytes())
        photo = candidate / "firefly-layout-a-markdown-320-light-large.png"
        metrics = candidate / "firefly-metrics-a-stream.json"
        extra = candidate / "unexpected.png"
        for path in (manifest, photo, metrics, candidate / "firefly-layout-c-motion-edited-390-light-large.png"):
            data = path.read_bytes()
            for content in (None, b"{}" if path == manifest else data + b" "):
                with self.subTest(name=path.name, missing=content is None):
                    if content is None:
                        path.unlink()
                    else:
                        path.write_bytes(content)
                    with self.assertRaises(ValueError):
                        self.export("baseline")
                    self.assertFalse(self.out.exists())
                    path.write_bytes(data)
        extra.write_bytes(photo.read_bytes())
        with self.assertRaises(ValueError):
            self.export("baseline")
        extra.unlink()
        # Windows runners may not have permission to create symbolic links.
        for linked in (candidate, manifest, photo, metrics):
            with self.subTest(linked=linked.name), patch.object(Path, "is_symlink", lambda path: path == linked):
                with self.assertRaises(ValueError):
                    self.export("baseline")
                self.assertFalse(self.out.exists())
        for field in ("sourceCommit", "candidateCommit", "runId", "runAttempt", "fixtureSHA256", "mode",
                      "images", "metrics", "files", "missing-file", "extra-file", "wrong-hash"):
            with self.subTest(field=field):
                changed = copy.deepcopy(original)
                if field == "missing-file":
                    del changed["files"][photo.name]
                elif field == "extra-file":
                    changed["files"][extra.name] = changed["files"][photo.name]
                elif field == "wrong-hash":
                    changed["files"][photo.name]["sha256"] = "f" * 64
                else:
                    changed[field] = None
                manifest.write_text(json.dumps(changed))
                with self.assertRaises(ValueError):
                    self.export("baseline")
                self.assertFalse(self.out.exists())

    def test_reject_missing_extra_duplicate_reassigned_failed_or_unsafe_attachments(self):
        self.prepare("candidate")
        original = copy.deepcopy(self.manifest)
        for fault in ("missing", "extra", "duplicate", "wrong-case", "failed", "traversal", "aliased", "wrong-matrix"):
            with self.subTest(fault=fault):
                self.manifest = copy.deepcopy(original)
                first = self.manifest[1]["attachments"]
                if fault == "missing":
                    first.pop(0)
                elif fault == "extra":
                    first[0]["suggestedHumanReadableName"] = "firefly-layout-unknown.png"
                elif fault == "duplicate":
                    first.append(first[0])
                elif fault == "wrong-case":
                    self.manifest[2]["attachments"].append(first.pop(0))
                elif fault == "failed":
                    first[0]["isAssociatedWithFailure"] = True
                elif fault == "traversal":
                    first[0]["exportedFileName"] = "../secret.png"
                elif fault == "aliased":
                    first[2]["exportedFileName"] = first[0]["exportedFileName"]
                with self.assertRaises(ValueError):
                    self.export("baseline" if fault == "wrong-matrix" else "candidate")
                self.assertFalse(self.out.exists())

    def test_reject_empty_duplicate_skipped_failed_or_extra_baseline_tests(self):
        self.prepare("baseline")
        cases = self.tree["testNodes"][0]["children"]
        for replacement in ([], cases + [cases[0]], cases + [dict(cases[0], name="other()")],
                            [cases[0], dict(cases[1], result="Skipped")], [cases[0], dict(cases[1], result="Failed")]):
            self.tree["testNodes"][0]["children"] = replacement
            with self.assertRaises(ValueError):
                self.export("baseline")

    def test_reject_corrupt_or_wrong_size_images_and_malformed_metrics(self):
        self.prepare("baseline")
        image = self.input / "0-0.png"
        valid = image.read_bytes()
        for altered in (b"not a png", valid[:-4], valid[:-13] + bytes(13), png(860), png(height=802)):
            image.write_bytes(altered)
            with self.assertRaises(ValueError):
                self.export("baseline")
        image.write_bytes(valid)
        for file in ("0-6.txt", "0-7.txt"):
            path = self.input / file
            rows = json.loads(path.read_bytes())
            for altered in ([], rows[:-1], rows[::-1] if file == "0-7.txt" else rows[:1] * 6,
                            *[[dict(rows[0], **{key: value})] + rows[1:] for key, value in (
                                ("layoutMs", -1), ("layoutMs", float("nan")), ("layoutMs", True),
                                ("heightPt", 0), ("utf8Bytes", 42), ("viewport", "390-dark-ax1"),
                                ("pass", True), ("phase", "final"))]):
                path.write_text(json.dumps(altered))
                with self.assertRaises(ValueError):
                    self.export("baseline")
                self.assertFalse(self.out.exists())
            path.write_text(json.dumps(rows))


if __name__ == "__main__":
    unittest.main()
