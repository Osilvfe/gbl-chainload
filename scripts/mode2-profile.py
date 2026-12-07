#!/usr/bin/env python3
"""mode2-profile — host tooling for gbl-chainload mode-2 profiles.

Subcommands:
  derive  <vbmeta.img> -o <profile.toml>  — derive a profile TOML from a
                                            stock vbmeta image.
  compile <profile.toml> -o <profile.bin> — compile a profile TOML to the
                                            120-byte gbl_mode2_profile binary.

The derived values mirror what KeymasterClient.c hashes in the GREEN-locked
branch; the AVB logic is ported from the canoe reference ota_to_overrides.py.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import re
import struct
import sys
from pathlib import Path
from typing import Sequence

try:
    import tomllib  # Python 3.11+
except ModuleNotFoundError:  # pragma: no cover
    import tomli as tomllib  # vendored backport for older hosts

# ---- gbl_mode2_profile binary layout (tools/shared/gbl_mode2_profile.h) ----
M2P_MAGIC = b"GM2P"
M2P_VERSION = 1
M2P_SIZE = 120
# struct: magic[4] version:u16 reserved:u16 is_unlocked:u32 color:u32
#         system_version:u32 system_spl:u32 rot_digest[32] pubkey_digest[32] vbh[32]
M2P_STRUCT = "<4sHHIIII32s32s32s"
assert struct.calcsize(M2P_STRUCT) == M2P_SIZE


# ===================== avbtool integration =====================

def _import_avbtool():
    """avbtool.py is a script, not a packaged module. Honor $AVBTOOL, then
    fall back to ~/avbtool.py and a couple of standard locations."""
    candidates = []
    env = os.environ.get("AVBTOOL")
    if env:
        candidates.append(Path(env))
    candidates += [
        Path.home() / "avbtool.py",
        Path("/usr/bin/avbtool"),
        Path("/usr/local/bin/avbtool"),
    ]
    for path in candidates:
        if path.is_file():
            sys.path.insert(0, str(path.parent))
            try:
                return __import__(path.stem), path
            except Exception as e:
                print(f"warning: failed to import {path}: {e}", file=sys.stderr)
    raise SystemExit(
        "error: avbtool.py not found. Set AVBTOOL=/path/to/avbtool.py "
        "or place it at ~/avbtool.py."
    )


def _read_pubkey_blob(blob: bytes, avbtool, vbmeta_path: Path) -> bytes:
    """Pull the raw AVB pubkey blob out of a vbmeta image."""
    if len(blob) < 256:
        raise SystemExit(f"error: {vbmeta_path}: too small to be a vbmeta image")
    header = avbtool.AvbVBMetaHeader(blob[:256])
    aux_off = 256 + header.authentication_data_block_size
    pk_off = aux_off + header.public_key_offset
    pk_size = header.public_key_size
    if pk_size == 0:
        raise SystemExit(f"error: {vbmeta_path}: vbmeta has no public key (unsigned?)")
    if pk_off + pk_size > len(blob):
        raise SystemExit(f"error: {vbmeta_path}: public key extends past file")
    return blob[pk_off:pk_off + pk_size]


def _parse_props(blob: bytes, avbtool) -> dict:
    """Flatten the vbmeta property descriptors into a dict."""
    header = avbtool.AvbVBMetaHeader(blob[:256])
    aux_off = 256 + header.authentication_data_block_size
    aux = blob[aux_off:aux_off + header.auxiliary_data_block_size]
    props = {}
    for desc in avbtool.parse_descriptors(aux):
        if isinstance(desc, avbtool.AvbPropertyDescriptor):
            key = desc.key.decode() if isinstance(desc.key, bytes) else desc.key
            val = desc.value.decode() if isinstance(desc.value, bytes) else desc.value
            props[key] = val
    return props


def _blob_len(blob: bytes, label: str) -> int:
    """Length of the meaningful part of a vbmeta image (header + auth + aux)."""
    if len(blob) < 256 or blob[:4] != b"AVB0":
        raise SystemExit(f"error: {label}: not a vbmeta image (bad magic)")
    auth = int.from_bytes(blob[12:20], "big")
    aux = int.from_bytes(blob[20:28], "big")
    size = 256 + auth + aux
    if size > len(blob):
        raise SystemExit(
            f"error: {label}: vbmeta declares {size} bytes but file is only {len(blob)}")
    return size


def _chain_slice(path: Path) -> bytes:
    """Load one chained vbmeta blob.

    Accepts a standalone vbmeta image (`AVB0` at 0) or a whole partition image
    carrying an AVB footer (`AVBf` in the last 64 bytes).
    """
    data = path.read_bytes()
    if len(data) >= 256 and data[:4] == b"AVB0":
        return data[:_blob_len(data, str(path))]
    if len(data) >= 64 and data[-64:-60] == b"AVBf":
        foot = data[-64:]
        offset = int.from_bytes(foot[20:28], "big")
        size = int.from_bytes(foot[28:36], "big")
        if offset + size > len(data):
            raise SystemExit(
                f"error: {path}: partition truncated "
                f"(vbmeta at {offset}+{size}, file {len(data)})")
        return data[offset:offset + size]
    raise SystemExit(f"error: {path}: not a vbmeta image and no AVB footer")


def _chain_descriptors(blob: bytes) -> list:
    """Names of the chain partitions declared by the root vbmeta (best effort)."""
    if len(blob) < 256 or blob[:4] != b"AVB0":
        return []
    auth = int.from_bytes(blob[12:20], "big")
    aux = int.from_bytes(blob[20:28], "big")
    if 256 + auth + aux > len(blob):
        return []
    desc = blob[256 + auth:256 + auth + aux]
    names = []
    off = 0
    while off + 16 <= len(desc):
        tag = int.from_bytes(desc[off:off + 8], "big")
        nbf = int.from_bytes(desc[off + 8:off + 16], "big")
        if tag == 4 and nbf >= 76:  # AVB_DESCRIPTOR_TAG_CHAIN_PARTITION
            body = desc[off + 16:off + 16 + nbf]
            name_len = int.from_bytes(body[4:8], "big")
            name = body[76:76 + name_len]
            names.append(name.decode("utf-8", "replace"))
        if nbf == 0:
            break
        off += 16 + nbf
    return names


def _compute_vbh(blob: bytes, avbtool, chain: Sequence[Path] = ()) -> bytes:
    """vbh = sha256(root_blob || chain_blob[0] || chain_blob[1] || …).

    This mirrors ABL's `ComputeVbMetaDigest()` (`VerifiedBoot.c`), which hashes
    every loaded vbmeta image in chain-descriptor order and publishes the result
    as `androidboot.vbmeta.digest`; KeyMint SET_VBH receives the same value.

    Hashing the root blob alone is only correct for a device whose root vbmeta
    carries no chain descriptors. For a typical Qualcomm image the chain also
    covers boot, dtbo, recovery, vbmeta_system and vbmeta_vendor, so pass
    `--chain` for each of them in descriptor order or the profile's `vbh` will
    not match the device.
    """
    ctx = hashlib.sha256()
    ctx.update(blob[:_blob_len(blob, "root vbmeta")])
    for path in chain:
        ctx.update(_chain_slice(Path(path)))
    return ctx.digest()


# ===================== encoders =====================

def _encode_os_version(version: str) -> int:
    """Bootloader-domain OS version: (Major<<14)|(Minor<<7)|SubMinor."""
    parts = (version or "0").split(".")
    while len(parts) < 3:
        parts.append("0")
    try:
        major, minor, sub = (int(parts[i]) for i in range(3))
    except ValueError:
        raise SystemExit(
            f"error: OS version {version!r} is not a valid M.N.P version string")
    if minor > 0x7F or sub > 0x7F:
        raise SystemExit(f"error: OS version {version!r} component exceeds 7-bit limit")
    if major > 0x3FFFF:
        raise SystemExit(
            f"error: OS version {version!r} major {major} exceeds 18-bit limit")
    return (major << 14) | (minor << 7) | sub


def _encode_spl(spl: str) -> int:
    """Bootloader-domain SPL: (Day<<11)|((Year-2000)<<4)|Month."""
    m = re.match(r"^(\d{4})-(\d{2})-(\d{2})", spl or "")
    if not m:
        raise SystemExit(
            f"error: unrecognized security patch {spl!r} (expected YYYY-MM-DD)")
    year, month, day = (int(g) for g in m.groups())
    if not (2000 <= year <= 2127):
        raise SystemExit(f"error: SPL year {year} out of range (2000-2127)")
    if not (1 <= month <= 12) or not (1 <= day <= 31):
        raise SystemExit(f"error: SPL {spl!r} has out-of-range month/day")
    return (day << 11) | ((year - 2000) << 4) | month


# ===================== derive =====================

def cmd_derive(args) -> int:
    vbmeta_path = Path(args.vbmeta)
    if not vbmeta_path.is_file():
        raise SystemExit(f"error: vbmeta image not found: {vbmeta_path}")

    avbtool, _avbtool_path = _import_avbtool()
    blob = vbmeta_path.read_bytes()

    pubkey = _read_pubkey_blob(blob, avbtool, vbmeta_path)
    props = _parse_props(blob, avbtool)

    rot_digest = hashlib.sha256(pubkey + b"\x00").digest()
    pubkey_digest = hashlib.sha256(pubkey).digest()
    chain = list(getattr(args, "chain", None) or [])
    if not chain:
        chains = _chain_descriptors(blob)
        if chains:
            print(
                "warning: root vbmeta declares chain partitions "
                f"({', '.join(chains)}); --chain was not given, so vbh is the "
                "root-only digest and will NOT match the device's "
                "androidboot.vbmeta.digest / KeyMint SET_VBH",
                file=sys.stderr,
            )
    vbh = _compute_vbh(blob, avbtool, chain)

    os_ver_str = props.get("com.android.build.boot.os_version")
    spl_str = props.get("com.android.build.boot.security_patch")
    if os_ver_str is None:
        raise SystemExit(
            "error: vbmeta has no com.android.build.boot.os_version property")
    if spl_str is None:
        raise SystemExit(
            "error: vbmeta has no com.android.build.boot.security_patch property")
    os_ver = _encode_os_version(os_ver_str)
    spl = _encode_spl(spl_str)

    src_sha = hashlib.sha256(blob).hexdigest()
    toml = (
        f"# generated by mode2-profile derive\n"
        f"# source: {vbmeta_path!r}\n"
        f"# sha256: {src_sha}\n"
        f"# os_version: {os_ver_str!r} -> 0x{os_ver:x}   "
        f"spl: {spl_str!r} -> 0x{spl:x}\n"
        f"version        = 1\n"
        f"is_unlocked    = 0\n"
        f"color          = 0\n"
        f"system_version = 0x{os_ver:x}\n"
        f"system_spl     = 0x{spl:x}\n"
        f'rot_digest     = "{rot_digest.hex()}"\n'
        f'pubkey_digest  = "{pubkey_digest.hex()}"\n'
        f'vbh            = "{vbh.hex()}"\n'
    )
    Path(args.output).write_text(toml)
    print(f"wrote {args.output}")
    print(f"  rot_digest    = {rot_digest.hex()}")
    print(f"  pubkey_digest = {pubkey_digest.hex()}")
    print(f"  vbh           = {vbh.hex()}")
    print(f"  os_version    = {os_ver_str!r} -> 0x{os_ver:x}")
    print(f"  spl           = {spl_str!r} -> 0x{spl:x}")
    return 0


# ===================== compile =====================

M2P_KEYS = {"version", "is_unlocked", "color", "system_version",
            "system_spl", "rot_digest", "pubkey_digest", "vbh"}


def _req(d: dict, key: str, typ):
    if key not in d:
        raise SystemExit(f"error: '{key}' missing from profile")
    v = d[key]
    if not isinstance(v, typ):
        raise SystemExit(f"error: '{key}' has wrong type (expected {typ.__name__})")
    return v


def _digest(d: dict, key: str) -> bytes:
    s = _req(d, key, str)
    if len(s) != 64 or re.fullmatch(r"[0-9a-f]{64}", s) is None:
        raise SystemExit(f"error: '{key}' must be 64 lowercase-hex chars")
    return bytes.fromhex(s)


def cmd_compile(args) -> int:
    toml_path = Path(args.toml)
    if not toml_path.is_file():
        raise SystemExit(f"error: profile not found: {toml_path}")
    try:
        with toml_path.open("rb") as _fh:
            prof = tomllib.load(_fh)
    except tomllib.TOMLDecodeError as e:
        raise SystemExit(f"error: malformed profile TOML: {e}")

    unknown = set(prof) - M2P_KEYS
    if unknown:
        raise SystemExit(f"error: unknown key(s) in profile: {', '.join(sorted(unknown))}")

    if _req(prof, "version", int) != 1:
        raise SystemExit(f"error: profile version {prof['version']}, expected 1")
    is_unlocked    = _req(prof, "is_unlocked", int)
    color          = _req(prof, "color", int)
    system_version = _req(prof, "system_version", int)
    system_spl     = _req(prof, "system_spl", int)
    rot_digest     = _digest(prof, "rot_digest")
    pubkey_digest  = _digest(prof, "pubkey_digest")
    vbh            = _digest(prof, "vbh")

    if is_unlocked not in (0, 1):
        raise SystemExit(f"error: is_unlocked must be 0 or 1 (got {is_unlocked})")
    if color not in (0, 1, 2, 3):
        raise SystemExit(f"error: color must be 0..3 (got {color})")
    for name, v in (("system_version", system_version), ("system_spl", system_spl)):
        if not (0 <= v <= 0xFFFFFFFF):
            raise SystemExit(f"error: {name} out of u32 range (got {v})")

    blob = struct.pack(M2P_STRUCT, M2P_MAGIC, M2P_VERSION, 0,
                       is_unlocked, color, system_version, system_spl,
                       rot_digest, pubkey_digest, vbh)
    assert len(blob) == M2P_SIZE
    Path(args.output).write_bytes(blob)
    print(f"wrote {args.output} ({len(blob)} bytes)")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(prog="mode2-profile",
                                 description="gbl-chainload mode-2 profile tooling")
    sub = ap.add_subparsers(dest="cmd", required=True)

    d = sub.add_parser("derive", help="derive a profile TOML from a vbmeta image")
    d.add_argument("vbmeta", help="stock vbmeta.img")
    d.add_argument("-o", "--output", required=True, help="output profile TOML path")
    d.add_argument("--chain", action="append", metavar="IMAGE",
                   help="chained vbmeta image in root-descriptor order "
                        "(boot, dtbo, recovery, vbmeta_system, vbmeta_vendor, …); "
                        "repeat for each. Without it vbh is root-only and will "
                        "not match the device's androidboot.vbmeta.digest")
    d.set_defaults(func=cmd_derive)

    c = sub.add_parser("compile", help="compile a profile TOML to a 120-byte binary")
    c.add_argument("toml", help="gbl-chainload_profile.toml")
    c.add_argument("-o", "--output", required=True, help="output profile.bin path")
    c.set_defaults(func=cmd_compile)

    args = ap.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
