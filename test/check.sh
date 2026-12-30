#!/usr/bin/env bash
# What shows that HLS is correct, with no board and no application, on this computer: all of it, before a merge.
#
#   test/check.sh                    all four
#   test/check.sh test atomvm        only these
#
#   test     mix test
#   atomvm   mix test of ehls_atomvm, a package of its own
#   circt    every kernel in simulation against its Elixir function (CIRCT, iverilog)
#   sim      the circuits around the kernels, in Migen (JOBS of the simulations at once; the number of cores)
#
# Everything runs, also after a failure; the exit status is 1 if anything failed. The logs: _build/check/.
# Needs Elixir; circt: CIRCT_BIN, iverilog, python3 with test/requirements.txt; sim: iverilog and that python3.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

CIRCT_VERSION=1.160.0
SIMS="cpu_ends zip lists_in rows choose storage storage_write storage_group latest events ehls_gpio links level_wiring
  clocked_startup comb_transform clock_domains cdc_ratios cdc_related rom_convert register_merge package_memory_mode sums wires_only"

parts=("$@")
[ $# -gt 0 ] || parts=(test atomvm circt sim)
for part in "${parts[@]}"; do
  case $part in
    test | atomvm | circt | sim) ;;
    *) echo "test/check.sh: no part $part (test, atomvm, circt, sim)" >&2; exit 2 ;;
  esac
done
has() { [[ " ${parts[*]} " == *" $1 "* ]]; }

# What is missing, before minutes of tests
missing=()
if has test || has atomvm || has circt; then
  command -v mix >/dev/null || missing+=("mix (Elixir)")
fi
if has circt || has sim; then
  command -v iverilog >/dev/null || missing+=("iverilog")
  python3 -c "import migen, litex, litedram" 2>/dev/null ||
    missing+=("migen, litex and litedram for $(command -v python3 || echo python3): pip install -r test/requirements.txt, in a venv")
fi
if has circt; then
  for tool in hlstool mlir-opt circt-opt firtool; do
    [ -x "${CIRCT_BIN:-}/$tool" ] || missing+=("\$CIRCT_BIN/$tool (CIRCT $CIRCT_VERSION, docs/getting_started.md; the tests need these four tools of it)")
  done
fi
if [ ${#missing[@]} -gt 0 ]; then
  printf 'test/check.sh needs %s\n' "${missing[@]}" >&2
  exit 2
fi

logs=$PWD/_build/check
rm -rf "$logs"
mkdir -p "$logs"
results=()
status=0

# record <name> <seconds> <exit status>
record() {
  local result=ok
  [ "$3" = 0 ] || { result=FAILED; status=1; }
  results+=("$(printf '%-6s %4ds  %s' "$result" "$2" "$1")")
}

# run <name> <command...>
run() {
  local name=$1 start=$SECONDS code
  shift
  echo "== $name"
  "$@" 2>&1 | tee "$logs/$name.log"
  code=${PIPESTATUS[0]}
  record "$name" $((SECONDS - start)) "$code"
}

one_sim() {
  local start=$SECONDS code=0
  python3 "test/sim_$1.py" >"$logs/sim_$1.log" 2>&1 || code=$?
  echo "$((SECONDS - start)) $code" >"$logs/sim_$1.result"
  [ "$code" = 0 ] && echo "ok     sim_$1" || { echo "FAILED sim_$1"; tail -n 40 "$logs/sim_$1.log"; }
}

sims() {
  echo "== sim"
  export logs
  export -f one_sim
  # shellcheck disable=SC2086
  printf '%s\n' $SIMS | xargs -P "${JOBS:-$(nproc)}" -I{} bash -c 'one_sim {}'
  local sim seconds code
  for sim in $SIMS; do
    # no result: it was killed
    read -r seconds code 2>/dev/null <"$logs/sim_$sim.result" || { seconds=0; code=1; }
    record "sim_$sim" "$seconds" "$code"
  done
}

for part in "${parts[@]}"; do
  case $part in
    test) run test mix test ;;
    atomvm) run atomvm env -C ehls_atomvm mix test ;;
    circt) run circt env EHLS_TEST_CIRCT=1 mix test --only circt ;;
    sim) sims ;;
  esac
done

echo
echo "== $(git rev-parse --short HEAD 2>/dev/null)$([ -z "$(git status --porcelain 2>/dev/null)" ] || echo ' with changes not committed')"
printf '%s\n' "${results[@]}"
[ $status = 0 ] && echo "All passed." || echo "FAILED. The logs: $logs"
exit $status
