defmodule EHLS.NIFTest do
  use ExUnit.Case

  # --target cpu: every case of test/cases as C, built with the host's C compiler and compared with Elixir
  @moduletag :nif
  @moduletag timeout: 300_000

  setup_all do
    if System.find_executable("gcc") || System.find_executable("cc"), do: :ok, else: {:skip, "no C compiler"}
  end

  @tag :tmp_dir
  test "every function case, as C, gives what the Elixir function gives", %{tmp_dir: dir} do
    files = Path.wildcard(Path.join(__DIR__, "cases/def_*.ex"))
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
    assert Enum.all?(calls, fn {_, _, e, _} -> e == 0 end), inspect(Enum.filter(calls, fn {_, _, e, _} -> e > 0 end))
  end

  defp call_desc(dir, module, function) do
    Path.wildcard(Path.join(dir, "cpu/calls/*.json"))
    |> Enum.map(&JSON.decode!(File.read!(&1)))
    |> Enum.find(&(&1["module"] == module and &1["function"] == function))
  end

  @tag :tmp_dir
  test "callables: what the circuit computes, and what cannot be one left out", %{tmp_dir: dir} do
    src = Path.join(dir, "calls.ex")

    File.write!(src, """
    defmodule NifCalls do
      use EHLS

      @t [3, 1, 4, 1, 5, 9, 2, 6]

      @spec pick(u3) :: u8
      def pick(i), do: Enum.at(@t, i)

      @spec swap({u8, s16}, {u32, u1}) :: {{s16, u8}, u33}
      def swap({a, b}, {c, d}), do: {{b, a}, c + d}

      @spec count(u8, u16) :: {[u8], u16}
      def count(x, n), do: {[x], n + x &&& 0xFFFF}

      @spec wide(u64, u8) :: u64
      def wide(x, y), do: x ||| y

      @spec odd(u8, u1) :: {[u8], u1}
      def odd(x, on), do: if(on == 1, do: {[x], 0}, else: {[], 1})

      @spec sum3(tuple(u8, 3)) :: u10
      def sum3(w), do: elem(w, 0) + elem(w, 1) + elem(w, 2)

      @spec below(u8, u8) :: u1
      def below(x, y), do: x < y

      @spec either(u8, u1) :: u1
      def either(x, y), do: if(x == 0, do: y, else: x < 3)

      @spec if_below(u8, u8) :: u8
      def if_below(x, y), do: if(below(x, y) == true, do: x, else: y)

      @spec next(u8, u8) :: u8
      def next(x, _y), do: x + 1

      @spec next_is_0(u8, u8) :: u1
      def next_is_0(x, y), do: if(next(x, y) == 0, do: 1, else: 0)

      @spec one_of(u2, u8) :: u8
      def one_of(i, x), do: elem({x, 1}, i)

      # integers as conditions, true or false in one branch only
      @spec sel(u1, u8, u8) :: u8
      def sel(on, a, b), do: if(on, do: a, else: b)

      @spec sel_and(u1, u8) :: u8
      def sel_and(on, a), do: if(on and a > 3, do: a, else: 0)

      @spec mixed(u8, u8) :: u8
      def mixed(x, y), do: if(x == 0, do: y < 3, else: x)

      # what is not read, in clauses and within a tuple
      @spec multi(u8, u8) :: u8
      def multi(0, _), do: 0
      def multi(x, _), do: x &&& 0x7F

      @spec flag({u8, u4}) :: u8
      def flag({a, _b}), do: a

      @spec push(u16, {u10, tuple(u16, 1024)}) :: {u16, {u10, tuple(u16, 1024)}}
      def push(x, {n, h}), do: {elem(h, n), {n + 1 &&& 1023, put_elem(h, n, x)}}

      @spec crc(u16, u16) :: u16
      def crc(x, s), do: for(_k <- 0..99_999, reduce: s, do: (s -> s * 3 + x &&& 0xFFFF))

      # calls the comparison cannot follow
      @spec op({:add, u8} | {:keep, u8, u8}) :: u8
      def op({:add, x}), do: x + 1
      def op({:keep, x, _}), do: x

      @spec use_op(u8, u8) :: u9
      def use_op(x, y), do: op({:add, x}) + (y &&& 1)

      @compile {:inline, inc: 1}
      @spec inc(u8) :: u8
      def inc(x), do: x + 1

      @spec use_inc(u8, u8) :: u9
      def use_inc(x, y), do: inc(x) + (y &&& 1)

      @spec use_use_inc(u8, u8) :: u10
      def use_use_inc(x, y), do: use_inc(x, y) + 1

      @spec counter(stream(u8)) :: stream(u8)
      definstance counter(x), on: :fpga do
        x |> transform(0, &count/2)
      end

      @spec odds(stream(u8)) :: stream(u8)
      definstance odds(x), on: :fpga do
        x |> transform(0, &odd/2)
      end
    end
    """)

    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Compile.run(["--target", "cpu", "--out", dir, "--vectors", "20", src]) end)
    read = &call_desc(dir, "NifCalls", &1)

    assert %{"arity" => 2, "args" => [["u8", "s16"], ["u32", "u1"]], "ret" => [["s16", "u8"], "u33"]} = read.("swap")
    assert read.("wide")["skip"] =~ "u64"
    assert read.("pick")["skip"] =~ "table"
    for f <- ~w(odd count), do: assert(read.(f)["skip"] =~ "a list")
    # (Elixir has true and false there, the circuit 1 and 0)
    assert read.("below")["skip"] =~ "true or false"
    assert read.("either")["skip"] =~ "true or false"
    assert read.("next")["used"] == [true, false]
    assert read.("multi")["used"] == [true, false]
    assert read.("flag")["used"] == [true, false]
    assert read.("sel")["skip"] =~ "an integer as a condition"
    assert read.("sel_and")["skip"] =~ "an integer as a condition"
    assert read.("mixed")["skip"] =~ "in one branch"
    assert read.("push")["skip"] =~ "more than 64"
    assert read.("crc")["skip"] =~ "a loop of 100000 turns"
    assert read.("use_op")["skip"] =~ "it calls op, whose values have several shapes"
    assert read.("use_inc")["skip"] =~ "it calls inc, which @compile inlines"
    assert read.("use_use_inc")["skip"] =~ "it calls inc, which @compile inlines"

    results = EHLS.NIF.check_calls(Path.join(dir, "cpu"), 200)
    by_name = Map.new(results, fn {k, v, e, left} -> {String.replace(k, ~r/^nif_calls_|__c\d+_[0-9a-f]{8}$/, ""), {v, e, left}} end)
    assert by_name |> Map.keys() |> Enum.sort() == ~w(flag if_below inc multi next next_is_0 one_of op__t sum3 swap)
    assert Enum.all?(by_name, fn {_, {v, e, _}} -> v >= 200 and e == 0 end)

    # where Elixir's value leaves its type, in the function or in one it calls, or Elixir stops: said, not compared
    for f <- ~w(if_below sum3 swap), do: assert({_, _, nil} = by_name[f])
    assert {_, _, {_, "NifCalls.next/2 gives 256: 256 is outside u8"}} = by_name["next"]
    assert {_, _, {_, "NifCalls.next/2 gives 256: 256 is outside u8"}} = by_name["next_is_0"]
    assert {_, _, {_, "NifCalls.one_of/2 stops: " <> _}} = by_name["one_of"]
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
  test "a file without a function with a @spec is an error, and --vectors 0 still runs the edge values", %{tmp_dir: dir} do
    empty = Path.join(dir, "empty.ex")
    File.write!(empty, "defmodule NifEmpty do\n  def f, do: 1\nend\n")

    assert_raise Mix.Error, ~r/no function with a @spec/, fn ->
      ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Compile.run(["--target", "cpu", "--out", Path.join(dir, "o1"), empty]) end)
    end

    one = Path.join(dir, "one.ex")
    File.write!(one, "defmodule NifOne do\n  use EHLS\n  @spec inc(u8) :: u9\n  def inc(x) do\n    x + 1\n  end\nend\n")

    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Compile.run(["--target", "cpu", "--out", Path.join(dir, "o2"), "--vectors", "0", one]) end)
    assert out =~ "RESULT nif_one_inc: vectors=11 errors=0"
  end
end
