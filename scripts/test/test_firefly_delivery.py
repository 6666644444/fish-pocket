import runpy, unittest
from pathlib import Path
from unittest.mock import patch

P = runpy.run_path(str(Path(__file__).resolve().parents[1]/"firefly-delivery.py"))
plan = P["plan"]
V = P["verify"].__globals__
sha, base = "b"*40, "a"*40

class TestDelivery(unittest.TestCase):
    def setUp(self):
        self.run = dict(head_sha=sha, head_branch="sync/candidate-dec", id=42, run_attempt=1,
            head_repository={"full_name":P["REPO"]}, path=".github/workflows/ios-ci.yml",
            event="push", status="completed", conclusion="success")
        self.jobs = {"jobs":[dict(name=name,run_id=42,run_attempt=1,head_sha=sha,status="completed",
            conclusion="success",steps=[dict(name=s,status="completed",conclusion="success") for s in V[key]])
            for name,key in [("engine-tests","REQUIRED_ENGINE_STEPS"),("build-and-test","REQUIRED_NATIVE_STEPS")]]}
    def check(self, files="app/View.swift", guard="", duplicate=False, tip=sha, ancestor=base):
        def git(*args):
            if args[0]=="merge-base": return ancestor
            return files if "-z" in args else guard
        with patch.dict(plan.__globals__,git=git,duplicate=lambda _: duplicate):
            return plan(self.run,self.jobs,base,tip,False)
    def test_runtime(self):
        for f in ("app/View.swift","engine/skills/sample/SKILL.md","native/entry.m","scripts/build-engine.sh"):
            self.assertEqual(self.check(f),"eligible")
    def test_skip(self):
        self.assertEqual(self.check("docs/a.md\0.github/workflows/a.yml\0scripts/upstream-plan.mjs"),"no-product-change")
        self.assertEqual(self.check(duplicate=True),"already-built-or-running")
        self.assertEqual(self.check(tip=base),"superseded")
    def test_existing_run(self):
        lookup = P["duplicate"]
        for state, result, artifact, expected in [
                ("queued",None,None,True), ("in_progress",None,None,True),
                ("completed","failure",None,False), ("completed","success","Firefly-unsigned-ipa",False),
                ("completed","success","Firefly-acceptance-unsigned-ipa",True)]:
            def api(endpoint):
                if endpoint.endswith("/artifacts"): return {"artifacts":[{"name":artifact}]}
                return {"workflow_runs":[dict(head_sha=sha,status=state,conclusion=result,id=43)]}
            with patch.dict(lookup.__globals__,api=api):
                self.assertEqual(lookup(sha),expected)
    def test_reject(self):
        for field,value in [("event","pull_request"),("head_branch","sync/validated-123"),("head_branch","main"),
                            ("head_repository",{"full_name":"other/fork"}),("conclusion","failure")]:
            with patch.dict(self.run,{field:value}),self.assertRaises(ValueError): self.check()
        with self.assertRaises(ValueError): self.check(guard="scripts/check-ipa-acceptance.py")
        with self.assertRaises(ValueError): self.check(ancestor=sha)
    def test_proof(self):
        for item in self.jobs["jobs"]:
            for key,value in [("head_sha",base), ("run_attempt",2), ("steps",item["steps"][:-1])]:
                with patch.dict(item,{key:value}), self.assertRaises(ValueError): self.check()
if __name__=="__main__": unittest.main()
