defmodule EHLS.WideStateTest do
  # Values of the state over 32 bits and memories of tuples (#296)
  use ExUnit.Case, async: false

  @cases Path.expand("cases/wide_state_cases.ex", __DIR__)

  test "the CPU's function is the one written" do
    [{mod, _}] = Code.compile_string("""
    defmodule WideStateCpu do
      use EHLS
      @spec keep({u3, s16, s40}, {s48, tuple({s16, s40}, 8)}) :: {[s40], {s48, tuple({s16, s40}, 8)}}
      def keep({i, a, b}, {n, kept}) do
        {_, y} = elem(kept, i)
        {[y], {signed(n + b, 48), put_elem(kept, i, {a, b})}}
      end

      @spec kept(stream({u3, s16, s40})) :: stream(s40)
      definstance kept(xs), do: xs |> transform({-1, block_ram(Tuple.duplicate({0, 0}, 8))}, &keep/2)
    end
    """)

    big = 0x40_0000_0001
    zero = {-1, Tuple.duplicate({0, 0}, 8)}
    assert {[0, ^big, 0], {-1, last}} = EHLS.run_cpu(&mod.keep/2, [{1, 5, big}, {1, 6, -big}, {2, 0, 0}], zero)
    assert last == put_elem(elem(zero, 1), 1, {6, -big})
  end

  test "the initial words of a stage as C: int64, the bits of the value" do
    spec = {:tuple, [{64, true}, {64, false}, {40, true}, {8, true}]}
    assert EHLS.Compiler.__init_words__({:{}, [], [-1, 0xFFFF_FFFF_FFFF_FFFE, -1, -1]}, spec, :own) == [-1, -2, 0xFF_FFFF_FFFF, 0xFF]
  end

  test "a value over 64 bits, a level over 32 and a tuple of another shape are errors" do
    compile = fn src -> Code.compile_string("defmodule WideStateBad#{System.unique_integer([:positive])} do\n use EHLS\n#{src}\nend") end

    assert_raise CompileError, ~r/values up to 64 bits|u1\.\.u64|64/, fn ->
      compile.("@spec f(u8, u65) :: {[u8], u65}\ndef f(x, s), do: {[x], s}\n@spec g(stream(u8)) :: stream(u8)\ndefinstance g(xs), do: xs |> transform(0, &f/2)")
    end

    assert_raise CompileError, ~r/starts from zeros, Tuple.duplicate\(\{0, 0\}, 4\)/, fn ->
      compile.("@spec f(u2, tuple({u8, u8}, 4)) :: {[u8], tuple({u8, u8}, 4)}\ndef f(i, s), do: {[elem(elem(s, i), 0)], put_elem(s, i, {1, 2})}\n" <>
        "@spec g(stream(u2)) :: stream(u8)\ndefinstance g(xs), do: xs |> transform(block_ram(Tuple.duplicate(0, 4)), &f/2)")
    end
  end

  test "an agent with a name holds values up to 32 bits: an error where it is placed, before any circuit (#377)" do
    message = fn f, instance ->
      e = assert_raise CompileError, fn -> Code.compile_string("defmodule WideNamed#{System.unique_integer([:positive])} do\n use EHLS\n#{f}\n#{instance}\nend", "named.ex") end
      Exception.message(e)
    end

    f = "@spec f(s32, {u8, s40}) :: {s32, {u8, s40}}\ndef f(x, {n, s}), do: {x, {n, signed(s + x, 40)}}"
    assert message.(f, "@spec g(stream(s32)) :: stream(s32)\ndefinstance g(xs) do\n{:ok, total} = EHLS.Agent.start_link({0, 0}, name: WideNamed.Total)\nxs |> EHLS.Agent.get_and_update(total, &f/2)\nend") =~
             "named.ex:8: the agent total holds a value of s40: the CPU reads a state in 32-bit words"

    # without a name nothing reads it
    f = String.replace(f, ["{s32, {", "{x, {n"], fn "{s32, {" -> "{[s32], {"; "{x, {n" -> "{[x], {n" end)
    assert Code.compile_string("defmodule WideUnnamed do\n use EHLS\n#{f}\n@spec g(stream(s32)) :: stream(s32)\ndefinstance g(xs), do: xs |> transform({0, 0}, &f/2)\nend") != []
  end

  @tag :circt
  @tag :tmp_dir
  @tag timeout: 120_000
  test "circuits equal to the functions, as pipelines and as state machines", %{tmp_dir: dir} do
    run = fn {d, env} ->
      System.cmd("mix", ["ehls.sim", "--out", Path.join(dir, d), "--vectors", "600", @cases], env: [{"EHLS_SOC", "litex"} | env], stderr_to_stdout: true)
    end

    for {log, code} <- [{"pipe", []}, {"seq", [{"EHLS_SCHEDULE", "sequential"}]}] |> Task.async_stream(run, timeout: 110_000) |> Enum.map(&elem(&1, 1)) do
      assert code == 0, log
      for k <- ~w(row nested pairs sums counted), do: assert(log =~ ~r/RESULT wide_state_cases_#{k}__\w+: .*errors=0/, log)
      for i <- ~w(rows nest summed paired counts), do: assert(log =~ ~r/RESULT #{i}\[0\.\.0\]: .*errors=0/, log)
    end

    hw = Path.join(dir, "pipe/hw")
    assert File.read!(Path.join(hw, "wide_state_cases_row__m_xs_c19.static.log")) =~ "a pipeline of"

    # an agent with a name: not with a value over 32 bits
    file = Path.join(dir, "named.ex")
    File.write!(file, """
    defmodule WideStateNamed do
      use EHLS
      @spec f(s32, s40) :: {s32, s40}
      def f(x, s), do: {x, signed(s + x, 40)}
      @spec g(stream(s32)) :: stream(s32)
      definstance g(xs) do
        {:ok, total} = EHLS.Agent.start_link(0, name: WideStateNamed.Total)
        xs |> EHLS.Agent.get_and_update(total, &f/2)
      end
    end
    """)

    {log, code} = System.cmd("mix", ["ehls.compile", "--out", Path.join(dir, "named"), "--vectors", "50", file], env: [{"EHLS_SOC", "litex"}], stderr_to_stdout: true)
    assert code != 0
    assert log =~ "the agent total holds a value of s40: the CPU reads a state in 32-bit words"
  end
end
