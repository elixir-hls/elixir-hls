defmodule EHLS.DomainResetTest do
  # A clock domain reset by a level of :sys (elixir-hls-dev#177): a register the CPU writes, synchronized with the
  # SoC's reset by the backend; an input synchronous to the domain taken as it comes
  use ExUnit.Case

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_domain_reset_#{System.unique_integer([:positive])}")
    out = Path.join(dir, "hw")
    File.mkdir_p!(out)
    previous = for name <- ["EHLS_OUT_DIR", "EHLS_SOC"], into: %{}, do: {name, System.get_env(name)}
    System.put_env(%{"EHLS_OUT_DIR" => out, "EHLS_SOC" => "litex"})
    conflict = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    on_exit(fn ->
      Code.put_compiler_option(:ignore_module_conflict, conflict)

      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      File.rm_rf!(dir)
    end)

    {:ok, dir: dir, out: out}
  end

  # the package: a counter on a clock pin, its domain reset by `reset` (the register hold, or the pin rst)
  defp package(dir, reset) do
    n = System.unique_integer([:positive])
    pkg = "ResetPkg#{n}"

    File.write!(Path.join(dir, "pkg.ex"), """
    defmodule #{pkg} do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "rst#{n}"
      def blocks, do: %{}
      def peripherals, do: []
      def circuits, do: [#{pkg}.Circuits]

      def endpoints(_) do
        %{dclk: {:clock, "A1", 16},
          hold: {:register, :w, 1, written: :hold_written},
          rst: {:pins, :in, "A3"},
          tick: {:pins, :in, "A2"},
          cnt: {:pins, :out, ["B1", "B2", "B3", "B4", "B5", "B6", "B7", "B8"]},
          kept: {:pins, :out, ["C1", "C2", "C3", "C4", "C5", "C6", "C7", "C8"]},
          ticks: {:pins, :out, ["D1", "D2", "D3", "D4", "D5", "D6", "D7", "D8"]},
          soc_rst: {:pins, :out, "E1"},
          dev_rst: {:pins, :out, "E2"}}
      end
    end
    """)

    File.write!(Path.join(dir, "circuits.ex"), """
    defmodule #{pkg}.Circuits do
      use EHLS, blocks: [#{pkg}]

      @spec count(u1, u8) :: {[u8], u8}
      def count(_tick, n) do
        {[n], n + 1}
      end

      # the same counter outside the reset, cleared by the domain's reset as a level: equal to the one in it; and the
      # edges counted, kept through the reset
      # (the steps up, constants of the wiring: 7500 :: u16, elixir-hls-dev#185)
      @spec count_kept({u1, u1, {u8, u8}, u16}, {u8, u8}) :: {[{u8, u8}], {u8, u8}}
      def count_kept({_tick, rst, {up, tick_up}, big}, {n, ticks}) do
        if big != 7500, do: {[{99, 99}], {99, 99}}, else:
          if(rst == 1, do: {[{0, ticks}], {0, ticks + tick_up}}, else: {[{n, ticks}], {n + up, ticks + tick_up}})
      end

      definstance counter, on: :fpga do
        clock_domain(:dev, clock: :dclk, reset: #{inspect(reset)})
        input(:tick, clock: :dev) |> to_clocked(:dev) |> transform(0, &count/2) |> output(:cnt)
      end

      definstance kept_counter, on: :fpga do
        clock_domain(:dev, clock: :dclk, reset: #{inspect(reset)})
        in_reset = reset(:dev)
        ups = {1, 1} :: {u8, u8}
        {input(:tick, clock: :dev), in_reset, ups, 7500 :: u16} |> to_clocked(:dev) |> transform({0, 0}, &count_kept/2, reset: false)
        |> output([:kept, :ticks])
        in_reset |> output(:dev_rst)
      end

      # the SoC's reset, as it is
      definstance soc_reset, on: :fpga do
        reset(:sys) |> output(:soc_rst)
      end
    end
    """)

    Enum.each(["pkg.ex", "circuits.ex"], &Code.compile_file(Path.join(dir, &1)))
    "rst#{n}"
  end

  defp domain(out) do
    [domain | _] = for f <- Path.wildcard(Path.join(out, "*.wiring")), d <- f |> File.read!() |> JSON.decode!() |> Map.fetch!("domains") |> Map.values(), do: d
    domain
  end

  test "a register as the reset: synchronized with the SoC's (reset_sys); a pin as it comes", %{dir: dir, out: out} do
    package(dir, :hold)
    assert %{"reset" => %{"name" => "hold"}, "reset_sys" => true} = domain(out)

    File.rm_rf!(out)
    File.mkdir_p!(out)
    package(dir, :rst)
    assert %{"reset" => %{"name" => "rst"}} = d = domain(out)
    refute Map.has_key?(d, "reset_sys")
  end

  test "reset(:dev): the domain's reset, a level of one bit in it", %{dir: dir, out: out} do
    package(dir, :hold)
    nodes = for f <- Path.wildcard(Path.join(out, "*.wiring")), n <- JSON.decode!(File.read!(f))["nodes"], n["op"] == "reset", do: n
    assert [%{"domain" => "dev", "width" => 1}, %{"width" => 1} = sys] = Enum.sort_by(nodes, &(&1["domain"] == nil))
    refute Map.has_key?(sys, "domain")

    # a pin's reset: the same node, the domain reset by the pin
    File.rm_rf!(out)
    File.mkdir_p!(out)
    package(dir, :rst)
    nodes = for f <- Path.wildcard(Path.join(out, "*.wiring")), n <- JSON.decode!(File.read!(f))["nodes"], n["op"] == "reset", do: n
    assert [%{"domain" => "dev", "width" => 1}, %{"width" => 1} = sys] = Enum.sort_by(nodes, &(&1["domain"] == nil))
    refute Map.has_key?(sys, "domain")
  end

  test "reset(:sys): the SoC's reset, a level of :sys", %{dir: dir, out: out} do
    n = System.unique_integer([:positive])

    File.write!(Path.join(dir, "sys.ex"), """
    defmodule SysReset#{n} do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "sr#{n}"
      def blocks, do: %{}
      def peripherals, do: []
      def circuits, do: [SysReset#{n}.Circuits]
      def endpoints(_), do: %{shown: {:register, :r, 1}}
    end

    defmodule SysReset#{n}.Circuits do
      use EHLS, blocks: [SysReset#{n}]

      definstance shown, on: :fpga do
        reset(:sys) |> output(:shown)
      end
    end
    """)

    Code.compile_file(Path.join(dir, "sys.ex"))
    nodes = for f <- Path.wildcard(Path.join(out, "*.wiring")), n <- JSON.decode!(File.read!(f))["nodes"], n["op"] == "reset", do: n
    assert [node] = nodes
    refute Map.has_key?(node, "domain")
  end

  test "reset(...) of a domain without a reset, or of none", %{dir: dir} do
    for {domain, message} <- [{"clock_domain(:dev, clock: :dclk)", "reset(:dev): the domain has no reset"},
                              {"clock_domain(:dev, clock: :dclk, reset: :rst)", "unknown clock domain :other"}] do
      n = System.unique_integer([:positive])
      read = if message =~ "other", do: ":other", else: ":dev"

      File.write!(Path.join(dir, "bad.ex"), """
      defmodule ResetLevel#{n} do
        @behaviour EHLS.Blocks
        def soc, do: :litex
        def gateware, do: "rl#{n}"
        def blocks, do: %{}
        def peripherals, do: []
        def circuits, do: [ResetLevel#{n}.Circuits]
        def endpoints(_), do: %{dclk: {:clock, "A1", 16}, rst: {:pins, :in, "A3"}, cnt: {:pins, :out, "B1"}}
      end

      defmodule ResetLevel#{n}.Circuits do
        use EHLS, blocks: [ResetLevel#{n}]

        definstance counter, on: :fpga do
          #{domain}
          reset(#{read}) |> output(:cnt)
        end
      end
      """)

      error = assert_raise CompileError, fn -> Code.compile_file(Path.join(dir, "bad.ex")) end
      assert Exception.message(error) =~ message
    end
  end

  test "a written: event is a pulse, no reset", %{dir: dir} do
    error =
      assert_raise CompileError, fn ->
        package(dir, :hold_written)
      end

    assert Exception.message(error) =~ ":hold_written is a register's written: event, a pulse: reset a clock_domain with a level"
  end

  # (Migen, LiteX and Icarus: the job that installs test/requirements.txt)
  @tag :circt
  test "the domain reset while its clock is stopped, let go on its clock, with the SoC's reset", %{dir: dir, out: out} do
    simulate(package(dir, :hold), out)
  end

  @tag :circt
  test "the domain reset by a pin, reset(:dev) the pin", %{dir: dir, out: out} do
    simulate(package(dir, :rst), out)
  end

  defp simulate(gw, out) do
    priv = to_string(:code.priv_dir(:elixir_hls))
    assert {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), out], stderr_to_stdout: true)

    for mlir <- Path.wildcard(Path.join(out, "*.comb.mlir")) do
      assert {_, 0} = System.cmd("bash", [Path.join(priv, "compile_comb.sh"), mlir, String.replace_suffix(mlir, ".mlir", ".sv")],
                                 stderr_to_stdout: true)
    end

    script = Path.expand("sim_domain_reset.py", __DIR__)
    {log, status} = System.cmd("python3", [script, out, gw], stderr_to_stdout: true)
    assert status == 0, log
    assert log =~ "sim_domain_reset: passed"
  end
end
