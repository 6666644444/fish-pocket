"""Offline delivery gate. Evidence inputs must come from the named GitHub runs."""
import argparse
import json
import re
import runpy
import subprocess
import sys
import zipfile
from pathlib import Path
from urllib.parse import urlsplit


HERE = Path(__file__).resolve().parent
REPOSITORY = "6666644444/fish-pocket"
GATES = (
    "skill-review", "mini-app-sdk", "office-ios", "real-models",
    "independent-reviews", "regression", "native-acceptance", "ipa-delivery",
)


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


def check(checklist, commit, receipt=None, run=None, jobs=None, ipa=None,
          download=None, report=None, *, verify_ci=None, verify_ipa=None):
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
    for flag in ("receipt", "run", "jobs", "ipa", "report"):
        parser.add_argument(f"--{flag}", type=Path)
    parser.add_argument("--download")
    args = parser.parse_args()
    commit = subprocess.check_output(["git", "rev-parse", "--verify", "--end-of-options", f"{args.candidate}^{{commit}}"],
                                     cwd=HERE.parent, text=True).strip()
    snapshots = [read(path) if path else None for path in (args.receipt, args.run, args.jobs)]
    result = check(read(args.checklist), commit, *snapshots, args.ipa, args.download, args.report,
                   verify_ci=runpy.run_path(str(HERE / "check-ipa-acceptance.py"))["verify"],
                   verify_ipa=runpy.run_path(str(HERE / "verify-freehand-ipa.py"))["verify"])
    print(json.dumps(result, indent=2, ensure_ascii=False))
    return 0 if result["ready"] else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, TypeError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"Delivery evidence could not be read: {error}")
