defmodule EHLS.NIFTest do
  use ExUnit.Case

  # --target cpu: every case of test/cases as C, built with the host's C compiler and compared with Elixir
  @moduletag :nif
  @moduletag timeout: 300_000

  setup_all do
    if System.find_executable("gcc") || System.find_executable("cc"), do: :ok, else: {:skip, "no C compiler"}
  end

  @tag :tmp_dir
  test "every defhls case, as C, gives what the Elixir function gives", %{tmp_dir: dir} do
    files = Path.wildcard(Path.join(__DIR__, "cases/defhls_*.ex"))
    assert files != []

    out =
      ExUnit.CaptureIO.capture_io(fn ->
        Mix.Tasks.Ehls.Compile.run(["--target", "cpu", "--out", dir, "--vectors", "300" | files])
      end)

    results = Regex.scan(~r/^RESULT (\S+): vectors=(\d+) errors=(\d+)/m, out)
    assert length(results) > 20
    assert Enum.all?(results, fn [_, _, _, e] -> e == "0" end), out

    # the same functions as callables (helpers too), as a module placed as C calls them (elixir-hls-dev#247)
    calls = EHLS.NIF.check_calls(Path.join(dir, "cpu"), 100)
    assert length(calls) > 40
    assert Enum.all?(calls, fn {_, _, e} -> e == 0 end), inspect(Enum.filter(calls, fn {_, _, e} -> e > 0 end))

    # every defhls gets a description, the ones that cannot be typed C with the reason
    assert %{"arity" => 2} = call_desc(dir, "DefhlsMemCases", "fir4")
  end

  @tag :tmp_dir
  test "callables: helpers, stateful and plain kernels typed; a u64 or a table that stays one left out", %{tmp_dir: dir} do
    src = Path.join(dir, "calls.ex")

    File.write!(src, """
    defmodule NifCalls do
      use EHLS

      @t [3, 1, 4, 1, 5, 9, 2, 6]

      defhls pick(i :: u3) :: u8 do
        Enum.at(@t, i)
      end

      defhls swap({a, b} :: {u8, s16}, {c, d} :: {u32, u1}) :: {{s16, u8}, u32} do
        {{b, a}, c + d}
      end

      defhls count(x :: u8, n :: u16) :: {u8, u16} do
        {x, n + x}
      end

      defhls wide(x :: u64, y :: u8) :: u64 do
        x + y
      end

      defhls keep(t :: tuple(u8, 1), x :: s8) :: {tuple(u8, 1), s8} do
        {t, x - 1}
      end

      defhls odd(x :: u8, on :: u1) :: {[u8], u1} do
        if on == 1, do: {[x], 0}, else: {[], 1}
      end

      defhls sum3(w :: tuple(u8, 3)) :: u16 do
        elem(w, 0) + elem(w, 1) + elem(w, 2)
      end

      defhls twice(x :: u8) :: u8 do
        x + x
      end

      defhls twices(s :: stream(u8)) :: stream(u8) do
        s |> map(&twice/1)
      end

      defhls constant(_x :: {}, _y :: {}) :: u8 do
        7
      end

      defhls nothing(_x :: u8, _y :: u8) :: {} do
        {}
      end

      defhls nothings(_x :: u8, _y :: u8) :: {{}, {}} do
        {{}, {}}
      end

      defhls bar_baz(x :: u8, y :: u8) :: u8 do
        x + y
      end

      definstance counter(x) do
        x |> transform(0, &count/2)
      end

      definstance odds(x) do
        x |> transform(0, &odd/2)
      end
    end

    # its kernel name is NifCalls.bar_baz's
    defmodule NifCallsBar do
      use EHLS

      defhls baz(x :: u8, y :: u8) :: u8 do
        x - y
      end
    end
    """)

    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Compile.run(["--target", "cpu", "--out", dir, "--vectors", "20", src]) end)
    read = &call_desc(dir, "NifCalls", &1)

    assert %{"arity" => 2, "args" => [["u8", "s16"], ["u32", "u1"]], "ret" => [["s16", "u8"], "u32"]} = read.("swap")
    assert %{"arity" => 2, "ret" => ["u8", "u16"]} = read.("count")
    refute Map.has_key?(read.("count"), "skip")
    assert read.("wide")["skip"] =~ "u64"
    assert read.("pick")["skip"] =~ "table"
    assert %{"arity" => 2, "skip" => "a list" <> _} = read.("odd")
    assert %{"arity" => 1, "skip" => "a window" <> _} = read.("sum3")
    assert %{"args" => [["u8"], "s8"], "ret" => [["u8"], "s8"]} = read.("keep")
    assert %{"arity" => 1, "skip" => "a stream function"} = read.("twices")
    assert read.("nothing")["skip"] =~ "an empty result"
    assert read.("nothings")["skip"] =~ "an empty result"

    # names: the kernel's, the arity and a hash of the identity (NifCalls.bar_baz and NifCallsBar.baz meet otherwise)
    k = read.("swap")["kernel"]
    assert k =~ ~r/^nif_calls_swap__c2_[0-9a-f]{8}$/
    assert read.("bar_baz")["kernel"] != call_desc(dir, "NifCallsBar", "baz")["kernel"]
    assert read.("constant")["used"] == [false, false]
    assert read.("swap")["used"] == [true, true]

    c = EHLS.NIF.call_source(File.read!(Path.join(dir, "cpu/calls/#{k}.mlir")), read.("swap"))
    assert c =~ "static void #{k}_step(uint64_t arg0, uint64_t arg1, uint64_t arg2, uint64_t arg3, uint64_t *r)"

    results = EHLS.NIF.check_calls(Path.join(dir, "cpu"), 200)
    # the instance's generated kernel (count__s) is a callable too; pick, wide, odd, sum3 and twices are left out
    names = Enum.map(results, fn {k, _, _} -> k |> String.replace(~r/__c\d+_[0-9a-f]{8}$/, "") end) |> Enum.sort()
    assert names == ~w(nif_calls_bar_baz nif_calls_bar_baz nif_calls_constant nif_calls_count nif_calls_count__s nif_calls_keep
                       nif_calls_swap nif_calls_twice)
    assert Enum.all?(results, fn {_, v, e} -> v >= 200 and e == 0 end)
  end

  test "the C of a kernel: the step, the packed batch function" do
    mlir = """
    module {
      func.func @k(%arg0: i32) -> (i32) {
        %v0 = arith.constant 3 : i32
        %v1 = arith.addi %arg0, %v0 : i32
        return %v1 : i32
      }
    }
    """

    sig = %{"kernel" => "k", "arg" => "u16", "ret" => "u32", "state" => [], "init" => [], "args" => [], "space" => nil}
    c = EHLS.NIF.c_source(mlir, sig)
    assert c =~ "k_step(uint64_t arg0, uint64_t *r)"
    assert c =~ "size_t k_run(k_t *st, const uint8_t *in, size_t n, uint8_t *out, const uint64_t *lv)"
    assert c =~ "#define K_IN_BYTES 2"
    assert c =~ "#define K_OUT_BYTES 4"
  end

  @tag :tmp_dir
  test "the AtomVM runtime backend: a table of the kernels that runs through ehls_nif.h", %{tmp_dir: dir} do
    src = Path.join(dir, "kd.ex")

    File.write!(src, """
    defmodule NifKd do
      use EHLS

      defhls stream_kernel(x :: u32) :: u32 do
        a = signed(x &&& 0xFFFF, 16)
        b = signed(x >>> 16, 16)
        if a > b, do: a * 3 + b, else: a + b * 2
      end

      defhls halve(x :: s16, 1 :: u1) :: {[s16], u1} do
        {[x >>> 1], 0}
      end

      defhls halve(_x :: s16, _n :: u1) :: {[s16], u1} do
        {[], 1}
      end
    end
    """)

    System.put_env("EHLS_RUNTIME", "atomvm")

    try do
      ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Compile.run(["--target", "cpu", "--out", dir, "--vectors", "50", src]) end)
    after
      System.delete_env("EHLS_RUNTIME")
    end

    assert File.exists?(Path.join(dir, "gen/hw_nif.erl"))
    erl = File.read!(Path.join(dir, "gen/hw_nif.erl"))
    assert erl =~ "kernel('NifKd.halve') -> 0;"
    assert erl =~ "kernel('NifKd.stream_kernel') -> 1;"
    assert erl =~ "layouts('NifKd.stream_kernel') -> {32, 32};"

    # the table runs on the host: stream_kernel(0x00020001) = 5; halve gives every second input, halved
    main = Path.join(dir, "main.c")

    File.write!(main, """
    #include <stdio.h>
    #include <stdlib.h>
    #include "ehls_nif.h"
    int main(void) {
      if (ehls_nif_count != 2) return 1;
      const struct ehls_nif_kernel *k = &ehls_nif_kernels[1];
      void *st = calloc(1, k->state_bytes);
      k->init(st);
      uint8_t in[4] = {1, 0, 2, 0}, out[4];
      if (k->run(st, in, 1, out, 0) != 4 || out[0] != 5 || out[1] || out[2] || out[3]) return 2;
      k = &ehls_nif_kernels[0];
      if (k->out_max != 1 || k->in_bytes != 2 || k->out_bytes != 2) return 3;
      st = calloc(1, k->state_bytes);
      k->init(st);
      uint8_t in2[8] = {4, 0, 8, 0, 12, 0, 16, 0}, out2[8];
      size_t n = k->run(st, in2, 2, out2, 0);          /* two calls: the state is kept */
      n += k->run(st, in2 + 4, 2, out2 + n, 0);
      printf("%zu %d %d\\n", n, out2[0], out2[2]);
      return n == 4 && out2[0] == 4 && out2[2] == 8 ? 0 : 4;
    }
    """)

    exe = Path.join(dir, "main")
    cc = System.find_executable("gcc") || System.find_executable("cc")
    inc = Path.join(EHLS.Backend.priv("atomvm"), "src")
    {log, 0} = System.cmd(cc, ["-Wall", "-I", inc, "-o", exe, main, Path.join(dir, "gen/ehls_nif_kernels.c")], stderr_to_stdout: true)
    refute log =~ "error"
    assert {_, 0} = System.cmd(exe, [])
  end

  @tag :tmp_dir
  test "a file without a defhls function is an error, and --vectors 0 still runs the edge values", %{tmp_dir: dir} do
    empty = Path.join(dir, "empty.ex")
    File.write!(empty, "defmodule NifEmpty do\n  def f, do: 1\nend\n")

    assert_raise Mix.Error, ~r/no defhls function/, fn ->
      ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Compile.run(["--target", "cpu", "--out", Path.join(dir, "o1"), empty]) end)
    end

    one = Path.join(dir, "one.ex")
    File.write!(one, "defmodule NifOne do\n  use EHLS\n  defhls inc(x :: u8) :: u8 do\n    x + 1\n  end\nend\n")

    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Compile.run(["--target", "cpu", "--out", Path.join(dir, "o2"), "--vectors", "0", one]) end)
    assert out =~ "RESULT nif_one_inc: vectors=11 errors=0"
  end

  # a callable's description by its function (the file names hold a hash)
  defp call_desc(dir, mod, fun) do
    Path.wildcard(Path.join(dir, "cpu/calls/*.json"))
    |> Enum.map(&(&1 |> File.read!() |> JSON.decode!()))
    |> Enum.find(&(&1["module"] == mod and &1["function"] == fun)) || flunk("no callable #{mod}.#{fun}")
  end
end
