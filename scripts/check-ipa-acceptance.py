"""Fail closed unless an exact-checkout, standalone iOS CI run passed both jobs."""
import json
import os
import sys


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
    for name in ("engine-tests", "build-and-test"):
        matching = [job for job in jobs["jobs"] if job.get("name") == name]
        if len(matching) != 1:
            raise ValueError(f"Expected exactly one acceptance job: {name}")
        job = matching[0]
        if (job.get("run_id"), job.get("head_sha"), job.get("status"), job.get("conclusion")) != (
            run["id"], commit, "completed", "success"
        ):
            raise ValueError(f"Acceptance job did not pass for this commit: {name}")


if __name__ == "__main__":
    try:
        verify(json.loads(os.environ["ACCEPTANCE_METADATA"]), json.load(sys.stdin),
               os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_SHA"], os.environ["ACCEPTANCE_RUN"])
    except (ValueError, KeyError, TypeError) as error:
        sys.exit(f"IPA acceptance rejected: {error}")
