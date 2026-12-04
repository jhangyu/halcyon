"""Install the Flutter SDK from git, for runners where flutter-action cannot.

subosito/flutter-action selects the SDK by runner architecture, and Flutter
publishes no Linux arm64 SDK archive, so the arm leg clones git instead.
All facts (ref, destination) arrive as argv from targets.py (G-5); this file
names no platform. Stdlib only, run as a script:
``install_flutter.py --ref <tag or commit> --dest ~/flutter``. The ref is the
workflows' flutter-version: a release tag, or a framework commit while the
pinned fix has no tag. The clone is blobless (full commit and tag history, so
the Flutter tool can name its own version; file contents come only for the
checked-out commit). Appends <dest>/bin to $GITHUB_PATH when set (later
workflow steps see it) and bootstraps with an absolute-path
``flutter --version --machine``, which must report the ref as its
frameworkVersion or frameworkRevision.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

REPO = "https://github.com/flutter/flutter.git"
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)


def main(argv=None):
    p = argparse.ArgumentParser()
    p.add_argument("--ref", required=True)
    p.add_argument("--dest", required=True)
    a = p.parse_args(argv)
    dest = Path(a.dest).expanduser().resolve()
    if not dest.exists():
        # core.longpaths: the Flutter monorepo's engine tree exceeds Windows'
        # 260-char path limit; stored in the clone so the checkout honours it.
        for cmd in (["git", "clone", "--filter=blob:none", "--no-checkout",
                     "--config", "core.longpaths=true", REPO, str(dest)],
                    ["git", "-C", str(dest), "checkout", "--detach", a.ref]):
            rc = subprocess.run(cmd, creationflags=NO_WINDOW).returncode
            if rc != 0:
                print(f"ERROR: {' '.join(cmd)} failed (rc {rc}) for flutter ref {a.ref}", file=sys.stderr)
                return rc
    bindir = dest / "bin"
    gh_path = os.environ.get("GITHUB_PATH")
    if gh_path:
        with open(gh_path, "a", encoding="utf-8") as f:
            f.write(f"{bindir}\n")
    out = subprocess.run([str(bindir / "flutter"), "--version", "--machine"], capture_output=True, text=True, creationflags=NO_WINDOW)
    print((out.stdout + out.stderr).strip())
    try:
        info = json.loads(out.stdout[out.stdout.index("{"):])
    except ValueError:
        info = {}
    reported = {info.get("frameworkVersion"), info.get("frameworkRevision")}
    if out.returncode != 0 or a.ref not in reported:
        print(f"ERROR: flutter --version --machine reported {sorted(map(str, reported))}, expected {a.ref} (rc {out.returncode})", file=sys.stderr)
        return 1
    print(f"FLUTTER-INSTALL-OK: {a.ref} at {dest}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
