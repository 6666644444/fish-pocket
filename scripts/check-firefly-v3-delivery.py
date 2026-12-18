"""Offline delivery gate. Evidence inputs must come from the named GitHub runs."""
import argparse
import json
import re
import runpy
import subprocess
import sys
import zipfile
from collections import Counter
from pathlib import Path
from urllib.parse import urlsplit


HERE = Path(__file__).resolve().parent
REPOSITORY = "6666644444/fish-pocket"
GATES = (
    "skill-review", "mini-app-sdk", "office-ios", "real-models",
    "independent-reviews", "regression", "native-acceptance", "ipa-delivery",
)
REVIEW_MINIMUM = 30
REVIEW_FIELDS = ("scope", "sourceTrace", "challengedAssumption", "counterexample", "testResult", "disposition", "remainingRisk")


def read(path):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError(f"Duplicate JSON key in {path}: {key}")
            result[key] = value
        return result

    value = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique)
    if not isinstance(value, dict):
        raise ValueError(f"Expected a JSON object in {path}")
    return value


def web_url(value):
    parsed = urlsplit(value)
    return parsed.scheme == "https" and bool(parsed.hostname) and not parsed.username and not parsed.password


def verify_reviews(manifest, candidate, evidence_root, verify_revisions):
    if not isinstance(manifest, dict) or manifest.get("candidate") != candidate:
        raise ValueError("Review manifest must identify this candidate commit")
    rounds = manifest.get("rounds")
    if not isinstance(rounds, list) or len(rounds) < REVIEW_MINIMUM:
        raise ValueError(f"Review manifest needs at least {REVIEW_MINIMUM} recorded rounds")
    seen_ids, seen_trials, seen_locations, revisions = set(), set(), set(), set()
    evidence_lines = {}
    areas = set()
    root = evidence_root.resolve()
    for record in rounds:
        if not isinstance(record, dict):
            raise ValueError("Each review round must be an object")
        number, area = record.get("round"), record.get("area")
        if type(number) is not int or number < 1 or number in seen_ids or type(area) is not int or not 1 <= area <= 30:
            raise ValueError("Review round IDs must be unique positive integers and areas must map to §17")
        seen_ids.add(number)
        areas.add(area)
        if any(not isinstance(record.get(key), str) or not record[key].strip() for key in REVIEW_FIELDS):
            raise ValueError(f"Review round {number} is missing its trace, challenge, test, disposition or remaining risk")
        trial = tuple(" ".join(record[key].casefold().split()) for key in ("counterexample", "testResult"))
        if trial in seen_trials:
            raise ValueError(f"Review round {number} repeats an existing counterexample and result")
        seen_trials.add(trial)
        baseline, target = record.get("baseline"), record.get("target")
        if any(not isinstance(ref, str) or not re.fullmatch(r"[a-f0-9]{40}", ref) for ref in (baseline, target)):
            raise ValueError(f"Review round {number} needs full baseline and tested commit hashes")
        revisions.add((baseline, target))
        location, anchor = record.get("evidenceFile"), record.get("evidenceAnchor")
        if not isinstance(location, str) or not location or not isinstance(anchor, str) or not anchor.strip():
            raise ValueError(f"Review round {number} needs a local evidence file and anchor")
        file = (root / location).resolve()
        if not file.is_relative_to(root) or not file.is_file() or file.stat().st_size > 8 * 1024 * 1024:
            raise ValueError(f"Review round {number} evidence is missing, outside the packet or oversized")
        location_key = (file, anchor.strip().casefold())
        if file not in evidence_lines:
            evidence_lines[file] = Counter(line.strip().casefold() for line in file.read_text(encoding="utf-8").splitlines())
        if location_key in seen_locations or evidence_lines[file][location_key[1]] != 1:
            raise ValueError(f"Review round {number} must have a distinct, existing evidence anchor")
        seen_locations.add(location_key)
    if areas != set(range(1, 31)):
        raise ValueError("Review manifest must cover every V3 §17 area")
    for baseline, target in sorted(revisions):
        if not verify_revisions(baseline, target, candidate):
            raise ValueError(f"Review evidence revisions are not in candidate history: {baseline} → {target}")


def check(checklist, commit, receipt=None, run=None, jobs=None, ipa=None,
          download=None, report=None, *, verify_ci=None, verify_ipa=None,
          reviews=None, verify_revisions=None, native_evidence=None):
    errors = []
    items = checklist.get("gates", {})
    if set(items) != set(GATES):
        raise ValueError("Checklist must contain every required gate exactly once by ID")
    pending = []
    for key in GATES:
        item = items[key]
        if not isinstance(item, dict) or item.get("state") not in {"open", "blocked", "passed"}:
            raise ValueError(f"Unknown state for {key}")
        if item["state"] != "passed" or item.get("commit") != commit or not item.get("evidence", "").strip():
            pending.append({"gate": key, "state": item["state"], "next": item["next"]})

    if reviews is None:
        errors.append("Supply the V3 independent review manifest and its local evidence packet.")
    else:
        try:
            verify_reviews(read(reviews), commit, reviews.parent, verify_revisions)
        except (OSError, ValueError, TypeError, RuntimeError) as error:
            errors.append(f"Independent reviews: {error}")

    acceptance_id = str((receipt or {}).get("acceptanceRunId", ""))
    acceptance_attempt = (receipt or {}).get("acceptanceRunAttempt")
    if run is None or jobs is None or not re.fullmatch(r"[1-9][0-9]*", acceptance_id):
        errors.append("Supply the iOS acceptance run and jobs snapshots, and the IPA workflow receipt that names that run.")
    elif type(acceptance_attempt) is not int or acceptance_attempt < 1 or acceptance_attempt != run.get("run_attempt"):
        errors.append("The IPA receipt must name the same acceptance attempt as the run snapshot.")
    else:
        try:
            verify_ci(run, jobs, REPOSITORY, commit, acceptance_id)
        except (ValueError, KeyError, TypeError) as error:
            errors.append(f"iOS acceptance: {error}")

    if native_evidence is None:
        errors.append("Supply Firefly-native-evidence.json from the exact acceptance attempt.")
    elif not re.fullmatch(r"[1-9][0-9]*", acceptance_id) or type(acceptance_attempt) is not int or acceptance_attempt < 1:
        errors.append("The IPA receipt must identify the run and attempt for native XCTest evidence.")
    else:
        try:
            verify_native = runpy.run_path(str(HERE / "check-v3-native-tests.py"))["verify_evidence"]
            evidence = read(native_evidence)
            verify_native(evidence, commit, acceptance_id, acceptance_attempt)
            # Both gates must pass on the very same SHA/run/attempt-bound XCTest tree.
            verify_layout = runpy.run_path(str(HERE / "test" / "check-intelligent-layout-xctest.py"))["verify"]
            verify_layout(evidence["results"])
        except (AttributeError, KeyError, OSError, TypeError, ValueError) as error:
            errors.append(f"Native XCTest evidence: {error}")

    if receipt is None or ipa is None:
        errors.append("Supply the downloaded IPA and its Firefly-ipa-verification.json receipt.")
    elif receipt.get("matchedSourceCommit") != commit or not re.fullmatch(r"[a-f0-9]{64}", str(receipt.get("sha256", ""))):
        errors.append("IPA receipt must name the candidate commit and include a valid SHA-256.")
    else:
        try:
            actual = verify_ipa(ipa, receipt["bundleId"], commit, receipt["declaredAppGroup"], v3=True)
            if any(actual[key] != receipt.get(key) for key in ("sha256", "bytes", "matchedSourceCommit")):
                errors.append("Downloaded IPA does not match the workflow receipt (SHA-256, size or commit).")
        except (ValueError, KeyError, OSError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
            errors.append(f"IPA verification: {error}")

    if not download or not web_url(download):
        errors.append("Supply the HTTPS download link for the verified IPA.")
    if report is None or not report.is_file() or report.stat().st_size == 0:
        errors.append("Supply the final acceptance report.")
    else:
        text = report.read_text(encoding="utf-8")
        digest = str((receipt or {}).get("sha256", ""))
        if commit not in text or not digest or digest not in text:
            errors.append("Final report must include this candidate commit and the IPA SHA-256.")
    next_action = next((item for item in pending if item["state"] != "blocked"), None)
    return {"ready": not pending and not errors, "commit": commit, "next": next_action,
            "pendingGates": pending, "missingOrInvalidEvidence": errors}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--candidate", required=True, help="Local git ref for the candidate being accepted")
    parser.add_argument("--checklist", type=Path, default=HERE.parent / "docs/firefly-v3-delivery.json")
    for flag in ("receipt", "run", "jobs", "ipa", "report", "reviews"):
        parser.add_argument(f"--{flag}", type=Path)
    parser.add_argument("--native-evidence", type=Path)
    parser.add_argument("--download")
    args = parser.parse_args()
    commit = subprocess.check_output(["git", "rev-parse", "--verify", "--end-of-options", f"{args.candidate}^{{commit}}"],
                                     cwd=HERE.parent, text=True).strip()
    snapshots = [read(path) if path else None for path in (args.receipt, args.run, args.jobs)]
    def verify_revisions(baseline, target, candidate):
        return all(subprocess.run(["git", "merge-base", "--is-ancestor", parent, child], cwd=HERE.parent,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
                   for parent, child in ((baseline, target), (target, candidate)))

    result = check(read(args.checklist), commit, *snapshots, args.ipa, args.download, args.report,
                   verify_ci=runpy.run_path(str(HERE / "check-ipa-acceptance.py"))["verify"],
                   verify_ipa=runpy.run_path(str(HERE / "verify-freehand-ipa.py"))["verify"],
                   reviews=args.reviews, verify_revisions=verify_revisions, native_evidence=args.native_evidence)
    print(json.dumps(result, indent=2, ensure_ascii=False))
    return 0 if result["ready"] else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, TypeError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"Delivery evidence could not be read: {error}")
