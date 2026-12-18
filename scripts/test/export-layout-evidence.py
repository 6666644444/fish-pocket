#!/usr/bin/env python3
"""Export only the hosted IntelligentLayoutVisualTests attachments from an xcresult."""
import argparse
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import zlib


ROOT = Path(__file__).resolve().parents[2]
BASELINE = "453f598733ce2fc8ad6a9ac018cf2909c9d185a9"
SUITE = "IntelligentLayoutVisualTests"
PHONES = ("320-light-large", "430-light-large", "320-light-ax1",
          "320-dark-large", "430-dark-large", "320-dark-ax1")
REFERENCES = {"a-markdown": "testMarkdownReferenceMatrix", "c-quantity": "testComponentReferenceMatrix"}
METRICS = dict(REFERENCES, **{"a-stream": REFERENCES["a-markdown"]})
# Each stream pass steps by 16 Swift characters through four copies of the prose, then
# renders the entire source live and once more as final. The tests derive these byte
# counts independently from the literals in the Swift fixture.
PREFIX_BYTES = (38, 80, 116, 140, 178, 212, 256, 280, 310, 350, 394, 432, 474, 510, 534, 572,
                606, 650, 674, 704, 744, 788, 826, 868, 904, 928, 966, 1000, 1044, 1068, 1098,
                1138, 1182, 1220, 1262, 1298, 1322, 1360, 1394, 1438, 1462, 1492, 1532, 1574)


def expected(mode):
    if mode not in ("candidate", "baseline"):
        raise ValueError("unknown comparison mode")
    items = {"firefly-metrics-" + label: test for label, test in METRICS.items()}

    def images(test, labels, phones):
        for label in labels:
            for phone in phones:
                items[f"firefly-layout-{label}-{phone}"] = test

    for label, test in REFERENCES.items():
        images(test, [label], PHONES)
    if mode == "candidate":
        images("testStreamingKeepsTextGeometryAndEnablesSelection", ("a-stream", "a-final"), PHONES[0:3:2])
        images("testMortgageWaitsForClosingFenceBeforeShowingControls",
               ("c-mortgage-partial", "c-mortgage-tail", "c-mortgage-final"), (PHONES[1], PHONES[5]))
        images("testInvalidCardsKeepFallbackAndHideRejectedInput",
               ("c-rejected", "c-rejected-alternate", "c-malformed"), [PHONES[3]])
        images("testPlotReactsToBoundInputAndRestores",
               ("c-motion-initial", "c-motion-edited", "c-motion-restored", "c-motion-reset"), ["390-light-large"])
    return items


def verify_results(tree, mode, tests):
    found = []

    def walk(nodes, suite=None):
        for node in nodes:
            kind = node["nodeType"]
            current = node["name"] if kind == "Test Suite" else suite
            if kind == "Test Case" and (current == SUITE or mode == "baseline"):
                found.append((current, node["name"].removesuffix("()"), node["result"]))
            walk(node.get("children", []), current)

    walk(tree["testNodes"])
    if sorted(found) != sorted((SUITE, name, "Passed") for name in tests):
        raise ValueError(f"{mode} requires one pass per visual test, found {found}")


def read_attachments(folder, required):
    groups = json.loads((folder / "manifest.json").read_bytes())
    if not isinstance(groups, list):
        raise ValueError("invalid xcresulttool attachment manifest")
    records = {}
    used = set()
    for group in groups:
        identifier = group.get("testIdentifier", "")
        for item in group["attachments"]:
            human = item.get("suggestedHumanReadableName", "")
            if not human.startswith(("firefly-layout-", "firefly-metrics-")):
                continue  # No diagnostics, private logs or attachments from unrelated tests.
            # XCTest appends a sequence number and UUID to the name given by the test.
            label = re.sub(r"(?:_\d+_[0-9a-fA-F-]+)?(?:\.(?:png|txt|text|json))?$", "", human)
            if label not in required or label in records:
                raise ValueError(f"unexpected or duplicate attachment {human}")
            test = required[label]
            if not re.fullmatch(rf"(?:DshIOSTests(?:\.xctest)?[./])?{SUITE}[./]{test}(?:\(\))?", identifier):
                raise ValueError(f"{label} must come from {SUITE}/{test}, found {identifier}")
            if item.get("isAssociatedWithFailure", False) is not False:
                raise ValueError(f"failure attachment {human}")
            file = item["exportedFileName"]
            path = folder / file
            if (not re.fullmatch(r"[A-Za-z0-9_.-]+", file) or file in (".", "..")
                    or path.is_symlink() or not path.is_file() or file.casefold() in used
                    or path.stat().st_size > 32 * 1024 * 1024):
                raise ValueError(f"invalid or repeated exported file for {label}")
            used.add(file.casefold())
            records[label] = (path, identifier, human)
    if required.keys() != records.keys():
        raise ValueError(f"missing visual attachments {sorted(required.keys() - records.keys())}")
    return records


def dimensions(data, label):
    # Validate the complete non-interlaced, 2x UIKit PNG before publishing it.
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        raise ValueError(f"{label} is not a PNG")
    pos = 8
    compressed = bytearray()
    size = None
    while pos + 12 <= len(data):
        length, tag = struct.unpack_from(">I4s", data, pos)
        chunk = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if pos > len(data) or zlib.crc32(tag + chunk) != int.from_bytes(data[pos-4:pos], "big"):
            raise ValueError(f"invalid PNG chunk for {label}")
        if tag == b"IHDR" and pos == 33 and length == 13:
            width, height, bits, color, comp, flt, interlace = struct.unpack(">IIBBBBB", chunk)
            if (width != 2 * int(label.split("-")[-3]) or not 40 <= height <= 8192 or height % 2
                    or color not in (2, 6) or bits not in (8, 16) or comp or flt or interlace):
                raise ValueError(f"unexpected native PNG geometry or format for {label}")
            size = width, height
            stride = 1 + width * (3 if color == 2 else 4) * (bits // 8)
        elif tag == b"IDAT" and size:
            compressed.extend(chunk)
        elif tag == b"IEND" and size and pos == len(data) and length == 0:
            decoder = zlib.decompressobj()
            pixels = decoder.decompress(compressed, height * stride + 1)
            if (decoder.eof and not decoder.unused_data and len(pixels) == height * stride
                    and max(pixels[::stride]) <= 4):
                return size
            break
        elif not size or tag[:1].isupper():
            break
    raise ValueError(f"invalid or incomplete PNG for {label}")


def verify_metrics(label, rows, sizes):
    if label == "a-stream":
        sample = [("stream", n) for n in PREFIX_BYTES] + [("final", PREFIX_BYTES[-1])]
        wanted = [("390-light-large", p, phase, n) for p in (1, 2, 3) for phase, n in sample]
    else:
        count = {"a-markdown": 650, "c-quantity": 350}[label]
        wanted = [(phone, 1, "first-layout", count) for phone in PHONES]
    if not isinstance(rows, list) or len(rows) != len(wanted):
        raise ValueError(f"{label} requires {len(wanted)} measurements")
    for i, (row, identity) in enumerate(zip(rows, wanted)):
        if (not isinstance(row, dict) or set(row) != {"viewport", "pass", "phase", "utf8Bytes", "heightPt", "layoutMs"}
                or type(row["pass"]) is not int or type(row["utf8Bytes"]) is not int
                or (row["viewport"], row["pass"], row["phase"], row["utf8Bytes"]) != identity
                or type(row["layoutMs"]) not in (float, int) or not math.isfinite(row["layoutMs"]) or row["layoutMs"] < 0
                or type(row["heightPt"]) not in (float, int) or not 20 <= row["heightPt"] <= 4096
                or row["heightPt"] % 1):
            raise ValueError(f"invalid {label} measurement {i + 1}")
        if label in REFERENCES and sizes[f"firefly-layout-{label}-{identity[0]}"][1] != 2 * row["heightPt"]:
            raise ValueError(f"metric and screenshot heights differ for {label} {identity[0]}")


def review_page(mode, commit, files, compare):
    body = ['<!doctype html><meta charset="utf-8"><title>Firefly · Intelligent Layout</title>',
            '<style>body{margin:2em auto;max-width:1000px;font:16px system-ui;padding:0 1em}'
            'section{display:flex;gap:1em;flex-wrap:wrap}figure{margin:0}img{max-width:100%;display:block}'
            'figcaption{padding:.5em 0}a{color:#1668be}</style>',
            f'<h1>Firefly · {mode}</h1><p>{commit}</p>',
            '<p>Hosted simulator views at 2×. Click a view for the original PNG. '
            'Times measure main-thread layout, excluding network and screenshot capture.</p>',
            '<p><a href="manifest.json">Manifest and SHA-256</a></p>']
    for file in files:
        if file.endswith(".json"):
            body.append(f'<p><a href="{file}">{file}</a></p>')
            continue
        body.append(f'<h2>{file.removeprefix("firefly-layout-")[:-4]}</h2><section>')
        for role, path in [(mode, file)] + ([("candidate", "../candidate/" + file)] if compare else []):
            width = int(file.split("-")[-3])
            body.append(f'<figure><figcaption>{role}</figcaption><a href="{path}">'
                        f'<img loading="lazy" width="{width}" src="{path}" alt="{role} {file}"></a></figure>')
        body.append('</section>')
    return "\n".join(body)


def verify_candidate(folder, provenance):
    """Recheck the actual files that will be published alongside the baseline."""
    required = expected("candidate")
    names = {label + (".png" if label.startswith("firefly-layout-") else ".json") for label in required}
    if (folder.is_symlink() or not folder.is_dir()
            or {p.name for p in folder.iterdir()} != names | {"manifest.json", "index.html"}):
        raise ValueError("comparison requires the complete candidate export and no extra files")
    for path in folder.iterdir():
        if path.is_symlink() or not path.is_file() or not 0 < path.stat().st_size <= 32 * 1024 * 1024:
            raise ValueError(f"invalid candidate evidence file {path.name}")
    candidate = json.loads((folder / "manifest.json").read_bytes())
    metadata = dict(provenance, mode="candidate", sourceCommit=provenance["candidateCommit"],
                    images=len(required) - len(METRICS), metrics=len(METRICS))
    if not isinstance(candidate, dict) or any(k not in candidate or candidate[k] != v for k, v in metadata.items()):
        raise ValueError("candidate matrix, commit, run, attempt or test fixture mismatch")
    files = candidate.get("files")
    if not isinstance(files, dict) or set(files) != names:
        raise ValueError("incomplete or unexpected candidate manifest entries")
    for name, record in files.items():
        if not isinstance(record, dict) or record.get("sha256") != sha256((folder / name).read_bytes()).hexdigest():
            raise ValueError(f"candidate SHA-256 mismatch for {name}")


def export(mode, folder, destination, tree, provenance, *, require_candidate=False):
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(f"refusing to replace {destination}")
    if require_candidate and mode != "baseline":
        raise ValueError("--require-candidate is only valid for a baseline comparison")
    sibling = destination.parent / "candidate"
    compare = mode == "baseline" and (require_candidate or sibling.exists() or sibling.is_symlink())
    if compare:
        verify_candidate(sibling, provenance)
    required = expected(mode)
    verify_results(tree, mode, set(required.values()))
    records = read_attachments(folder, required)
    files, sizes = {}, {}
    commit = BASELINE if mode == "baseline" else provenance["candidateCommit"]
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination.parent) as tmp:
        stage = Path(tmp) / mode
        stage.mkdir()
        for label in sorted(required, key=lambda name: name.startswith("firefly-metrics-")):
            path, test, human = records[label]
            payload = path.read_bytes()
            if label.startswith("firefly-layout-"):
                sizes[label] = dimensions(payload, label)
                file = label + ".png"
            else:
                verify_metrics(label.removeprefix("firefly-metrics-"), json.loads(payload), sizes)
                file = label + ".json"
            (stage / file).write_bytes(payload)
            files[file] = dict(sha256=sha256(payload).hexdigest(), testIdentifier=test,
                               suggestedHumanReadableName=human, exportedFileName=path.name)
        manifest = dict(provenance, mode=mode, sourceCommit=commit, images=len(sizes), metrics=len(METRICS), files=files)
        (stage / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        page = review_page(mode, commit, sorted(files, key=lambda name: not name.endswith(".json")), compare)
        (stage / "index.html").write_text(page, encoding="utf-8")
        stage.rename(destination)
    return manifest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("candidate", "baseline"))
    parser.add_argument("xcresult", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--require-candidate", action="store_true",
                        help="require a matching, complete sibling candidate export for the comparison")
    args = parser.parse_args()
    result = str(args.xcresult.resolve(strict=True))
    command = ["xcrun", "xcresulttool"]
    tree = json.loads(subprocess.check_output(command + ["get", "test-results", "tests", "--path", result, "--compact"]))
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    fixture = ROOT / f"app/DshIOSTests/{SUITE}.swift"
    provenance = dict(candidateCommit=commit, fixtureSHA256=sha256(fixture.read_bytes()).hexdigest(),
                      runId=os.getenv("GITHUB_RUN_ID"), runAttempt=os.getenv("GITHUB_RUN_ATTEMPT"))
    with tempfile.TemporaryDirectory() as folder:
        subprocess.run(command + ["export", "attachments", "--path", result, "--output-path", folder], check=True)
        report = export(args.mode, Path(folder), args.destination, tree, provenance,
                        require_candidate=args.require_candidate)
    print(f"{args.mode} {report['sourceCommit']}: {report['images']} PNGs and {report['metrics']} metrics files verified.")


if __name__ == "__main__":
    try:
        main()
    except (AttributeError, KeyError, OSError, OverflowError, TypeError, ValueError, zlib.error,
            subprocess.CalledProcessError) as error:
        sys.exit(f"Intelligent Layout export rejected: {error}")
