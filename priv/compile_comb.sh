#!/usr/bin/env bash
# Compile clockless EHLS hw.module MLIR to portable Verilog, and the drivers of its output bits
# (<output without .sv>.drivers.json, comb_drivers.py) with which LevelWiring shares registers. Without
# the table (EHLS_MERGE_REGISTERS=0, or a module comb_drivers.py cannot read) no output bit is shared.
set -euo pipefail
: "${CIRCT_BIN:?Set CIRCT_BIN to the CIRCT bin directory}"
input="${1:?usage: compile_comb.sh INPUT.comb.mlir [OUTPUT.sv]}"
output="${2:-${input%.mlir}.sv}"
lowered="${input%.mlir}.lowered.mlir"
final="${output%.sv}.final.mlir"
drivers="${output%.sv}.drivers.json"
rm -f "$drivers" "$drivers.tmp"

"$CIRCT_BIN/circt-opt" "$input" --map-arith-to-comb -o "$lowered"
"$CIRCT_BIN/firtool" --format=mlir \
    --lowering-options=disallowPackedArrays,disallowLocalVariables,noAlwaysComb \
    "$lowered" -o "$output" --output-final-mlir="$final"
if [ "${EHLS_MERGE_REGISTERS:-1}" != 0 ]; then
    if python3 "$(dirname "$0")/comb_drivers.py" "$final" "$drivers.tmp" "$output"; then
        mv "$drivers.tmp" "$drivers"
    else
        echo "compile_comb.sh: $output: no drivers table, its registers are not shared" >&2
        rm -f "$drivers.tmp"
    fi
fi
