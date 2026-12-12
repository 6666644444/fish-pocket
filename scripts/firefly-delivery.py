"""Plan delivery from trusted main. Never run or import code from the candidate."""
import json, os, re, runpy, subprocess, time
from pathlib import Path

REPO = "6666644444/fish-pocket"
REF = re.compile(r"sync/candidate-[a-zA-Z0-9][a-zA-Z0-9._-]{0,79}")
GUARDS = (".github/workflows/ios-ci.yml", ".github/workflows/ios-ipa.yml",
          "scripts/check-ipa-acceptance.py", "scripts/verify-freehand-ipa.py",
          "scripts/check-v3-native-tests.py")
verify = runpy.run_path(str(Path(__file__).with_name("check-ipa-acceptance.py")))["verify"]


def git(*args):
    return subprocess.check_output(["git", *args]).decode().rstrip("\n")


def api(endpoint):
    for attempt in range(3):
        try:
            return json.loads(subprocess.check_output(["gh", "api", "repos/" + REPO + "/" + endpoint],timeout=35))
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            if attempt == 2:
                raise
            time.sleep(2**attempt)


def changed(base, sha):
    # Include skills and their Markdown. Exclude only known non-shipping areas.
    return [p for p in git("diff", "--no-renames", "--name-only", "-z", base, sha, "--").split("\0")
            if p and not p.startswith(("docs/", ".github/", "scripts/test/", "engine/test/", "app/DshIOSTests/"))
            and not ("/" not in p and p.endswith(".md"))
            and p not in {"scripts/upstream-plan.mjs", "scripts/sync-upstream.sh",
                          "scripts/firefly-delivery.py", "scripts/firefly-package-notice.py",
                          "scripts/upstream-surfaces.mjs", "scripts/check-ipa-acceptance.py"}]


def plan(run, jobs, base, tip, dry):
    sha, branch = run["head_sha"], run["head_branch"]
    if not re.fullmatch("[0-9a-f]{40}", sha) or not re.fullmatch("[0-9a-f]{40}", base):
        raise ValueError("Invalid source or base")
    verify(run, jobs, REPO, sha, str(run["id"]))
    if not dry and not REF.fullmatch(branch):
        raise ValueError("Not a nominated candidate")
    if sha != tip:
        return "superseded"
    if git("merge-base", base, sha) != base:
        raise ValueError("Candidate does not descend from the stable version")
    if not changed(base, sha):
        return "no-product-change"
    if git("diff", "--name-only", base, sha, "--", *GUARDS):
        raise ValueError("Review changed CI or package verification before building")
    if duplicate(sha):
        return "already-built-or-running"
    return "eligible"


def duplicate(sha):
    for entry in api(f"actions/workflows/ios-ipa.yml/runs?head_sha={sha}&per_page=100")["workflow_runs"]:
        if entry["head_sha"] != sha:
            continue
        if entry["status"] != "completed":
            return True
        if entry["conclusion"] == "success":
            artifacts = api(f"actions/runs/{entry['id']}/artifacts")["artifacts"]
            if any(a["name"] == "Firefly-acceptance-unsigned-ipa" for a in artifacts):
                return True
    return False


def main():
    rid = os.environ["RUN_ID"]
    if not re.fullmatch("[1-9][0-9]*", rid):
        raise ValueError("Invalid acceptance ID")
    run = api("actions/runs/" + rid)
    if str(run["id"]) != rid or run["head_repository"]["full_name"] != REPO:
        raise ValueError("Unexpected run")
    jobs = api(f"actions/runs/{rid}/attempts/{int(run['run_attempt'])}/jobs?per_page=100")
    branch = run["head_branch"]
    sha = run["head_sha"]
    stable = os.environ["STABLE_BRANCH"]
    for ref in (stable, branch):
        subprocess.run(["git", "check-ref-format", "refs/heads/" + ref], check=True)
    base = api("git/ref/heads/" + stable)["object"]["sha"]
    tip = api("git/ref/heads/" + branch)["object"]["sha"]
    dry = os.environ["GITHUB_EVENT_NAME"] != "workflow_run"
    result = plan(run, jobs, base, tip, dry)
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as stream:
        print(f"### Firefly · {result}\n\n[CI {rid}](https://github.com/{REPO}/actions/runs/{rid}) · "
              f"[Changes](https://github.com/{REPO}/compare/{base}...{sha})\n\n"
              f"Stable `{base}` → candidate `{sha}`\n\nManual preview: {dry}", file=stream)
    if result == "eligible" and not dry:
        with open(os.environ["GITHUB_OUTPUT"], "a") as stream:
            print(f"branch={branch}\nsha={sha}\nrun={rid}\nbase={base}", file=stream)
    print(result)


if __name__ == "__main__":
    main()
