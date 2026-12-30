#!/usr/bin/env bash
# Runs the NIF kernels (`mix ehls.compile --target cpu`) as NIFs in a real AtomVM built for the host:
# the NIF (src/ehls_nif.c), the kernel table, EHLS.NIFRun and hwstream:pack/unpack, with the
# Erlang test ehls_nif_test.erl. Not the board: it shows that the NIF builds against AtomVM's headers
# and behaves (state between calls, chunks, the input limit); the Zephyr port is built by the target.
#
# usage: host_atomvm.sh <AtomVM source dir> <work dir>      (needs cmake, ninja, gperf, erlc, elixirc, rebar3, gcc)
# The pinned AtomVM of atomvm-tang25k: scripts/setup_atomvm.sh -> ext/AtomVM.
set -euo pipefail
ATOMVM=$(realpath "${1:?AtomVM source dir}")
W=$(mkdir -p "${2:?work dir}" && realpath "$2")
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PKG=$(dirname "$HERE")
PRIV="$PKG/priv"
ROOT=$(dirname "$PKG")
mkdir -p "$W/t"

# the kernels the test calls
cat > "$W/kd.ex" <<'EX'
defmodule NifKd do
  use EHLS

  @spec stream_kernel(u32) :: u32
  def stream_kernel(x) do
    a = signed(x &&& 0xFFFF, 16)
    b = signed(x >>> 16, 16)
    unsigned(if(a > b, do: a * 3 + b, else: a + b * 2), 32)
  end

  @spec halve(s16, u1) :: {[s16], u1}
  def halve(x, 1) do
    {[x >>> 1], 0}
  end

  def halve(_x, _n) do
    {[], 1}
  end
end

defmodule NifKdTyped do
  # functions of EHLS's types the server reaches, as typed C (elixir-hls-dev#247): a tuple helper with a 32-bit value (boxed on
  # AtomVM), a one-argument kernel with a signed result, a helper with an argument it does not read
  use EHLS

  @spec mix({u8, s16}, {u32, u1}) :: {{s16, u8}, u32}
  def mix({a, b}, {c, d}) do
    {{signed(b - 1, 16), a + 1 &&& 0xFF}, c + d &&& 0xFFFFFFFF}
  end

  @spec neg(s8) :: s8
  def neg(x) do
    signed(0 - x, 8)
  end

  @spec big(u32) :: {u32, s32}
  def big(x) do
    {x * 3 &&& 0xFFFFFFFF, signed(x, 32)}
  end

  @spec first(u8, u8) :: u8
  def first(x, _y) do
    x
  end
end

defmodule NifKdServer do
  # a GenServer placed as C (EHLS.NIF.Module; ehls_nif_module_test.erl runs it against its Elixir)
  use GenServer
  use EHLS, on: :nif
  import Bitwise

  @impl true
  def init(n), do: {:ok, %{count: n, routes: %{}, mod: NifKdHelper}}

  @impl true
  def handle_call({:add, x}, _from, s) when is_integer(x), do: {:reply, s.count + x, %{s | count: s.count + x}}
  def handle_call({:route, k, v}, _from, s), do: {:reply, :ok, %{s | routes: Map.put(s.routes, k, v)}}
  def handle_call({:get, k}, _from, s), do: {:reply, Map.get(s.routes, k, {0, 0}), s}
  def handle_call({:pkt, a, b}, _from, s), do: {:reply, pkt(a, b), s}
  def handle_call({:parse, bin}, _from, s), do: {:reply, parse(bin), s}
  def handle_call({:pad, data}, _from, s), do: {:reply, pad(data), s}
  def handle_call({:sum, n}, _from, s), do: {:reply, sum(n, 0), s}
  def handle_call({:fact, n}, _from, s), do: {:reply, fact(n), s}
  def handle_call({:out, x}, _from, s), do: {:reply, NifKdModel.twice(x) + 1, s}
  def handle_call({:var, x}, _from, s), do: {:reply, s.mod.twice(x), s}
  def handle_call({:model, x}, _from, s), do: {:reply, %{s | mod: NifKdModel}.mod.twice(x), s}
  def handle_call({:sleep, ms}, _from, s) do
    :timer.sleep(ms)
    {:reply, :slept, s}
  end

  def handle_call({:typed, p, q}, _from, s), do: {:reply, NifKdTyped.mix(p, q), s}
  def handle_call({:neg, x}, _from, s), do: {:reply, NifKdTyped.neg(x), s}
  def handle_call({:tbig, x}, _from, s), do: {:reply, NifKdTyped.big(x), s}
  def handle_call({:first, x, y}, _from, s), do: {:reply, NifKdTyped.first(x, y), s}
  # a register's number (elixir-hls-dev#250): literal names a number of the build, names in terms the C's table
  def handle_call(:regc, _from, s), do: {:reply, {:hw_kernels.reg(:lpkg, :stat), :hw_kernels.reg(:lpkg, :cmd)}, s}
  def handle_call({:regn, p, n}, _from, s), do: {:reply, :hw_kernels.reg(p, n), s}
  def handle_call({:div, x}, _from, s), do: {:reply, div(100, x), s}
  def handle_call({:with, a, b}, _from, s) do
    with {:ok, x} <- check(a),
         {:ok, y} <- check(b) do
      {:reply, x + y, s}
    else
      {:error, e} -> {:reply, {:error, e}, s}
    end
  end

  def handle_call({:fn, x}, _from, s), do: {:reply, Enum.map([x, x + 1], fn y -> y * 3 end), s}
  def handle_call({:dict, k, v}, _from, s) do
    old = :erlang.put(k, v)
    {:reply, {old, :erlang.get(k)}, s}
  end

  def handle_call({:big, x}, _from, s), do: {:reply, (x <<< 40) + 0x123456789, s}
  def handle_call({:shift, x, n}, _from, s), do: {:reply, {x >>> n, x <<< rem(n, 32)}, s}
  def handle_call({:wide, x}, _from, s), do: {:reply, {<<x::64>>, <<x::32-little>>, magic(<<x::32>>), u64(<<x::64>>)}, s}
  def handle_call({:either, x}, _from, s) when is_integer(x) when is_atom(x), do: {:reply, :either, s}
  def handle_call({:hidden, x}, _from, s), do: {:reply, __MODULE__.hidden(x), s}
  def handle_call({:native, x}, _from, s), do: {:reply, <<x::native-16>>, s}
  # the runtime's natives (binary_part/3, get/1) and its exact equality (=:= in a match, map keys)
  def handle_call({:part, b, p, l}, _from, s), do: {:reply, binary_part(b, p, l), s}
  def handle_call({:gpart, b}, _from, s) when binary_part(b, 0, 2) == <<1, 2>>, do: {:reply, :head, s}
  def handle_call({:gpart, _}, _from, s), do: {:reply, :other, s}
  def handle_call({:dict2, k1, k2, v}, _from, s) do
    :erlang.put(k1, v)
    {:reply, {:erlang.get(k2), :erlang.get(:nokey), :erlang.get(k1)}, s}
  end

  def handle_call({:eq, a, b}, _from, s) do
    same = case b do
      ^a -> :same
      _ -> :diff
    end

    {:reply, {same, a === b, a == b}, s}
  end

  def handle_call({:mfind, m, k}, _from, s) do
    found = case m do
      %{^k => v} -> {:found, v}
      _ -> :none
    end

    {:reply, {found, Map.get(m, k, :default), Map.put(m, k, :put)}, s}
  end
  def handle_call({:case, x}, _from, s) do
    r = case x do
      {a, b} when a > b -> :gt
      {_, _} -> :le
      [h | _] -> h
      <<n::little-16, rest::binary>> -> {n, byte_size(rest)}
      %{key: v} -> v
    end

    {:reply, r, s}
  end

  @impl true
  def handle_cast({:set, n}, s), do: {:noreply, %{s | count: n}}

  defp pkt(a, b), do: <<0x80, a, b::little-16, a::big-32>>

  defp parse(<<k, _, len::little-16, rest::binary>>) when byte_size(rest) >= len, do: {k, len, binary_part(rest, 0, len)}
  defp parse(_), do: :short

  defp pad(data) do
    p = rem(4 - rem(byte_size(data), 4), 4)
    <<data::binary, 0::size(p * 8)>>
  end

  defp hidden(x), do: x

  defp magic(<<0xDEADBEEF::32>>), do: :magic
  defp magic(<<n::32>>), do: n

  defp u64(<<n::64>>), do: n

  defp sum(0, acc), do: acc
  defp sum(n, acc), do: sum(n - 1, acc + n)

  defp fact(0), do: 1
  defp fact(n), do: n * fact(n - 1)

  defp check(x) when x > 0, do: {:ok, x}
  defp check(x), do: {:error, x}
end

defmodule NifKdHelper do
  # placed too: called from NifKdServer's C as C
  use EHLS, on: :nif
  def twice(x), do: x * 2
end

defmodule NifKdModel do
  # kept in the BEAM (on: :beam), though NifKdServer reaches it: a call-out; the calls kept in the process
  # dictionary, in order
  use EHLS, on: :beam

  def twice(x) do
    :erlang.put(:calls, [x | (:erlang.get(:calls) || [])])
    x * 2
  end
end
EX
# the register numbers of a build (its hardware pass's hw/packages.json), as hw_kernels_host.erl has them: the placed C
# resolves :hw_kernels.reg/2 from them (elixir-hls-dev#250)
mkdir -p "$W/build/hw"
cat > "$W/build/hw/packages.json" <<'JSON'
[{"module": "NifKdPkg", "gateware": "lpkg", "registers": [{"name": "stat", "index": 0}, {"name": "arg", "index": 1}, {"name": "cmd", "index": 2}]}]
JSON
(cd "$PKG" && EHLS_RUNTIME=EHLS.Runtime.AtomVM mix ehls.compile --target cpu --out "$W/build" --vectors 200 "$W/kd.ex" "$HERE/direct_call.ex")

# AtomVM for the host, then its link with the NIF added
[ -d "$W/vm" ] || cmake -G Ninja -S "$ATOMVM" -B "$W/vm" -DAVM_DISABLE_JIT=ON -DAVM_BUILD_DOCS=OFF > /dev/null
ninja -C "$W/vm" AtomVM PackBEAM atomvmlib > /dev/null
FL=$(ninja -C "$W/vm" -t commands src/AtomVM | grep "libAtomVM/context.c" | sed -n 1p |
     sed -E 's/^(\/usr\/bin\/)?cc//; s/ -MD -MT [^ ]+ -MF [^ ]+//; s/ -o [^ ]+//; s/ -c [^ ]+$//')
OBJ=()
for c in "$PRIV/src/ehls_nif.c" "$PRIV/src/hwstream_pack.c" "$HERE/host_shim.c"; do
    o="$W/$(basename "$c").o"
    # shellcheck disable=SC2086
    cc $FL -DEHLS_HOST_TEST -I"$PRIV/src" -I"$W/build/gen" -c "$c" -o "$o"
    OBJ+=("$o")
done
LIBS=("$W/vm/src/platforms/generic_unix/libAtomVM/liblibAtomVM.a" "$W/vm/src/platforms/generic_unix/lib/liblibAtomVMLinux-x86_64.a")
cc -Wl,--export-dynamic -rdynamic -Wl,--wrap=platform_nifs_get_nif "$W/vm/src/platforms/generic_unix/CMakeFiles/AtomVM.dir/main.c.o" \
    "${OBJ[@]}" -o "$W/AtomVM-ehls" "${LIBS[@]}" "${LIBS[@]}" -lm -lz -ldl -lrt 2> /dev/null

# the test's package
(cd "$W/t" && erlc -o . "$HERE/ehls_nif_test.erl" "$W/build/gen/hw_nif.erl" "$PRIV/lib/hwnif.erl" "$PRIV/lib/hwstream.erl" &&
 elixirc --no-docs --ignore-module-conflict -o . "$PRIV/lib/nif_run.ex" "$PRIV/lib/cpu_driver.ex" > /dev/null &&
 "$W/vm/tools/packbeam/packbeam" create ../t.avm ehls_nif_test.beam hw_nif.beam hwnif.beam hwstream.beam Elixir.EHLS.NIFRun.beam Elixir.EHLS.CpuDriver.beam)
EXA=$(find "$W/vm" -name exavmlib.avm | head -1)
"$W/AtomVM-ehls" "$W/t.avm" "$W/vm/libs/atomvmlib.avm" "$EXA" 2>&1 | head -20

# a GenServer placed as C (use EHLS, on: :nif): its callbacks' C against their Elixir (hwnif:server/3)
# NifKdModel, kept in the BEAM (on: :beam), is a call-out
if ! grep -q "a call-out (NifKdModel.twice/1)" "$W/build/cpu/NifKdServer.callouts"; then
    echo "host_atomvm: NifKdModel (on: :beam) is not a call-out" >&2
    exit 1
fi
mkdir -p "$W/tn"
cp "$HERE/hw_kernels_host.erl" "$W/tn/hw_kernels.erl"
(cd "$W/tn" && erlc -o . "$HERE/ehls_nif_module_test.erl" hw_kernels.erl "$W/build/gen/hw_nif.erl" "$PRIV/lib/hwnif.erl" \
   "$PRIV/lib/hwstream.erl" &&
 elixirc --no-docs --ignore-module-conflict -o . "$ROOT/lib/ehls/nif/module.ex" > /dev/null &&
 cp "$W/build/hostc/Elixir.NifKdServer.beam" "$W/build/hostc/Elixir.NifKdHelper.beam" "$W/build/hostc/Elixir.NifKdModel.beam" \
   "$W/build/hostc/Elixir.NifKdTyped.beam" . &&
 cp "$PKG/_build/${MIX_ENV:-dev}/lib/elixir_hls/ebin/Elixir.EHLS.beam" . &&
 "$W/vm/tools/packbeam/packbeam" create ../tn.avm ehls_nif_module_test.beam hw_kernels.beam hw_nif.beam hwnif.beam \
   hwstream.beam Elixir.EHLS.NIF.Module.beam Elixir.NifKdServer.beam Elixir.NifKdHelper.beam Elixir.NifKdModel.beam \
   Elixir.NifKdTyped.beam Elixir.EHLS.beam)
"$W/AtomVM-ehls" "$W/tn.avm" "$W/vm/libs/atomvmlib.avm" "$EXA" 2>&1 | head -40

# A placed caller's GenServer.call on a placed server as a direct call (direct_call.ex, ehls_direct_test.erl): the same
# requests on the C (built above with a runtime) and on the Elixir (the file built without one: gen_server's messages),
# their traces equal
if ! grep -q "GenServer.call(NifKdDev, _, :infinity) as a direct call" "$W/build/cpu/NifKdDev.callouts"; then
    echo "host_atomvm: NifKdDev.call/1's GenServer.call is not a direct call" >&2
    exit 1
fi
if grep -q "NifKdDev\|Process.whereis" "$W/build/cpu/NifKdUser.callouts"; then
    echo "host_atomvm: NifKdUser reaches NifKdDev by a call-out" >&2
    exit 1
fi
mkdir -p "$W/td" "$W/tp"
(cd "$W/td" && erlc -o . "$HERE/ehls_direct_test.erl" "$PRIV/lib/hwnif.erl" &&
 elixirc --no-docs --ignore-module-conflict -o . "$ROOT/lib/ehls/nif/module.ex" > /dev/null &&
 cp "$W/build/hostc/Elixir.NifKdDev.beam" "$W/build/hostc/Elixir.NifKdUser.beam" "$W/build/hostc/Elixir.NifKdTwice.beam" \
   "$W/build/hostc/Elixir.NifKdBeam.beam" . &&
 "$W/vm/tools/packbeam/packbeam" create ../td.avm ehls_direct_test.beam hwnif.beam Elixir.EHLS.NIF.Module.beam \
   Elixir.NifKdDev.beam Elixir.NifKdUser.beam Elixir.NifKdTwice.beam Elixir.NifKdBeam.beam)
(cd "$PKG" && env -u EHLS_RUNTIME -u EHLS_TARGET mix run --no-start -e \
   "Code.put_compiler_option(:debug_info, true); Kernel.ParallelCompiler.compile_to_path([\"$HERE/direct_call.ex\"], \"$W/tp\", return_diagnostics: true)" > /dev/null)
(cd "$W/tp" && cp "$W/td/ehls_direct_test.beam" . &&
 "$W/vm/tools/packbeam/packbeam" create ../tp.avm ehls_direct_test.beam Elixir.NifKdDev.beam Elixir.NifKdUser.beam \
   Elixir.NifKdTwice.beam Elixir.NifKdBeam.beam)
"$W/AtomVM-ehls" "$W/td.avm" "$W/vm/libs/atomvmlib.avm" "$EXA" > "$W/td.out" 2>&1 || true
"$W/AtomVM-ehls" "$W/tp.avm" "$W/vm/libs/atomvmlib.avm" "$EXA" > "$W/tp.out" 2>&1 || true
grep "ehls_direct_test" "$W/td.out" | sed 's/^/C:      /'
grep "ehls_direct_test" "$W/tp.out" | sed 's/^/Elixir: /'
c=$(tr -d '\n' < "$W/td.out" | grep -o "ehls_direct_test: trace.*ehls_direct_test: 200" || true)
e=$(tr -d '\n' < "$W/tp.out" | grep -o "ehls_direct_test: trace.*ehls_direct_test: 200" || true)
if [ -z "$c" ] || [ "$c" != "$e" ]; then
    echo "host_atomvm: the direct calls' trace differs from the Elixir's (td.out, tp.out in $W)" >&2
    exit 1
fi
echo "ehls_direct_test: ok (the C's trace equals the Elixir's)"
