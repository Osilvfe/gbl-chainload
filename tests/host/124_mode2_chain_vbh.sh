#!/usr/bin/env bash
# tests/host/124_mode2_chain_vbh.sh — mode2 `vbh` must be the *chained* digest.
#
# ABL's ComputeVbMetaDigest() (edk2/QcomModulePkg/Library/avb/VerifiedBoot.c)
# hashes the root vbmeta blob followed by every chained vbmeta blob, publishes
# it as androidboot.vbmeta.digest and hands the same value to KeyMint SET_VBH.
# A root-only `vbh` therefore mismatches both, which detectors can compare.
#
# This test pins:
#   * `--chain` changes vbh to SHA256(root || chain[0] || chain[1] || …)
#   * standalone images hash header+auth+aux only (trailing bytes ignored)
#   * partition images are sliced through their AVB footer
#   * truncated partitions, junk input and `--chain` outside `derive` are rejected
#   * omitting `--chain` on a chained root warns on stderr
#   * Rust and Python derive agree byte-for-byte with the same `--chain` set
set -euo pipefail
cd "$(dirname "$0")/../.."

ROOT=tests/fixtures/avb/vbmeta-infiniti-IN-16.0.7.201.img
AVBTOOL="${AVBTOOL:-$HOME/avbtool.py}"
[ -f "$ROOT" ] || { echo "SKIP: 124 — $ROOT missing"; exit 0; }

cargo build --release --quiet -p gbl
GBL=$PWD/target/release/gbl
OUT=tests/host/.last/124
mkdir -p "$OUT"

fail() { echo "FAIL 124: $1"; exit 1; }

# ---- synthetic chain images ---------------------------------------------
python3 - "$ROOT" "$OUT" <<'PY'
import hashlib, sys
from pathlib import Path

root = Path(sys.argv[1]).read_bytes()
out = Path(sys.argv[2])

def blob(ver, payload):
    h = bytearray(256)
    h[0:4] = b"AVB0"
    h[4:8] = ver.to_bytes(4, "big")
    h[12:20] = (0).to_bytes(8, "big")            # auth block
    h[20:28] = len(payload).to_bytes(8, "big")   # aux block
    return bytes(h) + payload

b1 = blob(1, b"\x01" * 32)
b2 = blob(2, b"\x02" * 16)
b3 = blob(3, b"\x03" * 48)

# standalone image with trailing garbage past header+auth+aux
(out / "b1.img").write_bytes(b1 + b"TRAILING GARBAGE" * 4)
(out / "b2.img").write_bytes(b2)

# partition image whose vbmeta lives at offset 1024, footer at the tail
def footer(image_size, vb_off, vb_size):
    f = bytearray(64)
    f[0:4] = b"AVBf"
    f[12:20] = image_size.to_bytes(8, "big")
    f[20:28] = vb_off.to_bytes(8, "big")
    f[28:36] = vb_size.to_bytes(8, "big")
    return bytes(f)

part = bytearray(b"\x00" * 4096)
part[1024:1024 + len(b3)] = b3
part[-64:] = footer(4096, 1024, len(b3))
(out / "part.img").write_bytes(bytes(part))

# truncated partition: footer declares a vbmeta past EOF
trunc = bytearray(b"\x00" * 2048)
trunc[-64:] = footer(4096, 1024, 2048)          # 1024+2048 > 2048
(out / "trunc.img").write_bytes(bytes(trunc))

(out / "junk.img").write_bytes(b"not a vbmeta" * 40)

root_len = 256 + int.from_bytes(root[12:20], "big") + int.from_bytes(root[20:28], "big")
expect = hashlib.sha256(root[:root_len] + b1 + b2 + b3).hexdigest()
(out / "expect.txt").write_text(expect)
PY

EXPECT=$(cat "$OUT/expect.txt")

# ---- chained derive ------------------------------------------------------
"$GBL" mode2 derive "$ROOT" \
  --chain "$OUT/b1.img" --chain "$OUT/b2.img" --chain "$OUT/part.img" \
  -o "$OUT/rust.toml" >"$OUT/rust.log" 2>&1 \
  || { cat "$OUT/rust.log"; fail "chained derive failed"; }

grep -Eq "^vbh *= *\"${EXPECT}\"" "$OUT/rust.toml" \
  || { cat "$OUT/rust.toml"; fail "chained vbh != SHA256(root||chain…)"; }

# Root-only digest must differ, otherwise the test proves nothing.
"$GBL" mode2 derive "$ROOT" -o "$OUT/root_only.toml" >"$OUT/root_only.log" 2>&1 \
  || { cat "$OUT/root_only.log"; fail "root-only derive failed"; }
grep -Eq "^vbh *= *\"${EXPECT}\"" "$OUT/root_only.toml" \
  && fail "root-only vbh unexpectedly equals the chained digest"

# The missing `--chain` case must be loud, not silent.
grep -q "chain partitions" "$OUT/root_only.log" \
  || fail "no warning when a chained root is derived without --chain"

# ---- rejections ----------------------------------------------------------
for bad in "$OUT/trunc.img" "$OUT/junk.img"; do
  if "$GBL" mode2 derive "$ROOT" --chain "$bad" -o "$OUT/bad.toml" \
       >"$OUT/bad.log" 2>&1; then
    fail "accepted an invalid chain image: $(basename "$bad")"
  fi
  [ -f "$OUT/bad.toml" ] && fail "left output behind for $(basename "$bad")"
done

# `--chain` is derive-only; `compile` must not silently ignore it.
if "$GBL" mode2 compile "$OUT/rust.toml" --chain "$OUT/b2.img" \
     -o "$OUT/never.bin" >/dev/null 2>&1; then
  fail "compile accepted --chain"
fi

# ---- Python parity -------------------------------------------------------
if [ -f "$AVBTOOL" ]; then
  AVBTOOL="$AVBTOOL" python3 scripts/mode2-profile.py derive "$ROOT" \
    --chain "$OUT/b1.img" --chain "$OUT/b2.img" --chain "$OUT/part.img" \
    -o "$OUT/py.toml" >"$OUT/py.log" 2>&1 \
    || { cat "$OUT/py.log"; fail "python chained derive failed"; }
  cmp "$OUT/rust.toml" "$OUT/py.toml" \
    || fail "rust and python chained TOML differ"

  if python3 scripts/mode2-profile.py derive "$ROOT" \
       --chain "$OUT/trunc.img" -o "$OUT/py_bad.toml" >/dev/null 2>&1; then
    fail "python accepted a truncated chain image"
  fi
  echo "  python parity: PASS"
else
  echo "  python parity: SKIP (avbtool.py not found; set AVBTOOL=)"
fi

echo "PASS: 124 mode2 chain vbh"
