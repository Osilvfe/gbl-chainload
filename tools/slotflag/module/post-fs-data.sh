#!/system/bin/sh
# gbl-slotflag — post-fs-data boot-state projection.
#
# Runs after first-stage init has already made the real unlocked/orange
# decisions and before zygote/system_server, so it cannot (and must not)
# influence DSU, AVB, FBE or KeyMint. It records the genuine handoff first,
# then projects locked/green for the rest of the boot.
#
# Never use `setprop` in this stage (the property service deadlocks here).
# `resetprop -n` writes the property area directly, which is also the only way
# to rewrite an existing `ro.*` value.

set -u

MODDIR=${MODDIR:-${0%/*}}
[ -n "${MODDIR:-}" ] || MODDIR=/data/adb/modules/gbl-slotflag
STATEDIR=/data/adb/gbl-slotflag
LOG="$STATEDIR/bootstate.log"
LOG_MAX_LINES=400

mkdir -p "$STATEDIR" 2>/dev/null

log_line() {
    ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo '-')
    printf '%s %s\n' "$ts" "$*" >> "$LOG" 2>/dev/null
}

rotate_log() {
    [ -f "$LOG" ] || return 0
    lines=$(wc -l < "$LOG" 2>/dev/null || echo 0)
    if [ "${lines:-0}" -gt "$LOG_MAX_LINES" ] && command -v tail >/dev/null 2>&1; then
        tail -n "$LOG_MAX_LINES" "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG" 2>/dev/null
    fi
}

get_prop() {
    /system/bin/getprop "$1" 2>/dev/null || getprop "$1" 2>/dev/null
}

set_prop() {
    if command -v resetprop >/dev/null 2>&1; then
        resetprop -n "$1" "$2" 2>>"$LOG" && return 0
    fi
    if [ -x /data/adb/ksu/bin/resetprop ]; then
        /data/adb/ksu/bin/resetprop -n "$1" "$2" 2>>"$LOG" && return 0
    fi
    if command -v ksud >/dev/null 2>&1; then
        ksud resetprop -n "$1" "$2" 2>>"$LOG" && return 0
    fi
    log_line "ERROR no resetprop/ksud found; leaving $1 untouched"
    return 1
}

dump_handoff() {
    if [ -r "$1" ] && command -v grep >/dev/null 2>&1; then
        grep -E 'verifiedbootstate|vbmeta\.|flash\.locked' "$1" 2>/dev/null |
            while IFS= read -r line; do log_line "handoff[$1]: $line"; done
    fi
}

rotate_log
log_line "=== boot $(get_prop ro.boot.slot_suffix) $(get_prop ro.boot.verifiedbootstate)/$(get_prop ro.boot.vbmeta.device_state)"

# Genuine handoff first: these files are root-only, which is why this stage is
# the right place to capture them.
dump_handoff /proc/bootconfig
dump_handoff /proc/cmdline

# These are genuine ABL values: the digest covers the whole vbmeta
# chain and must stay in sync with KeyMint SET_VBH / verifiedBootHash.
digest_before=$(get_prop ro.boot.vbmeta.digest)
size_before=$(get_prop ro.boot.vbmeta.size)

for p in ro.boot.verifiedbootstate ro.boot.vbmeta.device_state \
         ro.boot.flash.locked ro.secureboot.lockstate ro.boot.veritymode \
         ro.boot.vbmeta.digest ro.boot.vbmeta.size; do
    log_line "pre  $p=$(get_prop "$p")"
done

set_prop ro.boot.vbmeta.device_state locked
set_prop ro.boot.verifiedbootstate green
set_prop ro.boot.flash.locked 1

result=OK
for pair in ro.boot.vbmeta.device_state=locked ro.boot.verifiedbootstate=green ro.boot.flash.locked=1; do
    name=${pair%%=*}
    want=${pair#*=}
    got=$(get_prop "$name")
    if [ "$got" = "$want" ]; then
        log_line "post $name=$got"
    else
        log_line "post $name=$got (expected $want)"
        result=FAIL
    fi
done
digest_after=$(get_prop ro.boot.vbmeta.digest)
size_after=$(get_prop ro.boot.vbmeta.size)
log_line "keep ro.boot.vbmeta.digest=$digest_after"
log_line "keep ro.boot.vbmeta.size=$size_after"
[ "$digest_after" = "$digest_before" ] ||
    log_line "WARN ro.boot.vbmeta.digest changed during projection"
[ "$size_after" = "$size_before" ] ||
    log_line "WARN ro.boot.vbmeta.size changed during projection"
log_line "=== boot-state projection done: $result"
exit 0
