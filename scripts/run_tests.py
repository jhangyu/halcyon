#!/usr/bin/env python3
"""Halcyon unified test entry point — one `flutter test` run per setup group.

WHY THIS EXISTS
---------------
Every `flutter test <file>` pays its own compile and tester boot. The suite is
therefore split into SETUP GROUPS (tests that need the same environment), and
each group is ONE `flutter test` run over ONE generated entry file that
imports the group's test files and runs them under a single compile and a
single boot. The group's shared setup (sample corpus check, native library
resolve) runs once, in this script, before the group's run.

Groups (first-match-wins, see GROUPS):

  ceyx-library  tests that load the real Ceyx native library (+ samples)
  samples       tests that read the real sample photo corpus
  temp-file     tests that do real file I/O in per-test temp directories
  pure          everything else: fakes only, no file I/O (catch-all)

This script deliberately does NOT reimplement anything already in `scripts/ci/`:

  * process execution      -> ci.run.run_logged   (shell=False, RC self-capture,
                              Windows .bat resolution, no `| grep`)
  * artifact + RC trailer  -> ci.report.write_log (last line is exactly `RC=<n>`)

CI runs no tests (CI is compile-only by project rule), so this script is the
only suite-level test gate. It enforces the test policy mechanically:

  * total wall time above SUITE_BUDGET_S, or any single test above
    PER_TEST_LIMIT_S, exits non-zero; the slowest SLOWEST_LISTED tests are
    always listed. Hidden entries (setUpAll/tearDownAll hooks, `loading`) are
    shared group setup, counted once, and exempt from the per-test limit.
  * a sleep-like word or real-time wait anywhere under test/ exits non-zero
    (SLEEP_PATTERNS); the check runs before any group.
  * a tracked scripts/**/*.dart tool (outside scripts/tmp/) whose import
    closure reaches dart:ui, package:flutter* or package:sky_engine exits
    non-zero with the chain; the check runs before any group.
  * `dart run scripts/gen_file_associations.dart --check` exits non-zero when a
    platform file-association list drifts from SupportedPhotoFormats; the
    check runs before any group.
  * the TOTAL line prints the skip count.

USAGE
-----
    python3 scripts/run_tests.py --group samples   # one group by name
    python3 scripts/run_tests.py --group 3         # one group by 1-based index
    python3 scripts/run_tests.py --list            # group table + TOTAL row, runs nothing
    python3 scripts/run_tests.py --audit-coverage  # every test file in exactly one group
    python3 scripts/run_tests.py                   # every group, in order

Single files still run directly (`flutter test test/<path>_test.dart`); the
aggregated entry exists only so a group compiles and boots once.

Artifacts: build/ci-logs/tests-<group>.txt (last line `RC=<n>`, written by the
producing process) and tests-<group>.json (per-test results).

Final line on stdout is exactly:

    TOTAL: <X> passed, <Y> failed, <S> skipped, RC=<Z>

RC is non-zero if ANY group failed or a budget/policy check above fired. A SKIPPED test in the `samples` or
`ceyx-library` group is a failure: those groups assert their environment up
front, so a skip there means the test did not run (skip is not pass). A broken
group table (see expand_groups) exits 2 before anything runs, in every mode.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import urljoin, urlparse
from urllib.request import url2pathname

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, os.fspath(REPO_ROOT / "scripts"))

from ci import report, run  # noqa: E402  (path bootstrap must precede import)


# ---------------------------------------------------------------------------
# Group table — DATA, not logic. Membership is FIRST-MATCH-WINS: groups are
# expanded in order and a file belongs to the first group whose entry matches
# it. Entry kinds:
#   * directory -> every *_test.dart underneath (recursive), minus files an
#                  earlier group already claimed. `pure` names the whole test/
#                  directory, so a NEW test file always lands in some group.
#   * file      -> a nonexistent path is a hard error; a file an earlier group
#                  already claimed is a DUPLICATED hard error.
# A group expanding to zero files is a hard error too. Nothing may be dropped
# silently.
#
# "strict" groups assert their environment in group_setup() and fail on any
# skipped test.
# ---------------------------------------------------------------------------

SUITE_BUDGET_S = 40.0      # whole default run (global test policy)
PER_TEST_LIMIT_S = 1.0     # one test; hidden setup hooks are exempt
SLOWEST_LISTED = 10

_PIPE = "test/services/image_pipeline/"

GROUPS = [
    {
        "name": "ceyx-library",
        "strict": True,
        "paths": [_PIPE + "yuv420_display_path_test.dart"],
    },
    {
        "name": "samples",
        "strict": True,
        "paths": [_PIPE + name for name in (
            "dart_image_loader_test.dart",
            "dng_embedded_jpeg_extractor_test.dart",
            "photo_source_test.dart")]
        + ["test/services/library/photo_export_service_test.dart"],
    },
    {
        "name": "temp-file",
        "strict": False,
        "paths": [
            "test/models/photo_order_test.dart",
            "test/models/rename_rule_test.dart",
            "test/models/supported_photo_formats_test.dart",
            "test/services/library/photo_file_actions_delete_fallback_test.dart",
            "test/services/library/photo_file_actions_test.dart",
            "test/services/library/photo_status_store_test.dart",
            "test/services/rename/rename_coordinator_test.dart",
            "test/services/rename/rename_service_test.dart",
        ] + [_PIPE + name for name in (
            "buffer_release_test.dart",
            "decode_misc_test.dart",
            "decoded_rgba_test.dart",
            "full_res_band_test.dart",
            "full_res_convergence_test.dart",
            "image_preload_flow_test.dart",
            "lane_cancellation_test.dart",
            "lane_priority_misc_test.dart",
            "payload_claim_double_hold_test.dart",
            "q70_out_of_window_test.dart",
            "raw_container_extractor_test.dart",
            "sidebar_test.dart")],
    },
    {
        # Catch-all: every test file no group above claimed.
        "name": "pure",
        "strict": False,
        "paths": ["test"],
    },
]

ENTRY_DIR = REPO_ROOT / "test" / "_groups"  # generated, gitignored


def _is_test_file(path):
    return path.name.endswith("_test.dart") and ENTRY_DIR not in path.parents


def expand_groups(groups=None):
    """Ordered [(group, files)] for the table; exits 2 on any table error.

    Every error is collected and printed before exiting, so one run shows the
    whole damage instead of the first symptom.
    """
    groups = GROUPS if groups is None else groups
    claimed = {}
    errors = []
    expansion = []
    for group in groups:
        name = group["name"]
        files = []
        for entry in group["paths"]:
            target = REPO_ROOT / entry
            if target.is_dir():
                fresh = [p for p in sorted(target.rglob("*_test.dart"))
                         if _is_test_file(p) and p not in claimed]
            elif target.is_file():
                if target in claimed:
                    errors.append(f"DUPLICATED: {entry} listed in group {name} "
                                  f"but already claimed by {claimed[target]}")
                    fresh = []
                else:
                    fresh = [target]
            else:
                errors.append(f"MISSING: {entry} listed in group {name}")
                fresh = []
            for path in fresh:
                claimed[path] = name
            files.extend(fresh)
        if not files:
            errors.append(f"EMPTY: group {name} expands to zero test files")
        expansion.append((group, sorted(files)))
    if errors:
        for line in errors:
            print(line)
        sys.exit(2)
    return expansion


# ---------------------------------------------------------------------------
# Static declared-test count (the "declared" half of the declared-vs-executed
# check). `flutter test`'s progress line is overwritten in place, so the only
# way to know a whole file silently failed to load is to compare the count the
# source declares against the count the run reported.
# ---------------------------------------------------------------------------

_DECL_RE = re.compile(r"^[ \t]*(?:test|testWidgets)\(", re.MULTILINE)


def declared_count(files):
    total = 0
    for path in files:
        total += len(_DECL_RE.findall(path.read_text(encoding="utf-8", errors="replace")))
    return total


# `flutter test`'s expanded/compact reporter trailer, e.g.
#   "00:41 +212 ~9 -3: Some test name"
# Skips (`~`) and failures (`-`) are optional and their order is not assumed.
# The LAST match in the stream is the final tally.
_TALLY_RE = re.compile(r"\+(\d+)((?:\s+[~-]\d+)*)\s*:")


def parse_tally(text):
    """Returns (passed, failed, skipped) from the last reporter tally, or None."""
    matches = _TALLY_RE.findall(text)
    if not matches:
        return None
    passed, rest = matches[-1]
    counts = {"-": 0, "~": 0}
    for sign, value in re.findall(r"([~-])(\d+)", rest):
        counts[sign] = int(value)
    return int(passed), counts["-"], counts["~"]


def _loadavg():
    """1/5/15-minute load average, or None where the OS has no such notion."""
    try:
        return os.getloadavg()
    except (OSError, AttributeError):  # pragma: no cover - Windows
        return None


def _fmt_load(load):
    return "unavailable" if load is None else " ".join(f"{v:.2f}" for v in load)


def _append_timing(log_path, elapsed, load_before, load_after):
    """Inserts the timing block immediately BEFORE the artifact's `RC=<n>` line.

    The RC trailer must stay the literal last line (report.write_log's contract,
    so `tail -n 1` prints `RC=<n>` and nothing else) — hence insert, not append.
    """
    path = Path(log_path)
    lines = path.read_text(encoding="utf-8").splitlines()
    if not lines or not lines[-1].startswith("RC="):
        return
    lines[-1:-1] = [
        f"ELAPSED_SECONDS={elapsed:.1f}",
        f"LOADAVG_BEFORE={_fmt_load(load_before)}",
        f"LOADAVG_AFTER={_fmt_load(load_after)}",
    ]
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


# ---------------------------------------------------------------------------
# Policy enforcement: per-test durations and sleep-like words.
# ---------------------------------------------------------------------------

# A real-time wait or poll in a test substitutes time for state. `.delayed`
# with Duration.zero (an event-loop yield) and `.timeout(` (fail-fast cap) are
# deliberately NOT matched.
SLEEP_PATTERNS = [
    re.compile(r"sleep", re.IGNORECASE),
    re.compile(r"\.delayed\(\s*(?:const\s+)?Duration\(\s*"
               r"(?:microseconds|milliseconds|seconds|minutes)\s*:\s*[1-9]"),
    re.compile(r"\bTimer(?:\.periodic)?\("),
    re.compile(r"\b(?:pumpUntil|settleFrames|pumpAndSettle)\b"),
    re.compile(r"\bStopwatch\b|\bDateTime\.now\b"),
]


def sleep_word_violations(test_dir):
    """[(repo-relative path, line number, text)] for every sleep-like hit."""
    # Files git does not ignore: tracked or untracked-but-not-ignored (scratch under gitignored dirs is skipped).
    listing = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "*.dart"],
        cwd=test_dir, capture_output=True, text=True, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    if listing.returncode != 0:
        raise RuntimeError(f"git ls-files in {test_dir} failed rc={listing.returncode}: {listing.stderr.strip()}")
    hits = []
    for relative in sorted(set(listing.stdout.split("\0")) - {""}):
        path = test_dir / relative
        if ENTRY_DIR in path.parents or not path.is_file():
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        for pattern in SLEEP_PATTERNS:
            for match in pattern.finditer(text):
                line_number = text.count("\n", 0, match.start()) + 1
                line = text.splitlines()[line_number - 1].strip()
                hits.append((path.relative_to(REPO_ROOT).as_posix(), line_number, line))
    return sorted(set(hits))


# Plain-Dart tools (`dart run scripts/...`) have no Flutter engine: reaching
# dart:ui or a Flutter package from one fails at run time on that platform.
FLUTTER_ONLY_PACKAGES = ("flutter", "sky_engine")
DIRECTIVE_PATTERN = re.compile(
    r"""^[ \t]*(?:import|export|part)[ \t]+['"]([^'"]+)['"]"""
    r"""((?:\s*if\s*\([^)]*\)\s*['"][^'"]+['"])*)""", re.MULTILINE)
CONDITIONAL_URI_PATTERN = re.compile(r"""\)\s*['"]([^'"]+)['"]""")
LINE_COMMENT_PATTERN = re.compile(r"^[ \t]*//.*$", re.MULTILINE)


def _package_roots():
    config_path = REPO_ROOT / ".dart_tool" / "package_config.json"
    config = json.loads(config_path.read_text(encoding="utf-8"))
    roots = {}
    for package in config["packages"]:
        # rootUri is a URI reference (relative or absolute file:), not a path.
        root_uri = urljoin(config_path.parent.as_uri() + "/", package["rootUri"])
        root = Path(url2pathname(urlparse(root_uri).path))
        roots[package["name"]] = (root / package.get("packageUri", "lib/")).resolve()
    return roots


def _is_flutter_only(uri):
    if uri == "dart:ui":
        return True
    if uri.startswith("package:"):
        name = uri[len("package:"):].split("/", 1)[0]
        return name.startswith(FLUTTER_ONLY_PACKAGES)
    return False


def flutter_reach_violations(tool_paths, package_roots):
    """[chain] for each tool whose import closure reaches dart:ui or Flutter.

    A chain is [tool, file, ..., offending URI]; every branch of a
    conditional directive counts as reachable.
    """
    chains = []
    for tool in tool_paths:
        parents = {tool: None}
        queue = [tool]
        while queue:
            current = queue.pop(0)
            text = LINE_COMMENT_PATTERN.sub("", current.read_text(encoding="utf-8", errors="replace"))
            for match in DIRECTIVE_PATTERN.finditer(text):
                uris = [match.group(1)] + CONDITIONAL_URI_PATTERN.findall(match.group(2))
                for uri in uris:
                    if _is_flutter_only(uri):
                        chain, node = [uri], current
                        while node is not None:
                            chain.append(node)
                            node = parents[node]
                        chains.append(list(reversed(chain)))
                        continue
                    if uri.startswith("dart:"):
                        continue
                    if uri.startswith("package:"):
                        name, _, rest = uri[len("package:"):].partition("/")
                        if name not in package_roots:
                            raise RuntimeError(f"{current}: {uri} names a package missing from package_config.json")
                        target = package_roots[name] / rest
                    else:
                        target = (current.parent / uri).resolve()
                    if not target.is_file():
                        raise RuntimeError(f"{current}: directive {uri!r} resolves to missing file {target}")
                    if target not in parents:
                        parents[target] = current
                        queue.append(target)
    return chains


def tool_entry_points():
    listing = subprocess.run(
        ["git", "ls-files", "-z", "--", "scripts/*.dart"],
        cwd=REPO_ROOT, capture_output=True, text=True, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    if listing.returncode != 0:
        raise RuntimeError(f"git ls-files scripts failed rc={listing.returncode}: {listing.stderr.strip()}")
    relatives = sorted(set(listing.stdout.split("\0")) - {""})
    return [(REPO_ROOT / r).resolve() for r in relatives if not r.startswith("scripts/tmp/")]


def describe_chain(chain):
    return " -> ".join(
        step.relative_to(REPO_ROOT).as_posix() if isinstance(step, Path) and REPO_ROOT in step.parents
        else str(step) for step in chain)


def test_durations(json_path):
    """[(seconds, name)] of every non-hidden test in a flutter JSON report."""
    started, durations = {}, []
    for raw in Path(json_path).read_text(encoding="utf-8", errors="replace").splitlines():
        try:
            event = json.loads(raw)
        except ValueError:
            continue
        if not isinstance(event, dict):
            continue
        if event.get("type") == "testStart":
            started[event["test"]["id"]] = (event["time"], event["test"]["name"])
        elif event.get("type") == "testDone" and not event.get("hidden"):
            begin = started.get(event.get("testID"))
            if begin:
                durations.append(((event["time"] - begin[0]) / 1000.0, begin[1]))
    return durations


# ---------------------------------------------------------------------------
# Group setup: the shared environment of a group, established ONCE per run.
# ---------------------------------------------------------------------------

_SAMPLE_DIR = REPO_ROOT.parent / "ceyx" / "image_samples" / "batch_run_samples"
_LIBRARY_FILE = {"darwin": ("macos", "libdng_decoder_native.dylib"),
                 "win32": ("windows", "dng_decoder_native.dll")}
_LIBRARY_FILE_DEFAULT = ("linux", "libdng_decoder_native.so")


def group_setup(group):
    """Returns (child_env_additions, error). One `GROUP-SETUP` line per group."""
    name = group["name"]
    env = {}
    detail = ""
    if group["strict"]:
        # Both strict groups read the sample corpus; absence is a FAIL, not a skip.
        if "HALCYON_NO_SAMPLES" in os.environ:
            return env, "HALCYON_NO_SAMPLES is set: strict groups require the real corpus"
        dngs = sorted(_SAMPLE_DIR.glob("*.dng")) if _SAMPLE_DIR.is_dir() else []
        if not dngs:
            return env, f"sample corpus missing or empty: {_SAMPLE_DIR}"
        detail = f"samples={_SAMPLE_DIR} dng_files={len(dngs)}"
    if name == "ceyx-library":
        os_dir, file_name = _LIBRARY_FILE.get(sys.platform, _LIBRARY_FILE_DEFAULT)
        library_dir = REPO_ROOT.parent / "ceyx" / "plugin" / os_dir / "Libraries"
        if not (library_dir / file_name).is_file():
            return env, f"native library missing: {library_dir / file_name}"
        env["DNG_NATIVE_BUILD_DIR"] = os.fspath(library_dir)
        detail += f" DNG_NATIVE_BUILD_DIR={library_dir}"
    print(f"GROUP-SETUP {name} {detail.strip() or 'none'}")
    return env, None


def write_entry(group, files):
    """Writes the aggregated entry file; returns its repo-relative path."""
    ENTRY_DIR.mkdir(parents=True, exist_ok=True)
    entry = ENTRY_DIR / f"{group['name'].replace('-', '_')}_entry_test.dart"
    imports, bodies = ["import 'package:flutter_test/flutter_test.dart';"], []
    for index, path in enumerate(files):
        relative = os.path.relpath(path, ENTRY_DIR).replace(os.sep, "/")
        repo_relative = path.relative_to(REPO_ROOT).as_posix()
        imports.append(f"import '{relative}' as member{index};")
        bodies.append(f"  group('{repo_relative}', member{index}.main);")
    entry.write_text(
        "// GENERATED by scripts/run_tests.py on every run. Never edit.\n"
        + "\n".join(imports) + "\n\nvoid main() {\n" + "\n".join(bodies) + "\n}\n",
        encoding="utf-8")
    return entry.relative_to(REPO_ROOT)


def run_group(group, files):
    """Runs one group; returns a result dict. Never raises on a failing child."""
    name = group["name"]
    declared = declared_count(files)
    log_path = report.log_path_for(REPO_ROOT, "tests", name)
    # Exact per-test results beside the log: the console reporter throttles
    # progress lines when not on a terminal, so most test names never appear in
    # the .txt; prepush reads this file instead.
    json_path = log_path.with_suffix(".json")
    json_path.parent.mkdir(parents=True, exist_ok=True)

    extra_env, setup_error = group_setup(group)
    if setup_error:
        print(f"GROUP {name}: SETUP-FAILED {setup_error}")
        return {"name": name, "rc": 1, "passed": 0, "failed": 1, "skipped": 0,
                "declared": declared, "executed": 0, "log": ""}

    entry = write_entry(group, files)
    argv = ["flutter", "test", "--file-reporter",
            f"json:{os.fspath(json_path.relative_to(REPO_ROOT))}",
            os.fspath(entry)]

    # A group time is only interpretable next to the machine load that produced
    # it. Both samples and the elapsed time go INTO the artifact, so the
    # artifact is self-attributing.
    load_before = _loadavg()
    started = time.monotonic()
    # run_logged inherits this process's environment, so the group's variables
    # are set for the child's lifetime only.
    saved = {key: os.environ.get(key) for key in extra_env}
    os.environ.update(extra_env)
    try:
        result = run.run_logged(argv, log_path, cwd=REPO_ROOT)
    finally:
        for key, value in saved.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
    elapsed = time.monotonic() - started
    load_after = _loadavg()
    _append_timing(log_path, elapsed, load_before, load_after)

    tally = parse_tally(result.stdout + result.stderr)
    if tally is None:
        # No tally at all means the run never got as far as reporting — a
        # compile error or a missing toolchain. That is a failure regardless of
        # what the exit code says.
        print(f"GROUP {name}: no reporter tally found in output — treating as failure")
        passed = failed = skipped = 0
        rc = result.returncode or 1
    else:
        passed, failed, skipped = tally
        rc = result.returncode
        if group["strict"] and skipped:
            print(f"GROUP {name}: {skipped} skipped test(s) in a strict group — "
                  "skip is not pass")
            rc = rc or 1

    executed = passed + failed + skipped
    print(
        f"GROUP {name}: files={len(files)} declared={declared} executed={executed} "
        f"passed={passed} failed={failed} skipped={skipped} "
        f"elapsed={elapsed:.1f}s load={_fmt_load(load_before)} RC={rc} log={log_path}"
    )
    if tally is not None and executed != declared:
        # A warning, not a verdict: `test()` calls emitted inside loops or
        # helper functions legitimately make executed > declared. It exists so a
        # whole file failing to load can never pass unnoticed.
        print(
            f"COUNT-MISMATCH {name}: declared={declared} executed={executed} "
            "(check the group log before trusting a green result)"
        )
    return {"name": name, "rc": rc, "passed": passed, "failed": failed,
            "skipped": skipped, "declared": declared, "executed": executed,
            "log": os.fspath(log_path), "json": json_path}


def select_groups(expansion, selector):
    if selector is None:
        return expansion
    for index, (group, files) in enumerate(expansion, start=1):
        if selector == group["name"] or selector == str(index):
            return [(group, files)]
    return None


def audit_coverage(expansion):
    """Every `test/**/*_test.dart` must belong to exactly one group.

    Duplicates cannot survive expand_groups (first-match-wins for directories,
    a hard DUPLICATED error for explicit files), so what is left to check is the
    negative space: a test file under a directory no group names would never run
    while a full run still printed a green TOTAL.

    Returns 0 when coverage is exact, 1 otherwise.
    """
    on_disk = {p for p in (REPO_ROOT / "test").rglob("*_test.dart") if _is_test_file(p)}
    grouped = {path for _, files in expansion for path in files}
    orphans = sorted(on_disk - grouped)
    for path in orphans:
        print(f"UNGROUPED: {path.relative_to(REPO_ROOT)} belongs to no group — it would never run")
    print(f"COVERAGE: {len(on_disk)} files on disk, {len(grouped)} grouped, "
          f"{len(orphans)} ungrouped, 0 duplicated")
    return 1 if orphans else 0


def print_table(expansion):
    print(f"{'#':>2}  {'group':<14} {'files':>5} {'declared':>8}")
    total_files = total_declared = 0
    for index, (group, files) in enumerate(expansion, start=1):
        declared = declared_count(files)
        total_files += len(files)
        total_declared += declared
        print(f"{index:>2}  {group['name']:<14} {len(files):>5} {declared:>8}")
    print(f"{'':>2}  {'TOTAL':<14} {total_files:>5} {total_declared:>8}")


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="run_tests.py",
        description="Run the Halcyon test suite, one flutter test run per setup group.")
    parser.add_argument("--group", help="run one group only, by name or 1-based index")
    parser.add_argument("--list", action="store_true", help="print the group table and exit")
    parser.add_argument("--audit-coverage", action="store_true",
                        help="check every test file belongs to exactly one group, then exit")
    args = parser.parse_args(argv)

    run_started = time.monotonic()
    expansion = expand_groups()  # exits 2 on a broken table, in every mode

    if args.list:
        print_table(expansion)
        return 0
    if args.audit_coverage:
        return audit_coverage(expansion)

    # A full run is only meaningful if the groups actually cover the suite; a
    # green TOTAL over an incomplete roster is worse than a red one.
    if not args.group and audit_coverage(expansion) != 0:
        print("ERROR: group coverage is incomplete — fix GROUPS before trusting a full run",
              file=sys.stderr)
        return 2

    violations = sleep_word_violations(REPO_ROOT / "test")
    for path, line_number, line in violations:
        print(f"SLEEP-WORD {path}:{line_number}: {line}")
    if violations:
        print(f"ERROR: {len(violations)} sleep-like word(s) under test/ — "
              "tests wait on state, not on time", file=sys.stderr)
        return 1

    chains = flutter_reach_violations(tool_entry_points(), _package_roots())
    for chain in chains:
        print(f"FLUTTER-REACH {describe_chain(chain)}")
    if chains:
        print(f"ERROR: {len(chains)} scripts/ tool(s) reach dart:ui or Flutter — "
              "plain `dart run` tools must stay Flutter-free", file=sys.stderr)
        return 1

    association_check = run.run_logged(
        ["dart", "run", "scripts/gen_file_associations.dart", "--check"],
        REPO_ROOT / "build" / "ci-logs" / "file-associations.txt", cwd=REPO_ROOT)
    # run_logged already echoes a failing child's output.
    if association_check.returncode != 0:
        print("ERROR: file associations drifted from SupportedPhotoFormats — "
              "run `dart run scripts/gen_file_associations.dart`", file=sys.stderr)
        return 1

    selected = select_groups(expansion, args.group)
    if selected is None:
        names = ", ".join(group["name"] for group, _ in expansion)
        print(f"ERROR: unknown group {args.group!r}; known groups: {names}", file=sys.stderr)
        return 2

    results = [run_group(group, files) for group, files in selected]
    passed = sum(r["passed"] for r in results)
    failed = sum(r["failed"] for r in results)
    skipped = sum(r["skipped"] for r in results)
    rc = 0 if all(r["rc"] == 0 for r in results) else 1

    durations = [d for r in results if "json" in r and Path(r["json"]).is_file()
                 for d in test_durations(r["json"])]
    print(f"SLOWEST {SLOWEST_LISTED} tests:")
    for seconds, name in sorted(durations, reverse=True)[:SLOWEST_LISTED]:
        print(f"  {seconds:6.2f}s  {name}")
    over_limit = [(sec, name) for sec, name in durations if sec > PER_TEST_LIMIT_S]
    for seconds, name in over_limit:
        print(f"OVER-LIMIT test {seconds:.2f}s > {PER_TEST_LIMIT_S}s: {name}")
    wall = time.monotonic() - run_started
    print(f"WALL {wall:.1f}s (budget {SUITE_BUDGET_S:.0f}s)")
    if over_limit or (wall > SUITE_BUDGET_S and not args.group):
        if wall > SUITE_BUDGET_S and not args.group:
            print(f"OVER-BUDGET: {wall:.1f}s > {SUITE_BUDGET_S:.0f}s")
        rc = 1
    print(f"TOTAL: {passed} passed, {failed} failed, {skipped} skipped, RC={rc}")
    return rc


if __name__ == "__main__":
    sys.exit(main())
