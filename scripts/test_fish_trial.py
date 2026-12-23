import os
import tempfile
import unittest
from pathlib import Path

from fish_trial import checkout, git, plan


class TrialTests(unittest.TestCase):
    def setUp(self):
        start = Path.cwd()
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        os.chdir(folder.name)
        self.addCleanup(os.chdir, start)
        git("init", "-q", "-b", "public")
        git("config", "user.email", "trial@invalid.local")
        git("config", "user.name", "Trial")
        git("config", "core.autocrlf", "false")
        self.change("engine/test/x.test.mjs", "original")
        self.common = self.change("chat", "old")
        git("branch", "fish")
        self.anchor = self.change("chat", "unresolved")
        git("switch", "fish")
        self.base = self.change("chat", "custom")
        git("switch", "public")

    def change(self, path, body):
        p = Path(path)
        p.parent.mkdir(exist_ok=True, parents=True)
        p.write_text(body + "\n", encoding="utf-8", newline="\n")
        git("add", "--", path)
        git("commit", "-qm", "fixture")
        return git("rev-parse", "HEAD")

    def test_start_is_not_a_sync(self):
        res = plan(self.base, self.anchor, self.anchor, self.anchor)
        self.assertEqual(res["mode"], "baseline-only")
        self.assertEqual(res["attempts"][0]["conflicts"], ["chat"])
        checkout(res)
        self.assertEqual(git("rev-parse", "HEAD^{tree}"), git("rev-parse", "fish^{tree}"))
        self.assertEqual(git("rev-parse", "fish"), self.base)

    def test_trial_never_claims_history_and_replays_all_since_anchor(self):
        self.change("first", "a")
        head = self.change("second", "b")
        res = plan(self.base, self.anchor, head, head)
        self.assertEqual(res["mode"], "delta-only")
        self.assertEqual(res["delta_files"], 2)
        checkout(res)
        self.assertEqual(git("show", "-s", "--format=%P", "HEAD"), self.base)
        self.assertEqual(git("show", "HEAD:chat"), "custom")
        self.assertEqual(git("show", "HEAD:first"), "a")
        self.assertEqual(git("show", "HEAD:second"), "b")
        self.assertEqual(git("rev-parse", "fish"), self.base)

    def test_conflict_does_not_checkout(self):
        tip = self.change("chat", "another")
        res = plan(self.base, self.anchor, tip, tip)
        self.assertEqual(res["attempts"][-1]["conflicts"], ["chat"])
        with self.assertRaises(RuntimeError):
            checkout(res)
        self.assertEqual(git("branch", "--show-current"), "public")

    def test_additive_test_can_run(self):
        head = self.change("engine/test/new.test.mjs", "extra")
        res = plan(self.base, self.anchor, head, head)
        self.assertTrue(res["tree"])
        self.assertFalse(res["attempts"][-1]["guarded_paths"])

    def test_test_replacement_cannot_certify_itself(self):
        tip = self.change("engine/test/x.test.mjs", "delete tests")
        res = plan(self.base, self.anchor, tip, tip)
        self.assertFalse(res["tree"])
        self.assertTrue(res["attempts"][-1]["guarded_paths"])

    def test_previous_blocker_not_forgotten_when_next_batch_is_clean(self):
        before = self.change("chat", "new conflict")
        tip = self.change("next", "independent")
        res = plan(self.base, self.anchor, tip, tip, before)
        self.assertEqual(res["mode"], "latest-only")
        self.assertEqual([t["conflicts"] for t in res["attempts"]], [["chat"], ["chat"], []])
        checkout(res)
        self.assertEqual(git("show", "HEAD:chat"), "custom")
        self.assertEqual(git("show", "HEAD:next"), "independent")
        self.assertEqual(git("rev-parse", "fish"), self.base)

    def test_clean_full_and_invalid_refs(self):
        new = self.change("other", "ok")
        res = plan(self.common, self.anchor, new, new)
        self.assertEqual(res["mode"], "full")
        checkout(res)
        self.assertEqual(git("show", "HEAD:other"), "ok")
        for before, after, official in [(new, self.anchor, new),
                                        (self.anchor, new, self.anchor),
                                        (self.anchor, self.base, new)]:
            with self.assertRaises(RuntimeError):
                plan(self.base, before, after, official)
        with self.assertRaises(ValueError):
            plan(self.base, self.anchor, "main", new)


if __name__ == "__main__":
    unittest.main()
