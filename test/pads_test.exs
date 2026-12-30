defmodule EHLS.PadsTest do
  # A package's pads (EHLS.Blocks endpoints/1): pins, a bus and a clock pin, read and driven by its own circuits in
  # the clock's domain, with the I/O timing the SoC backend constrains
  use ExUnit.Case

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_pads_#{System.unique_integer([:positive])}")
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

  # the package: a device on a clock pin. While dir (from the other side) is 1, the other side drives the bus and the
  # circuits take its byte; while it is 0, the circuits drive the byte taken plus one (a cycle later, registered) and
  # stp 1. As a ULPI link turns its bus around: the bus let go in the cycle dir rises (its enable from dir, a
  # combinational step), the data and stp from the step's registers.
  @default """
    definstance echo, on: :fpga do
      clock_domain(:dev, clock: :dclk)
      {input(:dir, clock: :dev), input(:data, clock: :dev)} |> to_clocked(:dev) |> transform(0, &echo/2)
      |> output([:data, :stp])
      input(:dir, clock: :dev) |> to_clocked(:dev) |> let_go() |> output(:data_oe)
    end
  """

  @endpoints """
    %{dclk: {:clock, "A1", 16.667},
      dir: {:pins, :in, "A2", pull: :down, timing: [clock: :dclk, min: 1.5, max: 5.5]},
      data: {:bus, ["B1", "B2", "B3", "B4", "B5", "B6", "B7", "B8"], enable: :data_oe,
             timing: [clock: :dclk, min: 1.5, max: 5.5, setup: 5.5, hold: 0.5]},
      stp: {:pins, :out, "A3", timing: [clock: :dclk, setup: 5.5, hold: 0.5]},
      led: {:pins, :out, "A4", io_standard: "LVCMOS18"},
      oclk: {:clock, "A5", 10},
      gp: {:bus, "C1", enable: :gp_oe},
      fb: {:wire, 1}}
  """

  defp package(dir, circuits \\ @default, endpoints \\ @endpoints) do
    n = System.unique_integer([:positive])
    pkg = "Pads#{n}"

    File.write!(Path.join(dir, "pkg.ex"), """
    defmodule #{pkg} do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "pads#{n}"
      def blocks, do: %{}
      def peripherals, do: []
      def circuits, do: [#{pkg}.Circuits]
      def endpoints(_), do: #{endpoints}
    end
    """)

    File.write!(Path.join(dir, "circuits.ex"), """
    defmodule #{pkg}.Circuits do
      use EHLS, blocks: [#{pkg}]

      # {dir, byte on the bus} -> {{byte, stp}, the byte taken}
      @spec echo({u1, u8}, u8) :: {[{u8, u1}], u8}
      def echo({dir, d}, r) do
        if dir == 1, do: {[{r + 1, 0}], d}, else: {[{r + 1, 1}], r}
      end

      # the bus's enable: driven while dir is 0
      @spec let_go(u1) :: u1
      def let_go(dir) do
        if dir == 1, do: 0, else: 1
      end

    #{circuits}
    end
    """)

    {pkg, "pads#{n}"}
  end

  # another provider whose endpoint :board_clk is its port named as the package's clock pin
  defp other(dir, pkg) do
    File.write!(Path.join(dir, "other.ex"), """
    defmodule #{pkg}.Other do
      def soc, do: :litex
      def blocks, do: %{}
      def types, do: %{}
      def waits, do: []
      def gateware, do: "other"
      def level_ports(_) do
        %{board_clk: %{direction: :in, width: 1, ports: [:dclk]}, board_reset: %{direction: :in, width: 1, ports: [:dir]}}
      end
    end
    """)

    path = Path.join(dir, "circuits.ex")
    File.write!(path, String.replace(File.read!(path), "use EHLS, blocks: [#{pkg}]", "use EHLS, blocks: [#{pkg}, #{pkg}.Other]"))
  end

  defp compile!(dir, names), do: Enum.each(names, &Code.compile_file(Path.join(dir, &1)))
  defp read_json!(path), do: path |> File.read!() |> JSON.decode!()

  test "pads: endpoints of the package, in the JSON", %{dir: dir, out: out} do
    {_pkg, gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])
    [entry | _] = for f <- Path.wildcard(Path.join(out, "*.packages")), e <- read_json!(f), e["gateware"] == gw, do: e
    ends = Map.new(entry["endpoints"], &{&1["name"], &1})
    assert %{"kind" => "clock", "pins" => ["A1"], "period" => 16.667} = ends["dclk"]
    assert %{"kind" => "pins", "mode" => "in", "pull" => "down", "io_standard" => "LVCMOS33",
             "timing" => %{"clock" => "dclk", "min" => 1.5, "max" => 5.5}} = ends["dir"]
    assert %{"kind" => "bus", "width" => 8, "enable" => "data_oe", "timing" => %{"setup" => 5.5, "hold" => 0.5}} = ends["data"]
    assert %{"kind" => "pins", "mode" => "out", "io_standard" => "LVCMOS18", "timing" => nil} = ends["led"]
  end

  test "pads are the package's own, used in the domain of their timing's clock", %{dir: dir} do
    for {circuits, message} <- [
          # (a clock pin as a level)
          {"""
             definstance echo, on: :fpga do
               input(:dclk) |> output(:led)
             end
           """, ":dclk is a clock pin of its package: clock_domain(..., clock: :dclk)"},
          # (other pins as a clock)
          {"""
             definstance echo, on: :fpga do
               clock_domain(:dev, clock: :dir)
               input(:data, clock: :dev) |> to_clocked(:dev) |> output(:stp)
             end
           """, ":dir is no clock pin of its package: declare it {:clock, pin, period_ns}"},
          # (a pin with timing read in :sys)
          {"""
             definstance echo, on: :fpga do
               input(:dir) |> sync(:sys) |> output(:led)
             end
           """, ":dir has timing against :dclk: use it in the clock_domain of :dclk"},
          # (a pin with timing driven from :sys)
          {"""
             definstance echo, on: :fpga do
               clock_domain(:dev, clock: :dclk)
               input(:dir, clock: :dev) |> reg(:dev) |> to_clocked(:dev) |> cdc(:sys, mode: :bit) |> output(:stp)
             end
           """, ":stp has timing against :dclk: use it in the clock_domain of :dclk"},
          # (a pin with timing as the reset of another clock's domain)
          {"""
             definstance echo, on: :fpga do
               clock_domain(:other, clock: :oclk, reset: :dir)
               input(:gp, clock: :other) |> to_clocked(:other) |> output(:led)
             end
           """, ":dir has timing against :dclk: it resets a clock_domain of :dclk only"},
          # (... named in a list of one)
          {"""
             definstance echo, on: :fpga do
               clock_domain(:other, clock: :oclk, reset: [:dir])
               input(:gp, clock: :other) |> to_clocked(:other) |> output(:led)
             end
           """, ":dir has timing against :dclk: it resets a clock_domain of :dclk only"},
          # (a bus's enable on the bus's timing: driven from :sys)
          {"""
             definstance echo, on: :fpga do
               clock_domain(:dev, clock: :dclk)
               input(:dir, clock: :dev) |> reg(:dev) |> to_clocked(:dev) |> cdc(:sys, mode: :bit) |> output(:data_oe)
             end
           """, ":data_oe has timing against :dclk: use it in the clock_domain of :dclk"},
          # (a bus's enable is driven, not read)
          {"""
             definstance echo, on: :fpga do
               clock_domain(:dev, clock: :dclk)
               input(:data_oe, clock: :dev) |> to_clocked(:dev) |> output(:stp)
             end
           """, ":data_oe are enable pins of its package"},
          # (a bus read as it comes, not synchronous to :sys)
          {"""
             definstance echo, on: :fpga do
               input(:gp, clock: :sys) |> output(:led)
             end
           """, "input clock: :sys requires a port already synchronized to :sys"},
          # (the data of a bus is as wide as its pins)
          {"""
             definstance echo, on: :fpga do
               clock_domain(:dev, clock: :dclk)
               input(:dir, clock: :dev) |> to_clocked(:dev) |> output(:data)
             end
           """, "output :data expects u8, got u1"}
        ] do
      {_pkg, _gw} = package(dir, circuits)
      Code.compile_file(Path.join(dir, "pkg.ex"))
      error = assert_raise CompileError, fn -> compile!(dir, ["circuits.ex"]) end
      assert Exception.message(error) =~ message
    end

    # another module, not one of the package's circuits: its pins are not there
    {pkg, _gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])

    File.write!(Path.join(dir, "app.ex"), """
    defmodule #{pkg}.App do
      use EHLS, blocks: [#{pkg}]
      definstance looks, on: :fpga do
        input(:dir) |> output(:led)
      end
    end
    """)

    error = assert_raise CompileError, fn -> compile!(dir, ["app.ex"]) end
    assert Exception.message(error) =~ "unknown endpoint :dir"
  end

  test "the pads' description is checked" do
    for {endpoints, message} <- [
          {%{c: {:clock, "A1", 0}}, "c: a clock's period is in ns, 0.001 (1 ps) or more, got 0"},
          {%{c: {:clock, "A1", 0.0009}}, "c: a clock's period is in ns, 0.001 (1 ps) or more, got 0.0009"},
          {%{p: {:pins, :inout, "A1"}}, "p: pins are :in or :out (a bus is {:bus, pins}), got :inout"},
          {%{p: {:pins, :in, []}}, "p: pins are a pin or a list of 1 to 64"},
          {%{p: {:pins, :out, "A1", pull: :up}}, "p: unknown option [:pull] for out pins"},
          {%{p: {:pins, :in, "A1", timing: [clock: :c, min: 1]}}, "p: timing: is [clock: name, min: ns, max: ns]"},
          {%{p: {:pins, :in, "A1", timing: [clock: :c, min: 1, max: 2]}}, "p: timing: clock: :c is no clock of the package"},
          {%{c: {:clock, "A1", 10}, p: {:pins, :in, "A2", timing: [clock: :c, min: 3, max: 2]}}, "p: timing: min: is at most max:"},
          {%{b: {:bus, Enum.map(1..65, &"P#{&1}"), enable: :b_oe}}, "b: pins are a pin or a list of 1 to 64"},
          {%{b: {:bus, "B1 B2", enable: :b_oe}}, "b: pins are a pin or a list of 1 to 64"},
          {%{b: {:bus, "B1"}}, "b: a bus names its enable, an endpoint of one bit it is driven while 1: enable: name"},
          {%{b: {:bus, "B1", enable: :b}}, "a name used twice: [:b]"},
          {%{c: {:clock, "A1 A2", 10}}, "c: a clock is one pin, a string"}
        ] do
      defmodule BadPads do
        @behaviour EHLS.Blocks
        def soc, do: :litex
        def gateware, do: "bad_pads"
        def blocks, do: %{}
        def peripherals, do: []
        def circuits, do: []
        def endpoints(_), do: Process.get(:endpoints)
      end

      Process.put(:endpoints, endpoints)
      error = assert_raise ArgumentError, fn -> EHLS.Blocks.describe(BadPads, [], __ENV__) end
      assert Exception.message(error) =~ message
    end
  end

  test "a loop through a wire after a bus and its enable is found", %{dir: dir, out: out} do
    package(dir, """
      definstance echo, on: :fpga do
        clock_domain(:dev, clock: :dclk)
        {{input(:data, clock: :dev), input(:dir, clock: :dev)}, input(:fb, clock: :dev)} |> to_clocked(:dev)
        |> output([:data, :data_oe, :fb])
      end
    """)

    compile!(dir, ["pkg.ex", "circuits.ex"])
    priv = to_string(:code.priv_dir(:elixir_hls))
    {log, status} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), out], stderr_to_stdout: true)
    assert status != 0 and log =~ ~r/the wires fb -> fb of pads\d+ make a loop in one cycle/, log
  end

  test "a timed input used in the same cycle: dir lets go of the bus, straight into cdc as an asynchronous input", %{dir: dir} do
    package(dir, """
      definstance echo, on: :fpga do
        clock_domain(:dev, clock: :dclk)
        dir = input(:dir, clock: :dev) |> to_clocked(:dev)
        {{input(:data, clock: :dev) |> to_clocked(:dev), dir}, dir} |> output([:data, :data_oe, :stp])
        input(:dir, clock: :dev) |> to_clocked(:dev) |> cdc(:sys, mode: :bit) |> output(:led)
      end
    """)

    compile!(dir, ["pkg.ex", "circuits.ex"])
  end

  test "the clock of a pad's timing is its package's, not a port of that name of another provider", %{dir: dir} do
    for {circuits, message} <- [
          {"""
             definstance echo, on: :fpga do
               clock_domain(:dev, clock: :board_clk)
               input(:dir, clock: :dev) |> to_clocked(:dev) |> cdc(:sys, mode: :bit) |> output(:led)
             end
           """, ":dir has timing against :dclk: use it in the clock_domain of :dclk"},
          {"""
             definstance echo, on: :fpga do
               clock_domain(:dev, clock: :board_clk, reset: :dir)
               input(:gp, clock: :dev) |> to_clocked(:dev) |> cdc(:sys, mode: :bit) |> output(:led)
             end
           """, ":dir has timing against :dclk: it resets a clock_domain of :dclk only"}
        ] do
      {pkg, _} = package(dir, circuits)
      other(dir, pkg)
      error = assert_raise CompileError, fn -> compile!(dir, ["pkg.ex", "other.ex", "circuits.ex"]) end
      assert Exception.message(error) =~ message
    end

    # (the other provider's reset, its port named as the package's timed pin: not that pin, no timing)
    {pkg, _} = package(dir, """
      definstance echo, on: :fpga do
        clock_domain(:board, clock: :board_clk, reset: :board_reset)
        input(:gp, clock: :board) |> to_clocked(:board) |> cdc(:sys, mode: :bit) |> output(:led)
      end
    """)

    other(dir, pkg)
    compile!(dir, ["pkg.ex", "other.ex", "circuits.ex"])
  end

  # (Migen, LiteX and Icarus: the job that installs test/requirements.txt)
  @tag :circt
  test "the SoC backend: the pads requested, a bus turned around, the timing constrained", %{dir: dir, out: out} do
    {_pkg, gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])
    priv = to_string(:code.priv_dir(:elixir_hls))
    assert {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), out], stderr_to_stdout: true)

    for mlir <- Path.wildcard(Path.join(out, "*.comb.mlir")) do
      assert {_, 0} = System.cmd("bash", [Path.join(priv, "compile_comb.sh"), mlir, String.replace_suffix(mlir, ".mlir", ".sv")],
                                 stderr_to_stdout: true)
    end

    script = Path.expand("sim_pads.py", __DIR__)
    {log, status} = System.cmd("python3", [script, out, gw], stderr_to_stdout: true)
    assert status == 0, log
    assert log =~ "sim_pads: passed"
  end

  @tag :circt
  test "a board whose build takes no SDC: mix ehls.compile warns of timing:, the Tang does not (elixir-hls-dev#436)", %{dir: dir} do
    {pkg, _} = package(dir)
    device = System.get_env("EHLS_DEVICE")
    on_exit(fn -> if device, do: System.put_env("EHLS_DEVICE", device), else: System.delete_env("EHLS_DEVICE") end)

    warnings = fn device ->
      System.put_env("EHLS_DEVICE", device)
      args = ["--out", Path.join(dir, "o"), "--vectors", "10", Path.join(dir, "pkg.ex"), Path.join(dir, "circuits.ex")]
      log = ExUnit.CaptureIO.capture_io(:stderr, fn -> ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Compile.run(args) end) end)
      for line <- String.split(log, "\n"), line =~ "Vivado", do: line
    end

    lines = warnings.("ultrascale")
    assert length(lines) == 3
    for pin <- ~w(dir data stp), do: assert(Enum.any?(lines, &(&1 =~ "#{pkg}: timing: of the pin :#{pin} has no effect on this board: it is not given to Vivado")))
    assert warnings.("gowin_gw5a") == []
  end

  test "a Verilog module's sdc: is named with its package" do
    module = fn sdc -> %{"module" => "Elixir.My.Phy", "gateware" => "phy", "endpoints" => [%{"name" => "led"}], "verilog" => [%{"name" => "pll", "module" => "my_pll", "sdc" => sdc}]} end
    assert ["My.Phy: sdc: of the Verilog module :pll (my_pll) has no effect on this board" <> _] = Mix.Tasks.Ehls.Compile.no_sdc([module.(["create_clock"])])
    assert Mix.Tasks.Ehls.Compile.no_sdc([module.([])]) == []
  end
end
