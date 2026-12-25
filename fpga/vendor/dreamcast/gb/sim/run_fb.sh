#!/usr/bin/env bash
set -euo pipefail
trap 'rc=$?; if [ "$rc" -ne 0 ]; then echo FAIL; fi' EXIT
cd -- "$(dirname -- "$0")"
# Verilator 5 on the PATH; DC_ENV may name a script that sets it up
if [ -n "${DC_ENV:-}" ]; then . "$DC_ENV"; fi
for config in '0 2' '1 5'; do
    read -r filter latency <<< "$config"
    build="build_f${filter}_l${latency}"
    echo "Building filter=$filter latency=$latency"
    verilator --cc --exe --build -j 2 -Wall --top-module dc_gb_fb \
        -GFILTER="$filter" -GLATENCY="$latency" --Mdir "$build" \
        -CFLAGS "-std=c++17 -O2 -DTEST_FILTER=$filter -DTEST_LATENCY=$latency" \
        ../dc_gb_fb.sv "$PWD/tb_fb.cpp"
    "./$build/Vdc_gb_fb"
done
echo PASS
