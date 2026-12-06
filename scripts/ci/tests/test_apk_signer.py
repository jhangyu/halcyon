"""H-APK-SIGNER instrument: binfmt.apk_signer_certificates reads the signer
certificate out of a synthetic APK Signing Block (stdlib only), prefers v3 over
v2, and refuses an APK without a signing block instead of returning []."""

from __future__ import annotations

import struct
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from ci import binfmt  # noqa: E402

V2, V3 = 0x7109871A, 0xF05368C0


def _lp(payload):
    return struct.pack("<I", len(payload)) + payload


def _scheme_value(cert):
    signed_data = _lp(b"") + _lp(_lp(cert))  # digests, certificates
    return _lp(_lp(_lp(signed_data)))  # signers -> signer -> signed data


def make_apk(schemes):
    """Zip-shaped bytes: entries, APK Signing Block, empty central dir, EOCD."""
    body = b"PK\x03\x04 entries"
    pairs = b"".join(struct.pack("<QI", len(v) + 4, i) + v for i, v in schemes.items())
    block = b""
    if schemes:
        size = len(pairs) + 8 + 16
        block = struct.pack("<Q", size) + pairs + struct.pack("<Q", size) + b"APK Sig Block 42"
    cd_offset = len(body) + len(block)
    eocd = b"PK\x05\x06" + b"\x00" * 12 + struct.pack("<IH", cd_offset, 0)
    return body + block + eocd


class ApkSignerCertificates(unittest.TestCase):
    def test_v2_certificate(self):
        self.assertEqual(binfmt.apk_signer_certificates(make_apk({V2: _scheme_value(b"CERT2")})),
                         ("v2", [b"CERT2"]))

    def test_v3_preferred_over_v2(self):
        apk = make_apk({V2: _scheme_value(b"CERT2"), V3: _scheme_value(b"CERT3")})
        self.assertEqual(binfmt.apk_signer_certificates(apk), ("v3", [b"CERT3"]))

    def test_unsigned_apk_raises(self):
        with self.assertRaises(ValueError):
            binfmt.apk_signer_certificates(make_apk({}))


if __name__ == "__main__":
    unittest.main()
