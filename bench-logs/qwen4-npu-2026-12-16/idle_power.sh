#!/usr/bin/env bash
# idle_power.sh SECONDS -- mean package watts from RAPL over SECONDS (needs a readable energy_uj)
set -euo pipefail
z=$(grep -l '^package' /sys/class/powercap/*/name | head -1); z=$(dirname "$z")/energy_uj
a=$(cat "$z"); sleep "$1"; b=$(cat "$z")
awk -v a="$a" -v b="$b" -v s="$1" 'BEGIN{printf "idle_pkg_watts %.2f over %ds\n",(b-a)/1e6/s,s}'
