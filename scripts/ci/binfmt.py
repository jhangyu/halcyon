"""Binary-format readers for the R-7 assertion suite: executable architecture
(Mach-O / universal / ELF / PE headers) and PE import tables. Pure functions over
bytes; stdlib only; no subprocess (G-1/G-3)."""

from __future__ import annotations

import struct

_MACHO_CPU = {0x0100000C: "arm64", 0x01000007: "x86_64", 0x00000007: "i386"}
_ELF_MACHINE = {0x3E: "x86_64", 0xB7: "aarch64", 0x28: "arm", 0x03: "i386"}
_PE_MACHINE = {0x8664: "x86_64", 0xAA64: "arm64", 0x14C: "i386"}


def machine_arch(data):
    """Return the architecture name encoded in a Mach-O/ELF/PE header.

    Raises ValueError when the bytes are not a recognised executable format.
    """
    if len(data) < 64:
        raise ValueError("file too short to carry an executable header")
    magic = data[:4]
    if magic in (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe"):  # Mach-O 64/32 LE
        cputype = struct.unpack_from("<I", data, 4)[0]
        return _MACHO_CPU.get(cputype, f"macho-cputype-0x{cputype:x}")
    if magic == b"\xca\xfe\xba\xbe":  # universal binary
        count = struct.unpack_from(">I", data, 4)[0]
        slices = []
        for index in range(count):
            cputype = struct.unpack_from(">I", data, 8 + index * 20)[0]
            slices.append(_MACHO_CPU.get(cputype, f"0x{cputype:x}"))
        return "+".join(slices)
    if magic == b"\x7fELF":
        endian = "<" if data[5] == 1 else ">"
        machine = struct.unpack_from(endian + "H", data, 18)[0]
        return _ELF_MACHINE.get(machine, f"elf-machine-0x{machine:x}")
    if magic[:2] == b"MZ":
        pe_offset = struct.unpack_from("<I", data, 0x3C)[0]
        if data[pe_offset : pe_offset + 4] != b"PE\x00\x00":
            raise ValueError("MZ header without a PE signature")
        machine = struct.unpack_from("<H", data, pe_offset + 4)[0]
        return _PE_MACHINE.get(machine, f"pe-machine-0x{machine:x}")
    raise ValueError(f"unrecognised executable format (magic {magic!r})")


def pe_imports(data):
    """Return (static, delayed) imported DLL names of a PE image, lowercased.

    Read from data directories 1 (import) and 13 (delay import); raises
    ValueError when the bytes are not a PE image.
    """
    if data[:2] != b"MZ":
        raise ValueError("not a PE image (no MZ header)")
    pe_offset = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe_offset : pe_offset + 4] != b"PE\x00\x00":
        raise ValueError("MZ header without a PE signature")
    sections_count = struct.unpack_from("<H", data, pe_offset + 6)[0]
    optional_size = struct.unpack_from("<H", data, pe_offset + 20)[0]
    optional = pe_offset + 24
    magic = struct.unpack_from("<H", data, optional)[0]
    directories = optional + (112 if magic == 0x20B else 96)
    sections = [
        struct.unpack_from("<IIII", data, optional + optional_size + i * 40 + 8)
        for i in range(sections_count)
    ]

    def offset(rva):
        for virtual_size, virtual_address, raw_size, raw_offset in sections:
            if virtual_address <= rva < virtual_address + max(virtual_size, raw_size):
                return rva - virtual_address + raw_offset
        raise ValueError(f"RVA 0x{rva:x} lies in no section")

    def names(index, stride, name_field):
        rva = struct.unpack_from("<I", data, directories + index * 8)[0]
        found = []
        if not rva:
            return found
        cursor = offset(rva)
        while True:
            name_rva = struct.unpack_from("<I", data, cursor + name_field)[0]
            if not name_rva:
                return found
            start = offset(name_rva)
            found.append(data[start : data.index(b"\x00", start)].decode("ascii").lower())
            cursor += stride

    return names(1, 20, 12), names(13, 32, 4)


def parse_dwarfdump_uuid(stdout):
    """First LC_UUID in `dwarfdump --uuid` output, or None.

    Expected line shape: "UUID: 328BA3A4-A7F1-3FF9-BB8F-374BC06BFFCA (arm64) <path>".
    A universal binary prints one line per slice; the FIRST is returned. The
    single parser for both readers (assertions.py H-DECODER-HASH stage 3 and
    build_apps.py's pin writer), so they cannot drift into two derivations of
    the same identifier."""
    for line in stdout.splitlines():
        line = line.strip()
        if line.startswith("UUID:"):
            parts = line.split()
            if len(parts) >= 2:
                return parts[1]
    return None


def elf_needed(data):
    """DT_NEEDED sonames of a 64-bit little-endian ELF shared object, in order.

    Read from the SHT_DYNAMIC section and its linked string table (stripped
    libraries keep section headers). Raises ValueError for a missing
    SHT_DYNAMIC section (never a vacuous []) and for anything that is not
    ELF64 little-endian (x86_64 and aarch64 are both exactly that).
    """
    if data[:4] != b"\x7fELF":
        raise ValueError("not an ELF image (no ELF magic)")
    if data[4] != 2 or data[5] != 1:
        raise ValueError("only 64-bit little-endian ELF is supported")
    shoff = struct.unpack_from("<Q", data, 0x28)[0]
    shentsize, shnum = struct.unpack_from("<HH", data, 0x3A)
    sections = []
    for index in range(shnum):
        base = shoff + index * shentsize
        sh_type = struct.unpack_from("<I", data, base + 4)[0]
        sh_offset, sh_size = struct.unpack_from("<QQ", data, base + 0x18)
        sh_link = struct.unpack_from("<I", data, base + 0x28)[0]
        sections.append((sh_type, sh_offset, sh_size, sh_link))
    if not any(sh_type == 6 for sh_type, *_ in sections):  # SHT_DYNAMIC
        raise ValueError("ELF has no SHT_DYNAMIC section (stripped section headers?)")
    needed = []
    for sh_type, offset, size, link in sections:
        if sh_type != 6:  # SHT_DYNAMIC
            continue
        str_offset = sections[link][1]
        for entry in range(offset, offset + size, 16):
            tag, value = struct.unpack_from("<qQ", data, entry)
            if tag == 0:  # DT_NULL
                break
            if tag == 1:  # DT_NEEDED
                end = data.index(b"\x00", str_offset + value)
                needed.append(data[str_offset + value : end].decode("ascii"))
    return needed


_APK_SIG_BLOCK_MAGIC = b"APK Sig Block 42"
# APK Signature Scheme v3 and v2 block ids, v3 first: a v3 signer is what
# Android 9+ (and so every device minSdk 29 allows) compares at update time.
_APK_SIGNATURE_SCHEME_IDS = ((0xF05368C0, "v3"), (0x7109871A, "v2"))
_ZIP_EOCD_MAGIC = b"PK\x05\x06"
_ZIP_EOCD_MAX_SPAN = 22 + 0xFFFF  # fixed record plus the largest zip comment


def _length_prefixed(data, offset):
    """(payload, next_offset) of a uint32-LE length-prefixed field."""
    size = struct.unpack_from("<I", data, offset)[0]
    start = offset + 4
    if start + size > len(data):
        raise ValueError(f"length-prefixed field at {offset} overruns its container")
    return data[start : start + size], start + size


def _length_prefixed_items(data):
    items, offset = [], 0
    while offset < len(data):
        item, offset = _length_prefixed(data, offset)
        items.append(item)
    return items


def apk_signer_certificates(data):
    """(scheme, [DER certificate of each signer]) from an APK's signing block.

    Reads the APK Signing Block that sits just before the zip central
    directory, prefers the v3 scheme over v2, and returns each signer's first
    (leaf) certificate. Raises ValueError when there is no signing block or it
    carries neither scheme (an unsigned or v1-only APK), never a vacuous [].
    """
    eocd = data.rfind(_ZIP_EOCD_MAGIC, max(0, len(data) - _ZIP_EOCD_MAX_SPAN))
    if eocd < 0:
        raise ValueError("not a zip archive (no end-of-central-directory record)")
    cd_offset = struct.unpack_from("<I", data, eocd + 16)[0]
    if cd_offset < 24 or data[cd_offset - 16 : cd_offset] != _APK_SIG_BLOCK_MAGIC:
        raise ValueError("no APK Signing Block before the central directory (unsigned or v1-only)")
    block_size = struct.unpack_from("<Q", data, cd_offset - 24)[0]
    block_start = cd_offset - block_size - 8
    pairs = {}
    offset = block_start + 8
    while offset < cd_offset - 24:
        pair_size, pair_id = struct.unpack_from("<QI", data, offset)
        pairs[pair_id] = data[offset + 12 : offset + 8 + pair_size]
        offset += 8 + pair_size
    for scheme_id, scheme in _APK_SIGNATURE_SCHEME_IDS:
        if scheme_id not in pairs:
            continue
        signers, _ = _length_prefixed(pairs[scheme_id], 0)
        certificates = []
        for signer in _length_prefixed_items(signers):
            signed_data, _ = _length_prefixed(signer, 0)
            _digests, after_digests = _length_prefixed(signed_data, 0)
            certs, _ = _length_prefixed(signed_data, after_digests)
            certificates.append(_length_prefixed_items(certs)[0])
        return scheme, certificates
    raise ValueError(f"APK Signing Block carries neither a v3 nor a v2 signature (ids {sorted(pairs)})")
