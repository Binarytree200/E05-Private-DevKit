#!/bin/bash
# Compile the SDK's actual app-level handler on the host, stubbing the PMU and OS.
set -euo pipefail
sdk="${1:?path to prepared SDK}"
testdir="$(cd "$(dirname "$0")" && pwd)"
temp="$(mktemp -d "${TMPDIR:-/tmp}/e05-charge.XXXXXXXX")"
trap 'rm -rf "$temp"' EXIT
strip_includes() { sed '/^#include /d' "$1" > "$temp/$2"; }
strip_includes "$sdk/apps/watch/board/br35/sdk_config.h" profile.h
strip_includes "$sdk/interface/driver/cpu/br35/asm/charge.h" br35_charge.h
strip_includes "$sdk/apps/watch/include/battery_manager.h" battery_manager.h
strip_includes "$sdk/apps/watch/include/app_charge.h" app_charge.h
strip_includes "$sdk/apps/watch/battery/charge.c" handler.inc
# Only the full detector, its data and its shutdown helper need mocked MMIO.
sed -n '
    /^#define CHARGE_FULL_VBAT_MIN_VOLTAGE/p
    /^#define CHARGE_FULL_FILTER_TIMES/p
    /^static u16 constant_current_progi_volt/p
    /^static u16 charge_full_cnt/p
    /^static void e05_stop_charge_output(void)/,/^}/p
    /^static const u16 constant_current/ ,/^};/p
    /^static void charge_full_detect(void [*]priv)$/,/^}/p
' "$sdk/cpu/br35/charge/charge.c" > "$temp/cutoff.inc"
for test in charge_events charge_cutoff; do
    "${CC:-cc}" -std=c99 -O1 -Wall -Wextra -Werror -Wno-unused-parameter -fsanitize=address,undefined \
      -fno-sanitize-recover=all -I "$temp" -I "$sdk/apps/e05" \
      "$testdir/$test.c" -o "$temp/$test"
    "$temp/$test"
done
