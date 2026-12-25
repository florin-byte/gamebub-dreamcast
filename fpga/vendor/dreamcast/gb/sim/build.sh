#!/bin/bash
# build.sh [build dir] : Verilator build of the dc_gb_top bench (tb_gb.cpp) with the GB-416 configuration (../macros.txt)
set -euo pipefail
cd "$(dirname "$0")/../.."
B=${1:-$PWD/gb/sim/build_tb}
# Verilator 5 on the PATH; DC_ENV may name a script that sets it up
if [ -n "${DC_ENV:-}" ]; then . "$DC_ENV"; fi
M=$(for m in $(cat gb/macros.txt); do case $m in *=*) printf "+define+%s " $m;; *) printf "+define+%s=1 " $m;; esac; done)
P=$(ls rtl/*_pkg.sv rtl/*/*_pkg.sv 2>/dev/null)
S=$(ls rtl/*.sv rtl/gpu/*.sv rtl/aica/*.sv rtl/soc/*.sv rtl/mem/*.sv | grep -v _pkg.sv | grep -v "soc/dc_pocket.sv")
verilator --cc --exe --build -j 12 -O2 -CFLAGS -O2 -CFLAGS -DDC_MHZ=150 -Wno-fatal -Wno-WIDTH -Wno-UNOPTFLAT -Wno-MULTIDRIVEN -Wno-lint -Wno-style \
    $M --top-module dc_gb_top --Mdir "$B" $P $S gb/dc_synch3.sv gb/dc_gb_core.sv gb/dc_gb_top.sv gb/sim/oddr_sim.sv "$PWD/gb/sim/tb_gb.cpp"
echo "BUILT $B/Vdc_gb_top"
