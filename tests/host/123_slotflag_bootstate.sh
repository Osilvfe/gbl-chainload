#!/usr/bin/env bash
# gbl-slotflag module: boot-state projection + packaging guards.
#
# Fast by design: the aarch64 cross build is replaced by stubs so the packer,
# its guards and the zip layout are exercised without a cross toolchain. The
# real build is `bash tools/slotflag/build.sh`.
set -euo pipefail
cd "$(dirname "$0")/../.."
python3 - <<'PY'
import os
import re
import shutil
import stat
import subprocess
import tempfile
import zipfile
from pathlib import Path

root = Path.cwd()
tool = root / "tools/slotflag"
module = tool / "module"

expected_props = {
    "ro.boot.vbmeta.device_state": "locked",
    "ro.boot.verifiedbootstate": "green",
    "ro.boot.flash.locked": "1",
}


def parse_prop_file(path):
    props = {}
    for line in path.read_text().splitlines():
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        name, _, value = line.partition("=")
        props[name] = value
    return props


# --- static contract ------------------------------------------------------
props = parse_prop_file(module / "system.prop")
assert props == expected_props, f"system.prop drifted: {props}"

mp = {
    k: v
    for k, _, v in (
        line.partition("=")
        for line in (module / "module.prop").read_text().splitlines()
        if line
    )
}
assert mp["id"] == "gbl-slotflag", mp
for key in ("name", "version", "versionCode", "author", "description"):
    assert mp.get(key), f"module.prop missing {key}"

boot = (module / "post-fs-data.sh").read_text()
code = "\n".join(l for l in boot.splitlines() if not l.strip().startswith("#"))
assert "resetprop -n" in boot
assert not re.search(r"(?<![A-Za-z0-9_])setprop\b", code), "post-fs-data.sh must not call setprop"
assert "/proc/bootconfig" in boot and "/proc/cmdline" in boot, "handoff sources missing"

slotctl = (module / "bin/slotctl").read_text()
assert re.search(r"^\s*bootstate\)", slotctl, re.M), "slotctl lacks the bootstate command"
assert "bootstate_state" in slotctl and "bootstate_apply" in slotctl
assert "state) bootstate_state" in slotctl and "apply) bootstate_apply" in slotctl

action = (module / "action.sh").read_text()
assert "bootstate state" in action

customize = (module / "customize.sh").read_text()
for perm in ("post-fs-data.sh", "system.prop"):
    assert perm in customize, f"customize.sh does not set perms for {perm}"

build = (tool / "build.sh").read_text()
assert 'ALLOWED_PROPS="ro.boot.vbmeta.device_state ro.boot.verifiedbootstate ro.boot.flash.locked"' in build
assert "post-fs-data.sh" in build

for script in list(module.glob("*.sh")) + [module / "bin/slotctl"]:
    subprocess.run(["sh", "-n", str(script)], check=True)

# --- behaviour simulation: post-fs-data with fake getprop/resetprop -------
with tempfile.TemporaryDirectory(prefix="slotflag-pfdata-") as temporary:
    workspace = Path(temporary)
    stubs = workspace / "stubs"
    stubs.mkdir()
    db = workspace / "props.db"
    db.write_text(
        "ro.boot.verifiedbootstate=orange\n"
        "ro.boot.vbmeta.device_state=unlocked\n"
        "ro.boot.flash.locked=0\n"
        "ro.secureboot.lockstate=unlocked\n"
        "ro.boot.vbmeta.digest=9d6a19535e5f2ec05806d749267784a779a15744ad83bbfd971b0a2f6d75046c\n"
        "ro.boot.vbmeta.size=19520\n"
    )
    calls = workspace / "resetprop.calls"
    (stubs / "getprop").write_text(
        "#!/bin/sh\n"
        'grep "^$1=" "$PROPS_DB" 2>/dev/null | head -n1 | cut -d= -f2-\n'
    )
    (stubs / "resetprop").write_text(
        "#!/bin/sh\n"
        'if [ "$1" = "-n" ]; then shift; fi\n'
        'printf "%s\\n" "$*" >> "$RESETPROP_CALLS"\n'
        'if [ $# -eq 2 ]; then\n'
        '  grep -v "^$1=" "$PROPS_DB" > "$PROPS_DB.tmp" 2>/dev/null\n'
        '  printf "%s=%s\\n" "$1" "$2" >> "$PROPS_DB.tmp"\n'
        '  mv "$PROPS_DB.tmp" "$PROPS_DB"\n'
        'else\n'
        '  grep "^$1=" "$PROPS_DB" 2>/dev/null | head -n1 | cut -d= -f2-\n'
        'fi\n'
    )
    for stub in stubs.iterdir():
        stub.chmod(0o755)
    statedir = workspace / "state"
    env = dict(
        os.environ,
        PATH=f"{stubs}:{os.environ['PATH']}",
        MODDIR=str(module),
        PROPS_DB=str(db),
        RESETPROP_CALLS=str(calls),
    )
    # The script writes to /data/adb/gbl-slotflag; redirect by pre-creating the
    # directory is impossible on the host, so run it with a patched path.
    script = (module / "post-fs-data.sh").read_text().replace(
        "STATEDIR=/data/adb/gbl-slotflag", f"STATEDIR={statedir}"
    )
    sim = workspace / "post-fs-data.sh"
    sim.write_text(script)
    result = subprocess.run(["sh", str(sim)], env=env, capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    log = (statedir / "bootstate.log").read_text()
    assert "pre  ro.boot.verifiedbootstate=orange" in log, log
    assert "pre  ro.boot.vbmeta.device_state=unlocked" in log, log
    assert "post ro.boot.verifiedbootstate=green" in log, log
    assert "post ro.boot.vbmeta.device_state=locked" in log, log
    assert "post ro.boot.flash.locked=1" in log, log
    assert "pre  ro.boot.vbmeta.digest=9d6a1953" in log, log
    assert "keep ro.boot.vbmeta.digest=9d6a1953" in log, log
    assert "keep ro.boot.vbmeta.size=19520" in log, log
    assert "changed during projection" not in log, log
    assert "done: OK" in log, log
    assert log.index("pre  ro.boot.verifiedbootstate=orange") < log.index(
        "post ro.boot.verifiedbootstate=green"
    ), "the genuine handoff must be logged before the projection"
    assert "ro.boot.verifiedbootstate green" in calls.read_text()
    assert "ro.boot.flash.locked 1" in calls.read_text()
    assert "ro.secureboot.lockstate=unlocked" in db.read_text(), "must not touch other props"

# --- packaging with a stubbed toolchain ----------------------------------
with tempfile.TemporaryDirectory(prefix="slotflag-pack-") as temporary:
    workspace = Path(temporary)
    sandbox = workspace / "sandbox"
    sandbox.mkdir()
    copy = sandbox / "slotflag"
    shutil.copytree(tool, copy, ignore=shutil.ignore_patterns("node_modules"))
    stubs = workspace / "stubs"
    stubs.mkdir()
    (stubs / "cargo").write_text(
        "#!/bin/sh\n"
        ': "${STUB_ROOT:?}"\n'
        'd="$STUB_ROOT/target/aarch64-unknown-linux-gnu/release"\n'
        'mkdir -p "$d"\n'
        'printf "#!/bin/sh\\necho stub gbl\\n" > "$d/gbl"\n'
        'chmod 0755 "$d/gbl"\n'
        "exit 0\n"
    )
    for name in ("aarch64-unknown-linux-gnu-strip", "aarch64-linux-gnu-strip"):
        (stubs / name).write_text("#!/bin/sh\nexit 0\n")
    (stubs / "file").write_text(
        "#!/bin/sh\n"
        'printf "%s: ELF 64-bit LSB pie executable, ARM aarch64, version 1 (SYSV)\\n" "$1"\n'
    )
    for stub in stubs.iterdir():
        stub.chmod(0o755)

    out = workspace / "out"
    env = dict(
        os.environ,
        PATH=f"{stubs}:{os.environ['PATH']}",
        OUTDIR=str(out),
        STUB_ROOT=str(workspace),
    )
    packed = subprocess.run(
        ["bash", str(copy / "build.sh")], env=env, capture_output=True, text=True
    )
    assert packed.returncode == 0, packed.stderr
    zips = sorted(out.glob("gbl-slotflag-*.zip"))
    assert len(zips) == 1, zips
    with zipfile.ZipFile(zips[0]) as zf:
        names = set(zf.namelist())
        for required in (
            "module.prop",
            "system.prop",
            "post-fs-data.sh",
            "action.sh",
            "customize.sh",
            "uninstall.sh",
            "bin/gbl",
            "bin/slotctl",
            "webroot/index.html",
        ):
            assert required in names, f"zip missing {required}"
        for name in ("post-fs-data.sh", "action.sh", "customize.sh", "bin/slotctl", "bin/gbl"):
            mode = (zf.getinfo(name).external_attr >> 16) & 0o777
            assert mode & 0o100, f"{name} not executable in the zip"
        assert "ro.boot.verifiedbootstate=green" in zf.read("system.prop").decode()

    # Negative: a property outside the patch11 set must stop the build before
    # cargo even runs.
    for label, mutate, expect in (
        (
            "extra-prop",
            lambda m: (m / "system.prop").write_text(
                (m / "system.prop").read_text() + "ro.boot.oem_unlock_supported=0\n"
            ),
            "outside the patch11 allowlist",
        ),
        (
            "setprop",
            lambda m: (m / "post-fs-data.sh").write_text(
                (m / "post-fs-data.sh").read_text() + "\nsetprop ro.boot.flash.locked 1\n"
            ),
            "setprop",
        ),
    ):
        bad = workspace / f"bad-{label}"
        shutil.copytree(copy, bad, ignore=shutil.ignore_patterns("target", "out"))
        mutate(bad / "module")
        marker = workspace / f"cargo-ran-{label}"
        (stubs / "cargo").write_text(
            "#!/bin/sh\n"
            f': > "{marker}"\n'
            "exit 0\n"
        )
        result = subprocess.run(
            ["bash", str(bad / "build.sh")],
            env=dict(env, OUTDIR=str(workspace / f"out-{label}")),
            capture_output=True,
            text=True,
        )
        assert result.returncode != 0, f"{label}: build should fail"
        assert expect in result.stderr, f"{label}: {result.stderr}"
        assert not marker.exists(), f"{label}: guard must run before the cross build"
        # restore the stub for the next iteration
        (stubs / "cargo").write_text(
            "#!/bin/sh\n"
            ': "${STUB_ROOT:?}"\n'
            'd="$STUB_ROOT/target/aarch64-unknown-linux-gnu/release"\n'
            'mkdir -p "$d"\n'
            'printf "#!/bin/sh\\necho stub gbl\\n" > "$d/gbl"\n'
            'chmod 0755 "$d/gbl"\n'
            "exit 0\n"
        )
PY

echo "== cargo test -p gbl (slot tooling) =="
cargo test --release --locked -p gbl 2>&1 | tail -3

if node -e "require('jsdom')" >/dev/null 2>&1; then
    echo "== webui-test.js =="
    node tools/slotflag/webui-test.js | tail -3
else
    echo "skip webui-test.js (jsdom not installed: npm install jsdom)"
fi

echo 'ok 123_slotflag_bootstate — projection props, post-fs-data order, slotctl/action wiring, allowlist guards and stubbed zip'
