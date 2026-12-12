"""Read successful package metadata only. No code or artifacts from the producer run are executed."""
import os, re, runpy
from pathlib import Path
policy = runpy.run_path(str(Path(__file__).with_name("firefly-delivery.py")))
api, git, repo = [policy[k] for k in ("api", "git", "REPO")]
rid = os.environ["PACKAGE_RUN"]
if not re.fullmatch("[1-9][0-9]*",rid):
    raise ValueError("Unexpected run ID")
path = "actions/runs/" + rid
run = api(path)
sha = run["head_sha"]
if not (str(run["id"]) == rid and run["head_repository"]["full_name"] == repo
        and run["path"] == ".github/workflows/ios-ipa.yml" and run["event"] == "workflow_dispatch"
        and run["conclusion"] == "success" and re.fullmatch("[a-f0-9]{40}",sha)):
    raise ValueError("No verified package run")
jobs = api(f"{path}/attempts/{int(run['run_attempt'])}/jobs")["jobs"]
if len(jobs)!=1 or jobs[0]["head_sha"] != sha or jobs[0]["conclusion"]!="success":
    raise ValueError("Unexpected build")
for step in ("Check final candidate acceptance","Pack IPA","Verify the FreeHand device package before upload","Upload IPA"):
    if [s["conclusion"] for s in jobs[0]["steps"] if s["name"] == step] != ["success"]:
        raise ValueError("Missing mandatory packaging step")
artifact, = [a for a in api(path+"/artifacts")["artifacts"] if a["name"]=="Firefly-acceptance-unsigned-ipa" and not a["expired"]]
stable = api("git/ref/heads/"+os.environ["STABLE_BRANCH"])["object"]["sha"]
project=git("show",sha+":app/project.yml")
def number(key):
    match=re.search(r'(?m)^ +'+key+r': *["\x27]?([0-9]+(?:\.[0-9]+)*)["\x27]? *$',project)
    return match[1] if match else "see package receipt"
url="https://github.com/"+repo
download=f"{url}/actions/runs/{rid}/artifacts/{int(artifact['id'])}"
count=git("rev-list","--count",stable+".."+sha)
changes=git("diff","--stat","--stat-count=8",stable,sha).splitlines()
totals=changes[-1].strip() if changes else "Matches the current stable source"
if not re.fullmatch(r'[0-9A-Za-z ,()+-]+',totals):
    totals="View changes below"
paths=git("diff","--name-only","-z",stable,sha,"--").split("\0")
areas=", ".join(f"{area} ({sum(p.startswith(prefix) for p in paths)})" for area,prefix in
    [("App","app/"),("Engine","engine/"),("Native","native/"),("Build","scripts/")]
    if any(p.startswith(prefix) for p in paths)) or "No changes in app, engine, native or build paths"
with open(os.environ["GITHUB_STEP_SUMMARY"],"a") as out:
    print(f"""## Firefly {number('MARKETING_VERSION')} ({number('CURRENT_PROJECT_VERSION')}) · unsigned candidate

[Download IPA and verification receipt]({download}) · [Build]({url}/actions/runs/{rid}) · [Source]({url}/commit/{sha})

[{count} commits since stable · {totals}]({url}/compare/{stable}...{sha})

Changed areas · {areas}

Stable at report time `{stable}` → candidate `{sha}`

Artifact expires {artifact['expires_at']}. Check the enclosed receipt for IPA SHA-256, CI run and attempt.
This does not promote the candidate or publish a Release.""",file=out)
print(f"Firefly {number('MARKETING_VERSION')} ({number('CURRENT_PROJECT_VERSION')}) {sha} {download}")
