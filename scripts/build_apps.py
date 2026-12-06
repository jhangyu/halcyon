#!/usr/bin/env python3
"""build_apps.py - the single build entry point for Halcyon (native + Flutter).

One script, one behaviour, no per-platform drift: every target goes through the
same phases in the same order.

    Phase 0   host + tool checks for the requested target   (fail loudly, early)
    Phase 0b  Halide v21 distribution, if a native build is due
    Phase 1   native dng_decoder_native build + library placement
    Phase 2   flutter pub get + flutter build <target>
    Phase 3   artifact verification (+ the Windows manual-verification protocol)

Layout: <repo>/scripts/build_apps.py with ../ceyx as the sibling checkout.

Python 3 stdlib only. Run `python3 scripts/build_apps.py --help` for usage.
"""
import argparse
import hashlib
import json
import os
import platform
import re
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import typing
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

# Child process output is read as UTF-8 (see run_streaming) and relayed verbatim
# to our own stdout. On Windows that stdout defaults to the ANSI code page
# (cp1252), and Flutter prints U+221A SQUARE ROOT as its "step ok" marker — so
# the relay died with UnicodeEncodeError partway through a perfectly healthy
# build. Force UTF-8 here rather than only setting PYTHONIOENCODING in CI: a
# developer running this in a plain cmd.exe hits the identical crash.
for _stream in (sys.stdout, sys.stderr):
    _reconfigure = getattr(_stream, "reconfigure", None)
    if _reconfigure is not None:
        _reconfigure(encoding="utf-8", errors="replace")

# --------------------------------------------------------------------------
# Constants
# --------------------------------------------------------------------------
HALIDE_VERSION = "21.0.0"
HALIDE_COMMIT = "b629c80de18f1534ec71fddd8b567aa7027a0876"

# Mirrors native/scripts/fetch_halide_v21_dist.sh's uname mapping. Keeping the
# table here rather than shelling out to that script is deliberate: it is bash,
# and the Windows host has no guaranteed bash.
HALIDE_PLATFORMS = {
    ("macos", "arm64"): ("arm-64-osx", "tar.gz"),
    ("macos", "x86_64"): ("x86-64-osx", "tar.gz"),
    ("linux", "arm64"): ("arm-64-linux", "tar.gz"),
    ("linux", "x86_64"): ("x86-64-linux", "tar.gz"),
    ("windows", "x86_64"): ("x86-64-windows", "zip"),
}

# sha256 of each Halide asset. HALIDE_COMMIT only composes a FILENAME - GitHub
# release assets are mutable by anyone with push rights, so the name anchors
# nothing. These digests were read from the GitHub release API on 2026-08-22:
#   curl -s https://api.github.com/repos/halide/Halide/releases/tags/v21.0.0
#     | python3 -c "import json,sys; [print(a['name'], a.get('digest'))
#                                     for a in json.load(sys.stdin)['assets']]"
#
# ponytail: THESE ARE TRUST-ON-FIRST-USE DIGESTS, NOT AN INDEPENDENTLY VERIFIED
# PIN. They were obtained from the same authority that serves the bytes, on one
# machine, on one date. What that buys: any FUTURE change to an asset is caught.
# What it does NOT buy: if an asset was already substituted before 2026-08-22,
# these values faithfully record the substituted bytes and this check will pass.
# Upstream ships no .sha256/.asc/.sig asset and its release notes list no
# checksums (verified 2026-08-22: 8 assets, none checksum-like), so there is no
# second source to check against from inside this script.
# Upgrade path to a real pin - a HUMAN action, do not automate it away:
#   1. Have a second person, on a different machine and network, download the
#      same asset and compute `shasum -a 256`. Corroboration from an independent
#      observer is the only thing that turns TOFU into a pin.
#   2. If it matches, record WHO verified it and WHEN next to the value here.
#   3. If it differs, stop - that is the attack this table exists to catch.
# Re-read the server's view with the curl command at the top of this comment.
HALIDE_SHA256 = {
    "arm-64-osx": "040a6fbde5ba264870df4975138417ce2ff2c8e9de550302c8b17f36c36e5afa",
    "x86-64-osx": "d7d26c91adcfe62528e20e248ba673aa635de519669b19c47e5a367f856a8ab0",
    "arm-64-linux": "6fa8be9a556ddf3e899a0db59af84d69d0bebbf91ead90c03f90f731ab314d95",
    "x86-64-linux": "b56139ddc5d863486b9b339e1c9b7cc3f6aadd4dd8a2eff2202e79ca68706091",
    "x86-64-windows": "4efec94b7c8958b1ae0125a73245a148e4c98dbb54f2678bc34c6abe36ee899a",
}

# Default only, no longer a restriction. PL-6 parked Intel because the single
# prebuilt decoder dylib was arm64-only; since the ceyx v0.1.8 pin the release
# publishes SEPARATE macos-arm64 and macos-x86_64 assets, so `--macos-arch
# x86_64` is a supported, digest-verified build (see CEYX_FETCH_SPECS). arm64
# stays the default because that is what this project ships and what CI's
# Apple-silicon runner builds. `universal` remains unsupported: there is no fat
# release archive, and fetch_target_for() rejects it rather than guess an arch.
#
# RUNTIME FLOOR, and it differs by architecture: the bundled native stack
# (five dylibs as of the v0.1.24 repin, 2026-09-13 - liblcms2.2.dylib was
# REMOVED that release; the floor itself is unaffected since it was already
# driven by the bundled OpenMP runtime, not lcms2) requires macOS 15 on Apple
# silicon and macOS 14 on Intel (measured from the dylibs' own
# LC_BUILD_VERSION load commands; see the MINIMUM-OS section in
# scripts/ceyx_release_pin.json). Halcyon's own declared application minimum is
# macOS 11 (macos/Runner/Configs/AppInfo.xcconfig, Info.plist
# LSMinimumSystemVersion). That gap is REAL and deliberately left open here: by
# standing user ruling the native stack's requirements and the application's
# declared minimum are not to be conflated, and nothing in this file changes
# the app minimum.
#
# Forwarded to xcodebuild via FLUTTER_XCODE_ARCHS, which flutter_tools passes
# straight through (flutter_tools/lib/src/macos/build_macos.dart:258 ->
# ios/xcodeproj.dart:442). No file under macos/ needs to change.
MACOS_DEFAULT_ARCH = "arm64"

# Records which architecture build/macos was last built for, so switching arch
# can invalidate it (enforce_macos_arch_stamp).
MACOS_ARCH_STAMP = ".halcyon-macos-arch"

MACOS_JDK_CANDIDATES = [
    ("25", "/Library/Java/JavaVirtualMachines/temurin-25.jdk/Contents/Home"),
    ("21", "/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home"),
    ("17", "/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home"),
]

# --android-arch -> (flutter build apk --target-platform value, Android ABI
# directory name that --split-per-abi puts in the APK file name).
# Each ABI's decoder set is its own pin entry (fetch_target_for()).
ANDROID_ARCHS = {
    "arm64": ("android-arm64", "arm64-v8a"),
    "x86_64": ("android-x64", "x86_64"),
}

# target -> flutter build arguments
FLUTTER_BUILD_ARGS = {
    "macos": ["macos"],
    "ios": ["ios"],
    "android": ["apk"],
    "android-apk": ["apk"],
    "android-aab": ["appbundle"],
    "web": ["web"],
    "windows": ["windows"],
    "linux": ["linux"],
}

TARGET_HELP = [
    ("macos", "macOS app. Default target. Requires a macOS host."),
    ("ios", "iOS app (always --no-codesign; not a release target). macOS host."),
    ("android", "Android APK. Alias of android-apk."),
    ("android-apk", "Android APK."),
    ("android-aab", "Android App Bundle."),
    ("web", "Web app."),
    ("windows", "Windows desktop app. Requires a Windows host."),
    ("linux", "Linux desktop app. Requires a Linux host."),
    ("all", "Every target supported by the current host."),
]
TARGETS = [name for name, _ in TARGET_HELP]

# `all` is this list, host-filtered, skipping (not failing on) what this host
# cannot build. ios is intentionally NOT in it - an unattended `all` should not
# need signing decisions.
ALL_TARGETS = ["macos", "android-apk", "web", "windows", "linux"]

# Which native library each target needs, and how to build it. A target absent
# from this table has no native decoder (web, ios, linux today).
NATIVE_SPECS = {
    "macos": {
        "preset": "macos-metal",
        "build_dir": "build",
        "artifact": "libdng_decoder_native.dylib",
        "dest": Path("plugin") / "macos" / "Libraries",
        "stage1_preset": None,
    },
    "windows": {
        "preset": "windows-vulkan",
        "build_dir": "build-windows",
        "artifact": "dng_decoder_native.dll",
        "dest": Path("plugin") / "windows" / "Libraries",
        "stage1_preset": None,
    },
    "android": {
        "preset": "android-vulkan",
        "build_dir": str(Path("build-android") / "android-arm64"),
        "artifact": "libdng_decoder_native.so",
        "dest": Path("plugin") / "android" / "src" / "main" / "jniLibs" / "arm64-v8a",
        # Android is the one two-stage build: host generators first (W-stage1).
        "stage1_preset": "android-vulkan-stage1",
    },
}

# Phase 2 (HEIC): the vendored libheif/libde265 distribution, produced by
# ceyx's native/scripts/build_deps.py --component heif-stack. Only macOS is VERIFIED in phase 2;
# the Windows and Linux rows exist so the readiness check reports them, not
# because either has been run (spec section 7.3 records that build_apps.py's
# Windows native path has never run end to end).
HEIF_DIST = Path("native") / "third_party" / "heif-dist"
HEIF_RUNTIME_LIBS = {
    "macos": ["libheif.1.dylib", "libde265.0.dylib"],
    "windows": ["heif.dll", "libde265.dll"],
    "linux": ["libheif.so.1", "libde265.so.0"],
}
HEIF_VERIFIED_TARGETS = ("macos",)

# --------------------------------------------------------------------------
# ceyx prebuilt-library fetch (Linux/Windows/macOS) from a PINNED GitHub Release
# --------------------------------------------------------------------------
# Historically each platform's native library was committed into the ceyx repo.
# That broke down: ceyx main now DECLARES linux ffiPlugin but ships only a
# .gitkeep, so `flutter build linux` fails on the missing .so; and the committed
# Windows .dll is a stale hand-built binary, not the one ceyx CI now produces.
# ceyx publishes proper GitHub Releases, so build_apps.py can obtain the correct
# library for a target from a release and place it where the plugin's packaging
# CMake expects it.
#
# Linux, Windows, macOS and Android (arm64-v8a) are fetched. ceyx commits only
# README-jnilibs.md and .gitkeep under plugin/android/src/main/jniLibs and
# gitignores the .so files, so a fresh ceyx checkout has no Android decoder
# until this script places it.
#
# macOS was EXCLUDED until the CI-T11/HALCYON-MIGRATION campaign (2026-09):
# its plugin vendors interdependent dylibs (ceyx.podspec vendored_libraries)
# with install-name wiring that earlier ceyx releases, which published only
# the bare decoder, could not satisfy. As of ceyx tag v0.1.8 the release asset
# itself carried all SIX dylibs (decoder + lcms2 + jpeg + heif + de265 + omp),
# already @rpath-wired to each other (verified independently: lipo reports a
# single, consistent architecture per file within each of the two
# per-architecture archives; `otool -L` on the decoder named all five
# companions via @rpath with no non-system, non-rpath load command). As of the
# v0.1.24 repin (2026-09-13), liblcms2.2.dylib was REMOVED upstream, so the
# shipped set is now FIVE dylibs (decoder + jpeg + heif + de265 + omp) - still
# a self-contained set for the same @rpath reason, just one member smaller.
# There is no longer a technical reason to keep macOS on committed libraries.
# Codesigning the release asset is a
# SEPARATE, DEFERRED concern (parking-lot, user-ruled) and does not block this
# migration: this script does not codesign what it fetches for any platform
# today, so macOS fetching an unsigned-but-verified dylib set is consistent
# with, not a regression from, how Linux/Windows are already handled.
CEYX_REPO = "jhangyu/ceyx"

# The pin (tag + per-asset sha256) lives in a committed JSON file, NOT a Python
# constant, precisely so `--ceyx-release latest` can rewrite it as a small,
# reviewable, revertible diff without editing this script's source.
CEYX_PIN_PATH = Path(__file__).resolve().parent / "ceyx_release_pin.json"

# Upstream publishes ONE .tar.gz per component/platform (plus an artifacts.lock
# covering every archive in the release); the loose per-file .so/.dll assets this
# table used to name are retired from the next release onward. So each entry
# below names an ARCHIVE, the members to take out of it, and where they land.
#
# Per entry:
#   archive      release asset name (.tar.gz). The pin file holds its sha256.
#   members      [{member, artifact}] : path INSIDE the tarball -> on-disk name.
#                Every listed member must exist in the archive, and for a
#                placing entry exactly len(members) files are placed - that
#                count assertion is what keeps an atomic group atomic.
#   dest         path inside the ceyx checkout, mirroring plugin/<os>/
#                CMakeLists.txt's bundled-library path. None = not placed.
#   place        True: extracted into `dest` for the Flutter build to consume.
#                False: fetched, sha256-verified and lock-cross-checked only,
#                then extracted to a staging dir under build/. Used for entries
#                whose destination is a COMMITTED tree in ceyx (the
#                native/third_party/*-dist-windows SDK trees) which this
#                script must not overwrite; the pin still covers their bytes.
#   atomic_group documents (and asserts) a set that is useless unless all of it
#                arrives.
#
# The Windows decoder archive is an atomic group of FOUR DLLs (corrected
# 2026-09-13, v0.1.24 repin - this was three before libomp140.x86_64.dll
# joined the group; see the windows entry's "members" list below for why)
# because dng_decoder_native.dll dynamically imports heif.dll, libde265.dll,
# and libomp140.x86_64.dll (upstream's real runtime name - heif.dll's import
# table names it, so it must not be renamed; LGPL-3 keeps libheif/libde265 as
# separate shared libraries). Placing only the decoder produces an
# installation that fails at DynamicLibrary.open with an error naming the
# decoder and nothing else. libomp140.x86_64.dll's own further runtime
# dependencies (VCRUNTIME140.dll/VCRUNTIME140_1.dll, still not self-contained)
# are recorded once, in the pin's `_comment` - not restated here. Linux uses a
# one-element list so there is exactly one code path here.
#
# macOS is now fetched too (ceyx tag v0.1.8 onward - see the module comment
# above for why the earlier exclusion no longer applies). It is keyed by
# BUILD TARGET ARCHITECTURE, not by the host machine running this script:
# "macos-arm64" and "macos-x86_64" are two separate entries, matching the two
# separate per-architecture release archives (there is no universal/fat
# archive), and the entry selected at fetch time is whichever one
# --macos-arch already told the rest of this script to build (see
# fetch_target_for() below) - never the host's own architecture, since this
# script already supports cross-building macOS for an architecture other than
# the one it runs on (MACOS_DEFAULT_ARCH / PL-6), and a host-arch guess would
# silently fetch the wrong slice on exactly that cross-build. FIVE-file
# atomic_group (corrected 2026-09-13, v0.1.24 repin - this was six before
# liblcms2.2.dylib was removed upstream; see the macos-arm64 entry's
# "members" list below) for the same reason windows is: a partial set fails
# at dlopen/DynamicLibrary.open naming only the decoder.
CEYX_FETCH_SPECS = {
    "linux": {
        "archive": "dng_decoder_native-linux-x86_64.tar.gz",
        "dest": Path("plugin") / "linux" / "Libraries",
        "place": True,
        # Three members + atomic group (v0.1.30 archive listing, R2-Q): the
        # decoder NEEDs libheif.so.1 which NEEDs libde265.so.0; the extract
        # guard also refuses any unnamed .so. Mirrors linux-arm64 below.
        "atomic_group": True,
        "members": [
            {"member": "libdng_decoder_native.so", "artifact": "libdng_decoder_native.so"},
            {"member": "libheif.so.1",             "artifact": "libheif.so.1"},
            {"member": "libde265.so.0",            "artifact": "libde265.so.0"},
        ],
    },
    "windows": {
        "archive": "dng_decoder_native-windows-x86_64.tar.gz",
        "dest": Path("plugin") / "windows" / "Libraries",
        "place": True,
        "atomic_group": True,
        "members": [
            {"member": "dng_decoder_native.dll", "artifact": "dng_decoder_native.dll"},
            {"member": "heif.dll",               "artifact": "heif.dll"},
            {"member": "libde265.dll",           "artifact": "libde265.dll"},
            # libomp140.x86_64.dll (2026-09-13, v0.1.24 repin): the decoder DLL
            # imports it (PE import directory, verified against the published
            # asset) - this was a PRE-EXISTING latent gap (v0.1.23's decoder
            # already imported it but the v0.1.23 archive did not carry it;
            # shipping Windows builds relied on it being present from an
            # MSVC/VC++ redistributable on the target machine). v0.1.24 ships
            # the DLL inside the archive for the first time, closing that one
            # gap - but NOT making the placed set self-contained: libomp140
            # itself imports VCRUNTIME140.dll and VCRUNTIME140_1.dll (verified
            # via `objdump -p` against the published asset), and NEITHER is in
            # the archive or an OS default; both still require a Visual C++
            # redistributable on the target machine. This is a strict
            # improvement (one of two missing runtime deps closed), not a
            # complete fix. Part of the atomic group for the same reason as
            # heif.dll/libde265.dll above.
            {"member": "libomp140.x86_64.dll",   "artifact": "libomp140.x86_64.dll"},
        ],
    },
    # arm64 siblings (ceyx v0.1.30 first publishes them; armci campaign
    # 2026-10). Selected by `--desktop-arch arm64` on a native arm64 host
    # (fetch_target_for). Same dest/place/atomic_group shape as the x64 entries,
    # members read from the published archives' own listings. Linux: the
    # archive carries libheif.so.1 and libde265.so.0 next to the decoder, and
    # the unpinned-member guard in extract_ceyx_archive refuses any .so a spec
    # does not name, so all three are listed. Windows: dng_decoder_native.lib
    # also ships but is an import library (not .dll/.so/.dylib, so the guard
    # ignores it) and the x64 spec pins none, so it is not placed here either.
    "linux-arm64": {
        "archive": "dng_decoder_native-linux-arm64.tar.gz",
        "dest": Path("plugin") / "linux" / "Libraries",
        "place": True,
        "atomic_group": True,
        "members": [
            {"member": "libdng_decoder_native.so", "artifact": "libdng_decoder_native.so"},
            {"member": "libheif.so.1",             "artifact": "libheif.so.1"},
            {"member": "libde265.so.0",            "artifact": "libde265.so.0"},
        ],
    },
    "windows-arm64": {
        "archive": "dng_decoder_native-windows-arm64.tar.gz",
        "dest": Path("plugin") / "windows" / "Libraries",
        "place": True,
        "atomic_group": True,
        "members": [
            {"member": "dng_decoder_native.dll", "artifact": "dng_decoder_native.dll"},
            {"member": "heif.dll",               "artifact": "heif.dll"},
            {"member": "libde265.dll",           "artifact": "libde265.dll"},
            {"member": "libomp140.aarch64.dll",  "artifact": "libomp140.aarch64.dll"},
        ],
    },
    "macos-arm64": {
        "archive": "dng_decoder_native-macos-arm64.tar.gz",
        "dest": Path("plugin") / "macos" / "Libraries",
        "place": True,
        "atomic_group": True,
        # liblcms2.2.dylib REMOVED (2026-09-13, v0.1.24 repin): upstream's
        # announced lcms2 removal arrived in the artifact - the v0.1.24
        # archive contains five members (decoder, jpeg, heif, de265, omp),
        # not six. Leaving lcms2 in this list would make the unpinned-member
        # guard's sibling check (a missing-member fail) trip in the other
        # direction - CEYX_FETCH_SPECS must match the archive's real contents.
        "members": [
            {"member": "libdng_decoder_native.dylib", "artifact": "libdng_decoder_native.dylib"},
            {"member": "libjpeg.8.dylib",              "artifact": "libjpeg.8.dylib"},
            {"member": "libheif.1.dylib",              "artifact": "libheif.1.dylib"},
            {"member": "libde265.0.dylib",             "artifact": "libde265.0.dylib"},
            {"member": "libomp.dylib",                 "artifact": "libomp.dylib"},
        ],
    },
    "macos-x86_64": {
        "archive": "dng_decoder_native-macos-x86_64.tar.gz",
        "dest": Path("plugin") / "macos" / "Libraries",
        "place": True,
        "atomic_group": True,
        # liblcms2.2.dylib REMOVED (2026-09-13, v0.1.24 repin) - see the
        # macos-arm64 entry's comment above; same upstream change, same
        # five-member archive shape, applies to both architectures.
        "members": [
            {"member": "libdng_decoder_native.dylib", "artifact": "libdng_decoder_native.dylib"},
            {"member": "libjpeg.8.dylib",              "artifact": "libjpeg.8.dylib"},
            {"member": "libheif.1.dylib",              "artifact": "libheif.1.dylib"},
            {"member": "libde265.0.dylib",             "artifact": "libde265.0.dylib"},
            {"member": "libomp.dylib",                 "artifact": "libomp.dylib"},
        ],
    },
    # Placed into plugin/android/src/main/jniLibs/arm64-v8a, where the ceyx
    # plugin's Gradle jniLibs source set packs it into the APK. The .so files
    # there are gitignored in ceyx (only README-jnilibs.md and .gitkeep are
    # committed), so placing them overwrites nothing under version control.
    #
    # libheif.so / libde265.so (2026-09-05): this list named only the decoder
    # from the day this entry was first written, but ceyx commit 3911cce
    # ("feat(android): wire HEIF into the Android leg, multi-.so packaging")
    # -- predating and unrelated to the 2026-09 parallel-decode campaign --
    # already made the Android archive a 3-file set. That drift went
    # undetected because nothing checked this list against the archive's
    # actual contents until the loud unpinned-member guard in
    # extract_ceyx_archive() below was added (same 2026-09-05 fix that
    # caught the macOS webp-family gap); it is what surfaced this one too.
    # The three files are one atomic set: the decoder NEEDs libheif.so, which
    # NEEDs libde265.so.
    "android": {
        "archive": "dng_decoder_native-android-arm64-v8a.tar.gz",
        "dest": Path("plugin") / "android" / "src" / "main" / "jniLibs" / "arm64-v8a",
        "place": True,
        "atomic_group": True,
        "members": [
            {"member": "libdng_decoder_native.so",
             "artifact": "libdng_decoder_native.so"},
            {"member": "libheif.so", "artifact": "libheif.so"},
            {"member": "libde265.so", "artifact": "libde265.so"},
        ],
    },
    # The x86_64 ABI's decoder set (ceyx v0.1.38+), same three-file atomic set
    # as "android" above, placed into jniLibs/x86_64 for --android-arch x86_64.
    "android-x86_64": {
        "archive": "dng_decoder_native-android-x86_64.tar.gz",
        "dest": Path("plugin") / "android" / "src" / "main" / "jniLibs" / "x86_64",
        "place": True,
        "atomic_group": True,
        "members": [
            {"member": "libdng_decoder_native.so",
             "artifact": "libdng_decoder_native.so"},
            {"member": "libheif.so", "artifact": "libheif.so"},
            {"member": "libde265.so", "artifact": "libde265.so"},
        ],
    },
    # Third-party SDK dists. Their consumers are ceyx's own native build and its
    # committed native/third_party/* trees, so they are verified, not placed.
    # Only heif ships runtime DLLs (and those already travel inside the Windows
    # decoder archive above); libwebp and libjxl are STATIC-ONLY dists (.lib on
    # Windows, .a on Linux) linked into the decoder at ceyx build time, so there
    # is nothing for a halcyon build to place. They are pinned anyway, so every
    # archive this project's platforms depend on stays inside the sha256 +
    # artifacts.lock provenance check.
    "heif-dist-windows": {
        "archive": "heif-dist-windows-x86_64.tar.gz",
        "dest": None,
        "place": False,
        "not_placed_reason": (
            "consumed by ceyx's own native build, not a halcyon build; "
            "heif's runtime DLLs already travel inside the windows decoder "
            "archive above"
        ),
        "atomic_group": True,
        "members": [
            {"member": "bin/heif.dll",     "artifact": "heif.dll"},
            {"member": "bin/libde265.dll", "artifact": "libde265.dll"},
        ],
    },
    "libwebp-dist-windows": {
        "archive": "libwebp-dist-windows-x86_64.tar.gz",
        "dest": None,
        "place": False,
        "not_placed_reason": (
            "consumed by ceyx's own native build; libwebp is a STATIC-ONLY "
            "dist (.lib) linked at ceyx build time, nothing for halcyon to "
            "place"
        ),
        # Pre-existing gap, discovered at the v0.1.24 repin (2026-09-13): this
        # list named only libwebp.lib since it was first written, but the
        # archive has always carried 5 members (verified identical at v0.1.23
        # and v0.1.24 - not new drift). The other 4 are libwebp's own
        # transitive static deps, pulled in by ceyx's build the same way.
        "members": [
            {"member": "lib/libwebp.lib", "artifact": "libwebp.lib"},
            {"member": "lib/libsharpyuv.lib", "artifact": "libsharpyuv.lib"},
            {"member": "lib/libwebpdecoder.lib", "artifact": "libwebpdecoder.lib"},
            {"member": "lib/libwebpdemux.lib", "artifact": "libwebpdemux.lib"},
            {"member": "lib/libwebpmux.lib", "artifact": "libwebpmux.lib"},
        ],
    },
    "libjxl-dist-windows": {
        "archive": "libjxl-dist-windows-x86_64.tar.gz",
        "dest": None,
        "place": False,
        "not_placed_reason": (
            "consumed by ceyx's own native build; libjxl is a STATIC-ONLY "
            "dist (.lib) linked at ceyx build time, nothing for halcyon to "
            "place"
        ),
        # Pre-existing gap, discovered at the v0.1.24 repin (2026-09-13): this
        # list named only jxl.lib since it was first written, but the archive
        # has always carried 7 members (verified identical at v0.1.23 and
        # v0.1.24 - not new drift). The other 6 are libjxl's own transitive
        # static deps (brotli x3, highway, jxl_cms, jxl_threads), pulled in by
        # ceyx's build the same way.
        "members": [
            {"member": "lib/jxl.lib", "artifact": "jxl.lib"},
            {"member": "lib/brotlicommon.lib", "artifact": "brotlicommon.lib"},
            {"member": "lib/brotlidec.lib", "artifact": "brotlidec.lib"},
            {"member": "lib/brotlienc.lib", "artifact": "brotlienc.lib"},
            {"member": "lib/hwy.lib", "artifact": "hwy.lib"},
            {"member": "lib/jxl_cms.lib", "artifact": "jxl_cms.lib"},
            {"member": "lib/jxl_threads.lib", "artifact": "jxl_threads.lib"},
        ],
    },
    "libjxl-dist-linux": {
        "archive": "libjxl-dist-linux-x86_64.tar.gz",
        "dest": None,
        "place": False,
        "not_placed_reason": (
            "consumed by ceyx's own native build; libjxl is a STATIC-ONLY "
            "dist (.a) linked at ceyx build time, nothing for halcyon to "
            "place"
        ),
        # Pre-existing gap, discovered at the v0.1.24 repin (2026-09-13): this
        # list named only libjxl.a since it was first written, but the archive
        # has always carried 7 members (verified identical at v0.1.23 and
        # v0.1.24 - not new drift). The other 6 are libjxl's own transitive
        # static deps (brotli x3, highway, jxl_cms, jxl_threads), pulled in by
        # ceyx's build the same way.
        "members": [
            {"member": "lib/libjxl.a", "artifact": "libjxl.a"},
            {"member": "lib/libbrotlicommon.a", "artifact": "libbrotlicommon.a"},
            {"member": "lib/libbrotlidec.a", "artifact": "libbrotlidec.a"},
            {"member": "lib/libbrotlienc.a", "artifact": "libbrotlienc.a"},
            {"member": "lib/libhwy.a", "artifact": "libhwy.a"},
            {"member": "lib/libjxl_cms.a", "artifact": "libjxl_cms.a"},
            {"member": "lib/libjxl_threads.a", "artifact": "libjxl_threads.a"},
        ],
    },
    # No Android dist entries here (heif-dist-android / libjxl-dist-android /
    # libwebp-dist-android intentionally absent - user ruling A', 2026-09-13):
    # this is not an oversight. The Android decoder archive above already
    # carries libheif.so and libde265.so, and the APK links nothing else from
    # these dists, so there is no integrity surface for those three archives
    # to join. They are also structurally unlike their
    # Windows/Linux siblings above: the libjxl/libwebp android archives ship
    # their entire build-staging tree, not just the linkable artifacts
    # (libjxl-dist-android is 227 MB vs 3.3 MB for the Linux dist of the same
    # library), so folding them into CEYX_FETCH_SPECS would mean pinning and
    # digest-verifying ~230 MB of files this repo never reads. If Android
    # ever gains a real fetch path, re-add these as their own change with a
    # pin regeneration - don't restore this comment's absence silently.
}

# The provenance file every release carries: asset -> {sha256, size} for every
# archive in that release. It is CROSS-CHECKED against the pin (both must agree)
# so a re-uploaded asset cannot pass by matching only one of the two records.
CEYX_LOCK_ASSET = "artifacts.lock"

WARNING_COUNT = 0
CURRENT_PHASE = "startup"


# --------------------------------------------------------------------------
# Output helpers
# --------------------------------------------------------------------------
def phase(name):
    global CURRENT_PHASE
    CURRENT_PHASE = name
    print()
    print(f"==> {name}")


def log(msg):
    print()
    print(f"==> {msg}")


def step(msg):
    print(f"    {msg}")


def ok(msg):
    print(f"    [ok]   {msg}")


def warn(msg):
    global WARNING_COUNT
    WARNING_COUNT += 1
    print(f"    [warn] {msg}")


def fail(msg, hints=None) -> "typing.NoReturn":
    print()
    print(f"ERROR in {CURRENT_PHASE}: {msg}", file=sys.stderr)
    for h in hints or []:
        print(f"       -> {h}", file=sys.stderr)
    print(file=sys.stderr)
    sys.exit(1)


def decode_bytes(b):
    if b is None:
        return ""
    for enc in ("utf-8", "mbcs"):
        try:
            return b.decode(enc)
        except (UnicodeDecodeError, LookupError):
            continue
    return b.decode("utf-8", errors="replace")


# --------------------------------------------------------------------------
# Host detection
# --------------------------------------------------------------------------
def host_os():
    s = sys.platform
    if s == "darwin":
        return "macos"
    if s.startswith("linux"):
        return "linux"
    if s in ("win32", "cygwin", "msys"):
        return "windows"
    return "unknown"


def host_arch():
    m = platform.machine().lower()
    if m in ("arm64", "aarch64"):
        return "arm64"
    if m in ("x86_64", "amd64"):
        return "x86_64"
    return m


def supports_target(target):
    """windows/linux/macos/ios only build on their own OS."""
    host = host_os()
    if target in ("macos", "ios"):
        return host == "macos"
    if target == "windows":
        return host == "windows"
    if target == "linux":
        return host == "linux"
    if target in ("android", "android-apk", "android-aab", "web"):
        return True
    return False


def which(name):
    return shutil.which(name)


# --------------------------------------------------------------------------
# Layout resolution
# --------------------------------------------------------------------------
class Layout:
    def __init__(self, halcyon, decoder):
        self.halcyon = halcyon
        self.decoder = decoder

    @property
    def native(self):
        return self.decoder / "native"


def resolve_layout():
    """Find the Halcyon checkout (this script's repo) and its ../ceyx sibling."""
    here = Path(__file__).resolve().parent
    halcyon = here.parent
    if (halcyon / "pubspec.yaml").exists():
        return Layout(halcyon.resolve(), here.parent.parent / "ceyx")
    fail(
        "could not locate the Halcyon checkout (no pubspec.yaml found).",
        hints=["Run this script from inside the repo as scripts/build_apps.py."],
    )


# --------------------------------------------------------------------------
# Environment bootstrap
# --------------------------------------------------------------------------
def configure_android_java():
    """Pick a JDK for Gradle on macOS."""
    if host_os() != "macos":
        return
    for label, home in MACOS_JDK_CANDIDATES:
        if os.access(os.path.join(home, "bin", "java"), os.X_OK):
            os.environ["JAVA_HOME"] = home
            os.environ["PATH"] = os.path.join(home, "bin") + os.pathsep + os.environ.get("PATH", "")
            log(f"Using JDK {label} for Android build: {home}")
            return
    warn("no Temurin 25 / openjdk@21 / openjdk@17 found - falling back to the JDK already on PATH.")


def _read_registry_env(root, subkey):
    import winreg  # type: ignore[import]  # Windows-only; never imported at module level

    out = {}
    try:
        with winreg.OpenKey(root, subkey) as k:
            i = 0
            while True:
                try:
                    name, value, _ = winreg.EnumValue(k, i)
                except OSError:
                    break
                out[name] = value
                i += 1
    except OSError:
        pass
    return out


def refresh_env_from_registry():
    """Windows: this process's inherited env can be stale relative to tools
    installed after the parent shell started."""
    if host_os() != "windows":
        return
    import winreg  # type: ignore[import]

    machine = _read_registry_env(
        winreg.HKEY_LOCAL_MACHINE,
        r"SYSTEM\CurrentControlSet\Control\Session Manager\Environment",
    )
    user = _read_registry_env(winreg.HKEY_CURRENT_USER, "Environment")

    # Precedence is process > user > machine: a toolchain the user deliberately
    # front-loaded in their shell must win over the machine-wide PATH.
    # REG_EXPAND_SZ values arrive verbatim, so %SystemRoot%-style entries must
    # be expanded or they are inert.
    seen = set()
    entries = []
    for chunk in (os.environ.get("Path", ""), user.get("Path", ""), machine.get("Path", "")):
        for part in chunk.split(";"):
            part = os.path.expandvars(part).strip()
            if part and part.lower() not in seen:
                seen.add(part.lower())
                entries.append(part)
    os.environ["Path"] = ";".join(entries)

    for src in (machine, user):
        for k, v in src.items():
            if k.lower() == "path":
                continue
            os.environ.setdefault(k, os.path.expandvars(v) if isinstance(v, str) else v)


def locate_vs_install():
    vswhere = (
        Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)"))
        / "Microsoft Visual Studio" / "Installer" / "vswhere.exe"
    )
    if not vswhere.exists():
        return None
    try:
        # -requires: the newest VS install may lack the C++ workload while an
        # older one has it; without this vswhere hands back an unusable path.
        proc = subprocess.run(
            [str(vswhere), "-latest", "-products", "*",
             "-requires", "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
             "-property", "installationPath"],
            capture_output=True, timeout=30, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
    except (OSError, subprocess.SubprocessError):
        # TimeoutExpired is a SubprocessError, not an OSError - catching only
        # OSError turned a timeout into a traceback instead of the actionable
        # "could not establish an MSVC environment" hint.
        return None
    text = decode_bytes(proc.stdout).strip().splitlines()
    return Path(text[0]) if text else None


def ensure_msvc_env():
    """Ensure INCLUDE/LIB/PATH carry the MSVC + clang-cl toolchain (runbook S3).
    No-op off Windows."""
    if host_os() != "windows":
        return True
    if os.environ.get("INCLUDE") and os.environ.get("LIB"):
        # Any non-empty INCLUDE/LIB pair used to pass - including an x86 or
        # ARM64 Native Tools prompt, which only fails much later as an lld-link
        # machine-type mismatch against the x64 vulkan-1.lib. The preset pins no
        # architecture, so the ambient environment is the only thing deciding it.
        return arch_is_x64()

    vs_install = locate_vs_install()
    if vs_install is None:
        return False
    vcvars = vs_install / "VC" / "Auxiliary" / "Build" / "vcvars64.bat"
    if not vcvars.exists():
        return False

    try:
        # shell=True is required here: cmd.exe's own /c argument parsing does
        # not compose with Python's argv-list quoting when the batch path
        # contains spaces (e.g. "Program Files (x86)"), so the whole
        # "call vcvars && set" line is handed to the shell as one string.
        proc = subprocess.run(f'"{vcvars}" && set', shell=True, capture_output=True, timeout=180, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    except (OSError, subprocess.SubprocessError):
        return False
    if proc.returncode != 0:
        return False

    env = {}
    for line in decode_bytes(proc.stdout).splitlines():
        if "=" not in line:
            continue
        k, _, v = line.partition("=")
        if k and not k.startswith("*"):
            env[k] = v
    if "INCLUDE" not in env or "LIB" not in env:
        return False
    os.environ.update(env)
    return arch_is_x64()


def arch_is_x64():
    """vcvars64/the Native Tools prompt records its target arch here."""
    arch = os.environ.get("VSCMD_ARG_TGT_ARCH")
    if arch is None:
        warn("VSCMD_ARG_TGT_ARCH is unset - cannot confirm the MSVC toolchain targets x64.")
        return True
    if arch.lower() != "x64":
        print(f"    [warn] MSVC environment targets {arch}, not x64.")
        return False
    return True


# --------------------------------------------------------------------------
# Subprocess helper
# --------------------------------------------------------------------------
CMD_METACHARACTERS = set("&|<>^%\"")


def run_checked(exe, args, cwd, what, hints=None):
    args = [str(a) for a in args]
    step(f"{exe} {' '.join(args)}")
    # Windows CreateProcess() cannot exec a .BAT/.CMD directly (flutter ships
    # as flutter.bat); it needs a command interpreter. Resolve the real path so
    # the decision is based on what is on disk, not the bare name, then route
    # batch files through shell=True. With shell=True, Popen still accepts an
    # argv list and quotes it itself (subprocess.list2cmdline), which avoids
    # hand-building a quoted command string (that trap is documented in the
    # Windows handover's "do not repeat" table).
    resolved = shutil.which(exe) or exe
    use_shell = resolved.lower().endswith((".bat", ".cmd"))
    if use_shell:
        # list2cmdline implements CommandLineToArgvW quoting, NOT cmd.exe
        # quoting: `%PATH%` passes through unquoted and a metacharacter in an
        # unspaced token is not escaped, so a user-supplied path could inject a
        # command. No current call site can carry one, and this keeps it that way.
        # ponytail: refuse rather than escape. Upgrade path: caret-escape the
        # metacharacters if a legitimate argument ever needs one.
        for a in args:
            if CMD_METACHARACTERS & set(a):
                fail(
                    f"refusing to pass {a!r} to the batch file {resolved}: it contains a cmd.exe "
                    "metacharacter (& | < > ^ % \").",
                    hints=["Move or rename the offending path so it has no shell metacharacters."],
                )
    proc = subprocess.Popen(
        [resolved, *args],
        cwd=str(cwd),
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        stdin=subprocess.DEVNULL,  # a child prompt must not silently block the build
        bufsize=1,                 # real line buffering: only legal in text mode
        text=True,
        encoding="utf-8",
        errors="replace",
        shell=use_shell, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
    )
    assert proc.stdout is not None
    for line in proc.stdout:
        sys.stdout.write(line)
        sys.stdout.flush()
    proc.wait()
    if proc.returncode != 0:
        fail(
            f"{what} failed (exit code {proc.returncode}).",
            hints=hints or [
                "Fix the reported compiler/linker/tool error before re-running.",
                "Re-running is safe for a matching build tree; if the CMake/Flutter cache "
                "predates a target rename or a moved source dir, re-run with --clean.",
            ],
        )
    ok(what)


# --------------------------------------------------------------------------
# Phase 0: checks
# --------------------------------------------------------------------------
def cmake_version_ok(cmake_exe):
    """Returns a 3-tuple, or None if the version could not be established.
    None must be treated as a failure: it means the >=3.14 gate did not run."""
    try:
        proc = subprocess.run([cmake_exe, "--version"], capture_output=True, timeout=60, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    out = decode_bytes(proc.stdout)
    m = re.search(r"(\d+)\.(\d+)\.(\d+)", out) or re.search(r"(\d+)\.(\d+)", out)
    if not m:
        return None
    parts = [int(g) for g in m.groups()]
    while len(parts) < 3:
        parts.append(0)  # so the comparison against (3, 14, 0) means what it looks like
    return tuple(parts)


def preset_names(presets_file):
    """Preset names from the JSON, not a substring match on the raw text (which
    would also match a configurePreset back-reference or a description)."""
    try:
        data = json.loads(presets_file.read_text(encoding="utf-8", errors="replace"))
    except (OSError, ValueError) as e:
        return None, f"could not parse {presets_file}: {e}"
    names = set()
    for key in ("configurePresets", "buildPresets", "testPresets"):
        for entry in data.get(key, []) or []:
            if isinstance(entry, dict) and "name" in entry:
                names.add(entry["name"])
    return names, None


def vulkan_api_version(vulkaninfo_exe):
    """Actually run vulkaninfo and read apiVersion, instead of reporting that
    it exists and telling the user to run it themselves."""
    try:
        proc = subprocess.run([vulkaninfo_exe, "--summary"], capture_output=True, timeout=120, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    except (OSError, subprocess.SubprocessError):
        return None
    out = decode_bytes(proc.stdout) + decode_bytes(proc.stderr)
    m = re.search(r"apiVersion\s*[:=]\s*[^\d]*(\d+)\.(\d+)\.(\d+)", out)
    if not m:
        return None
    return tuple(int(g) for g in m.groups())


def check_native(target, layout, problems):
    """Tool checks for a native dng_decoder_native build (runbook S1/S3)."""
    spec = NATIVE_SPECS[target]

    if not layout.native.exists():
        problems.append(
            f"native project not found at {layout.native} - the ceyx "
            "checkout must sit beside the Halcyon checkout."
        )
        return

    # Validate the destination instead of fabricating it later with mkdir: a
    # wrong or stale decoder tree otherwise receives the library in a folder
    # CMake never reads, and the only symptom is a Phase 3 "not bundled"
    # diagnostic that points at everything except the real cause.
    dest_parent = (layout.decoder / spec["dest"]).parent
    if not dest_parent.exists():
        problems.append(
            f"{dest_parent} does not exist - this decoder checkout has no "
            f"{spec['dest'].parts[1]} plugin folder, so the built library would be placed "
            "where nothing reads it."
        )

    presets = layout.native / "CMakePresets.json"
    if not presets.exists():
        problems.append(f"CMakePresets.json not found at {presets}")
    else:
        names, err = preset_names(presets)
        if err:
            problems.append(err)
        else:
            for name in (spec["stage1_preset"], spec["preset"]):
                if name and name not in names:
                    problems.append(
                        f"CMake preset {name} is missing from {presets} - do not hand-invent "
                        "a preset (runbook S3); report that the work item has not landed."
                    )
                elif name:
                    ok(f"CMake preset {name} present")

    cmake_exe = which("cmake")
    if not cmake_exe:
        problems.append("cmake not found on PATH (3.14 or newer required).")
    else:
        ver = cmake_version_ok(cmake_exe)
        if ver is None:
            problems.append(
                f"could not establish the CMake version from {cmake_exe} - the >=3.14 gate "
                "did not run, so the build must not proceed."
            )
        elif ver < (3, 14, 0):
            problems.append(f"CMake {'.'.join(map(str, ver))} is older than the required 3.14 (runbook S1).")
        else:
            ok(f"cmake: {'.'.join(map(str, ver))} ({cmake_exe})")

    if target == "windows":
        if not ensure_msvc_env():
            problems.append(
                "could not establish an MSVC environment (INCLUDE/LIB). Start an "
                '"x64 Native Tools Command Prompt for VS 2022", or install the VS '
                "Build Tools C++ workload so vswhere/vcvars64.bat can be found."
            )
        else:
            ok("MSVC environment (INCLUDE/LIB) present")

        clang_cl = which("clang-cl")
        if not clang_cl:
            problems.append(
                "clang-cl not found on PATH. Install the \"C++ Clang tools for Windows\" "
                "component or standalone LLVM. Runbook S1: cl.exe is NOT sufficient - the "
                "byte-exact colour contract needs -ffp-contract=off."
            )
        else:
            ok(f"clang-cl: {clang_cl}")

        ninja_exe = which("ninja")
        if not ninja_exe:
            problems.append(
                "ninja not found on PATH (the windows-vulkan preset uses the Ninja generator)."
            )
        else:
            ok(f"ninja: {ninja_exe}")

        if not os.environ.get("VULKAN_SDK"):
            problems.append("VULKAN_SDK is not set - install the LunarG Vulkan SDK.")
        else:
            vulkan_lib = Path(os.environ["VULKAN_SDK"]) / "Lib" / "vulkan-1.lib"
            if not vulkan_lib.exists():
                problems.append(f"vulkan-1.lib not found at {vulkan_lib}")
            else:
                ok(f"Vulkan SDK: {os.environ['VULKAN_SDK']}")

        vulkaninfo_exe = which("vulkaninfo")
        if not vulkaninfo_exe:
            warn("vulkaninfo not on PATH - cannot pre-check GPU/driver Vulkan 1.1+ support.")
        else:
            api = vulkan_api_version(vulkaninfo_exe)
            if api is None:
                warn(f"{vulkaninfo_exe} ran but no apiVersion could be parsed - Vulkan 1.1+ unconfirmed.")
            elif api < (1, 1, 0):
                problems.append(
                    f"the Vulkan driver reports apiVersion {'.'.join(map(str, api))}; the decoder "
                    "needs 1.1+ with vk_int8/vk_int16/vk_int64 (findings R5). Decode would fail at "
                    "runtime even if the build succeeds."
                )
            else:
                ok(f"Vulkan apiVersion {'.'.join(map(str, api))}")

        nasm_exe = which("nasm")
        if not nasm_exe:
            warn(
                "nasm not found - libjpeg-turbo will build with WITH_SIMD=OFF. Whether the SIMD "
                "and C decode paths are bit-identical for this pipeline's colour conversions is "
                "UNVERIFIED, so this may cause cross-platform output divergence, not just slower "
                "decoding."
            )
            for guess in (r"C:\Program Files\NASM", r"C:\Program Files (x86)\NASM"):
                if Path(guess, "nasm.exe").exists():
                    step(f"nasm IS installed at {guess} but is not on PATH - add that folder and re-run.")
                    break
        else:
            ok(f"nasm: {nasm_exe}")

    if target == "android":
        if not which("ninja"):
            problems.append("ninja not found on PATH (the android-vulkan preset uses Ninja).")
        ndk = os.environ.get("ANDROID_NDK_HOME")
        if not ndk or not Path(ndk).exists():
            problems.append(
                "ANDROID_NDK_HOME is not set to an existing NDK - the android-vulkan preset's "
                "toolchainFile resolves through it."
            )
        else:
            ok(f"ANDROID_NDK_HOME: {ndk}")

    if target == "macos":
        if not which("xcodebuild"):
            problems.append("xcodebuild not found - install Xcode / the command line tools.")


def check_heif_dist(target, layout, problems):
    """Phase 0 readiness for the HEIC route (spec section 7.3).

    A missing dist is a PROBLEM, not a warning: cmake/heif.cmake fails the
    configure with the same message, and discovering it at Phase 0 costs
    seconds instead of a full Halide-backed configure.
    """
    dist = layout.native / "third_party" / "heif-dist"
    provenance = dist / "PROVENANCE.md"
    if not provenance.exists():
        problems.append(
            f"{provenance} not found - the HEIC route needs the vendored "
            "libheif/libde265 distribution. Run "
            "python3 ceyx/native/scripts/build_deps.py --component heif-stack, or configure the native "
            "build with -DDNG_ENABLE_HEIF=OFF to build without HEIC."
        )
        return

    libs = HEIF_RUNTIME_LIBS.get(target, [])
    missing = [name for name in libs if not (dist / "lib" / name).exists()]
    if missing:
        problems.append(
            f"HEIF dist at {dist} is missing {', '.join(missing)} - re-run "
            "python3 ceyx/native/scripts/build_deps.py --component heif-stack."
        )
        return

    suffix = "" if target in HEIF_VERIFIED_TARGETS else \
        " [unverified (phase 2 scope: macOS)]"
    for name in libs:
        ok(f"libheif/libde265 dist: {name}{suffix}")


def check_symlink_support(problems):
    """Flutter on Windows needs symlink support (Developer Mode). Without it
    Phase 2 dies deep inside the tool; the changes doc records this costing a
    whole session before the user enabled Developer Mode by hand."""
    try:
        with tempfile.TemporaryDirectory(prefix="halcyon_symlink_") as tmp:
            target = Path(tmp) / "t"
            target.mkdir()
            os.symlink(target, Path(tmp) / "l", target_is_directory=True)
    except OSError as e:
        problems.append(
            f"this account cannot create symlinks ({e}) - `flutter build windows` requires them. "
            "Enable Windows Developer Mode (Settings > Privacy & security > For developers) and "
            "re-run."
        )
        return
    ok("symlink support present (Developer Mode)")


def stale_cmake_target(target, layout, args):
    """S7: CMake does not update a cached $<TARGET_FILE_DIR:...> when the target
    is renamed, so a build/ tree from before the photo_selector_flutter ->
    halcyon rename fails with `No target "photo_selector_flutter"`. Detect it
    and name it, instead of telling the user to just re-run."""
    if target != "windows" or args.clean:
        return None
    build_dir = layout.halcyon / "build" / "windows"
    if not build_dir.exists():
        return None
    for cache in build_dir.rglob("CMakeCache.txt"):
        try:
            text = cache.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        if "photo_selector_flutter" in text:
            return (
                f"{cache} was configured for the old target name photo_selector_flutter. CMake "
                "cannot rename a cached target in place; the build would fail with "
                '`No target "photo_selector_flutter"`. Re-run with --clean.'
            )
    return None


def check_target(target, layout, args, native_due):
    """Phase 0. Collects every problem, then fails once with all of them."""
    problems = []

    if not supports_target(target):
        fail(
            f"'{target}' cannot be built on this host ({host_os()}).",
            hints=[
                "windows builds on Windows, linux on Linux, macos/ios on macOS.",
                "Use `all` to build everything this host supports.",
            ],
        )

    if args.skip_flutter_build:
        if not (which("flutter") or which("flutter.bat")):
            warn("flutter not on PATH - fine, --skip-flutter-build was requested.")
    else:
        flutter_exe = which("flutter") or which("flutter.bat")
        if not flutter_exe:
            problems.append("Flutter is not available in PATH.")
        else:
            ok(f"flutter: {flutter_exe}")

    if not (layout.decoder / "plugin" / "pubspec.yaml").exists():
        problems.append(
            f"the ceyx package was not found under {layout.decoder} - "
            "pubspec.yaml depends on it by relative path, so `flutter pub get` will fail."
        )
    else:
        ok(f"decoder package: {layout.decoder}")

    if target in ("android", "android-apk", "android-aab"):
        configure_android_java()
        if not which("java"):
            problems.append("no java on PATH after JDK selection - Gradle cannot run.")

    if target == "windows" and not args.skip_flutter_build:
        check_symlink_support(problems)

    stale = stale_cmake_target(target, layout, args)
    if stale:
        problems.append(stale)

    if native_due:
        check_native(native_target_for(target), layout, problems)

    if native_due and native_target_for(target) is not None:
        check_heif_dist(native_target_for(target), layout, problems)

    if args.cfa_sample_dng and not Path(args.cfa_sample_dng).exists():
        problems.append(f"--cfa-sample-dng file not found: {args.cfa_sample_dng}")

    if problems:
        fail(
            f"{len(problems)} prerequisite problem(s) for target '{target}':",
            hints=problems,
        )
    ok(f"host {host_os()}/{host_arch()} can build '{target}'")


# --------------------------------------------------------------------------
# Phase 0b: Halide v21 distribution
# --------------------------------------------------------------------------
def halide_asset():
    key = (host_os(), host_arch())
    if key not in HALIDE_PLATFORMS:
        fail(f"no Halide v{HALIDE_VERSION} distribution is published for {key[0]}/{key[1]}.")
    plat, ext = HALIDE_PLATFORMS[key]
    name = f"Halide-{HALIDE_VERSION}-{plat}-{HALIDE_COMMIT}.{ext}"
    url = f"https://github.com/halide/Halide/releases/download/v{HALIDE_VERSION}/{name}"
    return name, url, ext, HALIDE_SHA256.get(plat)


def download_with_progress(url, dest, failure_hints=None):
    step(f"downloading {os.path.basename(dest)}")
    step(f"from {url}")

    def _report(block_num, block_size, total_size):
        if total_size <= 0:
            return
        downloaded = block_num * block_size
        pct = min(100, downloaded * 100 // total_size)
        if block_num % 200 == 0 or downloaded >= total_size:
            step(f"  {pct}% ({downloaded // (1024 * 1024)} MiB / {total_size // (1024 * 1024)} MiB)")

    # A stalled connection used to hang forever with no output, because the
    # progress reporter only prints every 200 blocks.
    old_timeout = socket.getdefaulttimeout()
    socket.setdefaulttimeout(60)
    try:
        urllib.request.urlretrieve(url, dest, reporthook=_report)
    except Exception as e:  # noqa: BLE001 - surfaced via fail()
        hints = [f"Download it manually from {url}"]
        if failure_hints:
            hints.extend(failure_hints)
        else:
            hints.append(
                "Extract it so that <native>/third_party/halide/lib/ holds Halide.lib "
                "(Windows) or libHalide.a (POSIX), then re-run."
            )
        fail(
            f"download of {os.path.basename(dest)} failed: {e}",
            hints=hints,
        )
    finally:
        socket.setdefaulttimeout(old_timeout)


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def macho_uuid_of(path):
    """The Mach-O LC_UUID build identifier of `path`, or None if unavailable.

    Only meaningful for Mach-O members (macOS .dylib). Returns None rather
    than raising when `dwarfdump` is missing or the file carries no UUID load
    command (e.g. on a non-macOS host running this script), so pinning stays
    optional and never blocks a build on platforms this field does not apply
    to. Consumed by scripts/ci/assertions.py's H-DECODER-HASH stage 3 as the
    reference identifier for files a legitimate re-sign has changed the bytes
    of (see ceyx_release_pin.json's _comment for the full rationale)."""
    if shutil.which("dwarfdump") is None:
        return None
    try:
        proc = subprocess.run(
            ["dwarfdump", "--uuid", str(path)],
            capture_output=True, text=True, check=False, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
    except OSError:
        return None
    # A nonzero exit disowns whatever UUID-shaped text it printed: never let the
    # pin writer record an identifier dwarfdump itself failed to produce.
    if proc.returncode != 0:
        return None
    from ci.binfmt import parse_dwarfdump_uuid  # lazy: --help must not need the ci package

    return parse_dwarfdump_uuid(proc.stdout)


def _skip_doc(name):
    # Doxygen HTML under share/doc/ has MAX_PATH-busting filenames on Windows
    # and is not needed by the build.
    return "/share/doc/" in name.replace("\\", "/").lower()


def extract_archive(archive, ext, stage_dir):
    skipped = 0
    try:
        if ext == "zip":
            # zipfile.extract sanitises traversal, so no zip-slip guard is needed.
            with zipfile.ZipFile(archive) as zf:
                for name in zf.namelist():
                    if _skip_doc(name):
                        skipped += 1
                        continue
                    zf.extract(name, stage_dir)
        else:
            with tarfile.open(archive, "r:gz") as tf:
                for member in tf.getmembers():
                    if _skip_doc(member.name):
                        skipped += 1
                        continue
                    tf.extract(member, stage_dir)
    except (zipfile.BadZipFile, tarfile.TarError, OSError, EOFError) as e:
        # A truncated-but-complete-looking archive used to escape as a traceback.
        fail(
            f"{archive} could not be extracted: {e}",
            hints=["Delete the partial download and re-run; the archive is corrupt."],
        )
    if skipped:
        step(f"skipped {skipped} doc entries under share/doc/ (not needed for the build)")


def halide_present(halide_dir):
    return (halide_dir / "lib" / "Halide.lib").exists() or (halide_dir / "lib" / "libHalide.a").exists()


def ensure_halide(native_dir, expected_sha256=None):
    halide_dir = native_dir / "third_party" / "halide"
    asset, url, ext, pinned = halide_asset()
    expected_sha256 = expected_sha256 or pinned

    if halide_present(halide_dir):
        # The VERSION stamp this script writes is now read back: a leftover
        # Halide from another version/platform has a lib/ that satisfies the
        # existence check and would otherwise be accepted silently.
        stamp = halide_dir / "VERSION"
        stamped = stamp.read_text(encoding="utf-8", errors="replace") if stamp.exists() else ""
        if f"asset: {asset}" in stamped:
            ok(f"already present: {halide_dir} ({asset})")
        elif not stamped:
            warn(f"{halide_dir} has no VERSION stamp - cannot confirm it is {asset}. Using it as-is.")
        else:
            fail(
                f"{halide_dir} holds a different Halide distribution than this build expects.",
                hints=[
                    f"expected asset: {asset}",
                    "found: " + " / ".join(l for l in stamped.splitlines() if l.startswith("asset:")),
                    f"Delete {halide_dir} and re-run to fetch the pinned distribution.",
                ],
            )
        return

    with tempfile.TemporaryDirectory(prefix="halide21_") as tmp:
        tmp = Path(tmp)
        archive = tmp / asset
        download_with_progress(url, str(archive))

        # Verified after download and BEFORE extraction: a substituted archive
        # must never reach the extractor.
        observed = sha256_of(archive)
        if expected_sha256:
            if observed.lower() != expected_sha256.lower():
                # Quarantine rather than leave it where a later run could adopt it.
                quarantine = archive.with_suffix(archive.suffix + ".REJECTED")
                try:
                    archive.rename(quarantine)
                except OSError:
                    quarantine = archive
                fail(
                    f"{asset} sha256 MISMATCH - refusing to extract it.",
                    hints=[
                        f"expected: {expected_sha256}",
                        f"observed: {observed}",
                        f"quarantined at: {quarantine} (deleted with the temp dir on exit)",
                        "The release asset was replaced, or the download is corrupt. Do not "
                        "build with it. Re-run; if it mismatches again, the asset changed "
                        "upstream and HALIDE_SHA256 must be re-derived deliberately.",
                    ],
                )
            ok(f"sha256 verified: {observed}")
        else:
            # ponytail: reachable only on a host/arch with no pinned digest.
            # Upgrade path: add the digest to HALIDE_SHA256 from the release API.
            warn(f"no pinned sha256 for {asset} - integrity UNVERIFIED. observed: {observed}")

        stage_dir = tmp / "x"
        stage_dir.mkdir(parents=True, exist_ok=True)
        extract_archive(archive, ext, stage_dir)

        tops = [p for p in stage_dir.iterdir() if p.is_dir()]
        if len(tops) != 1:
            fail(
                f"unexpected archive layout in {asset}: {len(tops)} top-level folders "
                f"({[p.name for p in tops]}) - expected exactly one."
            )
        top = tops[0]

        halide_dir.mkdir(parents=True, exist_ok=True)
        for item in top.iterdir():
            dest = halide_dir / item.name
            if item.is_dir():
                shutil.copytree(item, dest, dirs_exist_ok=True)
            else:
                shutil.copy2(item, dest)

        # The v21.0.0 Windows asset nests the .lib under lib\Release\
        # (multi-config layout); find_package(Halide) expects lib\Halide.lib.
        nested_lib = halide_dir / "lib" / "Release" / "Halide.lib"
        flat_lib = halide_dir / "lib" / "Halide.lib"
        if nested_lib.exists() and not flat_lib.exists():
            step(f"mirroring {nested_lib} -> {flat_lib}")
            shutil.copy2(nested_lib, flat_lib)

        if not halide_present(halide_dir):
            fail(f"Halide extraction finished but no Halide library is present under {halide_dir}/lib.")

        (halide_dir / "VERSION").write_text(
            f"halide/Halide@v{HALIDE_VERSION}\n"
            f"binary_provenance: vendored from "
            f"https://github.com/halide/Halide/releases/tag/v{HALIDE_VERSION}\n"
            f"asset: {asset}\n"
            f"sha256: {observed}\n"
            "abi_notes: schedule changes break AOT artifacts; bump requires full regen.\n",
            encoding="ascii",
        )
    ok(f"installed: {halide_dir}")


# --------------------------------------------------------------------------
# ceyx prebuilt fetch from a pinned release
# --------------------------------------------------------------------------
def fetch_target_for(target, args=None):
    """Which CEYX_FETCH_SPECS entry a Flutter target consumes (None if none).

    macOS is resolved by the BUILD's target architecture (args.macos_arch),
    never by the host machine running this script - this script already
    supports cross-building macOS for an architecture other than its own
    (MACOS_DEFAULT_ARCH / PL-6), and a host-arch guess would silently fetch
    the wrong slice on exactly that cross-build. There is no universal/fat
    release archive, so --macos-arch universal has no matching entry and
    fails loudly here rather than guessing arm64 or x86_64 on its behalf."""
    if target in ("linux", "windows"):
        # Flutter linux/windows cannot cross-compile, so the build arch IS the
        # host arch. The selector is explicit (--desktop-arch, rendered from
        # targets.py build_flags like macos-x64's --macos-arch) and a mismatch
        # with the host fails loudly instead of fetching a wrong-arch prebuilt.
        # Default x86_64 keeps every pre-existing x64 leg's argv unchanged.
        arch = getattr(args, "desktop_arch", None) or "x86_64"
        if arch != host_arch():
            fail(
                f"--desktop-arch {arch} does not match this host ({host_arch()}): "
                f"Flutter {target} cannot cross-compile.",
                hints=["Run on a native runner of the target architecture."],
            )
        if arch == "x86_64":
            return target
        key = f"{target}-{arch}"
        if key not in CEYX_FETCH_SPECS:
            # ROUND 2: add CEYX_FETCH_SPECS["linux-arm64"/"windows-arm64"] once
            # the ceyx release's asset/member names exist, plus the pin entries.
            fail(
                f"no CEYX_FETCH_SPECS entry for {key!r} yet.",
                hints=["The arm64 ceyx asset names are not published/pinned yet."],
            )
        return key
    if target == "macos":
        arch = getattr(args, "macos_arch", None)
        if arch == "universal":
            fail(
                "the ceyx fetch path does not support --macos-arch universal "
                "- no single release archive contains both slices.",
                hints=["Pass --macos-arch arm64 or --macos-arch x86_64 to "
                       "fetch a matching prebuilt, or --native always to "
                       "compile a universal build locally."],
            )
        if arch not in ("arm64", "x86_64"):
            fail(
                f"cannot resolve which macOS ceyx release asset to fetch: "
                f"--macos-arch is {arch!r}.",
                hints=["Expected 'arm64' or 'x86_64'."],
            )
        return f"macos-{arch}"
    if target in ("android", "android-apk", "android-aab"):
        # arm64-v8a keeps the pin key "android"; other ABIs are
        # "android-<arch>". A multi-ABI build (no --android-arch) gets arm64.
        arch = getattr(args, "android_arch", None) or "arm64"
        return "android" if arch == "arm64" else f"android-{arch}"
    return None


def load_ceyx_pin():
    """The committed pin: {tag, lock:{asset,sha256}, assets:{entry:{archive,
    sha256}}}. Returns (tag, assets, lock). Fails loudly if the file is missing
    or malformed - a build must never fall back to an unpinned fetch by
    accident."""
    if not CEYX_PIN_PATH.exists():
        fail(
            f"the ceyx release pin {CEYX_PIN_PATH} is missing.",
            hints=["This file records the pinned tag and per-asset sha256.",
                   "Restore it from version control, or regenerate it with "
                   "`python3 scripts/build_apps.py --ceyx-release latest`."],
        )
    try:
        data = json.loads(CEYX_PIN_PATH.read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        fail(f"could not parse the ceyx release pin {CEYX_PIN_PATH}: {e}")
    tag = data.get("tag")
    assets = data.get("assets")
    if not tag or not isinstance(assets, dict):
        fail(f"{CEYX_PIN_PATH} is missing a 'tag' or 'assets' section.")
    lock = data.get("lock")
    if not isinstance(lock, dict) or not lock.get("asset") or not lock.get("sha256"):
        fail(
            f"{CEYX_PIN_PATH} is missing a 'lock' section with an asset + sha256.",
            hints=[
                "Every release now ships artifacts.lock; its own digest is pinned "
                "so the cross-check cannot be satisfied by a substituted lock.",
                "Re-derive it with: python3 scripts/build_apps.py "
                "--ceyx-release latest",
            ],
        )
    for plat, entry in assets.items():
        if not isinstance(entry, dict):
            fail(f"{CEYX_PIN_PATH} entry for '{plat}' is not an object.")
        if "archive" not in entry:
            fail(
                f"{CEYX_PIN_PATH} entry for '{plat}' uses the retired "
                "per-file asset shape (no 'archive').",
                hints=[
                    "Upstream now publishes one .tar.gz per component/platform; "
                    "each entry pins a single 'archive' + its sha256, plus the "
                    "digest of every library extracted from it.",
                    "Re-derive it with: python3 scripts/build_apps.py "
                    "--ceyx-release latest",
                ],
            )
        if not entry.get("archive") or not entry.get("sha256"):
            fail(
                f"{CEYX_PIN_PATH} '{plat}' has no archive or sha256: {entry}",
                hints=["An unpinned fetch is refused: the sha256 is the only "
                       "control over which bytes reach the build."],
            )
        # The extracted-library records stay in the pin (key 'libraries') even
        # though the ARCHIVE digest is what gates the download: scripts/ci/
        # assertions.py reads them as data (H-DECODER-DEPS / H-DECODER-HASH),
        # so the packaged artefact is checked against the same file a build is.
        libs = entry.get("libraries")
        if not isinstance(libs, list) or not libs:
            fail(f"{CEYX_PIN_PATH} '{plat}' has no 'libraries' records for the "
                 "files extracted from its archive.")
        for lib in libs:
            if not lib.get("member") or not lib.get("artifact") or not lib.get("sha256"):
                fail(f"{CEYX_PIN_PATH} '{plat}' library record needs member, "
                     f"artifact and sha256: {lib}")
        # "placed" (WI-15 S-H3) mirrors CEYX_FETCH_SPECS[ft]["place"]: whether
        # build_apps.py copies this asset's extracted libraries into a
        # plugin/<platform> tree it owns. "not_placed_reason" is the one-line
        # reason and must be present (non-empty) exactly when placed is False;
        # for placed=True it is either absent or null, never a value that
        # disagrees with "placed" (single writer: update_ceyx_pin_latest).
        placed = entry.get("placed")
        if not isinstance(placed, bool):
            fail(
                f"{CEYX_PIN_PATH} '{plat}' is missing a boolean 'placed' field.",
                hints=["Every asset entry must declare whether build_apps.py "
                       "places it; re-derive with --ceyx-release latest."],
            )
        reason = entry.get("not_placed_reason")
        if placed:
            if reason:
                fail(
                    f"{CEYX_PIN_PATH} '{plat}' has placed=true but also a "
                    f"'not_placed_reason' ({reason!r}) - the two disagree.",
                )
        else:
            if not reason or not isinstance(reason, str):
                fail(
                    f"{CEYX_PIN_PATH} '{plat}' has placed=false but no "
                    "non-empty 'not_placed_reason'.",
                    hints=["Add a one-line reason explaining why this asset "
                           "is verified but not placed."],
                )
    return tag, assets, lock


def ceyx_asset_url(tag, asset):
    # A public repo's release assets download without a token and WITHOUT
    # touching the rate-limited GitHub API - the anonymous 60 req/hr/IP limit is
    # shared across CI runners, so a pinned build must never depend on it.
    return f"https://github.com/{CEYX_REPO}/releases/download/{tag}/{asset}"


def ceyx_cache_dir(layout, tag):
    # Cached under the gitignored build/ tree, keyed by tag so a new pin never
    # collides with an old download. Invalidation is by content: every use
    # re-checks the sha256, so a stale or truncated cache entry is re-downloaded
    # rather than trusted.
    return layout.halcyon / "build" / "ceyx-release-cache" / tag


def fetch_ceyx_asset(tag, asset, expected_sha256, layout):
    """Return a path to the verified asset bytes, downloading (and caching) as
    needed. A sha256 mismatch fails the build loudly with expected vs actual."""
    cache_dir = ceyx_cache_dir(layout, tag)
    cache_dir.mkdir(parents=True, exist_ok=True)
    cached = cache_dir / asset

    if cached.exists():
        observed = sha256_of(cached)
        if observed.lower() == expected_sha256.lower():
            ok(f"cache hit: {cached} (sha256 verified)")
            return cached
        warn(f"cached {asset} sha256 mismatch - re-downloading (was {observed}).")

    url = ceyx_asset_url(tag, asset)
    tmp = cache_dir / (asset + ".part")
    old_timeout = socket.getdefaulttimeout()
    socket.setdefaulttimeout(60)
    try:
        download_with_progress(
            url,
            str(tmp),
            failure_hints=[
                f"Place the file at {cached} yourself, matching the pinned sha256 in "
                "scripts/ceyx_release_pin.json, then re-run.",
            ],
        )
    finally:
        socket.setdefaulttimeout(old_timeout)

    observed = sha256_of(tmp)
    if observed.lower() != expected_sha256.lower():
        quarantine = tmp.with_suffix(tmp.suffix + ".REJECTED")
        try:
            tmp.rename(quarantine)
        except OSError:
            quarantine = tmp
        fail(
            f"ceyx asset {asset} sha256 MISMATCH - refusing to use it.",
            hints=[
                f"expected: {expected_sha256}",
                f"observed: {observed}",
                f"quarantined at: {quarantine}",
                f"The pinned release {tag} was re-uploaded, or the download is "
                "corrupt. Delete the quarantined file and re-run; if it "
                "mismatches again the asset changed upstream and the pin in "
                f"{CEYX_PIN_PATH.name} must be re-derived deliberately "
                "(--ceyx-release latest).",
            ],
        )
    tmp.replace(cached)
    ok(f"downloaded and sha256-verified: {cached}")
    return cached


def _ceyx_stale_members(ft, layout):
    """Per-artifact staleness for fetch-target `ft`'s ALREADY-PRESENT members:
    returns a list of (artifact, observed, expected) tuples for every member
    whose on-disk sha256 disagrees with the pin. Empty means either every
    present member matches the pin, or the pin has no per-artifact digests
    for this fetch-target/artifact (degrades to a warning, not staleness -
    see below). Callers must check member EXISTENCE separately; this
    function assumes the caller already handled the absent case, and it is
    itself network-free so it stays safe to call from --check and from the
    --ceyx-check-pin preflight alike (2026-09-12, S-A2/S-A4)."""
    spec = CEYX_FETCH_SPECS[ft]
    dest_dir = layout.decoder / spec["dest"]
    try:
        _tag, assets, _lock = load_ceyx_pin()
    except SystemExit:
        raise
    entry = assets.get(ft) if isinstance(assets, dict) else None
    libraries = entry.get("libraries") if isinstance(entry, dict) else None
    if not isinstance(libraries, list) or not libraries:
        warn(f"ceyx pin has no per-artifact digests for '{ft}'; skipping the "
             "checksum-mismatch check for this fetch-target (falling back to "
             "absent-only staleness detection).")
        return []
    digest_by_artifact = {
        lib["artifact"]: lib["sha256"]
        for lib in libraries
        if isinstance(lib, dict) and "artifact" in lib and "sha256" in lib
    }
    stale = []
    for m in spec["members"]:
        artifact = m["artifact"]
        path = dest_dir / artifact
        if not path.exists():
            continue
        expected = digest_by_artifact.get(artifact)
        if expected is None:
            warn(f"ceyx pin has no digest for '{artifact}' under '{ft}'; "
                 "skipping the checksum-mismatch check for this artifact.")
            continue
        observed = sha256_of(path)
        if observed != expected:
            stale.append((artifact, observed, expected))
    return stale


def ceyx_fetch_is_due(ft, layout, args):
    """Whether to obtain the prebuilt library for fetch-target `ft` from the
    release. Precedence, documented so it is not emergent:
      * --fetch-native  -> always fetch and OVERWRITE (explicit force).
      * --native always -> an explicit local-compile request wins over
                           auto-fetch, but if a present local artifact is
                           checksum-stale against the pin the user is WARNED
                           (never silently) that the library they are about
                           to compile over is not the pinned one (S-A2,
                           2026-09-12) - the return is still False.
      * auto (default)  -> fetch when the destination library is ABSENT, or
                           when a PRESENT destination library's sha256 no
                           longer matches the pin (stale/corrupt local file -
                           see win-parity-plan.md P4a). A checksum-mismatched
                           local library must never be silently consumed by a
                           build; pass --fetch-native to force the download
                           unconditionally instead.
    The runbook S4 colour gate is NOT consulted here: it gates LOCALLY COMPILED
    libraries, and a fetched prebuilt is not compiled on this host. Its integrity
    control is the pinned per-asset sha256 instead - the same trust model as the
    committed libraries it replaces."""
    if args.fetch_native:
        return True
    # ANY missing artifact makes the fetch due (when not --native always).
    # Checking only the decoder would report "nothing to do" on every
    # checkout that predates the HEIF rollout -- they have
    # dng_decoder_native.dll and neither of its two dependency DLLs -- and
    # then ship an application that cannot load its decoder at all.
    spec = CEYX_FETCH_SPECS[ft]
    dest_dir = layout.decoder / spec["dest"]
    missing = any(not (dest_dir / m["artifact"]).exists() for m in spec["members"])
    stale = _ceyx_stale_members(ft, layout)
    if args.native == "always":
        # An explicit local-compile request wins over auto-fetch, but the
        # user must be told the on-disk library is NOT the pinned one (S-A2)
        # - the digest comparison above already ran before this early return.
        for artifact, observed, expected in stale:
            warn(f"CEYX-PIN-MISMATCH (fetch refused under --native always): "
                 f"{artifact} on-disk {observed} != pinned {expected}")
        return False
    if missing:
        return True
    # All members present. A checksum-mismatched local library (stale build,
    # hand-edited, partially corrupted) must never be silently consumed.
    for artifact, observed, expected in stale:
        warn(f"CEYX-PIN-MISMATCH: {artifact} sha256 differs from the pin "
             f"- refetching (on-disk {observed} != pinned {expected}) "
             "(use --native always to keep a locally built library)")
    return bool(stale)


def _ceyx_pin_digest_by_artifact(assets, ft):
    entry = assets.get(ft) if isinstance(assets, dict) else None
    libraries = entry.get("libraries") if isinstance(entry, dict) else None
    return {
        lib["artifact"]: lib["sha256"]
        for lib in (libraries or [])
        if isinstance(lib, dict) and "artifact" in lib and "sha256" in lib
    }


def ceyx_check_pin(layout):
    """S-A4: network-free digest preflight over every CEYX_FETCH_SPECS member
    that has a placement destination. Prints one PIN-* line per artifact plus
    a PIN-SUMMARY, and returns True iff there was at least one GENUINE
    mismatch (the caller decides the exit code). Reuses _ceyx_stale_members()
    so the preflight and the fetch gate (ceyx_fetch_is_due) can never drift
    into two different notions of "stale" - the same "one instrument, two
    readers" discipline assertions.py _check_symbol() applies to check_symbol.
    PIN-ABSENT is printed but is NOT treated as a mismatch: Linux legitimately
    ships only a .gitkeep locally until fetched, and "assertion skipped must
    be visible" is satisfied by printing the line, not by failing the run
    over it.

    OTHER-ARCH (2026-09-12 fix, reviewer-mandated): macos-arm64 and
    macos-x86_64 share ONE on-disk path per artifact (dng_ffi_artifacts.json
    documents this - only one architecture's bytes can be on disk at a
    time). Before this fix, whichever arch was NOT currently staged always
    read PIN-MISMATCH against its own pin entry, even though the on-disk
    bytes were legitimately the OTHER arch's pinned bytes - making a clean,
    single-arch-fetched tree unable to ever report RC=0. A stale artifact
    whose observed digest matches ANOTHER fetch-target sharing the same
    physical path is reclassified from PIN-MISMATCH to OTHER-ARCH: visible
    (never silent) and NOT counted in `mismatched`. A stale artifact matching
    NO sibling group's pin at all is still a genuine PIN-MISMATCH."""
    _tag, assets, _lock = load_ceyx_pin()

    # Map each physical path to every (ft, artifact) pair that names it, so a
    # mismatch on one ft can be checked against every sibling sharing the path.
    path_groups = {}
    for ft, spec in CEYX_FETCH_SPECS.items():
        if spec.get("dest") is None:
            continue
        dest_dir = layout.decoder / spec["dest"]
        for m in spec["members"]:
            path_groups.setdefault(dest_dir / m["artifact"], []).append((ft, m["artifact"]))

    checked = mismatched = absent = uncovered = other_arch = 0
    for ft, spec in sorted(CEYX_FETCH_SPECS.items()):
        if spec.get("dest") is None:
            continue
        dest_dir = layout.decoder / spec["dest"]
        stale_by_artifact = {a: (o, e) for a, o, e in _ceyx_stale_members(ft, layout)}
        digest_by_artifact = _ceyx_pin_digest_by_artifact(assets, ft)
        for m in spec["members"]:
            artifact = m["artifact"]
            checked += 1
            path = dest_dir / artifact
            if not path.exists():
                print(f"PIN-ABSENT {ft}/{artifact}")
                absent += 1
                continue
            if artifact in stale_by_artifact:
                observed, expected = stale_by_artifact[artifact]
                sibling_match = False
                for sib_ft, sib_artifact in path_groups.get(path, []):
                    if sib_ft == ft:
                        continue
                    sib_expected = _ceyx_pin_digest_by_artifact(assets, sib_ft).get(sib_artifact)
                    if sib_expected is not None and sib_expected == observed:
                        sibling_match = True
                        break
                if sibling_match:
                    print(f"OTHER-ARCH {ft}/{artifact} on-disk {observed} matches a "
                          "different pinned group sharing this path")
                    other_arch += 1
                else:
                    print(f"PIN-MISMATCH {ft}/{artifact} on-disk {observed} != pinned {expected}")
                    mismatched += 1
                continue
            if artifact not in digest_by_artifact:
                print(f"PIN-UNCOVERED {ft}/{artifact}")
                uncovered += 1
                continue
            observed = sha256_of(path)
            print(f"PIN-OK {ft}/{artifact} {observed[:12]}...")
    print(f"PIN-SUMMARY checked={checked} mismatched={mismatched} "
          f"absent={absent} uncovered={uncovered} other_arch={other_arch}")
    return mismatched > 0


def fetch_ceyx_lock(tag, layout, expected_sha256):
    """Download the release's artifacts.lock (itself sha256-pinned) and return
    its {asset: {sha256, size}} mapping."""
    path = fetch_ceyx_asset(tag, CEYX_LOCK_ASSET, expected_sha256, layout)
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        fail(f"could not parse the ceyx {CEYX_LOCK_ASSET} of release {tag}: {e}")
    entries = data.get("assets")
    if not isinstance(entries, dict) or not entries:
        fail(f"the ceyx {CEYX_LOCK_ASSET} of release {tag} has no 'assets' map.")
    return entries


def ceyx_lock_crosscheck(lock, asset, pinned_sha256, tag):
    """Both records must agree. The pin says which bytes this repo reviewed; the
    lock says which bytes the release claims to have published. Checking only
    one of them lets a re-upload that also rewrote that one record pass."""
    entry = lock.get(asset)
    if not isinstance(entry, dict) or not entry.get("sha256"):
        fail(
            f"{asset} is not covered by {CEYX_LOCK_ASSET} of release {tag}.",
            hints=["Every published archive must appear in the lock; an asset "
                   "outside it has no upstream provenance record.",
                   f"Assets in the lock: {', '.join(sorted(lock))}"],
        )
    if entry["sha256"].lower() != pinned_sha256.lower():
        fail(
            f"{asset}: pin and {CEYX_LOCK_ASSET} DISAGREE - refusing the fetch.",
            hints=[f"pin  ({CEYX_PIN_PATH.name}): {pinned_sha256}",
                   f"lock ({tag}):               {entry['sha256']}",
                   "The release was re-published after the pin was reviewed. "
                   "Re-derive the pin deliberately (--ceyx-release latest) and "
                   "review the diff."],
        )


def extract_ceyx_archive(archive_path, members, dest_dir, atomic_group=False,
                         pinned_digests=None):
    """Extract exactly `members` from a verified .tar.gz into dest_dir under
    their `artifact` names. Returns the list of written Paths.

    Every member must be present and the written count must equal the requested
    count: that is what makes an atomic group atomic - a Windows install that
    got the decoder but not heif.dll fails at DynamicLibrary.open with an error
    naming only the decoder, so a partial extraction must never be accepted."""
    dest_dir.mkdir(parents=True, exist_ok=True)
    written = []
    with tarfile.open(archive_path, "r:gz") as tf:
        names = set(tf.getnames())
        missing = [m["member"] for m in members if m["member"] not in names]
        if missing:
            fail(
                f"{archive_path.name} is missing expected member(s): "
                + ", ".join(missing),
                hints=["The upstream archive layout changed; CEYX_FETCH_SPECS "
                       "in this script must be updated deliberately.",
                       f"Archive contains: {', '.join(sorted(names)[:20])}"],
            )
        # Loud unpinned-member guard (2026-09-05, R3-T1b/webp-fetch-gap
        # incident): CEYX_FETCH_SPECS is a hand-maintained, fixed member
        # list. A prior campaign build's macos-arm64 decoder gained a
        # dynamic dependency on four webp-family dylibs that this list did
        # not name; had that archive been fetched, the 4 extra dylibs would
        # have been silently absent from the placed set with no error at
        # all - the exact "6-of-10 files" failure mode this guard exists to
        # convert into a hard stop. Any native-library member the archive
        # carries but the spec does not name is refused here, rather than
        # discovered later as a dlopen failure on a clean machine.
        expected_names = {m["member"] for m in members}
        native_exts = (".dylib", ".so", ".dll")
        unpinned = sorted(
            n for n in names
            if n not in expected_names and n.lower().endswith(native_exts)
        )
        if unpinned:
            fail(
                f"{archive_path.name} carries native librar{'y' if len(unpinned) == 1 else 'ies'} "
                f"not named in CEYX_FETCH_SPECS: {', '.join(unpinned)}",
                hints=["The archive's own dependency closure grew (e.g. a new "
                       "dynamically-linked third-party library) but this "
                       "script's fixed member list was not updated to match - "
                       "a partial, silently-incomplete fetch would otherwise "
                       "ship a decoder missing part of its own runtime "
                       "dependency closure.",
                       "Add the missing member(s) to CEYX_FETCH_SPECS for "
                       f"this platform, then re-run.",
                       f"Archive contains: {', '.join(sorted(names)[:20])}"],
            )
        for m in members:
            src = tf.extractfile(m["member"])
            if src is None:
                fail(f"{archive_path.name}: '{m['member']}' is not a regular file.")
            out = dest_dir / m["artifact"]
            with src, open(out, "wb") as fh:
                shutil.copyfileobj(src, fh)
            written.append(out)

    if len(written) != len(members):
        fail(f"{archive_path.name}: extracted {len(written)} of {len(members)} "
             "requested members.")
    if pinned_digests:
        # Defence in depth: the archive digest already gated the download, but
        # the pin also records each extracted file, and those records are what
        # scripts/ci/assertions.py measures the packaged app against. If the two
        # ever drift the build must stop here, not ship a library the CI gate
        # will then judge with a stale expectation.
        for out in written:
            expected = pinned_digests.get(out.name)
            if not expected:
                continue
            observed = sha256_of(out)
            if observed.lower() != expected.lower():
                fail(
                    f"{archive_path.name}: extracted {out.name} sha256 MISMATCH.",
                    hints=[f"expected (pin): {expected}",
                           f"observed:       {observed}",
                           "Re-derive the pin with --ceyx-release latest and "
                           "review the diff."],
                )
    present = [p for p in written if p.exists()]
    if len(present) != len(members):
        fail(
            f"{archive_path.name}: only {len(present)} of {len(members)} files "
            f"exist in {dest_dir} after extraction"
            + (" - this is an ATOMIC GROUP and must arrive complete." if atomic_group else "."),
        )
    return written


def fetch_ceyx_library(ft, layout):
    """Download the pinned release ARCHIVE for `ft`, verify its sha256 against
    both the pin and the release's artifacts.lock, extract the members and place
    them at the plugin's expected paths. Returns the list of placed Paths."""
    spec = CEYX_FETCH_SPECS[ft]
    tag, assets, lock_pin = load_ceyx_pin()
    if ft not in assets:
        fail(f"{CEYX_PIN_PATH.name} has no '{ft}' asset entry - cannot fetch.")
    entry = assets[ft]
    archive = entry["archive"]
    sha256 = entry["sha256"]
    if archive != spec["archive"]:
        fail(
            f"{CEYX_PIN_PATH.name} pins '{archive}' for '{ft}' but this script "
            f"expects '{spec['archive']}'.",
            hints=["Pin and CEYX_FETCH_SPECS must name the same asset; "
                   "re-derive the pin with --ceyx-release latest."],
        )

    phase(f"Phase 1: fetch ceyx prebuilt ({ft}) from release {tag}")
    dest_dir = layout.decoder / spec["dest"]
    if not dest_dir.parent.exists():
        fail(
            f"{dest_dir.parent} does not exist - this ceyx checkout has no "
            f"{spec['dest'].parts[1]} plugin folder, so the fetched libraries "
            "would be placed where nothing reads them.",
        )

    lock = fetch_ceyx_lock(tag, layout, lock_pin["sha256"])
    ceyx_lock_crosscheck(lock, archive, sha256, tag)
    step(f"lock:   {CEYX_LOCK_ASSET} agrees with the pin for {archive}")

    verified = fetch_ceyx_asset(tag, archive, sha256, layout)
    placed_paths = extract_ceyx_archive(
        verified, spec["members"], dest_dir,
        atomic_group=spec.get("atomic_group", False),
        pinned_digests={lib["artifact"]: lib["sha256"]
                        for lib in entry["libraries"]})
    step(f"archive: {archive}")
    step(f"sha256:  {sha256}  (pinned, lock-cross-checked, verified)")
    for m in spec["members"]:
        step(f"member:  {m['member']}  ->  {m['artifact']}")

    ok(f"placed {len(placed_paths)} librar{'y' if len(placed_paths) == 1 else 'ies'}: "
       + ", ".join(p.name for p in placed_paths))
    return placed_paths


def resolve_latest_ceyx_release():
    """Resolve the newest ceyx release via the GitHub API. Only reached on the
    explicit --ceyx-release latest opt-in, never on a pinned build."""
    url = f"https://api.github.com/repos/{CEYX_REPO}/releases/latest"
    req = urllib.request.Request(
        url, headers={"Accept": "application/vnd.github+json",
                      "User-Agent": "halcyon-build_apps"})
    old_timeout = socket.getdefaulttimeout()
    socket.setdefaulttimeout(60)
    try:
        with urllib.request.urlopen(req) as resp:
            data = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        fail(
            f"GitHub API returned HTTP {e.code} resolving the latest ceyx release.",
            hints=["403 usually means the anonymous 60 req/hr/IP rate limit was "
                   "hit - wait and retry, or set up an authenticated request.",
                   "This is why NORMAL builds are pinned and never call the API."],
        )
    except (urllib.error.URLError, OSError) as e:
        fail(f"could not reach the GitHub API: {e}",
             hints=["Check network connectivity; --ceyx-release latest needs it."])
    finally:
        socket.setdefaulttimeout(old_timeout)
    tag = data.get("tag_name")
    if not tag:
        fail("the GitHub API response has no tag_name for the latest release.")
    return tag


def _archive_library_members(archive_path, extensions):
    """Real member names inside `archive_path` (a .tar.gz), basename-only,
    filtered to `extensions` (lowercase suffixes, e.g. (".dll",)). Used by
    step 15.4's S-H2 check to compare what the archive ACTUALLY contains
    against what CEYX_FETCH_SPECS/the pin claim it contains."""
    with tarfile.open(archive_path, "r:gz") as tf:
        return [
            os.path.basename(n) for n in tf.getnames()
            if n.lower().endswith(extensions)
        ]


def _member_set_equal(pin_members, archive_members):
    """S-H2's literal check: the pin's member artifact names and the
    archive's real member names, as sets, are equal. Factored out of
    update_ceyx_pin_latest so it is unit-testable without a network
    download - extract_ceyx_archive's own "missing expected member(s)" /
    "unpinned native library" guards already make this False unreachable on
    a real --ceyx-release run (they fail first), so red/green for this
    helper is proven by a unit test, not a live CLI run."""
    return sorted(pin_members) == sorted(archive_members)


def download_ceyx_release_asset(layout, tag, asset):
    """(path, sha256) of `asset` in the per-tag cache, downloading only when absent.

    The cache build/ceyx-release-cache/<tag>/ is TRUSTED: files there are only
    ever produced by this function's atomic .part -> os.replace, so a present
    file is complete and is reused, and its sha256 is what gets pinned. A
    hand-placed or corrupt file would therefore be pinned unchecked - delete
    the tag's cache dir to force a fresh download."""
    cache_dir = ceyx_cache_dir(layout, tag)
    cache_dir.mkdir(parents=True, exist_ok=True)
    dest = cache_dir / asset
    if dest.exists():  # only ever created by the atomic rename below, so complete
        ok(f"cache hit: {dest}")
        return dest, sha256_of(dest)
    tmp = cache_dir / (asset + ".part")
    old_timeout = socket.getdefaulttimeout()
    socket.setdefaulttimeout(60)
    try:
        download_with_progress(
            ceyx_asset_url(tag, asset),
            str(tmp),
            failure_hints=[f"Place the file at {dest} yourself, then re-run."],
        )
    finally:
        socket.setdefaulttimeout(old_timeout)
    os.replace(tmp, dest)
    return dest, sha256_of(dest)


def update_ceyx_pin_latest(layout, tag=None):
    """--ceyx-release latest|<tag>: resolve the release, download every archive
    this script consumes, record their real sha256 (plus artifacts.lock's own
    digest, plus a digest per extracted library) in the pin file, and STOP. It
    never builds against the unpinned version - the maintainer reviews and
    commits the rewritten pin, then a normal (pinned) build consumes it.

    An explicit tag is accepted because the API's "latest" is a MUTABLE GitHub
    flag, not the newest tag: it can point at an older release than the one the
    maintainer means to pin (observed 2026-08-31 - the API reported v0.1.5 while
    v0.1.6 was published and not a prerelease)."""
    if tag:
        phase(f"ceyx pin update: explicit release {tag}")
    else:
        phase("ceyx pin update: resolving the latest release")
        tag = resolve_latest_ceyx_release()
    ok(f"target release: {tag}")

    def download_asset(asset):
        return download_ceyx_release_asset(layout, tag, asset)

    # The lock is recorded first: its own digest is pinned so that the
    # cross-check on a later build cannot be satisfied by a substituted lock.
    lock_path, lock_digest = download_asset(CEYX_LOCK_ASSET)
    ok(f"{CEYX_LOCK_ASSET}  sha256 {lock_digest}")
    try:
        lock_entries = json.loads(lock_path.read_text(encoding="utf-8")).get("assets", {})
    except (OSError, ValueError) as e:
        fail(f"could not parse the downloaded {CEYX_LOCK_ASSET}: {e}")

    new_assets = {}
    for ft, spec in sorted(CEYX_FETCH_SPECS.items()):
        archive = spec["archive"]
        archive_path, digest = download_asset(archive)
        ok(f"{ft}: {archive}  sha256 {digest}")
        # Record only what the release's own provenance file also vouches for:
        # an archive absent from the lock, or disagreeing with it, must not be
        # written into the pin as if it were reviewed.
        entry = lock_entries.get(archive)
        if not isinstance(entry, dict) or not entry.get("sha256"):
            fail(f"{archive} is absent from {CEYX_LOCK_ASSET} of {tag} - "
                 "refusing to pin an asset with no upstream provenance record.",
                 hints=[f"lock covers: {', '.join(sorted(lock_entries))}"])
        if entry["sha256"].lower() != digest.lower():
            fail(f"{archive}: downloaded bytes disagree with {CEYX_LOCK_ASSET}.",
                 hints=[f"downloaded: {digest}", f"lock:       {entry['sha256']}"])
        # Record each extracted library too: the archive digest gates the
        # download, these gate the files that actually reach the app (and are
        # read as data by scripts/ci/assertions.py).
        staging = ceyx_cache_dir(layout, tag) / "pin-extract" / ft
        extracted = extract_ceyx_archive(
            archive_path, spec["members"], staging,
            atomic_group=spec.get("atomic_group", False))
        # Step 15.4 (S-H2): print the positive record unconditionally - that
        # the gate ran and what it saw - not just fail loudly on mismatch.
        # extract_ceyx_archive's own guards above already turned any real
        # mismatch into a fail() one step earlier, so MEMBER_SET_EQUAL is
        # expected True here on every real run; see _member_set_equal's
        # docstring for how the False path is exercised (unit test).
        pin_members = sorted(m["artifact"] for m in spec["members"])
        exts = tuple(sorted({Path(m["artifact"]).suffix.lower()
                              for m in spec["members"]}))
        archive_members = sorted(_archive_library_members(archive_path, exts))
        equal = _member_set_equal(pin_members, archive_members)
        step(f"    PIN_MEMBERS({ft})={pin_members}")
        step(f"    ARCHIVE_MEMBERS({ft})={archive_members}")
        step(f"    MEMBER_SET_EQUAL={equal}")
        if not equal:
            fail(
                f"{archive}: pin members and archive members disagree for '{ft}'.",
                hints=[f"PIN_MEMBERS({ft}): {pin_members}",
                       f"ARCHIVE_MEMBERS({ft}): {archive_members}"],
            )
        by_name = {p.name: p for p in extracted}
        libs = []
        for m in spec["members"]:
            member_path = by_name[m["artifact"]]
            d = sha256_of(member_path)
            record = {"member": m["member"], "artifact": m["artifact"],
                      "sha256": d}
            # UUID is optional and only meaningful for Mach-O (.dylib) members:
            # macOS's Xcode-embed step re-signs some of these after fetch,
            # changing their bytes without changing their build identifier.
            # H-DECODER-HASH (scripts/ci/assertions.py) uses this as its stage-3
            # fallback reference when the digest no longer matches.
            if m["artifact"].endswith(".dylib"):
                u = macho_uuid_of(member_path)
                if u:
                    record["uuid"] = u
            step(f"    {m['member']} -> {m['artifact']}  sha256 {d}"
                 + (f"  uuid {record['uuid']}" if "uuid" in record else ""))
            libs.append(record)
        # placed/not_placed_reason (WI-15 S-H3): written FROM CEYX_FETCH_SPECS
        # so the pin and the code cannot disagree (single writer). Omit the
        # key entirely when placed is True - load_ceyx_pin() accepts absent
        # or null there, never a value.
        new_entry = {"archive": archive, "sha256": digest,
                     "placed": bool(spec["place"])}
        if not spec["place"]:
            new_entry["not_placed_reason"] = spec["not_placed_reason"]
        new_entry["libraries"] = libs
        new_assets[ft] = new_entry

    # Preserve the file's comment block; only tag/lock/assets are machine-managed.
    try:
        existing = json.loads(CEYX_PIN_PATH.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        existing = {}
    comment = existing.get("_comment")
    out = {}
    if comment is not None:
        out["_comment"] = comment
    out["tag"] = tag
    out["lock"] = {"asset": CEYX_LOCK_ASSET, "sha256": lock_digest}
    out["assets"] = new_assets
    CEYX_PIN_PATH.write_text(json.dumps(out, indent=2) + "\n", encoding="utf-8")

    print()
    ok(f"rewrote {CEYX_PIN_PATH}")
    step("REVIEW the diff and COMMIT it to update the pin. No build was run:")
    step("--ceyx-release latest only rewrites the pin; a normal pinned build then")
    step("consumes the reviewed version.")

    check_pin_ledger_freshness()


# Three separate re-pin campaigns forgot to update this ledger constant after
# rewriting the pin file, each time only discovered when CI's G-6 selftest
# (scripts/ci/tests/test_policy.py::TestPinFileUntouched) went red. Since
# --ceyx-release latest already stops without building, failing loudly here
# costs nothing and makes every future re-pin self-announcing instead of
# waiting for a CI round-trip to notice.
TEST_POLICY_PATH = (
    Path(__file__).resolve().parent / "ci" / "tests" / "test_policy.py"
)
_PIN_LEDGER_CONST_RE = re.compile(
    r'PIN_FILE_SHA256_REVIEWED\s*=\s*\(\s*["\']([0-9a-fA-F]{64})["\']\s*\)'
    r'|PIN_FILE_SHA256_REVIEWED\s*=\s*["\']([0-9a-fA-F]{64})["\']'
)


def _pin_file_sha256(pin_path=None):
    """Mirrors test_policy.py's TestPinFileUntouched.test_pin_file_untouched
    EXACTLY: read raw bytes, normalize CRLF -> LF, sha256 the result. Do not
    change this without also updating that test - they must always agree."""
    path = pin_path if pin_path is not None else CEYX_PIN_PATH
    raw = path.read_bytes()
    normalized = raw.replace(b"\r\n", b"\n")
    return hashlib.sha256(normalized).hexdigest()


def check_pin_ledger_freshness(pin_path=None, test_policy_path=None):
    """After update_ceyx_pin_latest() rewrites the pin file, verify that
    scripts/ci/tests/test_policy.py's frozen PIN_FILE_SHA256_REVIEWED constant
    (G-6) has been updated to match - READ-ONLY, this never edits
    test_policy.py. Exits with code 3 (distinct from the generic fail()'s 1)
    if the ledger is stale, so this failure mode is identifiable in scripts."""
    pin_path = pin_path if pin_path is not None else CEYX_PIN_PATH
    test_policy_path = (
        test_policy_path if test_policy_path is not None else TEST_POLICY_PATH
    )

    actual = _pin_file_sha256(pin_path)

    if not test_policy_path.is_file():
        print()
        print(f"WARNING: {test_policy_path} not found - cannot verify the "
              f"G-6 pin ledger constant PIN_FILE_SHA256_REVIEWED is fresh.",
              file=sys.stderr)
        print(f"       -> freshly computed pin sha256: {actual}", file=sys.stderr)
        sys.exit(3)

    text = test_policy_path.read_text(encoding="utf-8")
    m = _PIN_LEDGER_CONST_RE.search(text)
    if not m:
        print()
        print(f"WARNING: could not locate PIN_FILE_SHA256_REVIEWED in "
              f"{test_policy_path} - cannot verify the G-6 ledger is fresh.",
              file=sys.stderr)
        print(f"       -> freshly computed pin sha256: {actual}", file=sys.stderr)
        sys.exit(3)
    reviewed = m.group(1) or m.group(2)

    if reviewed.lower() != actual.lower():
        print()
        print("ERROR: the G-6 pin ledger is now STALE.", file=sys.stderr)
        print(f"       {pin_path} was just rewritten and no longer matches "
              f"the frozen PIN_FILE_SHA256_REVIEWED constant.", file=sys.stderr)
        print(f"       -> update PIN_FILE_SHA256_REVIEWED in "
              f"{test_policy_path} to:", file=sys.stderr)
        print(f"       -> {actual}", file=sys.stderr)
        print("       -> (this is the same failure TestPinFileUntouched in "
              "test_policy.py will raise in CI if left stale)", file=sys.stderr)
        sys.exit(3)

    ok(f"G-6 pin ledger constant is fresh (sha256 {actual})")


def verify_ceyx_release(layout, only=None):
    """--ceyx-release verify: exercise the whole consumption path against the
    PINNED release - download, sha256-verify, artifacts.lock cross-check and
    extract every CEYX_FETCH_SPECS entry - WITHOUT writing anything into the
    ceyx checkout. Extraction goes to a staging dir under halcyon build/.

    This exists so the fetch mechanism can be proven end-to-end on any host
    (a macOS box can verify the Linux and Windows archives it will never place),
    instead of only being exercised as a side effect of a platform build."""
    tag, assets, lock_pin = load_ceyx_pin()
    phase(f"ceyx release verify: {tag} (no files placed in the ceyx checkout)")
    lock = fetch_ceyx_lock(tag, layout, lock_pin["sha256"])
    ok(f"{CEYX_LOCK_ASSET} sha256 matches the pin; covers {len(lock)} assets")

    staging = layout.halcyon / "build" / "ceyx-release-verify" / tag
    failures = 0
    checked = []
    for ft, spec in sorted(CEYX_FETCH_SPECS.items()):
        if only and ft not in only:
            continue
        if ft not in assets:
            fail(f"{CEYX_PIN_PATH.name} has no '{ft}' entry - the pin does not "
                 "cover everything this script fetches.")
        entry = assets[ft]
        if entry["archive"] != spec["archive"]:
            fail(f"pin/spec archive mismatch for '{ft}': {entry['archive']} vs "
                 f"{spec['archive']}")
        step(f"--- {ft}: {entry['archive']}")
        ceyx_lock_crosscheck(lock, entry["archive"], entry["sha256"], tag)
        verified = fetch_ceyx_asset(tag, entry["archive"], entry["sha256"], layout)
        written = extract_ceyx_archive(
            verified, spec["members"], staging / ft,
            atomic_group=spec.get("atomic_group", False),
            pinned_digests={lib["artifact"]: lib["sha256"]
                            for lib in entry["libraries"]})
        n_expected = len(spec["members"])
        if len(written) != n_expected:
            failures += 1
        ok(f"{ft}: lock+pin agree, extracted {len(written)}/{n_expected} member(s)"
           + ("  [ATOMIC GROUP]" if spec.get("atomic_group") else ""))
        for p in written:
            step(f"  {p.name}  {p.stat().st_size} bytes")
        checked.append(ft)

    print()
    if failures:
        fail(f"{failures} entr(ies) did not extract the expected member count.")
    ok(f"VERIFIED {len(checked)} entr(ies) against release {tag}: "
       + ", ".join(checked))
    step(f"staging dir (safe to delete): {staging}")
    return checked


# --------------------------------------------------------------------------
# Phase 1: native build
# --------------------------------------------------------------------------
def native_target_for(target):
    """Which NATIVE_SPECS entry a Flutter target needs (None if it has none)."""
    if target in ("android", "android-apk", "android-aab"):
        return "android" if "android" in NATIVE_SPECS else None
    return target if target in NATIVE_SPECS else None


def native_is_due(target, layout, mode):
    """`--native auto|always|never` collapsed into one yes/no answer.

    auto = build only when the prebuilt library the Flutter build will consume
    is missing. That is why a macOS build is fast (the dylib is committed) and
    a fresh Windows build is not (only a .gitkeep is committed there)."""
    nt = native_target_for(target)
    if nt is None:
        if mode == "always":
            fail(f"--native always was requested but '{target}' has no native decoder library.")
        return False
    if mode == "never":
        return False
    if mode == "always":
        return True
    dest = layout.decoder / NATIVE_SPECS[nt]["dest"] / NATIVE_SPECS[nt]["artifact"]
    return not dest.exists()


# --------------------------------------------------------------------------
# FFI export assertion for LOCALLY BUILT decoder libraries.
#
# Mirrors the per-platform checks ceyx CI runs before publishing a release
# asset (macos_build.yml G3, windows_build.yml AC-W4, android_build.yml G6):
# a locally compiled library that passes every build/gate step above can still
# be missing FFI exports (Windows: a definition without FFI_EXPORT compiles,
# links, and fails only at Dart's lookupFunction on the user's machine) or be
# missing whole capabilities the fetched release binaries carry. Presence is
# the contract; on Windows ceyx_encode_webp_rgba8 is deliberately NOT gated
# (it is exported even when compiled as a stub), same as CI.
FFI_EXPORT_SYMBOLS = {
    "macos": ["ceyx_encode_jpeg_rgba8", "ceyx_encode_webp_rgba8"],
    "windows": ["ceyx_encode_jpeg_rgba8"],
    "android": ["ceyx_encode_jpeg_rgba8"],
}
# No "linux" key, deliberately: Linux is FETCH-ONLY (no NATIVE_SPECS entry, so
# native_target_for() never returns "linux"). Its provenance is gated at the pin's
# per-asset sha256, its exports upstream by ceyx linux_build.yml AC-L3/L5 and
# downstream by H-CEYX-SYMBOLS / H-CEYX-SYMBOLS-NM on the linux CI leg. Adding a
# key here would declare a gate for a code path that never runs — the shape the
# CEYX_FETCH_SPECS Windows/Linux HEIF-row comment already regrets.


def _android_export_listing_commands(built):
    # android: a cross-compiled ELF needs the NDK's own llvm-nm, not host nm.
    ndk = os.environ.get("ANDROID_NDK_HOME", "")
    exe = "llvm-nm.exe" if host_os() == "windows" else "llvm-nm"
    candidates = sorted(
        (Path(ndk) / "toolchains" / "llvm" / "prebuilt").glob(f"*/bin/{exe}")
    ) if ndk else []
    return [[str(c), "-D", str(built)] for c in candidates]


def _export_listing_commands(nt, built):
    """The command(s) that can read this artifact's export table, in
    preference order — exactly the tools ceyx CI uses per platform.

    Explicit dict, no fall-through: a native target with no entry here is a
    LOUD error, never a silently wrong instrument. (Before 2026-09-12 any
    non-macos/windows target inherited the Android NDK llvm-nm branch.)
    """
    builders = {
        "macos":   lambda: [["nm", "-gU", str(built)]],
        "windows": lambda: [["dumpbin", "-exports", str(built)],
                            ["llvm-nm", "--extern-only", "--defined-only", str(built)]],
        "android": lambda: _android_export_listing_commands(built),
    }
    try:
        return builders[nt]()
    except KeyError:
        raise ValueError(
            f"no export-listing instrument declared for native target {nt!r}; "
            f"known targets: {', '.join(sorted(builders))}"
        ) from None


def assert_ffi_exports(nt, built):
    """Fail the build unless every gated FFI symbol is in the export table.

    Unreadable export table = UNVERIFIED = fail (never warn-and-continue),
    matching ceyx CI's refusal to publish an unverified artifact.
    """
    commands = _export_listing_commands(nt, built)
    if not commands:
        fail(
            f"cannot verify FFI exports of {built}: no symbol-listing tool found.",
            hints=["android needs ANDROID_NDK_HOME set (llvm-nm comes from the NDK)."],
        )
    listing = None
    for argv in commands:
        try:
            proc = subprocess.run(argv, capture_output=True, text=True, timeout=120, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        except (OSError, subprocess.TimeoutExpired):
            continue
        if proc.returncode == 0:
            listing = proc.stdout
            step(f"export table read with: {argv[0]}")
            break
    if listing is None:
        fail(
            f"could not read the export table of {built} "
            f"(tried: {', '.join(a[0] for a in commands)}); export presence is "
            "UNVERIFIED, refusing to place the library.",
        )
    # Match semantics mirror ceyx CI: plain substring on macOS/android (Mach-O
    # exports carry a leading underscore — e.g. `_ceyx_encode_jpeg_rgba8` —
    # which a word-boundary match would reject), `grep -w` word match on Windows.
    if nt == "windows":
        missing = [s for s in FFI_EXPORT_SYMBOLS[nt]
                   if re.search(rf"\b{re.escape(s)}\b", listing) is None]
    else:
        missing = [s for s in FFI_EXPORT_SYMBOLS[nt] if s not in listing]
    if missing:
        fail(
            f"missing exported FFI symbol(s) in {built}: {' '.join(missing)} — "
            "the library does not export the FFI surface Dart looks up.",
            hints=[
                "On Windows this needs __declspec(dllexport) via FFI_EXPORT on the "
                "definitions in ceyx native/src/ffi/.",
                "A locally built library missing capabilities the pinned release "
                "carries must not replace it; prefer the release fetch.",
            ],
        )
    ok(f"FFI exports verified ({len(FFI_EXPORT_SYMBOLS[nt])} gated symbols): {built.name}")


def decoder_links_heif(library_bytes):
    """True when the PE image imports heif.dll (statically or delay-loaded).

    The ceyx_still_* exports exist even when HEIF is compiled out, so the
    export gate alone cannot prove HEIF is compiled in; the import table can.
    """
    from ci.binfmt import pe_imports  # lazy: --help must not need the ci package

    static, delayed = pe_imports(library_bytes)
    return "heif.dll" in static or "heif.dll" in delayed


def assert_heif_linked(nt, built):
    """Windows only: fail the build unless the decoder DLL imports heif.dll."""
    if nt != "windows":
        return
    if not decoder_links_heif(built.read_bytes()):
        fail(
            f"{built} does not import heif.dll - HEIF is not compiled in.",
            hints=["Build with -DDNG_ENABLE_HEIF=ON against the vendored HEIF dist."],
        )
    ok(f"heif.dll present in the import table: {built.name}")


def build_native(target, layout, args):
    nt = native_target_for(target)
    if nt is None:
        fail(f"'{target}' has no native decoder library to build.")
    spec = NATIVE_SPECS[nt]
    native_dir = layout.native

    phase(f"Phase 0b: Halide v{HALIDE_VERSION} distribution")
    ensure_halide(native_dir, args.halide_sha256)

    phase(f"Phase 1: native dng_decoder_native ({spec['preset']})")

    if spec["stage1_preset"]:
        # Android needs host generators before the cross build (Stage 1/2).
        run_checked("cmake", ["--preset", spec["stage1_preset"]], native_dir,
                    f"cmake configure ({spec['stage1_preset']})")
        run_checked("cmake", ["--build", "--preset", spec["stage1_preset"]], native_dir,
                    f"cmake build ({spec['stage1_preset']})")

    run_checked("cmake", ["--preset", spec["preset"]], native_dir,
                f"cmake configure ({spec['preset']})")

    if args.native_target:
        names = " ".join(args.native_target)
        run_checked("cmake", ["--build", "--preset", spec["preset"], "--target", *args.native_target],
                    native_dir, f"cmake build ({names})")
        ok(f"--native-target {names} built; stopping before library placement.")
        return None

    run_checked("cmake", ["--build", "--preset", spec["preset"], "--target", "dng_decoder_native"],
                native_dir, "cmake build (dng_decoder_native)")

    build_dir = native_dir / spec["build_dir"]
    built = build_dir / spec["artifact"]
    if not built.exists():
        fail(
            f"the build succeeded but {built} does not exist.",
            hints=[
                f"The preset is expected to write exactly {spec['artifact']} into {build_dir}.",
                "Check the build output above for where the shared library was actually written.",
            ],
        )
    ok(f"built: {built}")

    assert_ffi_exports(nt, built)
    assert_heif_linked(nt, built)

    if args.cfa_sample_dng:
        # runbook S4 colour gate: blue-sky B >> R, before the library is trusted.
        run_checked("cmake", ["--build", "--preset", spec["preset"], "--target", "test_cfa_color"],
                    native_dir, "cmake build (test_cfa_color)")
        exe_name = "test_cfa_color.exe" if host_os() == "windows" else "test_cfa_color"
        cfa_exe = build_dir / exe_name
        if not cfa_exe.exists():
            fail(f"{exe_name} not found at {cfa_exe}")
        run_checked(str(cfa_exe), [args.cfa_sample_dng, "--expect-blue-sky"], build_dir,
                    "test_cfa_color colour gate")
    else:
        warn("runbook S4 colour gate skipped: this library is unvalidated. "
             "Pass --cfa-sample-dng <blue-sky.dng> to validate it.")

    # H1 known-answer colour gate (spec section 7.5). S4 validates the RAW
    # demosaic/colour pipeline from a Bayer sample and shares no code with
    # HEIC's YUV -> RGB conversion, so extending --cfa-sample-dng to HEIC
    # would be theatre; HEIC needs its OWN reference comparison, in the same
    # Phase 1 position, failing the build the same way.
    #
    # There is deliberately no --no-h1-gate: the fixtures are committed, so
    # unlike S4 there is no "the user did not supply a sample" case to opt out
    # of. A disabled HEIF route is the only skip, and it prints a line.
    heif_sample = native_dir / "tests" / "data" / "h1_sample.heic"
    heif_reference = native_dir / "tests" / "data" / "h1_reference.rgba"
    if not heif_sample.exists() or not heif_reference.exists():
        fail(
            "the H1 HEIC colour-gate fixtures are missing.",
            hints=[
                f"expected {heif_sample} and {heif_reference}",
                "Regenerate with ceyx/native/tests/data/make_h1_fixtures.sh, or "
                "configure the native build with -DDNG_ENABLE_HEIF=OFF if this "
                "target has no HEIC route.",
            ],
        )
    run_checked("cmake", ["--build", "--preset", spec["preset"], "--target", "test_heif_color"],
                native_dir, "cmake build (test_heif_color)")
    h1_exe_name = "test_heif_color.exe" if host_os() == "windows" else "test_heif_color"
    h1_exe = build_dir / h1_exe_name
    if not h1_exe.exists():
        fail(f"{h1_exe_name} not found at {h1_exe}")
    run_checked(str(h1_exe), [str(heif_sample), str(heif_reference)], build_dir,
                "test_heif_color H1 colour gate")

    dest_dir = layout.decoder / spec["dest"]
    if not dest_dir.exists():
        dest_dir.mkdir(parents=True, exist_ok=True)
    placed = dest_dir / spec["artifact"]
    shutil.copy2(built, placed)
    if not placed.exists():
        fail(f"copy to {dest_dir} did not produce {spec['artifact']}")
    ok(f"placed: {placed}")
    if nt == "macos":
        # macOS's CMake POST_BUILD step (native/cmake/pipeline.cmake) vendors
        # any Homebrew-path deps next to the built dylib so the bundle is
        # self-contained -- carry those sibling .dylib files along too.
        for sibling in build_dir.glob("*.dylib"):
            if sibling.name == spec["artifact"]:
                continue
            shutil.copy2(sibling, dest_dir / sibling.name)
            ok(f"placed: {dest_dir / sibling.name}")
    return placed


# --------------------------------------------------------------------------
# Phase 2/3: Flutter build + artifact verification
# --------------------------------------------------------------------------
def git_build_commit(halcyon):
    """The commit this build's `lib/` came from, for the P-2 in-app version
    stamp (lib/perf/perf_log.dart's `kHalcyonBuildCommit`, injected below via
    --dart-define). Degrades to the literal string "unknown" on ANY failure
    (git missing, not a checkout, a timeout) rather than a plausible-looking
    wrong hash -- the whole point of the stamp is that a reader can trust it,
    so silence here would be worse than no stamp at all. A dirty working
    tree gets a distinguishable "<hash>-dirty" suffix: a hash claiming to be
    a clean commit while the tree had uncommitted changes is exactly the
    kind of confident-but-wrong provenance P-2 exists to prevent.
    """
    try:
        rev = subprocess.run(
            ["git", "rev-parse", "HEAD"],
            cwd=str(halcyon), capture_output=True, timeout=15, text=True, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
    except (OSError, subprocess.SubprocessError):
        return "unknown"
    if rev.returncode != 0:
        return "unknown"
    commit = rev.stdout.strip()
    if not commit:
        return "unknown"
    try:
        status = subprocess.run(
            ["git", "status", "--porcelain"],
            cwd=str(halcyon), capture_output=True, timeout=15, text=True, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
    except (OSError, subprocess.SubprocessError):
        # Commit hash is real; dirty-or-not is merely unknown. Report the
        # hash rather than throwing away a fact we do have.
        return commit
    if status.returncode == 0 and status.stdout.strip():
        return f"{commit}-dirty"
    return commit


def macos_config_name(mode):
    return {"debug": "Debug", "profile": "Profile", "release": "Release"}[mode]


def flutter_artifact(target, mode, halcyon, android_arch=None):
    """Where the artifact really is, plus a human label."""
    b = halcyon / "build"
    if target == "macos":
        d = b / "macos" / "Build" / "Products" / macos_config_name(mode)
        apps = sorted(d.glob("*.app"))
        return (apps[0] if apps else d), "macOS app bundle"
    if target == "ios":
        return b / "ios" / "iphoneos", "iOS build products"
    if target in ("android", "android-apk"):
        apks = b / "app" / "outputs" / "flutter-apk"
        if android_arch:
            return apks / f"app-{ANDROID_ARCHS[android_arch][1]}-{mode}.apk", "per-ABI APK"
        return apks, "APK output folder"
    if target == "android-aab":
        return b / "app" / "outputs" / "bundle", "App Bundle output folder"
    if target == "web":
        return b / "web", "web output folder"
    if target == "windows":
        # build/windows/<arch>/runner/<mode> - Flutter names the arch segment
        # after the native build arch (x64 or arm64), so glob it like linux.
        dirs = sorted((b / "windows").glob(f"*/runner/{macos_config_name(mode)}"))
        return (dirs[0] if dirs else b / "windows" / "x64" / "runner" / macos_config_name(mode)), "Windows runner folder"
    if target == "linux":
        # build/linux/<arch>/<mode>/bundle - the arch segment is host-dependent.
        bundles = sorted((b / "linux").glob(f"*/{mode}/bundle"))
        return (bundles[0] if bundles else b / "linux"), "Linux bundle"
    return b, "build folder"


def verify_windows_bundle(release_dir, halcyon, placed_dll):
    """runbook S5: the DLL must sit next to the exe. Never copy it by hand -
    that hides a real packaging bug."""
    bundled = release_dir / "dng_decoder_native.dll"
    if bundled.exists():
        ok(f"bundled: {bundled}")
    else:
        print()
        print("    Packaging check FAILED - running the runbook S5 diagnostics:")
        gen_plugins = halcyon / "windows" / "flutter" / "generated_plugins.cmake"
        if gen_plugins.exists():
            gen_text = gen_plugins.read_text(encoding="utf-8", errors="replace")
            if "ceyx" in gen_text:
                print("    1. generated_plugins.cmake DOES list ceyx (plugin discovered).")
            else:
                print("    1. generated_plugins.cmake does NOT list ceyx.")
                print("       -> flutter pub get did not pick up the plugin declaration (W10).")
                print("       -> try: flutter clean, then re-run this script (stale generated files).")
        else:
            print(f"    1. {gen_plugins} is missing entirely.")
        print(f"    2. Check that {placed_dll} existed at configure time (a stale CMake cache from")
        print("       before Phase 1 can still hold the empty value). Try: flutter clean, re-run.")
        print("       Then grep the CMake log for ceyx_bundled_libraries; if it")
        print("       resolves to empty, that is the silent-failure mode documented in")
        print("       plugin/windows/CMakeLists.txt.")
        fail(
            f"dng_decoder_native.dll is not in {release_dir}",
            hints=["Runbook S5: do not manually copy the DLL as a workaround - it would hide a real bug."],
        )

    exes = list(release_dir.glob("*.exe"))
    if not exes:
        warn(f"no .exe found in {release_dir} - the DLL is there but the runner is not.")
    else:
        for exe in exes:
            ok(f"runner exe alongside it: {exe.name}")


def print_windows_protocol(release_dir):
    phase("Phase 3: manual verification (this script does not automate it)")
    print()
    print("    Runbook S5 - correctness:")
    print(f"      1. Launch {release_dir}\\halcyon.exe")
    print("      2. Open DNG files from local_data\\photo_samples\\DNG\\ ONLY.")
    print("      3. Confirm DngResult.errorCode == 0 for each sample.")
    print("      4. Confirm there is no RAW_UNSUPPORTED / MISSING_PLUGIN fallback to the Dart")
    print("         preview path - a silent fallback looks like success while native decode failed.")
    print()
    print("    Runbook S6 - timing (the 1-second gate):")
    print("      1. Pick 3-5 representative DNG samples.")
    print("      2. COLD-LAUNCH the exe for every \"first decode\" measurement (fresh process).")
    print("      3. Record wall-clock \"decode requested\" -> \"decode complete\" (decodeMs + processMs).")
    print("      4. HARD GATE: if any first decode exceeds 1000 ms, STOP. Do not average it away,")
    print("         do not retry until fast, do not report a warm number. Record: exact ms, which")
    print("         sample, GPU model + driver version (vulkaninfo), and whether a second cold")
    print("         launch shows the same first-decode latency.")
    print("      5. Then, in the SAME warm process, decode 5-10 more samples; record min/median/max.")
    print("      6. If the gate is breached: write a handover document first (runbook S6).")
    print("      7. If the gate passes: record the numbers in runbook section 7 \"Results\".")


def lipo_slices(binary):
    """Architecture slices in a Mach-O file, or None if lipo could not say."""
    try:
        proc = subprocess.run(["lipo", "-info", str(binary)], capture_output=True, timeout=60, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    text = decode_bytes(proc.stdout).strip()
    tail = text.rsplit(":", 1)[-1] if ":" in text else text
    return set(tail.split()) or None


def verify_macos_slices(app_bundle, layout, args):
    """The app must not carry a slice the native decoder lacks: the linker only
    WARNS when it drops an incompatible dylib, so a universal app silently ships
    an Intel slice with no RAW decode at all (PL-6)."""
    binaries = sorted((app_bundle / "Contents" / "MacOS").glob("*"))
    exe = next((b for b in binaries if b.is_file() and os.access(b, os.X_OK)), None)
    if exe is None:
        warn(f"no executable found in {app_bundle}/Contents/MacOS - cannot check architectures.")
        return
    app_slices = lipo_slices(exe)
    if app_slices is None:
        warn(f"lipo could not report the architectures of {exe}.")
        return
    ok(f"app slices: {' '.join(sorted(app_slices))} ({exe.name})")

    if args.macos_arch != "universal" and app_slices != {args.macos_arch}:
        fail(
            f"expected an {args.macos_arch}-only app but {exe} has: {' '.join(sorted(app_slices))}",
            hints=[
                "FLUTTER_XCODE_ARCHS did not take effect - check the xcodebuild line above.",
                "Re-run with --clean if a previous universal build is cached.",
            ],
        )

    dylib = layout.decoder / NATIVE_SPECS["macos"]["dest"] / NATIVE_SPECS["macos"]["artifact"]
    if not dylib.exists():
        return
    lib_slices = lipo_slices(dylib)
    if lib_slices is None:
        return
    ok(f"decoder slices: {' '.join(sorted(lib_slices))}")
    missing = app_slices - lib_slices
    if missing:
        warn(
            f"the app has slice(s) {' '.join(sorted(missing))} that {dylib.name} does not - "
            "those slices link WITHOUT the native RAW decoder (ld only warns about this)."
        )


def verify_placed_macos_arch(layout, args):
    """Hard gate, run on EVERY macOS build: the decoder already staged in the
    ceyx checkout must be the architecture this build asked for.

    Why this is separate from the post-fetch architecture check in
    build_target(): ceyx_fetch_is_due() now also re-fetches on a sha256
    mismatch against the pin (see CEYX-PIN-MISMATCH, win-parity-plan.md P4a),
    which incidentally catches a wrong-architecture dylib too when the pin
    carries a digest for that entry - but that check degrades to a warning
    and "no fetch due" when the pin has no per-artifact digest coverage for
    a given asset, and it never runs at all on `--native always` (local
    compile wins over auto-fetch). Neither case re-verifies the ALREADY
    STAGED file's architecture once the fetch step has been skipped. So
    `--macos-arch x86_64` against an already-staged arm64 dylib can still
    skip the fetch, skip the post-fetch check (which lives inside
    `if fetch_due:`), build an x86_64 app around an arm64 decoder, and exit 0
    - the only complaint being verify_macos_slices()'s warn() after the fact.
    That ships an Intel app whose RAW decoder cannot load on any Intel Mac.

    This is not an exotic corruption: CEYX_FETCH_SPECS places macos-arm64 and
    macos-x86_64 into the SAME directory (plugin/macos/Libraries), so "the
    other architecture is staged" is the normal state right after building the
    other arch. Hence a hard fail rather than a warning."""
    if args.macos_arch == "universal":
        return  # unreachable today: fetch_target_for() rejects universal first.
    spec = NATIVE_SPECS["macos"]
    dylib = layout.decoder / spec["dest"] / spec["artifact"]
    if not dylib.exists():
        return  # a missing library is a different failure, reported elsewhere.
    slices = lipo_slices(dylib)
    if slices is None:
        fail(
            f"could not determine the architecture of the staged {dylib} "
            "(lipo failed or produced no usable output) - refusing to build on "
            "an unverified architecture.",
            hints=[f"Run `lipo -info {dylib}` directly to see the error.",
                   "Re-place the library with --fetch-native."],
        )
    if slices != {args.macos_arch}:
        fail(
            f"the staged decoder is {' '.join(sorted(slices))} but this build "
            f"targets {args.macos_arch}: {dylib}",
            hints=["Pass --fetch-native to replace it with the pinned "
                   f"macos-{args.macos_arch} release asset.",
                   "Both architectures are placed into the same directory, so "
                   "the previous build's architecture is still staged here.",
                   "Without this check the build would succeed and ship an "
                   f"app whose decoder cannot load on {args.macos_arch}."],
        )
    ok(f"staged decoder architecture matches the build: "
       f"{' '.join(sorted(slices))}")


def enforce_macos_arch_stamp(layout, args):
    """Wipe the macOS build directory when the requested architecture differs
    from the one it was last built for.

    Xcode keys its incremental state on the build directory, not on ARCHS, so
    an arm64 tree reused for an x86_64 build can carry stale products through.
    Deliberate trade-off (team-lead ruling, 2026-09-06): the two architectures
    therefore cannot coexist on disk. The alternative was redirecting SYMROOT
    per arch, which also moves the path `flutter build macos` expects to find
    its OWN products at - a real risk to the working arm64 path for a
    cosmetic gain. CI legs each build on a fresh runner, so they never see
    this; it exists for local arch-switching."""
    if args.macos_arch == "universal":
        return
    build_dir = layout.halcyon / "build" / "macos"
    stamp = layout.halcyon / "build" / MACOS_ARCH_STAMP
    previous = None
    if stamp.exists():
        try:
            previous = stamp.read_text(encoding="utf-8").strip() or None
        except OSError:
            previous = None
    if build_dir.exists() and previous is not None and previous != args.macos_arch:
        step(f"architecture changed ({previous} -> {args.macos_arch}) - "
             f"removing {build_dir} so no stale {previous} product survives")
        shutil.rmtree(build_dir, ignore_errors=True)
    stamp.parent.mkdir(parents=True, exist_ok=True)
    stamp.write_text(args.macos_arch + "\n", encoding="utf-8")


def verify_macos_heif_rpaths(app_bundle):
    """Mechanically prove spec section 7.2's DYNAMIC-linking decision shipped.

    Not a style check: static linking would trigger LGPL-3 section 4(d)(0)'s
    duty to ship relinkable object files with every release. `otool -L` naming
    both libraries via @rpath, and both files being present in Frameworks/, is
    the evidence that a user can replace them. Collected and reported once so a
    partial regression names every missing piece, not just the first.
    """
    problems = []
    frameworks = app_bundle / "Contents" / "Frameworks"
    decoder = frameworks / "libdng_decoder_native.dylib"
    if not decoder.exists():
        fail(f"{decoder} not bundled - the HEIC @rpath check cannot run.")
    for name in HEIF_RUNTIME_LIBS["macos"]:
        if not (frameworks / name).exists():
            problems.append(
                f"{name} is not in {frameworks} - the HEIC route would fail to "
                "load at runtime on any machine without a system libheif."
            )
    out = subprocess.run(["otool", "-L", str(decoder)],
                         capture_output=True, text=True, check=False, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0)).stdout
    for name in HEIF_RUNTIME_LIBS["macos"]:
        if f"@rpath/{name}" not in out:
            problems.append(
                f"{decoder} does not name @rpath/{name} - either HEIF was "
                "linked statically (which the LGPL-3 position forbids) or the "
                "install name was not set to @rpath."
            )
    if problems:
        fail("the shipped macOS bundle fails the HEIF @rpath verification.",
             hints=problems)
    ok("HEIF @rpath dependencies present in the app bundle "
       f"({', '.join(HEIF_RUNTIME_LIBS['macos'])})")


def verify_macos_dependency_closure(app_bundle):
    """Prove every @rpath dependency the bundled decoder (transitively) declares
    is physically present in Frameworks/, derived from `otool -L` on the actual
    binaries rather than a hand-maintained name list (R3-T1b: the webp-family
    libraries Phase 13's native encoder added - libwebpmux/libwebpdemux/libwebp/
    libsharpyuv - shipped in the decoder's load commands but were never added to
    ceyx.podspec's vendored_libraries, so CocoaPods never embedded them and this
    same Phase 3 step printed [ok] on a bundle that could not load the decoder
    at all. A fixed name list cannot see a dependency added after the list was
    written; walking the binary's own otool -L output can."""
    frameworks = app_bundle / "Contents" / "Frameworks"
    decoder = frameworks / "libdng_decoder_native.dylib"
    if not decoder.exists():
        fail(f"{decoder} not bundled - the dependency-closure check cannot run.")
    visited = set()
    missing = []
    stack = [decoder]
    while stack:
        lib = stack.pop()
        if lib in visited:
            continue
        visited.add(lib)
        if not lib.exists():
            continue
        out = subprocess.run(["otool", "-L", str(lib)],
                             capture_output=True, text=True, check=False, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0)).stdout
        for line in out.splitlines():
            line = line.strip()
            if not line.startswith("@rpath/"):
                continue
            name = line.split()[0][len("@rpath/"):]
            dep_path = frameworks / name
            if dep_path == lib:
                continue  # the binary's own install-name line, not a dependency
            if not dep_path.exists():
                missing.append(
                    f"{lib.name} declares @rpath/{name} but {dep_path} is not bundled"
                )
            elif dep_path not in visited:
                stack.append(dep_path)
    if missing:
        fail("the shipped macOS bundle's decoder dependency closure is incomplete.",
             hints=missing)
    ok(f"decoder dependency closure fully present in Frameworks/ "
       f"({len(visited)} librar{'y' if len(visited) == 1 else 'ies'} checked)")


def refresh_macos_pods(layout):
    """Re-run `pod install` when Libraries/ or Classes/ and the Pods project disagree.

    The podspec's `source_files = 'Classes/**/*'` glob is snapshotted the same
    way: after ceyx 6671bc86 replaced Classes/ceyx.c with CeyxDisplayPlugin.*,
    a stale Pods project failed with "Build input file cannot be found:
    .../Classes/ceyx.c".

    ceyx.podspec declares `vendored_libraries = 'Libraries/*'` (ceyx 633aaa5)
    precisely because the staged set differs per layout: ten files for a local
    dev build whose decoder links Homebrew's webp dynamically, six for the
    release/CI build that links libwebp statically. CocoaPods resolves that
    glob ONCE, at pod-install time, and bakes the result into
    macos/Pods/Pods.xcodeproj; neither the Podfile nor the podspec checksum
    changes when the directory does, so `flutter build` silently reuses the
    snapshot. Both directions of the mismatch are broken, which is why this
    compares the two sets for EQUALITY rather than for missing entries:
      - project has fewer files than staged -> the bundle ships an incomplete
        dependency closure (Phase 3 rejects it);
      - project has more files than staged -> the link fails outright with
        "library 'sharpyuv.0' not found", the exact failure 633aaa5 fixed.
    """
    pods_proj = layout.halcyon / "macos" / "Pods" / "Pods.xcodeproj" / "project.pbxproj"
    libs_dir = layout.decoder / NATIVE_SPECS["macos"]["dest"]
    if not pods_proj.exists() or not libs_dir.is_dir():
        return  # no Pods tree yet: flutter's own pod install resolves the glob
    classes_dir = libs_dir.parent / "Classes"
    pbxproj = pods_proj.read_text(errors="replace")
    staged = {f"Libraries/{p.name}" for p in libs_dir.glob("*.dylib")}
    staged |= {f"Classes/{p.relative_to(classes_dir).as_posix()}"
               for p in classes_dir.rglob("*")
               if p.is_file() and not p.name.startswith(".")}
    referenced = {f"Libraries/{n}" for n in re.findall(
        r"macos/Libraries/([^\s;\"]+\.dylib)", pbxproj)}
    referenced |= {f"Classes/{n}" for n in re.findall(
        r"macos/Classes/([^\s;\"]+)", pbxproj)}
    if staged == referenced:
        return
    drift = ", ".join(sorted(staged ^ referenced))
    step(f"Pods project disagrees with ceyx Libraries/ or Classes/ ({drift}) - re-running pod install")
    run_checked("pod", ["install"], layout.halcyon / "macos", "pod install")


LSREGISTER = ("/System/Library/Frameworks/CoreServices.framework/Frameworks/"
              "LaunchServices.framework/Support/lsregister")


def unregister_from_launch_services(app_bundle):
    """Xcode's RegisterWithLaunchServices step registers every built .app, and
    the record outlives the directory: each scratch clone, gate run and
    worktree build left one more stale "Halcyon" in Finder's Open With menu.
    Drop the record right after the build so only the installed app is offered;
    launching a build output directly re-registers it on demand."""
    try:
        result = subprocess.run([LSREGISTER, "-u", os.fspath(app_bundle)],
                                capture_output=True, text=True, timeout=60,
                                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    except (OSError, subprocess.SubprocessError) as exc:
        warn(f"lsregister -u {app_bundle} could not run ({exc}) - "
             "it will stay in the Open With menu.")
        return
    if result.returncode != 0:
        warn(f"lsregister -u {app_bundle} failed ({result.returncode}): "
             f"{result.stderr.strip()} - it will stay in the Open With menu.")


def macos_bundle_id(halcyon=Path(__file__).resolve().parent.parent):
    """Halcyon's bundle id, read from the one place the repo defines it."""
    xcconfig = halcyon / "macos" / "Runner" / "Configs" / "AppInfo.xcconfig"
    match = re.search(r"^PRODUCT_BUNDLE_IDENTIFIER\s*=\s*(\S+)", xcconfig.read_text(), re.M)
    if not match:
        fail(f"no PRODUCT_BUNDLE_IDENTIFIER in {xcconfig}")
    return match.group(1)


def prune_stale_launch_services_records(bundle_id=None):
    """Builds made outside this script (flutter run, worktrees, deleted scratch
    clones) leave LaunchServices records whose directory is gone. Unregister
    every record with this bundle id whose path no longer exists; existing
    bundles and other apps are never touched."""
    bundle_id = bundle_id or macos_bundle_id()
    try:
        dump = subprocess.run([LSREGISTER, "-dump"], capture_output=True, text=True,
                              timeout=120, check=True,
                              creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0)).stdout
    except (OSError, subprocess.SubprocessError) as exc:
        warn(f"lsregister -dump could not run ({exc}) - stale records not pruned.")
        return
    stale = set()
    for record in re.split(r"^-{20,}$", dump, flags=re.M):
        ident = re.search(r"^identifier:\s+(\S+)\s*$", record, re.M)
        path = re.search(r"^path:\s+(.+?) \(0x[0-9a-f]+\)\s*$", record, re.M)
        if ident and path and ident.group(1) == bundle_id and not os.path.exists(path.group(1)):
            stale.add(path.group(1))
    for path in sorted(stale):
        unregister_from_launch_services(path)
    ok(f"pruned {len(stale)} stale LaunchServices record(s) for {bundle_id}")


def build_flutter(target, layout, mode, args, placed_native):
    phase(f"Phase 2: flutter build {target} ({mode})")
    run_checked("flutter", ["pub", "get"], layout.halcyon, "flutter pub get")
    if target == "macos":
        prune_stale_launch_services_records(macos_bundle_id(layout.halcyon))
        refresh_macos_pods(layout)

    build_commit = git_build_commit(layout.halcyon)
    step(f"build commit stamp: {build_commit}")
    build_args = [
        "build", *FLUTTER_BUILD_ARGS[target], f"--{mode}",
        f"--dart-define=HALCYON_BUILD_COMMIT={build_commit}",
    ]
    if target == "ios":
        # iOS is not a release target; builds are always --no-codesign (flag
        # removed 2026-10-02, re-add with a signing config in ios/ if iOS returns).
        build_args.append("--no-codesign")
    if target in ("android", "android-apk") and args.android_arch:
        # One ABI per APK: --target-platform limits the AOT/engine .so to that
        # ABI and --split-per-abi names the output app-<abi>-release.apk, so
        # each CI leg's artefact path is distinct (flutter build apk -h).
        build_args += ["--target-platform", ANDROID_ARCHS[args.android_arch][0],
                       "--split-per-abi"]
    if target == "macos" and args.macos_arch != "universal":
        # flutter has no --arch flag for macOS; FLUTTER_XCODE_<SETTING> is the
        # supported passthrough and needs no edit under macos/.
        os.environ["FLUTTER_XCODE_ARCHS"] = args.macos_arch
        os.environ["FLUTTER_XCODE_ONLY_ACTIVE_ARCH"] = "NO"
        step(f"ARCHS={args.macos_arch} (via FLUTTER_XCODE_ARCHS)")
    run_checked("flutter", build_args, layout.halcyon, f"flutter build {target} --{mode}")

    phase("Phase 3: artifact verification")
    artifact, label = flutter_artifact(target, mode, layout.halcyon, args.android_arch)
    if not artifact.exists():
        fail(
            f"flutter reported success but the expected {label} is missing: {artifact}",
            hints=["Check the flutter output above; the artifact layout may have changed."],
        )
    ok(f"{label}: {artifact}")

    if target == "macos":
        try:
            verify_macos_slices(artifact, layout, args)
            verify_macos_heif_rpaths(artifact)
            verify_macos_dependency_closure(artifact)
        finally:
            unregister_from_launch_services(artifact)

    if target == "windows":
        expect_dll = (layout.decoder / NATIVE_SPECS["windows"]["dest"] /
                      NATIVE_SPECS["windows"]["artifact"])
        if placed_native or expect_dll.exists():
            verify_windows_bundle(artifact, layout.halcyon, placed_native or expect_dll)
            print_windows_protocol(artifact)
        else:
            warn(
                "no prebuilt dng_decoder_native.dll to bundle - the app will run without "
                "native RAW decode. Re-run with --native always to build it."
            )

        # Regenerate the Windows file-association .reg from
        # SupportedPhotoFormats.supportedExtensions so it cannot drift from the
        # app's actual supported set (scripts/gen_windows_associations.dart).
        run_checked(
            "dart",
            ["run", "scripts/gen_windows_associations.dart"],
            layout.halcyon,
            "generate windows/runner/halcyon_associations.reg",
        )


# --------------------------------------------------------------------------
# Orchestration
# --------------------------------------------------------------------------
CLEANABLE = {
    "macos": Path("build") / "macos",
    "ios": Path("build") / "ios",
    "android": Path("build") / "app",
    "android-apk": Path("build") / "app",
    "android-aab": Path("build") / "app",
    "web": Path("build") / "web",
    "windows": Path("build") / "windows",
    "linux": Path("build") / "linux",
}


def clean_target(target, layout):
    """--clean: delete only this target's own build output. A CMake cache that
    predates a target rename cannot be updated in place, which is the one case
    where re-running without cleaning loops forever on the same error."""
    victim = layout.halcyon / CLEANABLE[target]
    if victim.exists():
        step(f"removing {victim}")
        shutil.rmtree(victim)
        ok(f"cleaned: {victim}")
    else:
        ok(f"nothing to clean: {victim} does not exist")


def build_target(target, layout, mode, args):
    log(f"Target: {target} ({mode})")

    if args.clean and not args.check:
        phase(f"Phase 0: clean ({target})")
        clean_target(target, layout)

    # Whether a prebuilt from the pinned ceyx release (Linux/Windows/macOS)
    # will supply the library. Decided BEFORE Phase 0 because it decides
    # whether a LOCAL native build is due at all, and Phase 0's native
    # prerequisites (Vulkan SDK, HEIF dist, the runbook S4 colour gate) only
    # apply to a local compile. Deciding it afterwards made `windows
    # --fetch-native` fail Phase 0 on a clean checkout for prerequisites it
    # was never going to need. The decision is purely local (pin file + args +
    # destination paths), so no network traffic happens here; the download
    # itself still runs after --check has returned, and still precedes the
    # Flutter build that consumes the library.
    ft = fetch_target_for(target, args)
    if ft is not None and args.native == "always" and args.fetch_native:
        fail(
            "--native always (local compile) and --fetch-native (download the "
            "pinned prebuilt) both request the same library - pick one.",
            hints=["--fetch-native downloads the pinned release binary;",
                   "--native always compiles it locally from the ceyx sources."],
        )
    fetch_due = ft is not None and ceyx_fetch_is_due(ft, layout, args)

    # A due fetch satisfies the destination, so no local build is due.
    native_due = native_is_due(target, layout, args.native) and not fetch_due
    phase(f"Phase 0: prerequisite checks ({target})")
    check_target(target, layout, args, native_due)
    if args.check:
        return

    if fetch_due:
        fetched = fetch_ceyx_library(ft, layout)
        if target == "macos":
            # A correct pin/lock/sha256 chain only proves the BYTES are the
            # ones reviewed - it says nothing about whether those bytes are
            # actually the architecture this build asked for (ft already
            # encodes args.macos_arch via fetch_target_for(), but this reads
            # the placed file's own Mach-O header, independent of that
            # string, using the same lipo_slices() helper verify_macos_slices
            # already trusts). Fail loudly rather than let a mismatch surface
            # later as an obscure link/runtime error.
            decoder = next(
                (p for p in fetched if p.name == "libdng_decoder_native.dylib"),
                None)
            if decoder is None:
                fail(
                    f"fetch_ceyx_library placed {len(fetched)} file(s) for "
                    f"'{ft}' but libdng_decoder_native.dylib is not among "
                    "them - cannot verify the fetched architecture.",
                    hints=["This should be unreachable if the atomic-group "
                           "extraction succeeded; treat it as a defect in "
                           f"CEYX_FETCH_SPECS['{ft}'] or extract_ceyx_archive."],
                )
            slices = lipo_slices(decoder)
            if slices is None:
                fail(
                    f"could not determine the architecture of the fetched "
                    f"{decoder} (lipo failed or produced no usable output) - "
                    "refusing to proceed on an unverified architecture.",
                    hints=["Run `lipo -info` on this file directly to see "
                           "the underlying error.",
                           f"Re-derive the pin against tag v0.1.8 (this "
                           "project's pinned tag) and review the diff if the "
                           "archive itself looks corrupt."],
                )
            if slices != {args.macos_arch}:
                fail(
                    f"fetched {decoder} is {' '.join(sorted(slices))}, not "
                    f"{args.macos_arch} - the release asset does not match "
                    "the requested build architecture.",
                    hints=[f"CEYX_FETCH_SPECS['{ft}'] pinned the wrong "
                           "archive, or the release asset itself is "
                           "mislabelled.",
                           "Re-derive the pin against tag v0.1.8 (this "
                           "project's pinned tag) and review the diff."],
                )
            ok(f"fetched decoder architecture confirmed: "
               f"{' '.join(sorted(slices))}")

    placed_native = None
    if native_due:
        placed_native = build_native(target, layout, args)
        if args.native_target:
            return  # iteration aid: stop after the requested native targets
    else:
        nt = native_target_for(target)
        if nt:
            ok("native library already present - skipping the native build "
               "(pass --native always to force a rebuild).")

    if target == "macos":
        # Unconditional, and deliberately AFTER both the fetch and the local
        # native build: whatever produced the staged dylib, it is the file the
        # Flutter build is about to embed, so it is the file that must match.
        verify_placed_macos_arch(layout, args)

    if args.skip_flutter_build:
        phase("Phase 2: skipped (--skip-flutter-build)")
        return

    if target == "macos":
        enforce_macos_arch_stamp(layout, args)

    build_flutter(target, layout, mode, args, placed_native)


def build_all(layout, mode, args):
    for target in ALL_TARGETS:
        if supports_target(target):
            build_target(target, layout, mode, args)
        else:
            log(f"Skipping {target} build on {host_os()}")


def resolve_mode(args):
    mode = os.environ.get("BUILD_MODE", "release")
    if args.mode:
        mode = args.mode
    if mode not in ("debug", "profile", "release"):
        fail(f"unknown build mode '{mode}' (expected debug, profile or release).")
    return mode


def make_parser():
    epilog = ["Targets:"]
    for name, desc in TARGET_HELP:
        epilog.append(f"  {name:<12} {desc}")
    epilog += [
        "",
        "Examples:",
        "  python3 scripts/build_apps.py                       # macos, release",
        "  python3 scripts/build_apps.py web --debug",
        "  python3 scripts/build_apps.py all",
        "  python3 scripts/build_apps.py macos --check         # preflight only",
        "  python3 scripts/build_apps.py windows --native always --cfa-sample-dng sky.dng",
        "  python3 scripts/build_apps.py windows --clean",
        "  BUILD_MODE=debug python3 scripts/build_apps.py macos",
        "",
        "Exit codes:",
        "  0  success",
        "  1  a check, a build step or a verification failed",
        "",
        "Build outputs land under ./build/. The platform folders (macos/, android/,",
        "windows/, ...) are source/config, not build output.",
    ]
    p = argparse.ArgumentParser(
        prog="build_apps.py",
        description="Build Halcyon (native ceyx decoder + Flutter) for any supported target.",
        epilog="\n".join(epilog),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    p.add_argument("target", nargs="?", default="macos", choices=TARGETS,
                   help="What to build (default: macos).")
    mode = p.add_mutually_exclusive_group()
    mode.add_argument("--debug", dest="mode", action="store_const", const="debug",
                      help="Build in debug mode.")
    mode.add_argument("--profile", dest="mode", action="store_const", const="profile",
                      help="Build in profile mode.")
    mode.add_argument("--release", dest="mode", action="store_const", const="release",
                      help="Build in release mode (default; BUILD_MODE env also honoured).")
    p.add_argument("--check", action="store_true",
                   help="Run the Phase 0 host/tool checks only and exit non-zero if anything "
                        "required is missing. Builds nothing.")
    p.add_argument("--native", choices=["auto", "always", "never"], default="auto",
                   help="Native dng_decoder_native build: auto (default; build only when the "
                        "prebuilt library is missing), always, or never.")
    p.add_argument("--native-target", nargs="+", metavar="TARGET",
                   help="Configure, then build only these native CMake targets and stop "
                        "(iteration aid; skips library placement and the Flutter build).")
    p.add_argument("--skip-flutter-build", "--native-only", dest="skip_flutter_build",
                   action="store_true", help="Run the native phases only.")
    p.add_argument("--cfa-sample-dng", default="",
                   help="Optional blue-sky DNG sample. When given, a native build runs the "
                        "runbook S4 colour gate (blue-sky B >> R) on it; otherwise the gate is "
                        "skipped with a warning.")
    p.add_argument("--halide-sha256", default=None, metavar="HEX",
                   help="Verify the downloaded Halide distribution against this sha256, "
                        "overriding the built-in table. Use this if you have an INDEPENDENTLY "
                        "corroborated hash: the built-in values are trust-on-first-use (read "
                        "once from the same server that serves the asset), so they catch a "
                        "future substitution but not one that predates 2026-08-22.")
    p.add_argument("--fetch-native", action="store_true",
                   help="Obtain the target's native library from the PINNED ceyx "
                        "GitHub Release and place it, OVERWRITING any committed "
                        "copy (Linux/Windows/macOS). Without this flag a fetch "
                        "still happens automatically when the destination library "
                        "is absent - which is how a Linux build gets its .so.")
    p.add_argument("--ceyx-release", default="pinned", metavar="pinned|latest|verify|TAG",
                   help="Which ceyx release to use. 'pinned' (default) reads the "
                        "committed scripts/ceyx_release_pin.json and downloads by "
                        "tag without touching the rate-limited GitHub API. 'latest' "
                        "resolves the newest release via the API, records its real "
                        "per-asset sha256 (and artifacts.lock's own digest) back "
                        "into the pin file for review, and exits WITHOUT building - "
                        "it never builds unpinned. An explicit tag (e.g. v0.1.6) "
                        "does the same for that release, because the API's "
                        "'latest' is a mutable flag that can lag the newest "
                        "published release. 'verify' exercises the full "
                        "download + sha256 + artifacts.lock cross-check + extract "
                        "path for every pinned archive into a staging dir and "
                        "exits, writing nothing into the ceyx checkout.")
    p.add_argument("--ceyx-check-pin", action="store_true",
                   help="Network-free preflight: for every CEYX_FETCH_SPECS member with an "
                        "on-disk copy, compare its sha256 against the pin and print "
                        "PIN-OK/PIN-MISMATCH/PIN-ABSENT/PIN-UNCOVERED plus a PIN-SUMMARY line. "
                        "Builds nothing, fetches nothing. Exits non-zero on any mismatch.")
    p.add_argument("--clean", action="store_true",
                   help="Delete this target's build output before building (needed after a CMake "
                        "target rename - a cached target name cannot be updated in place).")
    p.add_argument("--desktop-arch", choices=["arm64", "x86_64"], default=None,
                   help="linux/windows build architecture (default x86_64). Must equal the "
                        "host's (no cross-compile); selects the pinned ceyx asset.")
    p.add_argument("--android-arch", choices=sorted(ANDROID_ARCHS), default=None,
                   help="android-apk: build one APK for this ABI only (arm64 -> arm64-v8a). "
                        "Default: Flutter's multi-ABI APK.")
    p.add_argument("--macos-arch", choices=["arm64", "x86_64", "universal"],
                   default=MACOS_DEFAULT_ARCH,
                   help=f"macOS architecture (default: {MACOS_DEFAULT_ARCH}). x86_64 (Intel) is "
                        "supported and cross-compiles from an Apple-silicon host; it consumes the "
                        "pinned macos-x86_64 ceyx asset, so pass --fetch-native when the other "
                        "architecture's dylib is already staged (both are placed into the same "
                        "directory, and a mismatch is now a hard failure). 'universal' is NOT "
                        "supported: the release publishes no fat archive, so there is no asset to "
                        "fetch and the build is refused rather than silently linking an x86_64 "
                        "slice with no native RAW decoder.")
    return p


def main():
    args = make_parser().parse_args()

    # Absolutize the S4 sample now: build_apps.py runs from the Halcyon repo, so
    # a relative --cfa-sample-dng passes the Phase-0 existence check here, but
    # test_cfa_color is invoked by run_checked with cwd=native/build, where the
    # same relative path resolves to nothing and LibRaw returns DATA_ERROR
    # (100008) on an empty read. Pinning it to an absolute path once removes the
    # cwd dependency for every downstream consumer.
    if args.cfa_sample_dng:
        args.cfa_sample_dng = os.path.abspath(args.cfa_sample_dng)

    print("=" * 62)
    print(" Halcyon build_apps.py - native + Flutter, one entry point")
    print("=" * 62)

    refresh_env_from_registry()
    layout = resolve_layout()
    mode = resolve_mode(args)

    step(f"halcyon: {layout.halcyon}")
    step(f"decoder: {layout.decoder}")
    step(f"host:    {host_os()}/{host_arch()}  mode: {mode}")

    if args.ceyx_check_pin:
        # Same early-exit shape as --check: network-free, builds nothing.
        mismatched = ceyx_check_pin(layout)
        print()
        print("=" * 62)
        if mismatched:
            print(" DONE - ceyx pin preflight found mismatch(es). No build ran.")
        else:
            print(" DONE - ceyx pin preflight clean. No build ran.")
        print("=" * 62)
        sys.exit(1 if mismatched else 0)

    if args.ceyx_release == "verify":
        # Mechanism proof only: verifies the pinned archives end-to-end and
        # STOPS. Nothing is placed in the ceyx checkout, so it is safe to run
        # on any host regardless of which platform it can build.
        verify_ceyx_release(layout)
        print()
        print("=" * 62)
        print(" DONE - ceyx pinned assets verified. No build ran.")
        print("=" * 62)
        return

    if args.ceyx_release != "pinned":
        # Opt-in pin update: rewrite the pin from the named release and STOP.
        # Never builds against an unpinned version (task decision).
        update_ceyx_pin_latest(
            layout, tag=None if args.ceyx_release == "latest" else args.ceyx_release)
        print()
        print("=" * 62)
        print(" DONE - ceyx pin rewritten; review and commit it. No build ran.")
        print("=" * 62)
        return

    aborted = False
    try:
        if args.target == "all":
            if args.check:
                for t in ALL_TARGETS:
                    if supports_target(t):
                        build_target(t, layout, mode, args)
            else:
                build_all(layout, mode, args)
        else:
            build_target(args.target, layout, mode, args)
    except SystemExit:
        aborted = True  # fail() on its way out - do not label that run "DONE"
        raise
    finally:
        # The summary must print on every exit path, including the
        # --native-target early return, so warnings can never vanish.
        print()
        print("=" * 62)
        if aborted:
            print(f" ABORTED with {WARNING_COUNT} warning(s) - see the ERROR above."
                  if WARNING_COUNT else " ABORTED - see the ERROR above.")
        elif WARNING_COUNT:
            print(f" DONE with {WARNING_COUNT} warning(s) - review the [warn] lines above.")
        else:
            print(" DONE - no warnings.")
        print("=" * 62)


if __name__ == "__main__":
    main()
