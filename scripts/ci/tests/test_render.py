"""Golden argv rendering + Windows path lints (Plan §WP-E / Spec §4.8).

What this proves: ``--print-plan``'s rendered argv is a pure function of the
data in ``scripts/ci/targets.py``, so a flag regression (a dropped
``--fetch-native``, a changed archive name) is caught pre-commit on *any*
host — the Windows argv can be asserted from a macOS laptop with no Windows
runner.

What this does NOT prove, stated per the plan's own caveat: nothing here
establishes Windows *runtime* behaviour (whether the interpreter is on PATH,
whether the DLL actually loads, etc). It eliminates the flag/path-mangling
families statically; the rest still needs a real runner (WP-F step F5/F7).

Each test independently recomputes the expected argv straight from
``targets.py`` data (not by re-reading the golden file back at itself) and
also compares against the frozen ``golden/<target>.txt`` file, so a golden
file that silently drifted from ``targets.py`` is caught too.
"""

from __future__ import annotations

import ast
import io
import os
import re
import sys
import unittest
from contextlib import redirect_stdout
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

GOLDEN_DIR = Path(__file__).resolve().parent / "golden"

# Plan §3/WP-E "print_plan() prints, per phase, `PLAN <phase>: <argv list repr>`";
# a provision line whose targets.py item carries a cwd appends ` cwd='<dir>'`.
PLAN_LINE_RE = re.compile(r"^PLAN (\w[\w-]*): (\[.*\])(?: cwd=('[^']*'))?\s*$")

TARGET_NAMES = ["macos", "macos-x64", "windows", "windows-arm", "linux", "linux-arm", "android-arm64", "android-x86_64", "web"]


def _capture_print_plan(target):
    """Runs phases.print_plan(REPO_ROOT, target), returns (rc, captured_stdout).

    Imported lazily (not at module top-level) so this test module can itself
    be *collected* and *run* — and correctly report a red/NotImplementedError
    state — even before WP-B lands scripts/ci/phases.py (E1's red half of the
    red -> green evidence requirement).
    """
    import ci.phases as phases  # noqa: PLC0415 (intentional lazy import, see above)

    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = phases.print_plan(REPO_ROOT, target)
    return rc, buf.getvalue()


def _parse_plan_lines(output):
    """{phase: argv_list} parsed from ``PLAN <phase>: <repr>`` lines."""
    parsed = {}
    for line in output.splitlines():
        m = PLAN_LINE_RE.match(line)
        if m:
            parsed[m.group(1)] = ast.literal_eval(m.group(2))
    return parsed


def _parse_provision_lines(output):
    """[(argv, cwd_or_None), ...] for every ``PLAN provision:`` line, in order."""
    parsed = []
    for line in output.splitlines():
        m = PLAN_LINE_RE.match(line)
        if m and m.group(1) == "provision":
            cwd = ast.literal_eval(m.group(3)) if m.group(3) else None
            parsed.append((ast.literal_eval(m.group(2)), cwd))
    return parsed


def _expected_build_argv(target):
    """Independently recomputed from targets.py — G-8/G-5: build_flags are the
    only per-platform fact, everything else is the fixed command shape."""
    import ci.targets as targets  # noqa: PLC0415

    spec = targets.spec(target)
    # The positional is build_target, NOT the CI target name: macos-x64 builds
    # build_apps.py's `macos` target with --macos-arch x86_64 (targets.py).
    return ["python3", "scripts/build_apps.py", spec["build_target"], *spec["build_flags"]]


def _normalize_build_argv(argv):
    """G-8 requires ``build()``/``print_plan()`` to render
    ``os.fspath(Path(repo_root, "scripts", "build_apps.py").resolve())`` — an
    *absolute* path whose text is host-native (POSIX on this runner, ``C:\\``
    on a real Windows one). That element is therefore not comparable across
    hosts byte-for-byte; every other element is a pure string straight out of
    ``targets.py`` and IS comparable. Normalize just that one element back to
    its repo-root-relative form so golden files stay host-independent."""
    normalized = []
    for element in argv:
        if element == sys.executable:
            # Element 0 is the RUNNING interpreter's absolute path (phases.py's
            # _build_argv). Host-native text, exactly like build_apps.py's path
            # below, so the golden files keep the portable spelling "python3".
            normalized.append("python3")
        elif element.endswith(str(Path("scripts", "build_apps.py"))) and Path(element).is_absolute():
            normalized.append("scripts/build_apps.py")
        else:
            normalized.append(element)
    return normalized


DRIVE_LETTER_RE = re.compile(r"^[A-Za-z]:[\\/]")


class GoldenArgvTestCase(unittest.TestCase):
    """Base: skip (not fail) if phases.py or print_plan is absent — regression
    guard, not a currently-exercised path: both are implemented today."""

    def _plans_for(self, target):
        try:
            rc, output = _capture_print_plan(target)
        except (ModuleNotFoundError, ImportError) as exc:
            self.skipTest(f"scripts/ci/phases.py not present: {exc}")
        except NotImplementedError as exc:
            self.skipTest(f"phases.print_plan not implemented: {exc}")
        self.assertEqual(rc, 0, f"--print-plan --target {target} must exit 0, got {rc}")
        plans = _parse_plan_lines(output)
        self.assertIn(
            "build",
            plans,
            f"--print-plan output for {target!r} has no 'PLAN build: ...' line:\n{output}",
        )
        return plans


def _make_golden_test(target):
    def test(self):
        plans = self._plans_for(target)
        rendered_build = _normalize_build_argv(plans["build"])

        golden_path = GOLDEN_DIR / f"{target}.txt"
        self.assertTrue(golden_path.is_file(), f"missing golden file {golden_path}")
        golden_argv = ast.literal_eval(golden_path.read_text(encoding="utf-8").strip())

        self.assertEqual(
            rendered_build,
            golden_argv,
            f"rendered build argv for {target!r} diverged from {golden_path}:\n"
            f"  rendered: {rendered_build!r}\n"
            f"  golden:   {golden_argv!r}",
        )
        self.assertEqual(
            rendered_build,
            _expected_build_argv(target),
            f"rendered build argv for {target!r} diverged from targets.py itself "
            f"(golden file and targets.py are both being compared independently)",
        )

    test.__name__ = f"test_golden_{target.replace('-', '_')}"
    return test


def _install_golden_tests():
    for target in TARGET_NAMES:
        setattr(
            GoldenArgvTestCase,
            f"test_golden_{target.replace('-', '_')}",
            _make_golden_test(target),
        )


_install_golden_tests()


class WindowsBuildFlagTestCase(GoldenArgvTestCase):
    def test_windows_has_fetch_native(self):
        plans = self._plans_for("windows")
        self.assertIn(
            "--fetch-native",
            plans["build"],
            "windows build argv must contain --fetch-native (targets.py windows build_flags)",
        )

    def test_macos_has_fetch_native(self):
        plans = self._plans_for("macos")
        self.assertIn(
            "--fetch-native",
            plans["build"],
            "macos migrated to the ceyx release pin (targets.py macos entry, pin key "
            "macos-arm64): its CI leg fetches the prebuilt decoder stack just "
            "like windows/linux, it no longer carries committed dylibs",
        )


class MacosX64ArgvTestCase(GoldenArgvTestCase):
    """The macOS x64 leg's whole reason to exist is one flag PAIR. A dropped or
    reordered `--macos-arch x86_64` renders an argv that builds arm64 while every
    downstream name still says x64, and the golden file alone would not say
    which half drifted — so assert the pair's adjacency and the value directly."""

    def test_macos_x64_renders_the_arch_flag_pair(self):
        argv = self._plans_for("macos-x64")["build"]
        self.assertIn("--macos-arch", argv, f"macos-x64 build argv lost --macos-arch: {argv!r}")
        self.assertEqual(
            argv[argv.index("--macos-arch") + 1],
            "x86_64",
            f"--macos-arch must be immediately followed by x86_64: {argv!r}",
        )
        self.assertIn("--fetch-native", argv,
                      "macos-x64 consumes the ceyx pin's macos-x86_64 entry, which "
                      "only --fetch-native selects")

    def test_macos_x64_builds_the_macos_positional(self):
        """build_apps.py has no `macos-x64` target — passing the CI target name
        as the positional would fail with an unknown-target error on the runner,
        which is the exact mismatch this file exists to catch pre-commit."""
        argv = self._plans_for("macos-x64")["build"]
        import ci.targets as targets  # noqa: PLC0415

        self.assertEqual(argv[2], "macos", f"positional must be 'macos': {argv!r}")
        self.assertEqual(targets.spec("macos-x64")["build_target"], "macos")

    def test_macos_legs_do_not_collide_on_archive_name(self):
        import ci.targets as targets  # noqa: PLC0415

        names = {t: targets.spec(t)["archive_name"] for t in ("macos", "macos-x64")}
        self.assertEqual(len(set(names.values())), 2,
                         f"the two macOS legs must not publish the same archive name: {names!r}")

    def test_macos_legs_consume_different_pin_entries(self):
        import ci.targets as targets  # noqa: PLC0415

        self.assertEqual(targets.spec("macos")["pin_platform"], "macos-arm64")
        self.assertEqual(targets.spec("macos-x64")["pin_platform"], "macos-x86_64")


class ArmLegsTestCase(unittest.TestCase):
    """linux-arm / windows-arm share build_target with their x64 siblings, so
    nothing but runs_on / pin_platform / archive_name keeps them apart."""

    def test_arm_legs_do_not_collide_with_x64_siblings(self):
        import ci.targets as targets  # noqa: PLC0415

        for x64, arm in (("linux", "linux-arm"), ("windows", "windows-arm")):
            a, b = targets.spec(x64), targets.spec(arm)
            self.assertEqual(a["build_target"], b["build_target"])
            for key in ("archive_name", "pin_platform", "runs_on"):
                self.assertNotEqual(a[key], b[key], f"{arm} must differ from {x64} on {key}")
            self.assertIn("arm64", b["archive_name"])
            self.assertIn("arm64", b["pin_platform"])
            self.assertIn("arm", b["runs_on"])


class DesktopArchSelectorTestCase(unittest.TestCase):
    """build_apps.fetch_target_for: --desktop-arch must match the host and the
    default (x64 legs, no flag) must keep returning the bare target name."""

    def _mod(self):
        import importlib.util  # noqa: PLC0415

        spec = importlib.util.spec_from_file_location(
            "build_apps_under_test", REPO_ROOT / "scripts" / "build_apps.py")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def test_default_and_mismatch(self):
        import argparse  # noqa: PLC0415

        m = self._mod()
        m.host_arch = lambda: "x86_64"
        self.assertEqual(m.fetch_target_for("linux", argparse.Namespace()), "linux")
        self.assertEqual(m.fetch_target_for("windows", argparse.Namespace(desktop_arch="x86_64")), "windows")
        with self.assertRaises(SystemExit):
            m.fetch_target_for("linux", argparse.Namespace(desktop_arch="arm64"))
        m.host_arch = lambda: "arm64"
        with self.assertRaises(SystemExit):  # x64 default on an arm host: loud, not silent
            m.fetch_target_for("linux", argparse.Namespace())
        self.assertEqual(m.fetch_target_for("linux", argparse.Namespace(desktop_arch="arm64")), "linux-arm64")
        self.assertEqual(m.fetch_target_for("windows", argparse.Namespace(desktop_arch="arm64")), "windows-arm64")
        del m.CEYX_FETCH_SPECS["linux-arm64"]
        with self.assertRaises(SystemExit):  # arm64 selected but no spec: loud, not silent
            m.fetch_target_for("linux", argparse.Namespace(desktop_arch="arm64"))


class NativeDartTestCase(unittest.TestCase):
    """scripts/ci/native_dart.py: pass when `dart --version` has the expected
    ABI, fail loudly (rc 1) when it does not."""

    def _run(self, expect):
        import os, tempfile, io, contextlib  # noqa: E401,PLC0415
        import ci.native_dart as nd  # noqa: PLC0415

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "bin").mkdir()
            dart = root / "bin" / "dart"
            dart.write_text('#!/bin/sh\necho \'Dart SDK on "windows_x64"\'\n')
            dart.chmod(0o755)
            stamp = root / "stamp"
            stamp.write_text("x")
            os.environ["FLUTTER_ROOT"] = td
            try:
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    rc = nd.main(["--stamp", "stamp", "--dart", "bin/dart", "--expect", expect,
                                  "--", sys.executable, "-c", "pass"])
            finally:
                del os.environ["FLUTTER_ROOT"]
            self.assertFalse(stamp.exists(), "stamp must be deleted before the refresh")
            return rc

    @unittest.skipUnless(os.name == "posix", "fake dart is a sh script")
    def test_match_and_mismatch(self):
        self.assertEqual(self._run("windows_x64"), 0)
        self.assertEqual(self._run("windows_arm64"), 1)


class ProvisionPlanCwdTestCase(unittest.TestCase):
    """targets.py carries each provision command's cwd as data; --print-plan
    must show it, so the macOS `pod install` working directory is asserted
    from any host instead of living in a phases.py branch on the command."""

    def _provision(self, target):
        rc, output = _capture_print_plan(target)
        self.assertEqual(rc, 0)
        parsed = _parse_provision_lines(output)
        raw = [line for line in output.splitlines() if line.startswith("PLAN provision:")]
        self.assertEqual(len(parsed), len(raw), f"unparsed provision line(s) in:\n{output}")
        return parsed

    def test_pod_install_plan_line_carries_the_macos_cwd(self):
        for target in ("macos", "macos-x64"):
            with self.subTest(target=target):
                self.assertEqual(
                    self._provision(target),
                    [
                        (["flutter", "pub", "get"], None),
                        (["flutter", "precache", "--macos"], None),
                        (["pod", "install"], "macos"),
                    ],
                )

    def test_other_provision_lines_run_from_the_repo_root(self):
        import ci.targets as targets  # noqa: PLC0415

        for target in ("windows", "linux", "android-arm64", "android-x86_64", "web"):
            with self.subTest(target=target):
                parsed = self._provision(target)
                self.assertEqual(len(parsed), len(targets.spec(target)["provision"]))
                self.assertEqual([cwd for _, cwd in parsed], [None] * len(parsed))

    def test_provision_runs_each_command_in_its_declared_cwd(self):
        import subprocess  # noqa: PLC0415
        import tempfile  # noqa: PLC0415
        from unittest import mock  # noqa: PLC0415

        import ci.phases as phases  # noqa: PLC0415

        calls = []

        def fake_run(argv, cwd=None, **_kwargs):
            calls.append((argv, cwd))
            return subprocess.CompletedProcess(argv, 0, stdout="", stderr="")

        with tempfile.TemporaryDirectory() as td, \
                mock.patch.object(phases.run, "run", side_effect=fake_run):
            root = Path(td)
            self.assertEqual(phases.provision(root, "macos"), 0)
        self.assertEqual(
            calls,
            [
                (["flutter", "pub", "get"], root),
                (["flutter", "precache", "--macos"], root),
                (["pod", "install"], root / "macos"),
            ],
        )


class ChildInterpreterTestCase(unittest.TestCase):
    """`ci.py check_python_interpreter()` refuses an MSYS-style interpreter for the PARENT process.
    Rendering the literal ``"python3"`` let ``run.py _resolve_argv()``'s ``shutil.which``
    pick a DIFFERENT interpreter for the child, so the refusal was bypassed for
    every build. The child must be the interpreter that was already vetted."""

    def test_build_argv_uses_the_running_interpreter(self):
        for target in TARGET_NAMES:
            with self.subTest(target=target):
                rc, output = _capture_print_plan(target)
                self.assertEqual(rc, 0, f"--print-plan --target {target} must exit 0")
                argv = _parse_plan_lines(output)["build"]
                self.assertEqual(
                    argv[0],
                    sys.executable,
                    f"{target}: the child interpreter must be sys.executable, "
                    f"not a PATH re-resolution of 'python3'",
                )


class WindowsPathLintTestCase(unittest.TestCase):
    """Zero-cost static lints over the WINDOWS target's stored data in
    ``targets.py`` (Spec §4.8) — these catch the drive-letter-eaten family
    (``D:/a/... -> \\d\\a\\...``) without needing a Windows host at all.

    Scope note: ``phases._build_argv`` renders one absolute path via
    ``os.fspath(Path(repo_root, ...).resolve())`` (G-8) — that element is
    necessarily host-native text (POSIX here, ``C:\\...`` on a real Windows
    runner) and is NOT the corruption class these lints exist to catch, so it
    is deliberately out of scope here (see ``_normalize_build_argv`` in the
    golden-argv tests above). What IS in scope, and what a real regression
    would look like: a hardcoded path-shaped **string literal** landing in
    ``targets.py``'s ``windows`` entry (``build_flags``, ``provision``,
    ``artifact_path``, ``archive_name``) — those strings are rendered
    verbatim into Windows argv/paths regardless of host, so a stray leading
    ``/`` or a mangled ``\\d\\a\\...`` shape there is a real, host-independent
    bug this test will catch on any platform this suite runs on."""

    def _windows_string_fields(self):
        import ci.targets as targets  # noqa: PLC0415

        spec = targets.spec("windows")
        fields = list(spec["build_flags"])
        for item in spec["provision"]:
            fields.extend(item["argv"])
            if item["cwd"]:
                fields.append(item["cwd"])
        fields.append(spec["artifact_path"])
        fields.append(spec["archive_name"])
        return fields

    def test_no_element_begins_with_unix_absolute_slash(self):
        offenders = [f for f in self._windows_string_fields() if f.startswith("/")]
        self.assertEqual(
            offenders,
            [],
            f"windows target data in targets.py must never contain a bare "
            f"unix-style absolute path (the corrupted form of a drive-letter "
            f"path): {offenders!r}",
        )

    def test_no_mangled_rooted_path_without_drive_letter(self):
        """Catches the ``D:/a/... -> \\d\\a\\...`` shape directly: a single
        leading backslash with no drive letter ahead of it."""
        offenders = []
        for field in self._windows_string_fields():
            if field.startswith("\\") and not field.startswith("\\\\"):
                if not DRIVE_LETTER_RE.match(field):
                    offenders.append(field)
        self.assertEqual(
            offenders,
            [],
            f"windows target data contains a rooted path with no drive letter "
            f"— this is exactly the drive-letter-eaten corruption shape: {offenders!r}",
        )


if __name__ == "__main__":
    unittest.main()
