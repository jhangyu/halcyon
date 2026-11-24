#!/usr/bin/env python3
"""One-shot Halcyon perf capture (macOS, Windows, Linux).

Does the whole loop:
  1. Launches `flutter run -d <macos|windows|linux> --dart-define=HALCYON_PERF_LOG=1` with the
     PERF| event log redirected into docs/logs/<today>/ (via the
     HALCYON_PERF_LOG_DIR dart-define, so nothing lands in the system temp dir).
  2. Waits for the app to come up, then waits for you to press Enter (set up
     the window / open the photo folder first).
     With --exe PATH it starts an already-built app instead (build it with
     `flutter build <macos|windows> --release --dart-define=HALCYON_PERF_LOG=1`);
     the log then lands in the system temp dir at the path the app prints.
  3. Captures --duration seconds (default 20): the PERF| log slice covering
     exactly that window, plus the `sample` call graph where the platform has
     that sampler (macOS only). The PERF| part is identical on every platform.
     The report states frames rendered while idle and frames per photo switch,
     so leave the app untouched for the idle part and switch photos for the rest.
  4. Runs tools/perf/analyze_perf.py on both artifacts, then quits the app.

Usage:
  python3 tools/perf/capture_perf.py [--duration 20] [--label capture]
                                  [--keep-running] [--mode debug|profile|release] [--exe PATH]
"""

import argparse
import datetime
import os
import re
import subprocess
import sys
import shutil
import threading

APP_START_TIMEOUT_S = 300
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)
DEVICE = {"darwin": "macos", "win32": "windows", "linux": "linux"}[sys.platform]

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
ANALYZE = os.path.join(REPO, "tools", "perf", "analyze_perf.py")
READY_RE = re.compile(r"HALCYON_PERF_LOG active -- writing to (\S+)")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--duration", type=int, default=20)
    ap.add_argument("--label", default="capture")
    ap.add_argument("--keep-running", action="store_true",
                    help="leave the app running after analysis")
    ap.add_argument("--mode", choices=("debug", "profile", "release"),
                    default="debug", help="flutter run build mode")
    ap.add_argument("--exe", help="already-built Halcyon executable to run "
                    "instead of `flutter run` (must be built with "
                    "HALCYON_PERF_LOG=1)")
    args = ap.parse_args()

    outdir = os.path.join(REPO, "docs", "logs",
                          datetime.date.today().isoformat())
    os.makedirs(outdir, exist_ok=True)
    stamp = datetime.datetime.now().strftime("%H%M%S")
    base = os.path.join(outdir, f"{args.label}_{stamp}")

    if args.exe:
        print(f"launching {args.exe} ...")
        command = [args.exe]
    else:
        print(f"launching flutter run -d {DEVICE} --{args.mode} (perf log on)...")
        command = [shutil.which("flutter") or sys.exit("flutter not on PATH"),
                   "run", "-d", DEVICE, f"--{args.mode}",
                   "--dart-define=HALCYON_PERF_LOG=1",
                   f"--dart-define=HALCYON_PERF_LOG_DIR={outdir}"]
    proc = subprocess.Popen(
        command,
        cwd=REPO, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT, text=True, creationflags=NO_WINDOW)

    log_path = None
    # Serializes writes to the real terminal between the background pump
    # thread (constant flutter/log chatter) and the main thread's input()
    # prompt below. Without this, a pump write landing between input()'s
    # prompt-write and its read can scroll the "type 's' + Enter" prompt off
    # screen while the terminal is still accepting keystrokes -- functionally
    # harmless (typing blind still works) but reads as "the prompt never
    # showed up / nothing happens when I type", which is the reported
    # symptom. Re-printing the prompt on every loop iteration (below) means
    # the user always sees it again even if an earlier one got buried.
    out_lock = threading.Lock()
    ready = threading.Event()

    def pump():
        nonlocal log_path
        for line in proc.stdout:
            with out_lock:
                sys.stdout.write("  | " + line)
                sys.stdout.flush()
            m = READY_RE.search(line)
            if m:
                log_path = m.group(1)
                ready.set()
        ready.set()  # stdout closed: the process ended

    t = threading.Thread(target=pump, daemon=True)
    t.start()

    if not ready.wait(timeout=APP_START_TIMEOUT_S) or log_path is None:
        sys.exit("flutter run exited or timed out before the app started")
    pid = int(re.search(r"halcyon_perf_(\d+)\.log", log_path).group(1))
    print(f"\napp up: pid={pid}\nPERF log: {log_path}")

    # Stray newlines buffered during the build make a bare input() return
    # instantly (observed twice); requiring a literal token is immune to that.
    # Holding out_lock across the input() call blocks the pump thread from
    # interleaving flutter's continuing build/log chatter with the prompt
    # while we're waiting on the user (see out_lock comment above) -- this is
    # what was making the "type 's' + Enter" prompt appear to vanish/never
    # respond in real runs.
    with out_lock:
        print("\n" + "=" * 70)
    answer = ""
    while answer.strip().lower() != "s":
        with out_lock:
            answer = input(f"READY — set up the window, then type 's' + Enter "
                            f"to START the {args.duration}s capture: ")
        if answer.strip().lower() != "s":
            print("(waiting — type 's' then Enter when ready)")
    print(f"START {datetime.datetime.now():%H:%M:%S} — capturing "
          f"{args.duration}s, do your loading now...")

    log_start = os.path.getsize(log_path) if os.path.exists(log_path) else 0
    sample_path = f"{base}_sample.txt"
    artifacts = []
    if sys.platform == "darwin":
        print(f"capturing... (sample {args.duration}s @1ms)")
        rc = subprocess.run(["sample", str(pid), str(args.duration), "1",
                             "-f", sample_path],
                            stdout=subprocess.DEVNULL,
                            stderr=subprocess.STDOUT,
                            creationflags=NO_WINDOW).returncode
        if rc == 0 and os.path.exists(sample_path):
            artifacts.append(("sample", sample_path))
        else:
            print(f"!! sample failed (rc={rc})")
    else:
        print(f"capturing {args.duration}s (no call-graph sampler on {DEVICE})...")
        threading.Event().wait(args.duration)  # user-chosen capture window
    # The slice below can miss the final <=300 ms of events (the app's periodic
    # flush); harmless for per-window counts.

    if os.path.exists(log_path):
        with open(log_path, "rb") as fh:
            fh.seek(log_start)
            chunk = fh.read()
        slice_path = f"{base}_perf.log"
        with open(slice_path, "wb") as fh:
            fh.write(chunk)
        if chunk.strip():
            artifacts.append(("log", slice_path))
        else:
            print("!! PERF log grew 0 bytes during the capture window")

    if not args.keep_running:
        print("quitting app...")
        try:
            # `flutter run`'s hot-reload key-command reader only switches into
            # single-keystroke (no-Enter) mode when its stdin is a real TTY
            # (flutter_tools' AnsiTerminal.keystrokes checks
            # stdio.stdinHasTerminal). Here stdin is a plain
            # subprocess.PIPE, so flutter_tools falls back to reading stdin
            # as newline-delimited lines -- a bare "q" with no trailing "\n"
            # sits in its line buffer forever and is never dispatched. That
            # made every run pay the full 15s `wait(timeout=...)` before
            # falling through to terminate() (and, worse, terminate() can
            # leave the actual macOS app process it spawned running instead
            # of getting flutter's own graceful app-shutdown path). Sending
            # "q\n" lets flutter's LineSplitter see the command immediately.
            if args.exe:
                proc.terminate()
            else:
                proc.stdin.write("q\n")
                proc.stdin.flush()
            proc.wait(timeout=15)
        except Exception:
            proc.terminate()

    print(f"\nartifacts under {outdir}/:")
    for _, p in artifacts:
        print(f"  {os.path.basename(p)}")
    for mode, p in artifacts:
        print(f"\n{'=' * 70}\n== analyze_perf.py {mode} "
              f"{os.path.basename(p)}\n{'=' * 70}")
        subprocess.run([sys.executable, ANALYZE, mode, p], creationflags=NO_WINDOW)
    return 0


if __name__ == "__main__":
    sys.exit(main())
