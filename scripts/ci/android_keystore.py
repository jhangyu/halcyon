"""Place the Android release keystore for the Gradle release build.

CI: the workflow passes the keystore as base64 in HALCYON_ANDROID_KEYSTORE_BASE64
(a repo secret). This decodes it to $RUNNER_TEMP/halcyon-release.keystore and
appends HALCYON_ANDROID_KEYSTORE_FILE=<path> to $GITHUB_ENV, so the later build
step (which gets the passwords and alias as secrets) can sign with it;
android/app/build.gradle.kts reads those variables.

Local (prepush leg clones, developer machines): no secret in the environment,
so android/key.properties must exist instead. Neither present = fail loudly,
never a debug-key build. Stdlib only; never prints key material.
"""

from __future__ import annotations

import base64
import binascii
import os
import sys
from pathlib import Path

SECRET_ENV = "HALCYON_ANDROID_KEYSTORE_BASE64"
PATH_ENV = "HALCYON_ANDROID_KEYSTORE_FILE"
KEYSTORE_NAME = "halcyon-release.keystore"
KEY_PROPERTIES = Path(__file__).resolve().parents[2] / "android" / "key.properties"


def main():
    encoded = os.environ.get(SECRET_ENV, "")
    if not encoded:
        if KEY_PROPERTIES.is_file():
            print(f"KEYSTORE: {SECRET_ENV} unset; Gradle signs with {KEY_PROPERTIES}")
            return 0
        print(f"ERROR: release signing key missing: expected {SECRET_ENV} (CI secret) "
              f"or {KEY_PROPERTIES}, found neither", file=sys.stderr)
        return 1
    temp, github_env = os.environ.get("RUNNER_TEMP"), os.environ.get("GITHUB_ENV")
    if not temp or not github_env:
        print(f"ERROR: {SECRET_ENV} is set but RUNNER_TEMP={temp!r} GITHUB_ENV={github_env!r}; "
              "expected both (a GitHub Actions runner)", file=sys.stderr)
        return 1
    try:
        data = base64.b64decode(encoded, validate=True)
    except binascii.Error as exc:
        print(f"ERROR: {SECRET_ENV} is not valid base64: {exc}", file=sys.stderr)
        return 1
    dest = Path(temp) / KEYSTORE_NAME
    dest.write_bytes(data)
    with open(github_env, "a", encoding="utf-8") as fh:
        fh.write(f"{PATH_ENV}={dest}\n")
    print(f"KEYSTORE: wrote {len(data)} bytes to {dest}; exported {PATH_ENV}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
