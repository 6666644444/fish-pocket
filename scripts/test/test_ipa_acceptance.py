import copy
import runpy
import unittest
from pathlib import Path


verify = runpy.run_path(str(Path(__file__).resolve().parents[1] / "check-ipa-acceptance.py"))["verify"]


class IPAAcceptanceTests(unittest.TestCase):
    def setUp(self):
        self.commit = "a" * 40
        self.run = dict(id=123, head_sha=self.commit, head_repository={"full_name": "owner/repo"},
                        path=".github/workflows/ios-ci.yml", event="push", status="completed", conclusion="success")
        self.jobs = {"jobs": [dict(name=name, run_id=123, head_sha=self.commit, status="completed", conclusion="success")
                              for name in ("engine-tests", "build-and-test")]}

    def check(self, run=None, jobs=None):
        verify(run if run is not None else self.run, jobs if jobs is not None else self.jobs,
               "owner/repo", self.commit, "123")

    def test_exact_success(self):
        self.check()
        self.check(run={**self.run, "event": "workflow_dispatch"})

    def test_rejects_other_commit_fork_workflow_event_or_state(self):
        for field, value in {"head_sha": "b" * 40, "id": 124, "head_repository": {"full_name": "fork/repo"},
                             "path": ".github/workflows/upstream-check.yml", "event": "pull_request",
                             "status": "queued", "conclusion": "failure"}.items():
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.check(run={**self.run, field: value})

    def test_rejects_missing_duplicate_stale_or_failed_job(self):
        invalid = [self.jobs["jobs"][:1], self.jobs["jobs"] + self.jobs["jobs"][:1]]
        for field, value in {"run_id": 999, "head_sha": "b" * 40, "status": "in_progress", "conclusion": "skipped"}.items():
            jobs = copy.deepcopy(self.jobs["jobs"])
            jobs[1][field] = value
            invalid.append(jobs)
        for jobs in invalid:
            with self.subTest(jobs=jobs), self.assertRaises(ValueError):
                self.check(jobs={"jobs": jobs})


if __name__ == "__main__":
    unittest.main()
