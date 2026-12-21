import copy
import hashlib
import json
import os
import plistlib
import runpy
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path


verify = runpy.run_path(str(Path(__file__).resolve().parents[1] / "check-ipa-acceptance.py"))["verify"]
ipa_verifier = runpy.run_path(str(Path(__file__).resolve().parents[1] / "verify-freehand-ipa.py"))
delivery = runpy.run_path(str(Path(__file__).resolve().parents[1] / "check-firefly-v3-delivery.py"))
native_tests = runpy.run_path(str(Path(__file__).resolve().parents[1] / "check-v3-native-tests.py"))
layout_tests = runpy.run_path(str(Path(__file__).with_name("check-intelligent-layout-xctest.py")))


def passing_native_results(required=None):
    if required is None:
        required = {**native_tests["REQUIRED"], **layout_tests["required"]}
    return {"testNodes": [dict(nodeType="Test Suite", name=suite, children=[
        dict(nodeType="Test Case", name=f"{name}()", result="Passed") for name in names
    ]) for suite, names in required.items()]}


class IPAAcceptanceTests(unittest.TestCase):
    def setUp(self):
        self.commit = "a" * 40
        self.run = dict(id=123, run_attempt=2, head_sha=self.commit, head_repository={"full_name": "owner/repo"},
                        path=".github/workflows/ios-ci.yml", event="push", status="completed", conclusion="success")
        self.jobs = {"jobs": [dict(name=name, run_id=123, run_attempt=2, head_sha=self.commit, status="completed", conclusion="success")
                              for name in ("engine-tests", "build-and-test")]}
        self.jobs["jobs"][0]["steps"] = [dict(name=name, status="completed", conclusion="success") for name in (
            "Upstream planner and translations", "Verify portable layout contracts", "Verify workbook editing and POSIX publication", "Install", "Check dependency advisories",
            "Verify pinned offline chat plugins", "Full engine regression suite",
        )]
        self.jobs["jobs"][1]["steps"] = [dict(name=name, status="completed", conclusion="success") for name in (
            "Verify Darwin image, Git and filesystem contracts", "Build for simulator testing", "Build and test (iOS simulator)", "Test summary", "Verify Firefly native XCTest cases",
            "Verify Intelligent Layout XCTest cases", "Export intelligent layout screenshots", "Preserve candidate screenshots", "Learning SQLite on NodeMobile",
            "Python packages on NodeMobile", "Capture Office previews in Firefly",
            "Native engine and moved-container smoke test", "Engine and UI route smoke test",
            "Verify native study layout and history interactions", "Compare with pinned layout baseline", "Preserve layout comparison", "Upload results",
        )]

    def check(self, run=None, jobs=None):
        verify(run if run is not None else self.run, jobs if jobs is not None else self.jobs,
               "owner/repo", self.commit, "123")

    def test_exact_success(self):
        self.check()
        self.check(run={**self.run, "event": "workflow_dispatch"})

    def test_cli_emits_only_verified_commit_attempt_and_steps(self):
        script = Path(__file__).resolve().parents[1] / "check-ipa-acceptance.py"
        env = {**os.environ, "GITHUB_REPOSITORY": "owner/repo", "GITHUB_SHA": self.commit,
               "ACCEPTANCE_RUN": "123", "ACCEPTANCE_METADATA": json.dumps(self.run)}

        def run(**override):
            return subprocess.run([sys.executable, str(script)], input=json.dumps(self.jobs), text=True,
                                  capture_output=True, env={**env, **override})

        valid = run()
        self.assertEqual(valid.returncode, 0, valid.stderr)
        self.assertEqual(json.loads(valid.stdout), {
            "repository": "owner/repo", "head_sha": self.commit, "run_id": 123, "run_attempt": 2,
            "verified_steps": {job["name"]: [step["name"] for step in job["steps"]] for job in self.jobs["jobs"]},
        })
        for overrides in ({"GITHUB_SHA": "b" * 40}, {"ACCEPTANCE_METADATA": json.dumps({**self.run, "run_attempt": 3})}):
            with self.subTest(overrides=overrides):
                invalid = run(**overrides)
                self.assertNotEqual(invalid.returncode, 0)
                self.assertEqual(invalid.stdout, "")

    def test_overall_success_without_required_xctest_step_cannot_authorize_packaging(self):
        jobs = copy.deepcopy(self.jobs)
        name = "Verify Firefly native XCTest cases"
        job = jobs["jobs"][1]
        job["steps"] = [step for step in job["steps"] if step["name"] != name]
        with self.assertRaisesRegex(ValueError, name):
            self.check(jobs=jobs)

    def test_resume_skips_blocked_work_without_passing_delivery(self):
        checklist = {"gates": {name: {"state": "blocked", "next": name} for name in delivery["GATES"]}}
        blocked = delivery["check"](checklist, self.commit)
        self.assertIsNone(blocked["next"])
        self.assertFalse(blocked["ready"])
        checklist["gates"]["mini-app-sdk"]["state"] = "open"
        resumed = delivery["check"](checklist, self.commit)
        self.assertEqual(resumed["next"]["gate"], "mini-app-sdk")
        self.assertIn("skill-review", [item["gate"] for item in resumed["pendingGates"]])
        self.assertFalse(resumed["ready"])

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

    def test_successful_native_job_requires_smoke_layout_and_actual_ui_steps(self):
        for name in ("Verify Darwin image, Git and filesystem contracts", "Build for simulator testing", "Export intelligent layout screenshots", "Preserve candidate screenshots", "Compare with pinned layout baseline", "Preserve layout comparison", "Upload results",
                     "Engine and UI route smoke test", "Verify Intelligent Layout XCTest cases",
                     "Verify native study layout and history interactions"):
            for mode in ("absent", "skipped", "duplicate", "failure", "in_progress"):
                jobs = copy.deepcopy(self.jobs)
                steps = jobs["jobs"][1]["steps"]
                step = next(step for step in steps if step["name"] == name)
                if mode == "absent":
                    steps.remove(step)
                elif mode == "duplicate":
                    steps.append(step.copy())
                elif mode == "in_progress":
                    step["status"] = mode
                else:
                    step["conclusion"] = mode
                with self.subTest(name=name, mode=mode), self.assertRaisesRegex(ValueError, name):
                    self.check(jobs=jobs)

    def test_successful_native_job_without_mounted_office_evidence_cannot_authorize_packaging(self):
        jobs = copy.deepcopy(self.jobs)
        step = next(step for step in jobs["jobs"][1]["steps"] if step["name"] == "Capture Office previews in Firefly")
        step["conclusion"] = "skipped"
        with self.assertRaisesRegex(ValueError, "Capture Office previews in Firefly"):
            self.check(jobs=jobs)

    def test_successful_engine_job_without_required_checks_cannot_authorize_packaging(self):
        for name in ("Verify portable layout contracts", "Verify workbook editing and POSIX publication", "Check dependency advisories", "Verify pinned offline chat plugins", "Full engine regression suite"):
            for mode in ("absent", "skipped", "duplicate"):
                jobs = copy.deepcopy(self.jobs)
                steps = jobs["jobs"][0]["steps"]
                step = next(step for step in steps if step["name"] == name)
                if mode == "absent":
                    steps.remove(step)
                elif mode == "skipped":
                    step["conclusion"] = "skipped"
                else:
                    steps.append(step.copy())
                with self.subTest(name=name, mode=mode), self.assertRaisesRegex(ValueError, name):
                    self.check(jobs=jobs)

    def test_success_from_a_different_run_attempt_cannot_authorize_packaging(self):
        jobs = copy.deepcopy(self.jobs)
        jobs["jobs"][1]["run_attempt"] = 1
        with self.assertRaisesRegex(ValueError, "attempt"):
            self.check(jobs=jobs)
        for attempt in (None, 0, True, "2"):
            with self.subTest(attempt=attempt), self.assertRaisesRegex(ValueError, "attempt"):
                self.check(run={**self.run, "run_attempt": attempt})


class NativeXCTestEvidenceTests(unittest.TestCase):
    def test_workflow_cli_writes_only_validated_results_with_run_identity(self):
        script = Path(__file__).resolve().parents[1] / "check-v3-native-tests.py"
        root = script.parent.parent
        commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()
        env = {**os.environ, "GITHUB_RUN_ID": "123", "GITHUB_RUN_ATTEMPT": "2"}
        results = passing_native_results()
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "native.json"
            cmd = [sys.executable, str(script), "--evidence-out", str(output)]
            failed = subprocess.run(cmd, input='{"testNodes": []}', text=True, capture_output=True, cwd=root, env=env)
            self.assertNotEqual(failed.returncode, 0)
            self.assertFalse(output.exists())
            passed = subprocess.run(cmd, input=json.dumps(results), text=True, capture_output=True, cwd=root, env=env)
            self.assertEqual(passed.returncode, 0, passed.stderr)
            artifact = json.loads(output.read_text(encoding="utf-8"))
            self.assertEqual(artifact, dict(commit=commit, runId="123", runAttempt=2, results=results))
            native_tests["verify_evidence"](artifact, commit, "123", 2)

    def test_only_named_suite_passes_satisfy_the_native_gate(self):
        suites = [dict(nodeType="Test Suite", name=suite, children=[
            dict(nodeType="Test Case", name=f"{name}()", result="Passed") for name in names
        ]) for suite, names in native_tests["REQUIRED"].items()]
        root = {"testNodes": [dict(nodeType="Test Plan", children=[
            dict(nodeType="Unit test bundle", name="DshIOSTests", children=suites)
        ])]}
        native_tests["verify"](root)
        pdf_cases = next(suite["children"] for suite in suites if suite["name"] == "PDFPageExportTests")
        pdf_copy = next(case for case in pdf_cases if case["name"] == "testWholeDocumentExportPreservesOriginalBytes()")
        pdf_cases.remove(pdf_copy)
        with self.assertRaisesRegex(ValueError, "PDFPageExportTests/testWholeDocumentExportPreservesOriginalBytes"):
            native_tests["verify"](root)
        pdf_cases.append(pdf_copy)
        original = suites[0]["children"][0].copy()
        for result in ("Skipped", "Failed", "Expected Failure", None):
            suites[0]["children"][0]["result"] = result
            with self.subTest(result=result), self.assertRaisesRegex(ValueError, original["name"][:-2]):
                native_tests["verify"](root)
        suites[0]["children"][0] = original
        suites[0]["children"].append(original.copy())
        with self.assertRaisesRegex(ValueError, original["name"][:-2]):
            native_tests["verify"](root)
        suites[0]["children"].pop()
        suites[1]["children"].append(suites[0]["children"].pop(0))
        with self.assertRaisesRegex(ValueError, original["name"][:-2]):
            native_tests["verify"](root)


class IPAArchiveTests(unittest.TestCase):
    def test_v3_rejects_missing_or_stale_engine_assembly(self):
        commit, sources = ipa_verifier["source_blobs"]("HEAD", v3=True)
        root = "Payload/Test.app/"
        bundle = "example.test.firefly"
        device = struct.pack("<14I", 0xFEEDFACF, 0x0100000C, 0, 2, 1, 24, 0, 0, 0x32, 24, 2, 0, 0, 0)
        payload = {root + "nodejs-project/" + key: value for key, value in sources.items()}
        for suffix, directory in [("", root), (".Share", root + "PlugIns/Share.appex/"),
                                  (".LiveActivity", root + "PlugIns/Live.appex/")]:
            payload[directory + "Info.plist"] = plistlib.dumps(dict(
                CFBundleIdentifier=bundle + suffix, CFBundleExecutable="Test",
                CFBundleSupportedPlatforms=["iPhoneOS"], CFBundleShortVersionString="1.0", CFBundleVersion="1"))
            payload[directory + "Test"] = device
        for package in ("PIL", "lxml"):
            payload[root + f"python/native-packages/{package}/__init__.py"] = b"fixture"
        office_files = ("docx/__init__.py", "docx/templates/default.docx", "openpyxl/__init__.py",
                        "pptx/__init__.py", "pptx/templates/default.pptx", "et_xmlfile/__init__.py",
                        "xlsxwriter/__init__.py", "typing_extensions.py")
        for name in office_files:
            payload[root + "python/native-packages/" + name] = b"fixture"
        for package, module in (("PIL", "_imaging"), ("lxml", "etree"), ("lxml", "objectify")):
            name = f"{package}.{module}"
            target = f"Frameworks/{name}.framework/{name}"
            payload[root + f"python/native-packages/{package}/{module}.fwork"] = (target + "\n").encode()
            binary = bytearray(device)
            struct.pack_into("<I", binary, 12, 6)  # MH_DYLIB
            payload[root + target] = bytes(binary)
        lock = json.loads(subprocess.check_output(
            ["git", "show", f"{commit}:engine/package-lock.json"], cwd=Path(__file__).resolve().parents[2]))
        package_names = ("@deepseek-ai/dsh-agent-loop", "@deepseek-ai/dsh-llm", "@deepseek-ai/dsh-llm-pi-ai",
                         "@earendil-works/pi-ai", "openai")
        versions = {name: lock["packages"]["node_modules/" + name]["version"] for name in package_names}
        for name, version in versions.items():
            payload[root + f"nodejs-project/node_modules/{name}/package.json"] = json.dumps(
                {"name": name, "version": version}).encode()
        shim = "node-addon-require-builtin-ios-arm64"
        installed = root + "nodejs-project/node_modules/" + shim
        for leaf in ("index.js", "package.json"):
            payload[installed + "/" + leaf] = sources[f"shims/{shim}/{leaf}"]
        shim_errors = ("shim-link", "shim-text", "shim-missing", "shim-stale", "shim-shadow", "shim-manifest")
        adapter = "@deepseek-ai/dsh-llm-pi-ai"
        manifest = root + f"nodejs-project/node_modules/{adapter}/package.json"
        package_errors = {
            "missing-package": "Missing engine package manifest",
            "misplaced-package": "Missing engine package manifest",
            "stale-package": "Engine package manifest differs from pinned lock",
            "wrong-package-name": "Engine package manifest differs from pinned lock",
        }
        candidate = root + "nodejs-project/plugins/learning/skills.mjs"
        auth = root + "nodejs-project/runtime/skill-candidate-auth.mjs"
        bootstrap = root + "nodejs-project/boot.mjs"
        extra_skill = root + "nodejs-project/skills/untracked/SKILL.md"
        linked_members = {
            "linked-shim": installed + "/index.js",
            "linked-auth": auth,
            "linked-office": root + "python/native-packages/docx/templates/default.docx",
            "linked-pointer": root + "python/native-packages/PIL/_imaging.fwork",
            "linked-framework": root + "Frameworks/PIL._imaging.framework/PIL._imaging",
            "linked-app-binary": root + "Test",
            "linked-extension-plist": root + "PlugIns/Share.appex/Info.plist",
        }
        with tempfile.TemporaryDirectory() as directory:
            ipa = Path(directory) / "fixture.ipa"
            for version in ("exact", "missing", "stale", "missing-binary", "bad-pointer", "simulator-binary", "missing-template",
                            "stale-auth", "stale-bootstrap", "linked-auth", "unexpected-skill", "linked-office",
                            "linked-pointer", "linked-framework", "linked-app-binary", "linked-extension-plist", "linked-shim", *shim_errors, *package_errors):
                with self.subTest(version=version):
                    with zipfile.ZipFile(ipa, "w") as archive:
                        if version in ("shim-link", "shim-text"):
                            # Some re-packers extract a Unix link as a JS file containing its target.
                            entry = zipfile.ZipInfo(installed)
                            entry.create_system = 3
                            entry.external_attr = ((stat.S_IFLNK if version == "shim-link" else stat.S_IFREG) | 0o755) << 16
                            archive.writestr(entry, ("../shims/" + shim).encode())
                        if version == "shim-shadow":
                            archive.writestr(installed + ".js", b"wrong")
                        for key, data in payload.items():
                            if key.startswith(installed + "/"):
                                if version in ("shim-link", "shim-text", "shim-missing"):
                                    continue
                                if (key.endswith("/index.js") and version == "shim-stale") or (
                                        key.endswith("/package.json") and version == "shim-manifest"):
                                    data = b"stale"
                            if key == manifest:
                                if version in ("missing-package", "misplaced-package"):
                                    continue
                                if version == "stale-package":
                                    data = json.dumps({"name": adapter, "version": "0.0.0-stale"})
                                if version == "wrong-package-name":
                                    data = json.dumps({"name": "other", "version": versions[adapter]})
                            if key == candidate and version == "missing":
                                continue
                            if key.endswith("/PIL._imaging") and version == "missing-binary":
                                continue
                            if key.endswith("/pptx/templates/default.pptx") and version == "missing-template":
                                continue
                            if key.endswith("/PIL/_imaging.fwork") and version == "bad-pointer":
                                data = b"../other/framework\n"
                            if key.endswith("/PIL._imaging") and version == "simulator-binary":
                                binary = bytearray(data)
                                struct.pack_into("<I", binary, 40, 7)  # PLATFORM_IOSSIMULATOR
                                data = bytes(binary)
                            if (key, version) in ((candidate, "stale"), (auth, "stale-auth"), (bootstrap, "stale-bootstrap")):
                                data = b"old"
                            if key == linked_members.get(version):
                                linked = zipfile.ZipInfo(key)
                                linked.create_system = 3
                                linked.external_attr = (stat.S_IFLNK | 0o777) << 16
                                archive.writestr(linked, data)
                            else:
                                archive.writestr(key, data)
                        if version == "stale-auth" and auth not in payload:
                            archive.writestr(auth, b"old")
                        if version == "stale-bootstrap" and bootstrap not in payload:
                            archive.writestr(bootstrap, b"old")
                        if version == "unexpected-skill":
                            archive.writestr(extra_skill, b"untracked bundled skill")
                        if version == "misplaced-package":
                            archive.writestr(manifest.replace("nodejs-project/", "Resources/nodejs-project/"),
                                             payload[manifest])
                        if version == "stale-package":
                            # A staged lock can be rewritten by npm; it is not the authority.
                            wrong_lock = copy.deepcopy(lock)
                            wrong_lock["packages"]["node_modules/" + adapter]["version"] = "0.0.0-stale"
                            archive.writestr(root + "nodejs-project/package-lock.json", json.dumps(wrong_lock))
                    check = ipa_verifier["verify"]
                    if version == "exact":
                        result = check(ipa, bundle, commit, v3=True)
                        self.assertEqual(result["matchedSourceFiles"], len(sources))
                        self.assertEqual(result["sha256"], hashlib.sha256(ipa.read_bytes()).hexdigest())
                        self.assertEqual(result["verifiedPythonModules"], ["PIL._imaging", "lxml.etree", "lxml.objectify"])
                        self.assertEqual(result["verifiedOfficeFiles"], list(office_files))
                        self.assertEqual(result["verifiedEngineManifestVersions"], versions)
                        self.check_delivery(ipa, commit, result)
                    elif version in shim_errors:
                        with self.assertRaisesRegex(ValueError, shim):
                            check(ipa, bundle, commit, v3=True)
                    elif version in package_errors:
                        with self.assertRaisesRegex(ValueError, package_errors[version] + ": " + adapter):
                            check(ipa, bundle, commit, v3=True)
                    elif version in ("missing", "stale"):
                        with self.assertRaisesRegex(ValueError, "plugins/learning/skills.mjs"):
                            check(ipa, bundle, commit, v3=True)
                    elif version == "missing-template":
                        with self.assertRaisesRegex(ValueError, "Missing or empty Office runtime file"):
                            check(ipa, bundle, commit, v3=True)
                    elif version in ("stale-auth", "stale-bootstrap", "linked-auth", "unexpected-skill"):
                        with self.assertRaisesRegex(ValueError, {"stale-auth": "skill-candidate-auth.mjs",
                                                                  "linked-auth": "skill-candidate-auth.mjs",
                                                                  "stale-bootstrap": "boot.mjs",
                                                                  "unexpected-skill": "untracked/SKILL.md"}[version]):
                            check(ipa, bundle, commit, v3=True)
                    elif version.startswith("linked-"):
                        with self.assertRaisesRegex(ValueError, "regular IPA member"):
                            check(ipa, bundle, commit, v3=True)
                    else:
                        with self.assertRaisesRegex(ValueError, "PIL._imaging"):
                            check(ipa, bundle, commit, v3=True)

    def check_delivery(self, ipa, commit, verified):
        gate = delivery["check"]
        checklist = {"gates": {name: {"state": "passed", "commit": commit, "evidence": "fixture", "next": "fixture"}
                               for name in delivery["GATES"]}}
        ci = IPAAcceptanceTests()
        ci.setUp()
        repo = delivery["REPOSITORY"]
        run = {**ci.run, "head_sha": commit, "head_repository": {"full_name": repo}}
        for job in ci.jobs["jobs"]:
            job["head_sha"] = commit
        receipt = {**verified, "acceptanceRunId": "123", "acceptanceRunAttempt": 2}
        native_evidence = ipa.with_suffix(".native.json")
        valid_native = dict(commit=commit, runId="123", runAttempt=2, results=passing_native_results())
        native_evidence.write_text(json.dumps(valid_native), encoding="utf-8")
        report = ipa.with_suffix(".md")
        report.write_text(f"{commit}\n{receipt['sha256']}\n", encoding="utf-8")
        reviews = ipa.with_suffix(".reviews.json")
        rounds = [dict(round=i, area=i, baseline=commit, target=commit, scope=f"Test area {i}",
                       sourceTrace=f"Trace {i}", challengedAssumption=f"Assumption {i}",
                       counterexample=f"Case {i}", testResult=f"Result {i}", disposition="Fixture only",
                       remainingRisk="Fixture only", evidenceFile="evidence.md", evidenceAnchor=f"## Case {i:02d}")
                  for i in range(1, 31)]
        evidence = ipa.parent / "evidence.md"
        headings = "\n".join(item["evidenceAnchor"] for item in rounds)
        evidence.write_text(headings, encoding="utf-8")
        def write_reviews(records):
            reviews.write_text(json.dumps(dict(candidate=commit, rounds=records)), encoding="utf-8")
        write_reviews(rounds)

        def result(**overrides):
            return gate(**{**dict(checklist=checklist, commit=commit, receipt=receipt, run=run, jobs=ci.jobs, ipa=ipa,
                                 download="https://example.com/candidate", report=report,
                                 verify_ci=verify, verify_ipa=ipa_verifier["verify"], reviews=reviews, native_evidence=native_evidence,
                                 verify_revisions=lambda baseline, target, candidate: baseline == target == candidate), **overrides})

        self.assertTrue(result()["ready"])
        for name in ("Verify Intelligent Layout XCTest cases", "Verify native study layout and history interactions"):
            jobs = copy.deepcopy(ci.jobs)
            next(step for step in jobs["jobs"][1]["steps"] if step["name"] == name)["conclusion"] = "skipped"
            with self.subTest(skipped=name):
                rejected = result(jobs=jobs)
                self.assertFalse(rejected["ready"])
                self.assertTrue(any(name in error for error in rejected["missingOrInvalidEvidence"]))
        self.assertFalse(result(native_evidence=None)["ready"])
        # Passing CI step names cannot fill holes in the exact attempt's archived test tree.
        for only, missing in ((native_tests["REQUIRED"], "IntelligentLayoutTests/"),
                              (layout_tests["required"], "LearningSkillCandidateTests/")):
            with self.subTest(missing=missing):
                partial = dict(valid_native, results=passing_native_results(only))
                native_evidence.write_text(json.dumps(partial), encoding="utf-8")
                rejected = result()
                self.assertFalse(rejected["ready"])
                self.assertTrue(any(missing in error for error in rejected["missingOrInvalidEvidence"]))
        for outcome in ("missing", "duplicate", "Failed", "Skipped"):
            with self.subTest(layout_outcome=outcome):
                altered = copy.deepcopy(valid_native)
                cases = next(s["children"] for s in altered["results"]["testNodes"]
                             if s["name"] == "IntelligentLayoutVisualTests")
                case = cases.pop()
                if outcome == "duplicate":
                    cases.extend([case, case])
                elif outcome != "missing":
                    cases.append(dict(case, result=outcome))
                native_evidence.write_text(json.dumps(altered), encoding="utf-8")
                rejected = result()
                self.assertFalse(rejected["ready"])
                self.assertTrue(any(case["name"].removesuffix("()") in error
                                    for error in rejected["missingOrInvalidEvidence"]))
        for changes in ({"commit": "b" * 40}, {"runId": "124"}, {"runAttempt": 1}, {"runAttempt": "2"},
                        {"results": {"testNodes": []}}):
            with self.subTest(native_evidence=changes):
                native_evidence.write_text(json.dumps({**valid_native, **changes}), encoding="utf-8")
                self.assertTrue(any(error.startswith("Native XCTest evidence:") for error in result()["missingOrInvalidEvidence"]))
        native_evidence.write_text(json.dumps(valid_native), encoding="utf-8")
        self.assertFalse(result(reviews=None)["ready"])
        for missing_or_duplicate in (
            rounds[:-1], rounds[:-1] + [{**rounds[-2], "round": 30, "area": 30}],
            rounds[:-1] + [{**rounds[-1], "evidenceAnchor": "not present"}],
            rounds[:-1] + [{**rounds[-1], "area": 29}],
            rounds[:-1] + [{**rounds[-1], "evidenceFile": "../outside.md"}],
            rounds[:-1] + [{**rounds[-1], "target": "b" * 40}],
        ):
            write_reviews(missing_or_duplicate)
            self.assertTrue(any(error.startswith("Independent reviews:") for error in result()["missingOrInvalidEvidence"]))
        write_reviews(rounds)
        for ambiguous_text in (headings + "\n" + rounds[-1]["evidenceAnchor"].upper(), headings + " suffix"):
            evidence.write_text(ambiguous_text, encoding="utf-8")
            self.assertTrue(any(error.startswith("Independent reviews:") for error in result()["missingOrInvalidEvidence"]))
        evidence.write_text(headings, encoding="utf-8")
        self.assertTrue(result()["ready"])
        for attempt in (None, 1, True, "2"):
            with self.subTest(receipt_attempt=attempt):
                wrong = result(receipt={**receipt, "acceptanceRunAttempt": attempt})
                self.assertFalse(wrong["ready"])
                self.assertTrue(any("attempt" in error for error in wrong["missingOrInvalidEvidence"]))
        self.assertFalse(result(receipt={**receipt, "sha256": "b" * 64})["ready"])
        self.assertFalse(result(run={**run, "head_sha": "b" * 40})["ready"])
        self.assertFalse(result(download=None, report=None)["ready"])
        checklist["gates"]["real-models"]["commit"] = "b" * 40
        self.assertEqual(result()["next"]["gate"], "real-models")
        self.assertFalse(result()["ready"])


if __name__ == "__main__":
    unittest.main()
