"""One-shot CI status check for the post-push loop (project CLAUDE.md "CI Loop").

Prints the run state and a one-line next-step prompt. On failure it saves
``gh run view --log-failed`` to a file. A single check: no sleep, no loop — the
caller (a scheduled wake-up) decides when to run it again.

    python3 scripts/ci/ci_loop.py --repo jhangyu/Halcyon --run-id 123
    python3 scripts/ci/ci_loop.py --repo jhangyu/Halcyon --commit <sha>
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

FAILED_LOG_DIR = Path("build") / "ci-logs"
NEXT_STEP = {
    "queued": "Run is queued: schedule another check in about 3 minutes.",
    "in_progress": "Run is in progress: schedule another check in about 3 minutes.",
    "success": "Run is green: continue to the release step (version tag, release, acceptance).",
    "failure": "Run failed: read the saved log, reproduce locally, fix, push again, restart the loop.",
}


def _gh(args):
    proc = subprocess.run(["gh", *args], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise SystemExit(
            f"gh {' '.join(args)} exited {proc.returncode} (expected 0): {proc.stderr.strip()}"
        )
    return proc.stdout


def resolve_run(repo, run_id, commit):
    if run_id is not None:
        return str(run_id)
    out = _gh(["run", "list", "-R", repo, "--commit", commit, "--limit", "1",
               "--json", "databaseId"])
    runs = json.loads(out)
    if not runs:
        raise SystemExit(f"no workflow run found in {repo} for commit {commit} (expected one)")
    return str(runs[0]["databaseId"])


def classify(status, conclusion):
    """queued / in_progress / success / failure. Other conclusions count as failure."""
    if status != "completed":
        return status if status in ("queued", "in_progress") else "in_progress"
    return "success" if conclusion == "success" else "failure"


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo", required=True, help="owner/name")
    which = ap.add_mutually_exclusive_group(required=True)
    which.add_argument("--run-id", type=int)
    which.add_argument("--commit")
    ap.add_argument("--log-dir", type=Path, default=FAILED_LOG_DIR)
    args = ap.parse_args(argv)

    run_id = resolve_run(args.repo, args.run_id, args.commit)
    info = json.loads(_gh(["run", "view", run_id, "-R", args.repo,
                           "--json", "status,conclusion,headSha"]))
    state = classify(info["status"], info["conclusion"])
    print(f"CI-RUN repo={args.repo} run={run_id} head={info['headSha'][:8]} state={state}")
    if state == "failure":
        log = _gh(["run", "view", run_id, "-R", args.repo, "--log-failed"])
        args.log_dir.mkdir(parents=True, exist_ok=True)
        path = args.log_dir / f"ci-run-{run_id}-failed.txt"
        path.write_text(log, encoding="utf-8")
        print(f"CI-LOG {path}")
    print(f"NEXT {NEXT_STEP[state]}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
