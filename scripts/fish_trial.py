"""Compute a read-only Fish trial. Never mark the observation point as merged."""
import json
import os
import re
import subprocess
from pathlib import Path

SHA = re.compile(r"[0-9a-f]{40}")


def git(*args, allow=(0,)):
    p = subprocess.run(["git", *args], stdout=subprocess.PIPE)
    if p.returncode not in allow:
        raise RuntimeError(f"git {args[0]} exited {p.returncode}")
    return p.stdout.decode("utf-8", "surrogateescape").rstrip("\n")


def paths(a, b):
    return set(git("diff", "--name-only", "--no-renames", "-z", a, b, "--").split("\0")) - {""}


def merge(a, b, since=None):
    options = [f"--merge-base={since}"] if since else []
    p = subprocess.run(["git", "merge-tree", "--write-tree", "--name-only", "--no-messages",
                        "-z", *options, a, b], stdout=subprocess.PIPE)
    tree, *conflicts = p.stdout.decode("utf-8", "surrogateescape").rstrip("\0").split("\0")
    if p.returncode != int(bool(conflicts)) or not SHA.fullmatch(tree) or git("cat-file", "-t", tree) != "tree":
        raise RuntimeError("Invalid merge result")
    return tree, conflicts


def plan(base, anchor, tip, upstream, prior=None):
    prior = prior or anchor
    for rev in (base, anchor, tip, upstream, prior):
        if not SHA.fullmatch(rev) or git("cat-file", "-t", rev) != "commit":
            raise ValueError("Expected pinned commits")
    git("merge-base", "--is-ancestor", anchor, prior)
    git("merge-base", "--is-ancestor", prior, tip)
    git("merge-base", "--is-ancestor", tip, upstream)
    # Try the entire merge first. A backlog must remain visible even if an
    # independent incremental test works. Never write a conflicted tree.
    windows = [("full", None)]
    if anchor != tip:
        windows.append(("delta-only", anchor))
    if prior not in (anchor, tip):
        windows.append(("latest-only", prior))
    report = dict(base=base, anchor=anchor, prior=prior, tip=tip,
                  delta_files=len(paths(anchor, tip)), attempts=[], tree=None)
    guarded = (".github/", "scripts/", "engine/test/", "app/DshIOSTests/",
               "app/DshIOSHistoryUITests/", ".gitmodules", ".gitattributes")
    for mode, start in windows:
        tree, conflicts = merge(base, tip, start)
        changed = paths(base, tree) if not conflicts else set()
        if start and changed - paths(start, tip):
            raise ValueError("Incremental merge altered an unrelated path")
        held = {p for p in changed if p.startswith(guarded)}
        # Allow additional ordinary tests, but never a replacement/deletion or symlink.
        if held:
            entries = git("ls-tree", "-r", "-z", tree, "--", "engine/test", "app/DshIOSTests",
                          "app/DshIOSHistoryUITests").split("\0")
            new = set(git("diff", "--no-renames", "--name-only", "--diff-filter=A", "-z",
                          base, tree, "--").split("\0"))
            for entry in entries:
                if not entry.startswith("100644 blob "):
                    continue
                path = entry.split("\t", 1)[1]
                if path in new and re.fullmatch(
                    r"(?:engine/test/[\w.-]+\.test\.mjs|app/DshIOS(?:HistoryUI)?Tests/[\w.-]+\.swift)", path
                ):
                    held.discard(path)
        held = sorted(held)
        report["attempts"].append(dict(mode=mode, conflicts=conflicts, guarded_paths=held))
        report["mode"] = mode
        if not conflicts and not held:
            report.update(tree=tree, trial_files=len(changed))
            break
    if anchor == tip and not report["tree"]:
        report.update(mode="baseline-only", tree=git("rev-parse", base + "^{tree}"), trial_files=0)
    return report


def checkout(report):
    if not report["tree"]:
        raise RuntimeError("Conflict or test infrastructure change requires review")
    # Single parent even for a clean trial. A temporary branch is never a sync cursor.
    name = "trial/integration-" + report["tip"][:12]
    txn = git("-c", "user.name=Fish trial", "-c", "user.email=trial@invalid.local",
              "commit-tree", report["tree"], "-p", report["base"],
              "-m", "Temporary " + report["mode"] + " test of " + report["tip"])
    git("switch", "-c", name, txn)
    if git("rev-parse", "HEAD^{tree}") != report["tree"] or git("status", "--porcelain"):
        raise RuntimeError("Trial checkout mismatch")


if __name__ == "__main__":
    info = plan(os.environ["FISH_BASE"], os.environ["OBSERVED"], os.environ["TIP"],
                git("rev-parse", "refs/remotes/public/main"), os.environ["PRIOR"])
    with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a", encoding="utf-8") as out:
        print("### Fish upstream trial", file=out)
        print("Only an isolated simulation. No release or branch promotion.", file=out)
        print("Mode **" + info["mode"] + "**", file=out)
        for attempt in info["attempts"]:
            print("\n-", attempt["mode"], "conflicts", len(attempt["conflicts"]),
                  "protected paths", len(attempt["guarded_paths"]), file=out)
        # Escape markup and keep the summary below the service limit.
        detail = json.dumps(info, indent=2, ensure_ascii=True).replace(chr(96), r"\u0060")
        print("\n```json\n" + detail[:120000] + "\n```", file=out)
    checkout(info)
