#!/usr/bin/env bash
# tests/host/085_efisp_package.sh — efisp-package.py chains the host-side
# tools into a single-EFI + GBLP1 overlay the EDK2 parser can locate.
#
# Post-Task-13 invariants (PR1):
#   * gbl patch is invoked WITHOUT --no-mode1 (flag retired Task 12).
#   * gbl pack  is invoked WITH --manifest 0x0N derived from --mode N.
#   * --oem is allowed for ANY mode (decoupled from --mode 2).
#
# PR2 Task 8: the 7 host C tools collapsed into the `gbl` multicall;
# efisp-package.py now calls `gbl <sub>` rather than the standalone
# binaries. The argv-recording shim below wraps `gbl` itself and
# dispatches argv-capture per subcommand so we can assert what reached
# each one.
set -euo pipefail
cd "$(dirname "$0")/../.."

# Reproducible gbl pack output (see 060_pack_roundtrip.sh) — the shim chain
# inherits this env into the real gbl invoked by efisp-package.py.
: "${SOURCE_DATE_EPOCH:=0}"
export SOURCE_DATE_EPOCH

cargo build --release --quiet -p gbl
make -s -C tests/host/helpers parser_harness
H=tests/host/helpers/parser_harness
OUT=tests/host/.last/085
rm -rf "$OUT"; mkdir -p "$OUT/tools"

# Stage the real gbl multicall behind an argv-recording shim. The shim
# splits on the first argument (the subcommand) and writes per-subcommand
# argv files so the existing assertions ("--no-mode1" must not appear,
# "--manifest" + "0x01" must appear, etc.) keep working without
# subcommand-name changes.
REAL="$OUT/tools/real"
mkdir -p "$REAL"
cp "$PWD/target/release/gbl" "$REAL/gbl"

cat > "$OUT/tools/gbl" <<EOF
#!/usr/bin/env bash
sub=\${1:-}
shift || true
# Capture argv per-subcommand so the assert_argv calls below can pin
# what reached patch / pack / unwrap etc.
printf '%s\n' "\$@" > "$OUT/\${sub}.argv"
# mode2 has two actions (derive, compile); keep one file per action so
# the derive argv is not overwritten by the following compile.
printf '%s\n' "\$@" > "$OUT/\${sub}-\${1:-}.argv"
exec "$REAL/gbl" "\$sub" "\$@"
EOF
chmod +x "$OUT/tools/gbl"

# An fv-unwrap input is a raw ABL partition (LZMA-FV wrapped). The
# tests/fixtures/abl/ contains only curated ABL wrappers, separate from
# recovery and vbmeta fixtures.
ABL=$(ls tests/fixtures/abl/*abl*.img 2>/dev/null | head -1 || true)
[ -n "$ABL" ] || { echo "SKIP: 085 — no tests/fixtures/abl/*abl*.img fixture present"; exit 0; }

# A throwaway base EFI: efisp-package.py just concatenates it, so any
# small file with a PE 'MZ' header is enough for the structural check.
printf 'MZ' > "$OUT/base.efi"
head -c 4096 /dev/zero >> "$OUT/base.efi"

# assert_argv FILE NEEDLE LABEL — fail if NEEDLE missing from argv FILE.
assert_argv() {
  grep -qxF -e "$2" "$1" \
    || { echo "FAIL: $3 — expected argv line '$2' in $1"; cat "$1"; exit 1; }
}

# assert_no_argv FILE NEEDLE LABEL — fail if NEEDLE present in argv FILE.
assert_no_argv() {
  if grep -qxF -e "$2" "$1"; then
    echo "FAIL: $3 — unexpected argv line '$2' in $1"; cat "$1"; exit 1
  fi
}

# mode 1 — plain gbl patch (no --oem), gbl pack gets --manifest 0x01.
python3 scripts/efisp-package.py \
  --abl "$ABL" --mode 1 --efi "$OUT/base.efi" \
  --tools-dir "$OUT/tools" --out "$OUT/mode1.efi" \
  >"$OUT/m1.log" 2>&1 \
  || { echo "FAIL: efisp-package.py mode 1 failed"; cat "$OUT/m1.log"; exit 1; }
"$H" scan-cached-abl "$OUT/mode1.efi" | grep -q 'status=0' \
  || { echo "FAIL: mode-1 output has no locatable cached-ABL overlay"; exit 1; }
assert_no_argv "$OUT/patch.argv" "--no-mode1" "mode 1 patch"
assert_no_argv "$OUT/patch.argv" "--oem"      "mode 1 patch (no --oem)"
assert_argv    "$OUT/patch.argv" "--mode"     "mode 1 patch mode flag"
assert_argv    "$OUT/patch.argv" "1"          "mode 1 patch mode value"
assert_no_argv "$OUT/patch.argv" "--require-patch11" "mode 1 skips patch11"
assert_argv    "$OUT/pack.argv"  "--manifest" "mode 1 pack manifest flag"
assert_argv    "$OUT/pack.argv"  "0x01"       "mode 1 pack manifest bits"

# mode 0 — plain patch (no --oem, no --no-mode1), pack --manifest 0x00.
python3 scripts/efisp-package.py \
  --abl "$ABL" --mode 0 --efi "$OUT/base.efi" \
  --tools-dir "$OUT/tools" --out "$OUT/mode0.efi" \
  >"$OUT/m0.log" 2>&1 \
  || { echo "FAIL: efisp-package.py mode 0 failed"; cat "$OUT/m0.log"; exit 1; }
"$H" scan-cached-abl "$OUT/mode0.efi" | grep -q 'status=0' \
  || { echo "FAIL: mode-0 output has no locatable cached-ABL overlay"; exit 1; }
assert_no_argv "$OUT/patch.argv" "--no-mode1" "mode 0 patch"
assert_no_argv "$OUT/patch.argv" "--oem"      "mode 0 patch (no --oem)"
assert_argv    "$OUT/patch.argv" "--mode"     "mode 0 patch mode flag"
assert_argv    "$OUT/patch.argv" "0"          "mode 0 patch mode value"
assert_no_argv "$OUT/patch.argv" "--require-patch11" "mode 0 skips patch11"
assert_argv    "$OUT/pack.argv"  "--manifest" "mode 0 pack manifest flag"
assert_argv    "$OUT/pack.argv"  "0x00"       "mode 0 pack manifest bits"

# mode 0 + --oem — now allowed (decoupled from --mode 2). patch must
# receive --oem oplus; pack still gets --manifest 0x00.
python3 scripts/efisp-package.py \
  --abl "$ABL" --mode 0 --efi "$OUT/base.efi" --oem oplus \
  --tools-dir "$OUT/tools" --out "$OUT/mode0-oem.efi" \
  >"$OUT/m0oem.log" 2>&1 \
  || { echo "FAIL: efisp-package.py mode 0 + --oem failed"; cat "$OUT/m0oem.log"; exit 1; }
"$H" scan-cached-abl "$OUT/mode0-oem.efi" | grep -q 'status=0' \
  || { echo "FAIL: mode-0-with-oem output has no locatable cached-ABL overlay"; exit 1; }
assert_no_argv "$OUT/patch.argv" "--no-mode1" "mode 0+oem patch"
assert_argv    "$OUT/patch.argv" "--oem"      "mode 0+oem patch --oem flag"
assert_argv    "$OUT/patch.argv" "oplus"      "mode 0+oem patch --oem value"
assert_argv    "$OUT/pack.argv"  "0x00"       "mode 0+oem pack manifest bits"

# pre-flight gate: mode 2 without --stock-vbmeta must abort non-zero.
python3 scripts/efisp-package.py \
  --abl "$ABL" --mode 2 --efi "$OUT/base.efi" --out "$OUT/bad.efi" \
  --tools-dir "$OUT/tools" \
  >/dev/null 2>&1 \
  && { echo "FAIL: mode 2 accepted without --stock-vbmeta"; exit 1; } || true

# mode 2 success — stock-vbmeta profile without default patch11.
VBMETA=tests/fixtures/avb/vbmeta-infiniti-IN-16.0.7.201.img
if [ -f "$VBMETA" ]; then
  python3 scripts/efisp-package.py \
    --abl "$ABL" --mode 2 --efi "$OUT/base.efi" --stock-vbmeta "$VBMETA" \
    --oem oplus --tools-dir "$OUT/tools" --out "$OUT/mode2.efi" \
    >"$OUT/m2.log" 2>&1 \
    || { echo "FAIL: efisp-package.py mode 2 failed"; cat "$OUT/m2.log"; exit 1; }
  "$H" scan-cached-abl "$OUT/mode2.efi" | grep -q 'status=0' \
    || { echo "FAIL: mode-2 output has no locatable cached-ABL overlay"; exit 1; }
  assert_no_argv "$OUT/patch.argv" "--require-patch11" "mode 2 skips default patch11"
  assert_argv "$OUT/patch.argv" "--mode" "mode 2 patch mode flag"
  assert_argv "$OUT/patch.argv" "2" "mode 2 patch mode value"
  assert_argv "$OUT/pack.argv" "0x02" "mode 2 pack manifest bits"
  python3 scripts/efisp-package.py \
    --abl "$ABL" --mode 2 --efi "$OUT/base.efi" --stock-vbmeta "$VBMETA" \
    --oem oplus --require-patch11 --tools-dir "$OUT/tools" --out "$OUT/mode2-patch11.efi" \
    >"$OUT/m2-patch11.log" 2>&1 \
    || { echo "FAIL: explicit patch11 packaging failed"; cat "$OUT/m2-patch11.log"; exit 1; }
  assert_argv "$OUT/patch.argv" "--require-patch11" "mode 2 explicit patch11"
  assert_argv "$OUT/pack.argv" "0x02" "explicit patch11 preserves mode 2 manifest bits"
  "$H" scan-cached-abl "$OUT/mode2-patch11.efi" | grep -q 'status=0' \
    || { echo "FAIL: explicit patch11 output has no locatable cached-ABL overlay"; exit 1; }

  # --chain forwarding: derive must receive every chained image, in order.
  python3 - "$OUT" <<'CHAINIMG'
import sys
from pathlib import Path
out = Path(sys.argv[1])
for n in (1, 2):
    h = bytearray(256)
    h[0:4] = b"AVB0"
    h[4:8] = n.to_bytes(4, "big")
    (out / f"chain{n}.img").write_bytes(bytes(h))
CHAINIMG
  python3 scripts/efisp-package.py \
    --abl "$ABL" --mode 2 --efi "$OUT/base.efi" --stock-vbmeta "$VBMETA" \
    --chain "$OUT/chain1.img" --chain "$OUT/chain2.img" \
    --tools-dir "$OUT/tools" --out "$OUT/mode2-chain.efi" \
    >"$OUT/m2-chain.log" 2>&1 \
    || { echo "FAIL: efisp-package.py --chain failed"; cat "$OUT/m2-chain.log"; exit 1; }
  "$H" scan-cached-abl "$OUT/mode2-chain.efi" | grep -q 'status=0' \
    || { echo "FAIL: --chain output has no locatable cached-ABL overlay"; exit 1; }
  awk '/^--chain$/{getline v; print v}' "$OUT/mode2-derive.argv" > "$OUT/chain.order"
  printf '%s\n' "$OUT/chain1.img" "$OUT/chain2.img" > "$OUT/chain.expected"
  cmp "$OUT/chain.order" "$OUT/chain.expected" \
    || { echo "FAIL: --chain not forwarded in order"; cat "$OUT/mode2-derive.argv"; exit 1; }
fi

for mode in 0 1; do
  if python3 scripts/efisp-package.py --abl "$ABL" --mode "$mode" \
    --efi "$OUT/base.efi" --require-patch11 --tools-dir "$OUT/tools" \
    --out "$OUT/rejected-mode$mode.efi" >"$OUT/rejected-mode$mode.log" 2>&1; then
    echo "FAIL: mode $mode accepted --require-patch11"
    exit 1
  fi
  grep -qF -- '--require-patch11 is only valid for --mode 2' "$OUT/rejected-mode$mode.log"
  [ ! -f "$OUT/rejected-mode$mode.efi" ] || { echo "FAIL: rejected mode $mode left an EFI"; exit 1; }
done

# pre-flight gate: --stock-vbmeta on mode 1 must abort non-zero.
python3 scripts/efisp-package.py \
  --abl "$ABL" --mode 1 --efi "$OUT/base.efi" --stock-vbmeta "$ABL" \
  --tools-dir "$OUT/tools" \
  --out "$OUT/bad.efi" >/dev/null 2>&1 \
  && { echo "FAIL: --stock-vbmeta accepted on mode 1"; exit 1; } || true

# pre-flight gate: --chain outside mode 2 must abort with a clear message.
if python3 scripts/efisp-package.py \
  --abl "$ABL" --mode 1 --efi "$OUT/base.efi" --chain "$OUT/chain1.img" \
  --tools-dir "$OUT/tools" --out "$OUT/bad-chain.efi" \
  >"$OUT/bad-chain.log" 2>&1; then
  echo "FAIL: --chain accepted on mode 1"; exit 1
fi
grep -qF -- '--chain is only valid for --mode 2' "$OUT/bad-chain.log" \
  || { echo "FAIL: mode 1 --chain rejection message missing"; cat "$OUT/bad-chain.log"; exit 1; }
[ ! -f "$OUT/bad-chain.efi" ] || { echo "FAIL: rejected --chain left an EFI"; exit 1; }

# --oem on mode 0 must NOT be gated any more (covered by mode 0+oem case
# above; this is the explicit negative-of-the-old-gate assertion).
python3 scripts/efisp-package.py \
  --abl "$ABL" --mode 0 --efi "$OUT/base.efi" --oem oplus \
  --tools-dir "$OUT/tools" --out "$OUT/mode0-oem2.efi" \
  >/dev/null 2>&1 \
  || { echo "FAIL: --oem rejected on mode 0 (old mode-2-only gate still firing)"; exit 1; }

echo "PASS: 085 efisp package"
