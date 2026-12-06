"""R-7 capability assertions: does the artefact we are about to ship actually
have the capability, or do we merely have a platform proxy that agrees with it?

Frozen interface: Plan_ci_rewrite.md §2 / §WP-C, Spec_ci_rewrite.md §4.5.

Design rules this module exists to enforce (ceyx burned four rounds learning
them, 2026-08-30):

  * Every assertion states what it MEASURES, on which platforms that instrument
    is VALID, WHY it is valid there, the RED STATE that makes it fail, and the
    EXPECTED green result. ``validate_suite()`` refuses a record missing any of
    the five, and ``run_suite()`` calls it first, so an under-specified
    assertion can never run.
  * The instrument must test the capability, not a proxy for it. The
    entry-point assertion ``H-CEYX-SYMBOLS`` is a functional FFI probe
    (``DynamicLibrary.open`` + ``lookup``) because that is the question the
    loader answers at runtime on every platform. The ``nm``/``dumpbin``
    symbol-table instrument is kept only as the secondary record
    ``H-CEYX-SYMBOLS-NM``, and is NOT ``valid_on`` windows: PE exports nothing
    by default, so on Windows the symbol table measures a build-system setting
    rather than reachability (OQ-1 ruling c, PL-9).
  * A silently skipped gate produces a green report indistinguishable from a
    full run (2026-08-25). So: a skip for an artefact on its OWN platform is a
    FAILURE, every legitimate skip prints exactly one ``SKIP:`` line, and the
    summary states the skipped count.
  * G-3: no ``| grep`` in any argv. Tool output is captured to ``str`` and
    matched in Python.
  * G-6: ``ceyx_release_pin.json`` and ``dng_ffi_artifacts.json`` are read as
    DATA and never written. The Windows DLL list is never hardcoded here.

Artefact source. The assertions run against the packaged archive when one
exists — that is the difference between "we built the right bytes" and "we
shipped the right bytes". When no archive exists yet (``ci.yml``'s build job
runs ``assert-capabilities`` before any packaging), the built artefact tree is
used instead and the source is named in every line of output, so a reader can
always tell which of the two was measured.
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

from . import binfmt, report, sources, targets
from .run import run

SYMBOL = "ceyx_decode_into_buffer_oriented"

# 2026-09-08 (ceyx v0.1.19 re-pin): SYMBOL used to be
# "dng_decode_and_process_sized"; upstream DELETED that entry point in ceyx
# 53d61d1 (decode-pool retirement). It now names
# ceyx_decode_into_buffer_oriented — upstream's own replacement positive control
# (ceyx 364b962): always compiled, always CEYX_FFI_EXPORT'd, hence valid on PE
# too. It is CEYX_SYMBOLS[0] and ffi_probe.dart's default symbol.
#
# The full entry-point set the Dart side looks up in the shipped decoder; this
# tuple is what H-CEYX-SYMBOLS and H-CEYX-SYMBOLS-NM check. Verified present in
# the v0.1.19 shipped dylib on 2026-09-08 (`nm -gU` dumped to a file, then
# matched — see docs/logs/2026-09-08/nm-v0.1.19-macos-arm64.txt: all three
# listed, and neither dng_decode_and_process nor …_sized survives).
# NOTE the leading-underscore convention: Mach-O prefixes C symbols with "_", so
# nm prints "_ceyx_probe_output_size". check_symbol() does a substring match, so
# the undecorated spelling below matches on both Mach-O and ELF.
CEYX_SYMBOLS = (
    SYMBOL,
    "ceyx_probe_output_size",
    "ceyx_decode_into_buffer",
)

# Host detection is a dict lookup, not a branch (G-5). It is used ONLY for skip
# semantics — "is this artefact running on its own platform?" — never to choose
# what to build or where to look.
_HOST_BY_SYS_PLATFORM = {"darwin": "macos", "linux": "linux", "win32": "windows"}

# The runner executable's basename is a per-platform FACT and therefore lives in
# targets.py (G-5), never here: only macOS is named after the product; Windows
# and Linux are lowercase. A hardcoded
# ("Halcyon", "Halcyon.exe") tuple used to live here and made H-ARCH unfalsifiable
# on two of the three platforms it claims to be valid_on.

# How many observed executable-bit members a failure message may list.
_MAX_OBSERVED_LISTED = 10

_NO_DECODER = "scripts/ci/targets.py declares no decoder_artifact for this target"


@dataclass(frozen=True)
class Assertion:
    id: str
    measures: str
    valid_on: tuple
    why_valid: str
    red_state: str
    expected: str


SUITE = {
    "H-ARCH": Assertion(
        id="H-ARCH",
        measures=(
            "the machine architecture of the app executable inside the shipped "
            "artefact equals the architecture declared for that target"
        ),
        valid_on=("macos", "linux", "windows", "android"),
        why_valid=(
            "The architecture is read structurally from the file's own header "
            "(Mach-O cputype / ELF e_machine / PE IMAGE_FILE_HEADER.Machine) in "
            "pure Python, so no external tool, no host toolchain and no shell "
            "pipeline can invert the answer (G-3). The three headers are "
            "format-defined constants, which is why one instrument is valid on "
            "all three platforms."
        ),
        red_state=(
            "point the assertion at a binary of a different architecture (e.g. "
            "an x86_64 executable for the macos target): it fails naming both "
            "the expected and the observed arch"
        ),
        expected="observed arch == the target's expected_arch in scripts/ci/targets.py",
    ),
    "H-DECODER-PRESENT": Assertion(
        id="H-DECODER-PRESENT",
        measures=(
            "the ceyx decoder library is present INSIDE the shipped artefact, "
            "at a path the app can DynamicLibrary.open"
        ),
        valid_on=("macos", "linux", "windows", "android"),
        why_valid=(
            "The inventory is read from the archive itself (zipfile/tarfile), "
            "not from the build tree, so it catches the packaging step dropping "
            "a library that the build produced correctly. Library presence is "
            "a necessary condition for DynamicLibrary.open on every platform."
        ),
        red_state=(
            "remove the decoder library from a staging copy before packaging: "
            "the assertion fails naming the missing basename"
        ),
        expected="a member whose basename == the target's decoder_artifact exists",
    ),
    "H-DECODER-DEPS": Assertion(
        id="H-DECODER-DEPS",
        measures=(
            "every ceyx library the pin declares for this platform is in the "
            "artefact TOGETHER: the decoder plus every companion library listed "
            "in ceyx_release_pin.json assets.<platform>.libraries (the set is "
            "whatever the current pin declares; no count is stated here because "
            "it changes with repins)"
        ),
        valid_on=("windows", "macos", "linux", "android"),
        why_valid=(
            "The expected list is read as data from ceyx_release_pin.json's "
            "assets.<platform>.libraries — never hardcoded (R-1a/R-1c) — so a "
            "repin that adds or removes a companion library moves the gate "
            "automatically, with no change to this assertion. It measures the "
            "exact failure this gate exists for: a Windows install missing a "
            "dynamic import fails at DynamicLibrary.open with an error naming "
            "only the decoder. On macOS the same shape applies to the macOS "
            "atomic group added by the HALCYON-MIGRATION campaign (2026-09, tag "
            "v0.1.8): a partial fetch/package would produce an app that fails "
            "at load time naming only the decoder, never the missing companion."
        ),
        red_state=(
            "delete any one pinned member from a staging copy of the archive: "
            "the assertion fails naming that member (e.g. heif.dll, or "
            "libomp140.x86_64.dll, which the pin's Windows group now carries)"
        ),
        expected=(
            "all pinned library artifact names present in the artefact; on ELF "
            "also every DT_NEEDED of a placed library is bundled or a distro soname"
        ),
    ),
    "H-DECODER-HASH": Assertion(
        id="H-DECODER-HASH",
        measures=(
            "the SHA-256 of each ceyx library AS SHIPPED equals the pinned "
            "digest; OR, only when that mismatches, that the shipped file's "
            "code signature internally verifies AND its Mach-O build "
            "identifier (LC_UUID) matches the pin's recorded identifier"
        ),
        valid_on=("linux", "windows", "macos", "android"),
        why_valid=(
            "hashlib over the artefact member's own bytes. build_apps.py "
            "verifies the digest at FETCH time; hashing the shipped member "
            "instead is what distinguishes 'we downloaded the right bytes' from "
            "'we shipped the right bytes' — the two differ whenever anything "
            "between fetch and package rewrites the file. macOS was previously "
            "excluded because it was intentionally absent from the pin; as of "
            "tag v0.1.8 (HALCYON-MIGRATION campaign, 2026-09) the pin covers "
            "macos-arm64/macos-x86_64 with a full libraries[] list, so this "
            "assertion now applies there too. Note the fetched decoder itself "
            "requires macOS 15 on Apple silicon / macOS 14 on Intel at runtime "
            "(the bundled OpenMP runtime already required macOS 15 in the "
            "previously-committed set, on both architectures) — a fact this "
            "assertion does not measure (it checks bytes, not the minimum-OS "
            "load command) but that is recorded in ceyx_release_pin.json's "
            "comment and should be read alongside a pass here.\n"
            "THREE-STAGE FALLBACK (macOS only; Windows/Linux never reach past "
            "stage 1, since nothing re-signs those files): Xcode's Embed "
            "Frameworks step deterministically re-signs libheif.1.dylib and "
            "libde265.0.dylib, changing their bytes with no change to their "
            "actual code — making stage-1 digest equality structurally "
            "unsatisfiable for exactly those two files, regardless of "
            "re-pinning. Stage 2 runs `codesign --verify` on the shipped file "
            "on a stage-1 mismatch; failure to verify is treated exactly like "
            "today's plain digest-mismatch FAIL, since a corrupted file's "
            "recorded per-page content hashes no longer match its actual "
            "bytes (proven empirically: a one-byte-flipped copy fails "
            "`codesign --verify` with 'invalid signature'). Stage 3 runs only "
            "if stage 2 verifies: it compares the shipped file's Mach-O "
            "LC_UUID against the pin's optional `uuid` field (populated by "
            "build_apps.py's update_ceyx_pin_latest via `dwarfdump --uuid`) — "
            "a match PASSES but is reported as verified 'by build identity, "
            "re-signed by packaging', a DIFFERENT message from a digest "
            "match, because a reader must be told which guarantee actually "
            "held. This fallback is keyed on the stage-1-mismatch PROPERTY, "
            "not a filename list, so it self-adjusts to whatever a future "
            "packaging change re-signs.\n"
            "LIMITATION, stated here rather than left implicit: a valid "
            "code signature proves INTERNAL CONSISTENCY (the file's own "
            "recorded content hashes still match its actual bytes), NOT "
            "PROVENANCE (that these are the bytes the release actually "
            "published) — a deliberately substituted-then-re-signed binary "
            "carrying a forged or preserved identifier would pass stage 3 "
            "cleanly. This is an accepted gap, not a defect, because "
            "provenance is already gated completely and separately at the "
            "FETCH boundary: the sha256-against-the-release's-own-lock "
            "cross-check in fetch_ceyx_library / ceyx_lock_crosscheck "
            "(scripts/build_apps.py). Nothing in this fallback weakens or "
            "bypasses that gate — the UUID identifies WHICH build was "
            "embedded, it never substitutes for verifying WHERE the bytes "
            "originally came from. Empirically, a one-byte-flipped copy's "
            "LC_UUID is UNCHANGED from the clean original, which is exactly "
            "why stage 3 can never run alone — stage 2's signature-verify is "
            "what still catches corruption once digest equality is gone."
        ),
        red_state=(
            "flip one byte of a library in a staging copy: stage 1 (digest) "
            "fails as before; for the two libraries where stage 2/3 would "
            "otherwise apply, the corruption ALSO breaks the code signature "
            "(`codesign --verify` reports 'invalid signature'), so the "
            "assertion still fails overall, naming the corrupted file and "
            "the digest mismatch — a corrupted library never reaches a PASS "
            "via the identity fallback, because the identifier alone (which "
            "a byte flip does not change) is never sufficient on its own"
        ),
        expected=(
            "for every pinned library: sha256(member) == pin digest, OR "
            "(only on mismatch) codesign --verify passes AND the shipped "
            "file's LC_UUID == the pin's uuid field"
        ),
    ),
    "H-DECODER-ARCH": Assertion(
        id="H-DECODER-ARCH",
        measures=(
            "the machine architecture of the ceyx DECODER LIBRARY inside the "
            "shipped artefact equals the architecture declared for that target"
        ),
        valid_on=("macos", "linux", "windows", "android"),
        why_valid=(
            "Same structural header read as H-ARCH (Mach-O cputype / ELF "
            "e_machine / PE Machine), in pure Python, so it is host-independent "
            "and no toolchain can invert it. It is a SEPARATE assertion from "
            "H-ARCH because they measure different files that can disagree: "
            "H-ARCH reads the Flutter runner, which the local build produces, "
            "while this reads the prebuilt decoder, which is FETCHED from the "
            "ceyx release pin. The macOS x64 leg is exactly the case where they "
            "can diverge — an app correctly built x86_64 next to an arm64 "
            "decoder dylib fetched from the wrong pin entry is a shipping "
            "artefact that cannot load its own decoder at runtime, and every "
            "other assertion in the suite (presence, pinned digests, nm "
            "symbols) passes on it, because nm parses a foreign-architecture "
            "Mach-O file perfectly happily. Nothing else in the suite would "
            "catch it."
        ),
        red_state=(
            "put the arm64 decoder dylib in an x86_64 target's artefact (i.e. "
            "fetch the macos-arm64 pin entry for the macos-x64 leg): the "
            "assertion fails naming both the expected and the observed arch"
        ),
        expected="observed decoder arch == the target's expected_arch in scripts/ci/targets.py",
    ),
    "H-CEYX-SYMBOLS-NM": Assertion(
        id="H-CEYX-SYMBOLS-NM",
        measures=(
            "EVERY entry point the Dart side looks up — "
            + ", ".join(CEYX_SYMBOLS)
            + " — appears in the shipped decoder's symbol table"
        ),
        valid_on=("macos", "linux"),
        why_valid=(
            "Mach-O/ELF default symbol visibility is permissive: a symbol "
            "listed by nm really is dlsym-resolvable, so the table agrees with "
            "the runtime. It exists because a guarded FFI lookup nulls out the "
            "ENTIRE binding when ANY one symbol is missing, so a decoder "
            "carrying only the historical symbol ships a silently absent "
            "feature — the 2026-09-06 incident. WINDOWS IS DELIBERATELY "
            "EXCLUDED from valid_on: PE exports nothing unless the build "
            "declares it, so dumpbin /exports measures a build-system setting, "
            "not runtime reachability — ceyx spent two rounds forcing a "
            "healthy artefact to satisfy that instrument (2026-08-30). Windows "
            "may only be re-included after its red state is demonstrated on a "
            "real Windows runner (PL-9). The tool's output is captured to a str "
            "and matched in Python, never piped to grep (G-3: `nm | grep -q` "
            "returns 141 under pipefail when the symbol IS found)."
        ),
        red_state=(
            "run against a decoder built without ceyx_decode_into_buffer_oriented "
            "(or "
            "strip it): the captured nm output lacks that name and the "
            "assertion fails naming exactly which symbols were missing"
        ),
        expected="all of " + ", ".join(CEYX_SYMBOLS) + " occur in the captured nm output",
    ),
    "H-CEYX-SYMBOLS": Assertion(
        id="H-CEYX-SYMBOLS",
        measures=(
            "EVERY entry point the Dart side looks up — "
            + ", ".join(CEYX_SYMBOLS)
            + " — is REACHABLE at runtime in the shipped decoder"
        ),
        valid_on=("macos", "linux", "windows"),
        why_valid=(
            "scripts/ci/probe/ffi_probe.dart performs DynamicLibrary.open + "
            "lookup, which asks the platform loader the same question the app "
            "asks, so it is capability, not proxy, and it is format-agnostic — "
            "which is exactly why it, and not nm/dumpbin, is valid on Windows "
            "(OQ-1 ruling c — the 2026-08/09 ci-rewrite campaign's OQ-1, also "
            "cited in ffi_probe.dart's header; NOT this campaign's OQ-C1). It "
            "can only run where the library is loadable, so it applies on the "
            "artefact's own platform; on a foreign host it reports a SKIP with "
            "that reason rather than a false pass. It exists because a guarded "
            "FFI lookup nulls out the ENTIRE binding when ANY one symbol is "
            "missing, so a decoder carrying only the historical symbol ships a "
            "silently absent feature — the 2026-09-06 incident. Checking the "
            "whole SET functionally, not just the symbol table, is what closes "
            "that gap on Windows too, where the symbol table is not a valid "
            "instrument."
        ),
        red_state=(
            "append a bogus symbol to the probe invocation against the real "
            "shipped decoder: exit 1 with PROBE-FAIL naming that symbol "
            "(demonstrated: docs/logs/2026-09-12/red-ceyx-symbols.txt, green "
            "control docs/logs/2026-09-12/green-ceyx-symbols.txt; the same "
            "probe's earlier single-symbol red states: "
            "docs/logs/2026-08-31/red-state-H-SIZED-SYMBOL.txt and "
            "docs/logs/2026-09-08/red-probe-bogus-symbol.txt, green control "
            "docs/logs/2026-09-08/green-probe-oriented.txt)"
        ),
        expected="probe exits 0 printing one PROBE-OK line per symbol in "
        + ", ".join(CEYX_SYMBOLS),
    ),
    "H-ENGINE-DELAYLOAD": Assertion(
        id="H-ENGINE-DELAYLOAD",
        measures=(
            "the shipped halcyon.exe imports flutter_windows.dll, and every "
            "bundled DLL that itself imports flutter_windows.dll (the plugin "
            "DLLs), through its DELAY-import table only, never its static one"
        ),
        valid_on=("windows",),
        why_valid=(
            "The engine statically links its own CRT, which captures stdout/"
            "stderr once when flutter_windows.dll initializes. A double-clicked "
            "launch has no std handles, so the runner must point them at NUL "
            "(EnsureStdOutputHandles, windows/runner/utils.cpp) BEFORE that "
            "initialization; otherwise every dart:io stdout/stderr write fails "
            "with errno 6 and kills ceyx's decode workers (v1.0.13-v1.0.15). A "
            "static import of the engine, or of any DLL that imports it, loads "
            "it before wWinMain. The import and delay-import directories (data "
            "directories 1 and 13) are read structurally from the PE file in "
            "pure Python, and the plugin set is discovered from the bundle's "
            "own DLLs, not from FLUTTER_PLUGIN_LIST, so a plugin linked by any "
            "route is covered"
        ),
        red_state=(
            "run against the v1.0.15 zip (built before the delay-load): exit 1 "
            "naming flutter_windows.dll, desktop_drop_plugin.dll and "
            "file_selector_windows_plugin.dll as static imports (demonstrated: "
            "a scratch capture, not retained)"
        ),
        expected=(
            "flutter_windows.dll is in the delay imports and neither it nor "
            "any bundled DLL importing it is in the static imports"
        ),
    ),
    "H-APK-SIGNER": Assertion(
        id="H-APK-SIGNER",
        measures=(
            "the SHA-256 of every signer certificate in the shipped APK's "
            "signing block equals the target's signer_sha256 in targets.py"
        ),
        valid_on=("android",),
        why_valid=(
            "Android accepts an APK as an in-place update only when its signer "
            "certificate matches the installed app's; that certificate is the "
            "one in the APK Signing Block (v3, else v2), which this reads in "
            "pure Python from the APK bytes, so no host tool can change the "
            "answer. A build signed with a runner's own debug key (the pre-"
            "2026-12-06 state) carries a different certificate and fails here"
        ),
        red_state=(
            "sign the release build with the debug key (signingConfig = "
            "signingConfigs.getByName(\"debug\")): the assertion fails naming "
            "the expected and the observed certificate SHA-256"
        ),
        expected="every signer certificate SHA-256 == the target's signer_sha256",
    ),
}

_MANDATORY_FIELDS = ("measures", "valid_on", "why_valid", "red_state", "expected")


def validate_suite():
    """Raise ValueError naming any assertion missing a mandatory field."""
    for key, record in SUITE.items():
        if record.id != key:
            raise ValueError(f"assertion {key!r}: id field is {record.id!r}")
        for field_name in _MANDATORY_FIELDS:
            value = getattr(record, field_name, None)
            if value is None or (hasattr(value, "__len__") and len(value) == 0):
                raise ValueError(
                    f"assertion {key!r} is missing mandatory field {field_name!r}; "
                    "an assertion that does not state what it measures, where it "
                    "is valid, why, its red state and its expected result may "
                    "not run (Spec §4.5)"
                )


# --------------------------------------------------------------------------
# Data loading (read-only; G-6)
# --------------------------------------------------------------------------


def _load_json(path):
    with open(path, "r", encoding="utf-8") as handle:
        return json.load(handle)


def platform_of(repo_root, target):
    """The artefact platform name (macos/windows/linux/android) for a CI target.

    Read from ``targets.spec(target)["assert_platform"]`` — data, not a branch,
    and in the one file G-5 designates for per-platform facts.

    Why this is NOT derived from dng_ffi_artifacts.json's key any more: two CI
    legs can ship the SAME platform for different architectures (macos /
    macos-x64), and each carries its own expected_arch and decoder_artifact
    in targets.py. Deriving the platform name from the manifest KEY would
    have given the x64 leg a platform of its own ("macos-x86_64"), which is in
    no assertion's ``valid_on`` and, worse, would never equal ``host_platform()``
    — so run_suite()'s "a skip on the artefact's OWN platform is a FAILURE" rule
    (Spec §4.5) would have silently stopped applying to that entire leg, which
    is precisely the 2026-08-25 silently-skipped-gate failure. Architecture is
    asserted as architecture (H-ARCH / H-DECODER-ARCH), never smuggled in as a
    platform name. The ``repo_root`` parameter is retained for call-site
    compatibility and is unused.
    """
    del repo_root  # kept for signature stability; the answer is target data now
    return targets.spec(target)["assert_platform"]


def pinned_libraries(repo_root, pin_platform):
    """The pin's library records for a platform, as data. [] when unpinned."""
    if not pin_platform:
        return []
    pin = _load_json(Path(repo_root) / "scripts" / "ceyx_release_pin.json")
    return pin["assets"][pin_platform]["libraries"]


# --------------------------------------------------------------------------
# Assertion implementations. Each returns (status, message) with status in
# {"pass", "fail", "skip"}.
# --------------------------------------------------------------------------


def _assert_arch(ctx):
    if ctx["decoder_artifact"] is None:
        return "skip", _NO_DECODER
    expected = ctx["expected_arch"]
    # Per-platform fact, looked up as data (G-5). Exact, case-sensitive basename
    # match: the artefact is inspected with Python on every host, so the match
    # must not inherit the host filesystem's case-folding behaviour.
    executable = ctx["spec"]["app_executable"]
    if not executable:
        return "skip", "this target declares no app_executable"
    hits = ctx["source"].find([executable])
    if not hits:
        observed = ctx["source"].executable_members()
        shown = observed[:_MAX_OBSERVED_LISTED]
        suffix = (
            f" (+{len(observed) - len(shown)} more)" if len(observed) > len(shown) else ""
        )
        return "fail", (
            f"no app executable named {executable!r} found in "
            f"{ctx['source'].describe()}; expected {executable!r}, found "
            f"executable-bit members {shown!r}{suffix}"
        )
    observed = []
    for name in hits:
        try:
            arch = binfmt.machine_arch(ctx["source"].read(name))
        except ValueError as exc:
            return "fail", f"{name}: {exc}"
        observed.append((name, arch))
        if arch != expected:
            return "fail", f"{name}: expected arch {expected}, observed {arch}"
    detail = ", ".join(f"{n}={a}" for n, a in observed)
    return "pass", f"expected {expected}; {detail}"


def _assert_decoder_present(ctx):
    if ctx["decoder_artifact"] is None:
        return "skip", _NO_DECODER
    basename = ctx["decoder_artifact"]
    hits = ctx["source"].find([basename])
    if not hits:
        return "fail", (
            f"{basename} is absent from {ctx['source'].describe()} — the app "
            "would fail at DynamicLibrary.open"
        )
    return "pass", f"{basename} at {hits[0]}"


# sonames an ELF decoder stack may leave to the distro (glibc, the C++/OpenMP
# runtimes, zlib, libjpeg-turbo): readelf -d of the v0.1.30 linux archives
# (docs/logs/2026-10-02/hal-r2q-linux-deps.md) lists exactly these besides the
# bundled libheif.so.1 / libde265.so.0. Anything else must ship in the artefact.
# Android: the NDK stable system libraries the arm64-v8a decoder stack NEEDs
# (libvulkan/liblog/libandroid plus bionic libc/libm/libdl and libz, read with
# binfmt.elf_needed from the ceyx android archive's three .so files).
# Keyed by assert_platform; an artefact platform absent here allows nothing.
_ELF_DISTRO_NEEDED = {
    "linux": (
        "libc.so", "libm.so", "libdl.so", "libpthread.so", "librt.so", "ld-linux",
        "libstdc++.so", "libgcc_s.so", "libgomp.so", "libz.so", "libjpeg.so",
    ),
    "android": (
        "libc.so", "libm.so", "libdl.so", "libz.so", "liblog.so", "libandroid.so",
        "libvulkan.so",
    ),
}


def _assert_decoder_deps(ctx):
    libraries = ctx["pin_libraries"]
    if not libraries:
        return "skip", "this target has no pin_platform, so the pin declares no libraries"
    missing = []
    found = []
    for library in libraries:
        name = library["artifact"]
        hits = ctx["source"].find([name])
        (found if hits else missing).append(name)
    if missing:
        return "fail", (
            "pinned libraries missing from the artefact: "
            + ", ".join(sorted(missing))
            + f" (present: {', '.join(sorted(found)) or 'none'})"
        )
    # ELF only (Mach-O/PE members never carry the ELF magic, so the windows and
    # macOS behaviour is unchanged): every DT_NEEDED of a placed library must be
    # a distro-provided soname or ship in the artefact. A dependency the pin
    # does not list (a new ceyx companion) is then caught instead of surfacing
    # as a dlopen failure naming only the decoder.
    source = ctx["source"]
    bundled = {m.rsplit("/", 1)[-1] for m in source.members()}
    system = _ELF_DISTRO_NEEDED.get(ctx["artefact_platform"], ())
    unresolved = []
    for library in libraries:
        for hit in source.find([library["artifact"]]):
            data = source.read(hit)
            if data[:4] != b"\x7fELF":
                continue
            try:
                needed = binfmt.elf_needed(data)
            except ValueError as exc:
                return "fail", f"{hit}: ELF dynamic section unreadable: {exc}"
            for soname in needed:
                if soname not in bundled and not soname.startswith(system):
                    unresolved.append(f"{library['artifact']} needs {soname}")
    if unresolved:
        return "fail", "NEEDED libraries neither bundled nor distro-provided: " + "; ".join(sorted(set(unresolved)))
    return "pass", f"all pinned libraries present: {', '.join(found)}"


def _macho_uuid_of_file(path):
    """The Mach-O LC_UUID of an on-disk file, or None if unreadable/absent.

    Shares binfmt.parse_dwarfdump_uuid with build_apps.py's macho_uuid_of, and
    both treat a nonzero dwarfdump exit as "no UUID", so the pin writer and this
    reader cannot drift into two derivations of the same identifier."""
    if shutil.which("dwarfdump") is None:
        return None
    result = run(["dwarfdump", "--uuid", os.fspath(path)])
    if result.returncode != 0:
        return None
    return binfmt.parse_dwarfdump_uuid(result.stdout)


def _assert_decoder_hash(ctx):
    """Stage 1: sha256(shipped) == pin digest -> PASS, unchanged from before.

    Stage 2 (only on stage-1 mismatch): `codesign --verify` the shipped file.
    Fails to verify -> FAIL, same failure mode as a plain digest mismatch.
    This is what still catches corruption once digest equality is no longer
    available as the sole instrument (see stage 3's limitation below).

    Stage 3 (only if stage 2 verifies): compare the shipped file's Mach-O
    LC_UUID against the pin's optional `uuid` field. Match -> PASS, but
    reported as verified "by build identity, re-signed by packaging" -- a
    DIFFERENT message than a digest match, because a reader must be able to
    tell which guarantee actually applies to a given library.

    Why stage 3 exists at all: macOS's Xcode "Embed Frameworks" step
    deterministically re-signs libheif.1.dylib and libde265.0.dylib,
    changing their bytes (and hence sha256) with no change to their actual
    code. Stage 1 is therefore structurally unable to pass for those two
    files regardless of re-pinning; stages 2-3 recover a real (weaker,
    explicitly-labelled) guarantee instead of leaving the check permanently
    failing. This is keyed on the PROPERTY (stage-1 mismatch), not a
    filename list, so it self-adjusts to whatever a future packaging change
    re-signs.

    LIMITATION, stated here because it must not be left for a reader to
    discover on their own: a valid code signature only proves INTERNAL
    CONSISTENCY -- the file's own recorded content hashes still match its
    actual bytes. It does NOT prove PROVENANCE -- that these are the bytes
    the release actually published. A deliberately substituted binary that
    was then re-signed (preserving or forging its identifier) would verify
    cleanly here. That is an accepted gap, not a defect: provenance is
    already gated completely and separately at the FETCH boundary (the
    sha256-against-the-release's-own-lock cross-check in
    fetch_ceyx_library / ceyx_lock_crosscheck, scripts/build_apps.py), and
    nothing in this three-stage design weakens or bypasses that gate.
    """
    libraries = ctx["pin_libraries"]
    if not libraries:
        return "skip", "this target has no pin_platform, so there are no pinned digests"
    failures = []
    checked = []
    root = None
    for library in libraries:
        name = library["artifact"]
        hits = ctx["source"].find([name])
        if not hits:
            failures.append(f"{name}: absent from the artefact")
            continue
        data = ctx["source"].read(hits[0])
        observed = hashlib.sha256(data).hexdigest()
        if observed == library["sha256"]:
            checked.append(f"{name}={observed[:12]}… (digest-verified)")
            continue

        # Stage 1 failed. A real on-disk path is required from here on:
        # codesign and dwarfdump inspect files, not bytes.
        if root is None:
            root = ctx["source"].materialise(ctx["workdir"])
        disk_path = Path(root) / hits[0]

        codesign = shutil.which("codesign")
        if codesign is None:
            failures.append(
                f"{name}: expected sha256 {library['sha256']}, observed "
                f"{observed} (codesign not on PATH, cannot attempt the "
                "build-identity fallback)"
            )
            continue
        verify = run([codesign, "--verify", "--strict", os.fspath(disk_path)])
        if verify.returncode != 0:
            detail = (verify.stderr or verify.stdout or "").strip()
            failures.append(
                f"{name}: expected sha256 {library['sha256']}, observed "
                f"{observed}, and its code signature does not verify "
                f"({detail or f'codesign exited {verify.returncode}'})"
            )
            continue

        # Stage 2 passed: the shipped file is internally consistent, but that
        # alone does not identify it. Stage 3 checks it is the SAME BUILD the
        # pin recorded, via the identifier a re-sign does not change.
        pin_uuid = library.get("uuid")
        if not pin_uuid:
            failures.append(
                f"{name}: expected sha256 {library['sha256']}, observed "
                f"{observed}; signature verifies but the pin has no 'uuid' "
                "field to fall back to (re-pin with build_apps.py to add one)"
            )
            continue
        observed_uuid = _macho_uuid_of_file(disk_path)
        if observed_uuid is None:
            failures.append(
                f"{name}: expected sha256 {library['sha256']}, observed "
                f"{observed}; signature verifies but its LC_UUID could not "
                "be read (dwarfdump missing or file is not Mach-O)"
            )
            continue
        if observed_uuid.lower() != pin_uuid.lower():
            failures.append(
                f"{name}: expected sha256 {library['sha256']}, observed "
                f"{observed}; signature verifies but LC_UUID {observed_uuid} "
                f"does not match the pinned {pin_uuid} -- this is a "
                "different build, not merely a re-sign"
            )
            continue
        checked.append(
            f"{name}={observed_uuid} (verified by build identity, "
            "re-signed by packaging)"
        )
    if failures:
        return "fail", "; ".join(failures)
    return "pass", "pinned digests matched: " + ", ".join(checked)


def _decoder_disk_path(ctx):
    """Absolute on-disk path of the decoder library, extracting if needed.

    dlopen treats a relative path as a search name rather than a file path, so
    the probe is always handed an absolute path.
    """
    if ctx["decoder_artifact"] is None:
        return None, _NO_DECODER
    basename = ctx["decoder_artifact"]
    root = ctx["source"].materialise(ctx["workdir"])
    matches = sorted(Path(root).rglob(basename))
    if not matches:
        return None, f"{basename} not found under {root}"
    return matches[0].resolve(), None


def _run_probe(ctx, symbols):
    """Shared body of H-CEYX-SYMBOLS (callable with any symbol list).

    ``symbols`` is appended to the probe argv; an empty list falls back to
    ffi_probe.dart's own default (SYMBOL).
    """
    if ctx["host"] != ctx["artefact_platform"]:
        return "skip", (
            f"a {ctx['artefact_platform']} library cannot be loaded on a "
            f"{ctx['host']} host; the functional probe runs on the artefact's "
            "own platform (cross-platform runs are covered by that platform's CI job)"
        )
    dart = shutil.which("dart")
    if dart is None:
        return "skip", "dart is not on PATH"
    path, error = _decoder_disk_path(ctx)
    if path is None:
        return "fail", error
    probe = Path(ctx["repo_root"]) / "scripts" / "ci" / "probe" / "ffi_probe.dart"
    dll_dir = os.fspath(path.parent)
    probe_env = dict(os.environ)
    probe_env["PATH"] = dll_dir + os.pathsep + probe_env.get("PATH", "")
    result = run(
        [dart, "run", os.fspath(probe.resolve()), os.fspath(path), *symbols],
        cwd=dll_dir,
        env=probe_env,
    )
    output = (result.stdout + result.stderr).strip().splitlines()
    ok_count = sum(1 for line in output if line.startswith("PROBE-OK:"))
    stderr_lines = result.stderr.strip().splitlines()
    tail = stderr_lines[-1] if stderr_lines else (output[-1] if output else "(no output)")
    if result.returncode != 0:
        return "fail", f"probe exited {result.returncode}: {tail} ({ok_count} PROBE-OK seen)"
    return "pass", tail if tail != "(no output)" else f"{ok_count} PROBE-OK line(s)"


def _assert_ceyx_symbols(ctx):
    return _run_probe(ctx, list(CEYX_SYMBOLS))


def _assert_decoder_arch(ctx):
    """The FETCHED decoder library's own architecture, read from its header.

    Deliberately reads the member's bytes out of the artefact source (rather
    than materialising and shelling out to lipo/file) for the same reason
    H-ARCH does: a struct.unpack of a format-defined constant cannot be
    inverted by a missing tool, a foreign host, or a shell pipeline (G-3).
    """
    if ctx["decoder_artifact"] is None:
        return "skip", _NO_DECODER
    expected = ctx["expected_arch"]
    basename = ctx["decoder_artifact"]
    hits = ctx["source"].find([basename])
    if not hits:
        return "fail", (
            f"{basename} is absent from {ctx['source'].describe()}, so its "
            "architecture cannot be read"
        )
    try:
        arch = binfmt.machine_arch(ctx["source"].read(hits[0]))
    except ValueError as exc:
        return "fail", f"{hits[0]}: {exc}"
    if arch != expected:
        return "fail", (
            f"{hits[0]}: expected decoder arch {expected}, observed {arch} — "
            "the app would fail at DynamicLibrary.open on the target machine"
        )
    return "pass", f"{hits[0]}={arch} (expected {expected})"


def _assert_ceyx_symbols_nm(ctx):
    """All of CEYX_SYMBOLS in the shipped decoder's symbol table."""
    if ctx["decoder_artifact"] is None:
        return "skip", _NO_DECODER
    tool = ctx["symbol_tool"]
    if not tool or shutil.which(tool) is None:
        return "skip", f"symbol-table tool {tool!r} is not on PATH"
    path, error = _decoder_disk_path(ctx)
    if path is None:
        return "fail", error
    check = _check_symbol()
    tool_args = ctx["symbol_tool_args"]
    missing = []
    unreadable = []
    for symbol in CEYX_SYMBOLS:
        status = check(path, tool, tool_args, symbol)
        if status == "skipped":
            unreadable.append(symbol)
        elif status != "present":
            missing.append(symbol)
    if unreadable:
        # The tool resolved but could not read the file — an environment defect,
        # reported as a skip so run_suite()'s own-platform rule can turn it into
        # a failure where that is the right answer, rather than deciding here.
        return "skip", f"{tool} resolved but could not inspect {path.name}"
    if missing:
        return "fail", (
            f"absent from {tool} output for {path.name}: {', '.join(missing)} "
            f"(checked {', '.join(CEYX_SYMBOLS)})"
        )
    return "pass", f"{tool} lists all of {', '.join(CEYX_SYMBOLS)} for {path.name}"


_ENGINE_DLL = "flutter_windows.dll"


def _assert_engine_delayload(ctx):
    executable = ctx["spec"]["app_executable"]
    source = ctx["source"]
    hits = source.find([executable])
    if not hits:
        return "fail", f"no {executable!r} in {source.describe()}"
    exe = hits[0]
    folder = exe.rsplit("/", 1)[0] + "/" if "/" in exe else ""
    try:
        static, delayed = binfmt.pe_imports(source.read(exe))
        engine_importers = {_ENGINE_DLL}
        for name in source.members():
            base = name.rsplit("/", 1)[-1]
            if name == folder + base and base.lower().endswith(".dll"):
                if _ENGINE_DLL in binfmt.pe_imports(source.read(name))[0]:
                    engine_importers.add(base.lower())
    except ValueError as exc:
        return "fail", f"PE import table unreadable: {exc}"
    eager = sorted(engine_importers & set(static))
    if eager:
        return "fail", (
            f"{exe} statically imports {', '.join(eager)}, so the engine's CRT "
            "captures the std handles before EnsureStdOutputHandles() runs "
            "(windows/CMakeLists.txt /DELAYLOAD block missing or incomplete)"
        )
    if _ENGINE_DLL not in delayed:
        return "fail", f"{exe} does not delay-import {_ENGINE_DLL} (delay imports: {delayed})"
    return "pass", (
        f"{exe} delay-imports {', '.join(sorted(engine_importers & set(delayed)))}; "
        "none statically"
    )


def _assert_apk_signer(ctx):
    expected = ctx["spec"]["signer_sha256"]
    if expected is None:
        return "skip", "scripts/ci/targets.py declares no signer_sha256 for this target"
    apk = Path(ctx["source"].location)
    if not apk.is_file():
        return "fail", f"expected the APK file itself as the artefact, found {ctx['source'].describe()}"
    try:
        scheme, certificates = binfmt.apk_signer_certificates(apk.read_bytes())
    except ValueError as exc:
        return "fail", f"{apk}: {exc}"
    observed = [hashlib.sha256(cert).hexdigest() for cert in certificates]
    if not observed or any(digest != expected for digest in observed):
        return "fail", f"{apk} ({scheme}): expected signer sha256 {expected}, observed {observed}"
    return "pass", f"{scheme} signer sha256 {expected} ({apk.name})"


def _check_symbol():
    """Import scripts/check_dng_ffi_artifacts.py's check_symbol lazily.

    ``scripts/`` is not a package, so the import happens here rather than at
    module import time, keeping ``import ci.assertions`` free of side effects.
    """
    scripts_dir = os.fspath(Path(__file__).resolve().parent.parent)
    if scripts_dir not in sys.path:
        sys.path.insert(0, scripts_dir)
    from check_dng_ffi_artifacts import check_symbol

    return check_symbol


_IMPLEMENTATIONS = {
    "H-ARCH": _assert_arch,
    "H-DECODER-PRESENT": _assert_decoder_present,
    "H-DECODER-DEPS": _assert_decoder_deps,
    "H-DECODER-HASH": _assert_decoder_hash,
    "H-DECODER-ARCH": _assert_decoder_arch,
    "H-CEYX-SYMBOLS-NM": _assert_ceyx_symbols_nm,
    "H-CEYX-SYMBOLS": _assert_ceyx_symbols,
    "H-ENGINE-DELAYLOAD": _assert_engine_delayload,
    "H-APK-SIGNER": _assert_apk_signer,
}


def host_platform():
    """This host's platform name, or None if it is not one of the three."""
    return _HOST_BY_SYS_PLATFORM.get(sys.platform)


def run_suite(repo_root, target, archive=None):
    """Run the assertions targets.spec(target) declares. Returns an exit code.

    A skip on the artefact's OWN platform is a FAILURE: the tool's absence is
    an environment defect, not a legitimate skip (Spec §4.5).
    """
    validate_suite()
    repo_root = Path(repo_root).resolve()
    spec = targets.spec(target)
    ids = list(spec["assertions"])

    print(f"ASSERT: target={target} assertions={len(ids)}")
    if not ids:
        print(f"ASSERT-SUMMARY: {target} assertions=0 failed=0 skipped=0")
        return 0

    source, error = sources.resolve_source(repo_root, target, archive=archive)
    if source is None:
        print(error)
        print(f"ASSERT-SUMMARY: {target} assertions={len(ids)} failed={len(ids)} skipped=0")
        return 1
    print(f"ASSERT-SOURCE: {source.describe()}")

    manifest_key = spec["ffi_manifest_key"]
    manifest_entry = (
        _load_json(repo_root / "scripts" / "dng_ffi_artifacts.json")["platforms"][manifest_key]
        if manifest_key
        else {}
    )
    artefact_platform = platform_of(repo_root, target)

    failed = 0
    skipped = 0
    with tempfile.TemporaryDirectory(prefix="halcyon-assert-") as workdir:
        ctx = {
            "repo_root": repo_root,
            "target": target,
            "spec": spec,
            "source": source,
            "decoder_artifact": spec["decoder_artifact"],
            "expected_arch": spec["expected_arch"],
            "symbol_tool": manifest_entry.get("tool"),
            "symbol_tool_args": manifest_entry.get("tool_args", []),
            "pin_libraries": pinned_libraries(repo_root, spec["pin_platform"]),
            "workdir": workdir,
            "host": host_platform(),
            "artefact_platform": artefact_platform,
        }
        for assertion_id in ids:
            record = SUITE[assertion_id]
            if artefact_platform not in record.valid_on:
                skipped += 1
                print(
                    report.skip_line(
                        assertion_id,
                        f"not valid_on {artefact_platform} (valid_on: "
                        f"{', '.join(record.valid_on)})",
                    )
                )
                continue
            status, message = _IMPLEMENTATIONS[assertion_id](ctx)
            if status == "pass":
                print(f"ASSERT-OK: {assertion_id} — {message}")
            elif status == "skip":
                if artefact_platform == ctx["host"]:
                    failed += 1
                    print(
                        f"ASSERT-FAIL: {assertion_id} — skipped on its own "
                        f"platform, which is an environment defect, not a "
                        f"legitimate skip: {message}"
                    )
                else:
                    skipped += 1
                    print(report.skip_line(assertion_id, message))
            else:
                failed += 1
                print(f"ASSERT-FAIL: {assertion_id} — {message}")
                print(f"    red_state: {record.red_state}")

    print(
        f"ASSERT-SUMMARY: {target} assertions={len(ids)} failed={failed} "
        f"skipped={skipped}"
    )
    return 1 if failed else 0
