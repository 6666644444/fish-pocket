"""Fail closed unless an exact-checkout, standalone iOS CI run passed both jobs."""
import json
import os
import sys


REQUIRED_NATIVE_STEPS = (
    "Verify Darwin image, Git and filesystem contracts", "Build for simulator testing", "Build and test (iOS simulator)",
    "Test summary",
    "Verify Firefly native XCTest cases",
    "Verify Intelligent Layout XCTest cases", "Export intelligent layout screenshots", "Preserve candidate screenshots",
    "Learning SQLite on NodeMobile",
    "Python packages on NodeMobile",
    "Capture Office previews in Firefly",
    "Native engine and moved-container smoke test",
    "Engine and UI route smoke test",
    "Verify native study layout and history interactions", "Compare with pinned layout baseline", "Preserve layout comparison", "Upload results",
)
REQUIRED_ENGINE_STEPS = (
    "Upstream planner and translations", "Verify portable layout contracts",
    "Verify workbook editing and POSIX publication",
    "Install",
    "Check dependency advisories",
    "Verify pinned offline chat plugins",
    "Full engine regression suite",
)
REQUIRED_STEPS = {"engine-tests": REQUIRED_ENGINE_STEPS, "build-and-test": REQUIRED_NATIVE_STEPS}


def verify(run, jobs, repository, commit, run_id):
    criteria = (
        str(run.get("id")) == run_id,
        run.get("head_sha") == commit,
        (run.get("head_repository") or {}).get("full_name") == repository,
        run.get("path") == ".github/workflows/ios-ci.yml",
        run.get("event") in {"push", "workflow_dispatch"},
        run.get("status") == "completed",
        run.get("conclusion") == "success",
    )
    if not all(criteria):
        raise ValueError("Acceptance must be a successful standalone iOS CI run from the same repository and commit")
    attempt = run.get("run_attempt")
    if type(attempt) is not int or attempt < 1:
        raise ValueError("Acceptance must name a valid run attempt")
    for name, required_steps in REQUIRED_STEPS.items():
        matching = [job for job in jobs["jobs"] if job.get("name") == name]
        if len(matching) != 1:
            raise ValueError(f"Expected exactly one acceptance job: {name}")
        job = matching[0]
        if type(job.get("run_attempt")) is not int or job["run_attempt"] != attempt:
            raise ValueError(f"Acceptance job is from a different run attempt: {name}")
        if (job.get("run_id"), job.get("head_sha"), job.get("status"), job.get("conclusion")) != (
            run["id"], commit, "completed", "success"
        ):
            raise ValueError(f"Acceptance job did not pass for this commit: {name}")
        for step_name in required_steps:
            steps = [step for step in job.get("steps", []) if step.get("name") == step_name]
            if len(steps) != 1 or (steps[0].get("status"), steps[0].get("conclusion")) != ("completed", "success"):
                raise ValueError(f"Required acceptance step did not pass: {step_name}")


if __name__ == "__main__":
    try:
        run = json.loads(os.environ["ACCEPTANCE_METADATA"])
        verify(run, json.load(sys.stdin), os.environ["GITHUB_REPOSITORY"],
               os.environ["GITHUB_SHA"], os.environ["ACCEPTANCE_RUN"])
        print(json.dumps({
            "repository": os.environ["GITHUB_REPOSITORY"], "head_sha": run["head_sha"],
            "run_id": run["id"], "run_attempt": run["run_attempt"],
            "verified_steps": REQUIRED_STEPS,
        }))
    except (ValueError, KeyError, TypeError) as error:
        sys.exit(f"IPA acceptance rejected: {error}")
