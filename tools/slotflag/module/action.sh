#!/system/bin/sh
# KernelSU action button: slot attributes, then boot-state projection.
MODDIR=${0%/*}
"$MODDIR/bin/slotctl" state
echo
"$MODDIR/bin/slotctl" bootstate state
