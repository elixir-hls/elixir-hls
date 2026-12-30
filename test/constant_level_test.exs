defmodule EHLS.ConstantLevelTest do
  # An integer constant as a level of the wiring, with its type (elixir-hls-dev#185): `7500 :: u16`, a tuple of them,
  # a module attribute; a field of a tuple of any domain. test/domain_reset_test.exs simulates one in a step's input.
  use ExUnit.Case

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_const_#{System.unique_integer([:positive])}")
    out = Path.join(dir, "hw")
    File.mkdir_p!(out)
    previous = for name <- ["EHLS_OUT_DIR", "EHLS_SOC"], into: %{}, do: {name, System.get_env(name)}
    System.put_env(%{"EHLS_OUT_DIR" => out, "EHLS_SOC" => "litex"})

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      File.rm_rf!(dir)
    end)

    {:ok, dir: dir, out: out}
  end

  defp package(dir, body) do
    n = System.unique_integer([:positive])

    File.write!(Path.join(dir, "const.ex"), """
    defmodule Const#{n} do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "const#{n}"
      def blocks, do: %{src: {:source, 0}}
      def types, do: %{src: {nil, :u8}}
      def peripherals, do: []
      def circuits, do: [Const#{n}.Circuits]
      def endpoints(_), do: %{dclk: {:clock, "A1", 16}, rst: {:pins, :in, "A2"}, tick: {:pins, :in, "A3"},
                               out: {:pins, :out, ["B1", "B2", "B3", "B4", "B5", "B6", "B7", "B8"]},
                               out2: {:pins, :out, ["C1", "C2", "C3", "C4", "C5", "C6", "C7", "C8"]},
                               out3: {:pins, :out, ["D1", "D2", "D3", "D4", "D5", "D6", "D7", "D8"]},
                               out4: {:pins, :out, ["F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8"]},
                               stp: {:pins, :out, "E1", timing: [clock: :dclk, setup: 5, hold: 0]},
                               stp2: {:pins, :out, "E2", timing: [clock: :dclk, setup: 5, hold: 0]},
                               shown: {:register, :r, 32}, flag: {:register, :r, 1}, one: {:wire, 1}, src: {:source, :u8, buffer: 4}}
    end

    defmodule Const#{n}.Circuits do
      use EHLS, blocks: [Const#{n}]
      @cycle 7500

      @spec add({u1, {u4, s4}, u16}, u8) :: {[u8], u8}
      def add({tick, {a, b}, c}, n) do
        {[n], n + tick + a + c}
      end

      @spec widen(u16) :: u32
      def widen(c), do: c
      @spec flip(u1) :: u1
      def flip(b), do: 1 - b
      @spec count({u1, {u1, u1}}, u8) :: {[u8], u8}
      def count({_tick, _pair}, n), do: {[n], n + 1}
      @spec step({u1, u1}, u8) :: {[u8], u8}
      def step({tick, one}, n), do: {[n], n + tick + one}

    #{body}
    end
    """)

    Code.compile_file(Path.join(dir, "const.ex"))
  end

  defp nodes(out, op) do
    for f <- Path.wildcard(Path.join(out, "*.wiring")), w = JSON.decode!(File.read!(f)), n <- w["nodes"], n["op"] == op,
        do: n
  end

  test "constants in a tuple of a domain's signals, a tuple of them, an attribute, bound to a name", %{dir: dir, out: out} do
    package(dir, """
      definstance counter, on: :fpga do
        clock_domain(:dev, clock: :dclk, reset: :rst)
        pair = {3, -2} :: {u4, s4}
        {input(:tick, clock: :dev), pair, @cycle :: u16} |> to_clocked(:dev) |> transform(0, &add/2) |> output(:out)
      end

      definstance shown, on: :fpga do
        (40_000 :: u16) |> widen() |> output(:shown)
      end
    """)

    consts = nodes(out, "const") |> Enum.sort_by(& &1["value"])
    # (-2 in four bits: 14, the low field first)
    assert [%{"value" => 227, "width" => 8}, %{"value" => 7500, "width" => 16}, %{"value" => 40_000, "width" => 16}] ==
             Enum.map(consts, &Map.take(&1, ["value", "width"]))
    refute Enum.any?(consts, &Map.has_key?(&1, "domain"))
    # the tuple of the pin, the pair and the attribute: in :dev, clocked there
    assert [%{"domain" => "dev", "fields" => [1, 8, 16]}] = nodes(out, "tuple")
  end

  test "a constant wherever a level of a domain goes", %{dir: dir, out: out} do
    package(dir, """
      definstance counter, on: :fpga do
        clock_domain(:dev, clock: :dclk, reset: :rst)
        # (a clocked tuple stays clocked with a constant in it: no to_clocked needed)
        ticked = input(:tick, clock: :dev) |> to_clocked(:dev)
        {ticked, (0 :: u1) |> flip()} |> transform(0, &step/2) |> output(:out)
        {input(:tick, clock: :dev), {1 :: u1, 0 :: u1}} |> to_clocked(:dev) |> transform(0, &count/2) |> output(:out2)
        (1 :: u1) |> reg(:dev, initial: 0) |> output(:stp)
        (1 :: u1) |> output(:one)
        (1 :: u1) |> output(:stp2)
        {ticked, (1 :: u1) |> to_clocked(:dev)} |> transform(0, &step/2) |> output(:out4)
        {input(:tick, clock: :dev), input(:one, clock: :dev)} |> to_clocked(:dev) |> transform(0, &step/2) |> output(:out3)
      end

      definstance source, on: :fpga do
        (5 :: u8) |> to_clocked(:sys) |> output(:src, when: (1 :: u1))
        ({1} :: {u1}) |> output(:flag)
      end
    """)

    tuples = nodes(out, "tuple")
    # the tuple of a clocked :dev signal and a constant: clocked in :dev
    assert Enum.any?(tuples, &match?(%{"domain" => "dev", "clock" => "dev"}, &1))
    # (a constant's register and clocked signal in :dev)
    assert Enum.any?(nodes(out, "reg"), &match?(%{"domain" => "dev"}, &1))
    # the wire driven by a constant is read on :dev: gen_manifest takes it
    priv = to_string(:code.priv_dir(:elixir_hls))
    assert {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), out], stderr_to_stdout: true)
  end

  test "a constant crosses no domain", %{dir: dir} do
    error =
      assert_raise CompileError, fn ->
        package(dir, """
          definstance counter, on: :fpga do
            clock_domain(:dev, clock: :dclk, reset: :rst)
            (1 :: u1) |> cdc(:dev, mode: :bit) |> output(:stp)
          end
        """)
      end

    assert Exception.message(error) =~ "cdc of a constant: it is in every domain, use it in :dev as it is"
  end

  test "a constant's type and value", %{dir: dir} do
    for {expression, message} <- [
          {"300 :: u8", "the constant 300 must fit in u8"},
          {"-1 :: u8", "the constant -1 must fit in u8"},
          {"128 :: s8", "the constant 128 must fit in s8"},
          {"1 :: u0", "u0: a constant's type is u1..u64 or s1..s64, or a tuple of them"},
          {"1 :: u65", "u65: a constant's type is u1..u64 or s1..s64, or a tuple of them"},
          {"1 :: byte", "byte: a constant's type is u1..u64 or s1..s64, or a tuple of them"},
          {"{1, 2, 3} :: {u4, u4}", "the constant {1, 2, 3} must match {u4, u4}"}
        ] do
      error =
        assert_raise CompileError, fn ->
          package(dir, """
            definstance counter, on: :fpga do
              (#{expression}) |> output(:shown)
            end
          """)
        end

      assert Exception.message(error) =~ message, expression
    end
  end
end
