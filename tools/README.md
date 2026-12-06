# tools/

Host + recovery tooling for gbl-chainload. A single Rust multicall binary
`gbl` replaces the seven legacy C tools (`gbl-commit`, `gbl-pack`,
`gblp1-inspect`, `fv-unwrap`, `mode2-profile`, `vbmeta-graft`,
`abl-patcher`). Each former tool maps 1:1 to a subcommand of `gbl`:

| Old binary       | New invocation                          |
|------------------|-----------------------------------------|
| `abl-patcher`    | `gbl patch`                             |
| `gbl-commit`     | `gbl commit`                            |
| `gbl-pack`       | `gbl pack`                              |
| `gblp1-inspect`  | `gbl inspect`                           |
| `fv-unwrap`      | `gbl unwrap`                            |
| `mode2-profile`  | `gbl mode2 {derive,compile,build}`      |
| `vbmeta-graft`   | `gbl avb {list,check,graft,list-hash}`  |

Argv shape, exit codes, and byte-for-byte outputs are preserved against the
captured C-tool golden outputs in `tests/host/goldens/` (see
`docs/archive/validation/2026-05-23-rust-consolidation-parity.md` for
the bit-level parity report). The Python parity tools
(`scripts/mode2-profile.py`, `scripts/vbmeta-graft.py`) still exist as
reference / convenience wrappers and now dispatch through `gbl <sub>`
under the hood.

## Building

All builds use locally installed toolchains. For the native host tool:

```
cargo build --release --locked -p gbl
```

| Platform                    | Output                  | How                                                                            |
|-----------------------------|-------------------------|--------------------------------------------------------------------------------|
| Host (Linux dev binary)     | `target/release/gbl`    | `cargo build --release -p gbl`                                                 |
| Static Linux musl release   | `dist/linux/gbl`        | `scripts/build-cross-tools.sh linux`                                           |
| Android (aarch64, recovery) | `dist/recovery/gbl`     | `scripts/build-recovery-tools.sh`                                              |
| Windows (x86_64 PE)         | `dist/windows/gbl.exe`  | `scripts/build-cross-tools.sh windows`                                         |
| macOS (universal Mach-O)    | `dist/macos/gbl`        | `scripts/build-cross-tools.sh macos` (x86_64 + arm64 merged via `lipo` / `llvm-lipo`) |

`scripts/build.sh` orchestrates the full four-phase build (cargo workspace
+ EDK2 firmware + recovery cross-build + host build). CI builds firmware
and each supported host platform with local toolchains.
`SHA256SUMS` is emitted by the recovery and cross-platform scripts.

Use Rust / Cargo 1.85 or newer and install the Rust target(s) for each
cross build with `rustup target add <target>`:

| Platform | Rust target(s) | Local linker requirements |
| --- | --- | --- |
| Linux musl | `x86_64-unknown-linux-musl` | `musl-gcc` (`musl-tools` on Debian / Ubuntu), on an x86_64 Linux host |
| Windows | `x86_64-pc-windows-gnu` | `x86_64-w64-mingw32-gcc` and `x86_64-w64-mingw32-dlltool` (`mingw-w64`) |
| macOS | `x86_64-apple-darwin`, `aarch64-apple-darwin` | Apple clang on macOS, or Zig (previously 0.13.0) on Linux; `lipo` / `llvm-lipo` to merge slices |
| Android recovery | `aarch64-linux-android` | Android NDK with API 31 clang (previously r27c) |

Set `ANDROID_NDK_HOME` (also accepts `ANDROID_NDK_ROOT` / `ANDROID_NDK`)
for recovery builds. `NDK_BIN` or
`CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER` may select an existing NDK
toolchain directly. `scripts/build-recovery-tools.sh --check-only` checks
prerequisites without building. The output targets the Android recovery
runtime; it is not a Linux musl binary or a guarantee of static linking.

`scripts/build-cross-tools.sh all` requires every platform's toolchain on
the host. CI instead builds Linux / Windows on Linux runners and macOS
on a macOS runner. All helpers require Python 3 for checksums; generated
Zig linker wrappers live under ignored `Build/native-toolchain/`, not
in system directories.

`gbl --version` reports the Cargo package version. The compiled-in
`packer_version` string embedded in `gbl pack` output picks up the in-tree
`VERSION` file for release-branch stability; runs that need
deterministic timestamps set `SOURCE_DATE_EPOCH` (the in-tree golden
tests do exactly this — see `tests/host/060_pack_roundtrip.sh`).

## Subcommands

### `gbl unwrap`

```
gbl unwrap <INPUT> <OUTPUT>
```

Extracts the PE32+ payload out of a dumped Qualcomm-style ABL/XBL
partition image. Walks the arm32-ELF wrapper, the EDK2 firmware volume,
the LZMA-compressed `EFI_SECTION_GUID_DEFINED` section, and nested PE32
sections; emits the inner PE. LZMA decompression uses the pure-Rust
`lzma-rs` crate — no `liblzma` link.

```
gbl unwrap stock_abl.img extracted.efi
```

### `gbl patch`

```
gbl patch --in <PE> [--out <OUT>] [--check-anchors-only] [--oem <id>] [--mode 0|1|2]
          [--require-patch11]
```

Drives the same `DynamicPatchLib` Rust code that runs on-device, but
against a PE on the host. Used to either dry-check anchor coverage on a
candidate partition image (`--check-anchors-only`) or produce a
pre-patched PE for the GBLP1 cache.

Flags:

- `--oem <id>` — OEM patch group. Canonical: `oplus`, `none`. Default
  `none` (no OEM-scoped patches). `oneplus` is accepted as a deprecation
  alias for `oplus` (still maps to `Oem::Oplus`; prints a one-time
  warning; will be removed in a future release). `oplus` enables
  patch7/12/13. All three are skipped with `none` or no `--oem`; they
  are not attempted and do not count as optional misses.
- `--mode <0|1|2>` — defaults to `0`. Every mode skips patch11 by default,
  independently of OEM selection; mode `2` permits explicit opt-in.
- `--require-patch11` — explicitly enable patch11a/11b/11c and fail unless
  all three apply. Requires `--mode 2`; `efisp-package.py` forwards this
  flag only when explicitly supplied. The disabled-vbmeta cmdline edit is 11c.
- `--experimental-vbmeta-cmdline` — deprecated no-op retained for script
  compatibility.
- `abl_permissive` patch6/10 are always applied during host packaging and
  firmware fallback. The manifest selects protocol-hook overlays; it does
  not undo already-patched cached ABL bytes.

The always-on cross-OEM group contains patch6/10. Patch11 is in the separate
mode-2 group. Patch12/13 remain optional
Oplus-only patches; their instruction rewrites and GPT write behavior are
unchanged. Firmware fallback from a live ABL enables patch12/13 only when
both Oplus vendor strings (`if olock secure lock state, Not allow Fastboot.`
and `OplusInitRecordData failed: %r\n`) are present. Unknown/non-Oplus
images skip them entirely. This content check does not enable patch7,
which remains host-only. It does not change already-generated EFISP files.

Note (post-PR1): `gbl patch` has NO `--no-mode1` flag. Engine-rework
PR1 collapsed the old mode-1 patch group into `abl_permissive`; the always-on
set now contains patch6/10. Patch11 has a separate mode-2 gate, while the
on-device manifest selects the protocol-hook overlays.

```
gbl patch --check-anchors-only --in extracted.efi
gbl patch --oem oplus --in extracted.efi --out patched.efi
gbl patch --oem oplus --mode 2 --require-patch11 \
          --in extracted.efi --out patched-experimental.efi
```

### `gbl pack`

```
gbl pack --out OUT
         [--cached-abl PE --source RAW --extracted PE]
         [--mode2-profile BIN]
         [--manifest BITS]
```

Builds the GBLP1 overlay binary that the on-device `GblPayloadLib`
consumes. Three non-overlapping entry kinds, any of which can be
combined into a single overlay:

- `--cached-abl PE --source RAW --extracted PE` — cache a pre-patched
  ABL PE (`gbl_cached_abl` record), so the on-device patch step can be
  skipped. `--source` and `--extracted` provide the source-meta SHA
  trail.
- `--mode2-profile BIN` — embed the 120-byte `gbl_mode2_profile` struct
  (mode-2 overlay; emitted by `gbl mode2 compile`).
- `--manifest BITS` — capability-bits manifest entry (PR1 Task 3 wire
  format; type `0x0020`). `BITS` accepts hex (`0x01`) or decimal (`2`).

`SOURCE_DATE_EPOCH` is honored for the embedded ISO timestamp; the
golden tests pin it to `0` for byte-stable output.

```
gbl pack \
  --cached-abl patched.efi \
  --source     stock_abl.img \
  --extracted  extracted.efi \
  --mode2-profile profile.bin \
  --manifest      0x01 \
  --out           payload.bin
```

### `gbl inspect`

```
gbl inspect <IMAGE>
```

GBLP1 container inspector — parses + verifies a GBLP1 container and
reports per-entry SHA-256 status. Used by the diag mode and host-side
regression suite. Scans for the GBLP1 header inside an arbitrary image
(so it works on a bare `payload.bin` or a full EFISP = base EFI ||
GBLP1), validates the header and every entry digest, and prints a
`result:` verdict (`ok`, `entry_sha_mismatch`, `not_a_gblp1`), exiting
non-zero on any failure.

Pretty-prints the PR1 manifest entry's capability bits when present.

```
gbl inspect payload.bin
```

### `gbl mode2`

Mode-2 profile tooling. Three subcommands:

```
gbl mode2 derive  <VBMETA>  -o <OUT.TOML>     # vbmeta → human-readable TOML
gbl mode2 compile <IN.TOML> -o <OUT.BIN>      # TOML → 120-byte binary struct
gbl mode2 build   <VBMETA>  -o <OUT.BIN>      # composite: derive + compile
```

The 120-byte `gbl_mode2_profile` binary (`OUT.BIN`) is what
`gbl pack --mode2-profile` consumes. The intermediate TOML is for
human review and diff against operator-curated baselines.

The standalone `scripts/mode2-profile.py` (pure-Python equivalent of the
old C `mode2-profile`) still exists for dev iteration and now dispatches
through `gbl mode2` for the produced binary. Use `gbl mode2` directly
for shippable builds — no Python runtime requirement.

```
gbl mode2 derive  stock_vbmeta.img -o profile.toml
gbl mode2 compile profile.toml     -o profile.bin
# or composite:
gbl mode2 build   stock_vbmeta.img -o profile.bin
```

### `gbl avb`

AVB vbmeta tooling for partition-level cohabitation (the on-device
mode-2 pattern, done off-device). Four subcommands:

```
gbl avb list      <IMAGE>                                  # walk descriptors
gbl avb check     <CANDIDATE> <MAIN_VBMETA> <PART>         # chain-validate candidate
gbl avb graft     --stock <S> --custom <C> --part-size <N> --out <O>
gbl avb list-hash <ACTIVE_VBMETA> <BYNAME_DIR>             # walk hash + chain over byname
```

`graft` is the easy host path: needs only the stock partition image
(stock vbmeta footer is read from it directly), the custom partition
image, the target partition size, and an output path. If the custom
image is AVB-footered, the tool uses its `OriginalImageSize`;
otherwise it treats the whole custom file as the payload. For a full
partition-sized custom image, `--part-size` is usually the custom file
size.

`check` is the optional safety verification — walks the *device's*
main `vbmeta.img`, finds the chain descriptor for `<part>`, and confirms
the candidate partition image's vbmeta key matches that descriptor's
public key.

`list-hash` walks both hash and chain descriptors over an on-device-style
`by-name/` directory, producing the structured forensic report used by
diag mode and the host parity tests (`tests/host/090`).

```
gbl avb list <stock-or-candidate-partition.img>
gbl avb graft \
    --stock     stock_partition.img \
    --custom    custom_partition.img \
    --part-size <target-partition-bytes> \
    --out       grafted_partition.img
gbl avb check grafted_partition.img vbmeta.img <partition-name>
```

### `gbl commit`

```
gbl commit --src FILE --dst PATH [--backup PATH] [--verify]
```

POSIX raw write of `--src` to `--dst`. Same code on host (writes regular
files; used by tests) and Android (writes `/dev/block/by-name/efisp`
from inside the recovery ZIP). `--backup` first reads the destination
and saves a restore copy; `--verify` reads the destination back through
an **uncached** path (`posix_fadvise(POSIX_FADV_DONTNEED)` on the dst
fd before re-read) and SHA-256-checks it against the source, restoring
from backup on mismatch.

The uncached read-back catches non-persisting writes — see issue #43 /
main commit 6d3adc6 for the bug it shipped to address.

```
gbl commit \
  --src installed.efi \
  --dst /tmp/efisp.out \
  --backup /tmp/efisp.bak \
  --verify
```

## Engine-rework deltas (PR1 contract)

- `gbl patch` has no `--no-mode1` flag (PR1 Task 12 dropped the mode-1
  patch group as a separate gate; patch6/10 remain always-on, patch11 is
  mode-2-only, and the manifest selects runtime protocol-hook overlays).
- `gbl pack --manifest <bits>` emits a PR1 Task 3 capability-bits
  manifest entry (type `0x0020`); `BITS` accepts hex or decimal.
- `gbl inspect` pretty-prints the manifest entry's bit fields (PR1
  Task 4).
- `gbl patch --oem oplus` is canonical; `--oem oneplus` is a deprecation
  alias.

## Host packaging workflow

Use `scripts/efisp-package.py` when you want to prepare an EFISP payload
on a desktop host instead of inside the recovery ZIP. The script chains
`gbl unwrap → gbl patch → gbl pack` (plus `gbl mode2 derive` + `compile`
for mode 2) and concatenates the result with a base `mode-N.efi` to
produce a single ready-to-stage EFISP image. It produces a file — it
does not write device storage.

```
python3 scripts/efisp-package.py \
  --abl  stock_abl.img \
  --mode 0|1|2 \
  --efi  gbl-chainload.efi \
  [--stock-vbmeta stock_vbmeta.img] \
  [--oem oplus] \
  [--require-patch11] \
  [--out installed.efi]
```

Mode-specific inputs:

The packager forwards `--mode` to `gbl patch`; no mode enables patch11 by
default. Use `--mode 2 --require-patch11` to explicitly select all three edits
in the cached ABL. Requesting the flag with mode 0/1 is rejected. Firmware
dynamic fallback always skips patch11, independently of `WantProfileSpoof`;
explicit opt-in only affects the host-prepared cache. TEE/SPU profile spoofing
and profile validation remain enabled in mode 2. Existing cached ABLs are not
unpatched; regenerate old EFISP images, including mode 2, from stock inputs
to remove their earlier patch11. Recovery prebuilts also need explicit updates.

For OnePlus/Oppo/Realme packaging, pass `--oem oplus` to include patch12/13
as well as patch7. For Xiaomi/Redmi, omit `--oem` or use `--oem none`.

| Mode | Base EFI | Required extra files | What gets packed |
| --- | --- | --- | --- |
| 0 | shared `gbl-chainload.efi` | none | patch6/10 + selected OEM patches; manifest `0x00` |
| 1 | shared `gbl-chainload.efi` | none | patch6/10 + selected OEM patches; manifest `0x01` |
| 2 | shared `gbl-chainload.efi` | `--stock-vbmeta` | patch6/10 + selected OEM patches + profile; explicit `--require-patch11` adds patch11; manifest `0x02` |

For mode 2, `--stock-vbmeta` is the device's main vbmeta image used to
derive the 120-byte mode-2 profile. It is separate from any partition
image used with `gbl avb graft`.

Firmware validates the mode-2 profile before either cached or dynamic ABL
loading. Missing or invalid profiles return to GBL fastboot without
chainloading; there is no automatic "honest boot" fallback for a cached ABL
already carrying patch11. QSEE profile rewrites require a successfully
named `keymaster` / `keymaster64` handle, not just a matching command number.

### Testing and device staging

Verify the packaged payload before booting it:

```
gbl inspect installed.efi
```

Device testing must use the RAM-only staging path:

```
fastboot stage installed.efi
fastboot oem boot-efi
```

`fastboot stage` + `fastboot oem boot-efi` loads the EFI into RAM for the
current boot without flashing EFISP. The boot chain may still write logs
or boot metadata; RAM staging is not a general read-only guarantee.
Follow [AGENTS.md](../AGENTS.md) for operator-controlled device testing and
partition-write restrictions. Do not assume an editor-specific safety hook
is installed.

## Advanced usage

- `gbl unwrap` by itself to debug ABL/FV extraction failures before
  running the full package script.
- `gbl patch --check-anchors-only --in <extracted.efi>` to validate
  patch anchor coverage without producing a patched output. Useful
  when surveying a fresh OTA ABL for engine compatibility.
- `gbl mode2 derive` to review the TOML profile derived from a stock
  `vbmeta.img`; `gbl mode2 compile` to turn the reviewed TOML into the
  binary profile consumed by `gbl pack`.
- `gbl pack` directly when combining a cached ABL and mode-2 profile by
  hand, or when constructing focused regression fixtures.
- `gbl inspect <image>` on either a bare `payload.bin` or a full
  base-EFI-plus-GBLP1 image to verify per-entry SHA-256 status.
- `gbl commit` only for file/block-device write workflows you
  intentionally control; `efisp-package.py` itself does not call it
  and does not flash.

## Platform matrix

| Tool       | Linux (host) | Linux (musl) | Android | Windows | macOS |
|------------|--------------|--------------|---------|---------|-------|
| `gbl`      | ✓            | ✓            | ✓       | ✓ *     | ✓     |

\* Windows builds require mingw-w64 GCC and dlltool. Test 084 checks each
platform independently and skips targets whose local prerequisites are
missing. CI builds and smoke-tests all three desktop release platforms.

Both native and cross builds use the host's Rust toolchain and the
linkers listed above; no build container is required.

## Crate map

The `gbl` multicall is a thin clap front-end over five in-workspace
crates that hold the actual logic. The same crates are linked into the
EDK2 firmware build as `aarch64-unknown-none` staticlibs via FFI shims:

| Crate                              | Role                                            |
|------------------------------------|-------------------------------------------------|
| `crates/pe-utils`                  | PE32+ sanity + UTF-16 efisp marker scan         |
| `crates/gblp1`                     | GBLP1 v1 parse + pack + streaming SHA + CRC     |
| `crates/mode2-profile-core`        | Mode-2 derive (vbmeta) + compile/parse (TOML)   |
| `crates/patch-engine`              | DynamicPatchLib host inversion                  |
| `crates/avb-parse`                 | AvbParseLib inversion (descriptor walk + chain) |

See each crate's `lib.rs` doc block for the API surface; the
`tests/parity.rs` file under each crate locks behavior against the
captured pre-Rust C-tool goldens.
