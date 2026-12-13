defmodule EHLS.VerilogModuleTest do
  # A package's Verilog module (EHLS.Blocks verilog/1) beside its circuits: its ports on the package's pads (a
  # differential pair, a single pin), its wires and a clock it drives, the board's clock into it
  use ExUnit.Case

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_verilog_#{System.unique_integer([:positive])}")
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

  # the module: the board's clock halved (bclk); on bclk a count it drives out, a level it takes back from the
  # circuits, its bit 0 on a differential pair (P the bit, N its complement), and a comparator's input registered
  @tdiv """
  module tdiv #(parameter STEP = 1) (
      input  wire       clk_in,
      output reg        clk_out = 0,
      output reg  [7:0] count = 0,
      input  wire [7:0] level,
      inout  wire       dx_p,
      inout  wire       dx_n,
      input  wire       cmp,
      output reg        seen = 0
  );
      always @(posedge clk_in) clk_out <= ~clk_out;
      always @(posedge clk_out) begin
          count <= count + STEP;
          seen <= cmp;
      end
      assign dx_p = level[0];
      assign dx_n = ~level[0];
  endmodule
  """

  # the circuits on bclk: the level is the count plus one, registered; the comparator's input to a pin
  @default """
    definstance follow, on: :fpga do
      clock_domain(:b, clock: :bclk)
      input(:count, clock: :b) |> to_clocked(:b) |> transform(0, &step/2) |> output(:level)
      input(:seen, clock: :b) |> to_clocked(:b) |> output(:led)
    end
  """

  @endpoints """
    %{bclk: {:clock, :module, 40},
      dx: {:pads, [p: "F5", n: "G5"], io_standard: "LVCMOS33D", drive: 8, vccio: "3.3", diff_termination: :off,
            pull: :none},
      cmp: {:pads, "B1", io_standard: "LVDS25"},
      count: {:wire, 8},
      level: {:wire, 8},
      seen: {:wire, 1},
      led: {:pins, :out, "C1"}}
  """

  defp verilog(source) do
    """
      %{div: %{module: "tdiv", sources: [#{inspect(source)}], parameters: %{STEP: 1},
               ports: %{clk_in: {:in, {:clock, :board, 50_000_000}}, clk_out: {:out, :bclk},
                        count: {:out, :count, clock: :bclk}, level: {:in, :level}, seen: {:out, :seen, clock: :bclk},
                        dx_p: {:out, {:pads, :dx, :p}}, dx_n: {:out, {:pads, :dx, :n}}, cmp: {:in, {:pads, :cmp}}},
               sdc: ["create_clock -name tdiv_b -period 40 [get_pins {{instance}/clk_out}]"]}}
    """
  end

  defp package(dir, circuits \\ @default, endpoints \\ @endpoints, modules \\ nil) do
    n = System.unique_integer([:positive])
    pkg = "VerilogPkg#{n}"
    source = Path.join(dir, "tdiv.v")
    File.write!(source, @tdiv)

    File.write!(Path.join(dir, "pkg.ex"), """
    defmodule #{pkg} do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "vmod#{n}"
      def blocks, do: %{}
      def peripherals, do: []
      def circuits, do: [#{pkg}.Circuits]
      def endpoints(_), do: #{endpoints}
      def verilog(_), do: #{modules || verilog(source)}
    end
    """)

    File.write!(Path.join(dir, "circuits.ex"), """
    defmodule #{pkg}.Circuits do
      use EHLS, blocks: [#{pkg}]

      defhls step(c :: u8, r :: u8) :: {u8, u8} do
        {r, c + 1}
      end

    #{circuits}
    end
    """)

    {pkg, "vmod#{n}", source}
  end

  defp compile!(dir, names), do: Enum.each(names, &Code.compile_file(Path.join(dir, &1)))
  defp read_json!(path), do: path |> File.read!() |> JSON.decode!()

  defp manifest(out) do
    priv = to_string(:code.priv_dir(:elixir_hls))
    System.cmd("python3", [Path.join(priv, "gen_manifest.py"), out], stderr_to_stdout: true)
  end

  test "the module, its pads and its clock in the JSON", %{dir: dir, out: out} do
    {_pkg, gw, source} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])
    [entry | _] = for f <- Path.wildcard(Path.join(out, "*.packages")), e <- read_json!(f), e["gateware"] == gw, do: e
    ends = Map.new(entry["endpoints"], &{&1["name"], &1})
    assert %{"kind" => "clock", "module" => true, "pins" => [], "period" => 40} = ends["bclk"]

    assert %{"kind" => "pads", "subsignals" => [["p", "F5"], ["n", "G5"]], "width" => 2, "io_standard" => "LVCMOS33D",
             "drive" => 8, "vccio" => "3.3", "diff_termination" => "off", "pull" => "none"} = ends["dx"]

    assert %{"kind" => "pads", "pins" => ["B1"], "io_standard" => "LVDS25", "drive" => nil, "pull" => nil} = ends["cmp"]

    assert [%{"name" => "div", "module" => "tdiv", "instance" => instance, "sources" => [^source],
              "parameters" => [["STEP", 1]], "sdc" => [_], "ports" => ports}] = entry["verilog"]

    assert instance == "#{gw}_div"
    ports = Map.new(ports, &{&1["port"], &1})
    assert %{"direction" => "in", "kind" => "board_clock", "hz" => 50_000_000} = ports["clk_in"]
    assert %{"direction" => "out", "kind" => "clock", "endpoint" => "bclk"} = ports["clk_out"]
    assert %{"direction" => "out", "kind" => "wire", "endpoint" => "count", "clock" => "bclk"} = ports["count"]
    assert %{"direction" => "in", "kind" => "wire", "endpoint" => "level"} = ports["level"]
    assert %{"direction" => "out", "kind" => "pads", "endpoint" => "dx", "subsignal" => "p"} = ports["dx_p"]
    assert %{"direction" => "in", "kind" => "pads", "endpoint" => "cmp", "subsignal" => nil} = ports["cmp"]
    assert {_, 0} = manifest(out)
  end

  test "pads are the Verilog modules', not the circuits'", %{dir: dir} do
    for {circuits, message} <- [
          {"""
             definstance follow, on: :fpga do
               clock_domain(:b, clock: :bclk)
               input(:cmp, clock: :b) |> to_clocked(:b) |> output(:led)
             end
           """, ":cmp are pads of its package's Verilog modules (verilog/1), not of its circuits"},
          {"""
             definstance follow, on: :fpga do
               clock_domain(:b, clock: :cmp)
               input(:seen, clock: :b) |> to_clocked(:b) |> output(:led)
             end
           """, ":cmp is no clock pin of its package"}
        ] do
      package(dir, circuits)
      error = assert_raise CompileError, fn -> compile!(dir, ["pkg.ex", "circuits.ex"]) end
      assert Exception.message(error) =~ message
    end
  end

  test "a wire the module drives is driven once and read on its clock; one it reads is driven", %{dir: dir, out: out} do
    # (the circuits drive count too)
    package(dir, """
      definstance follow, on: :fpga do
        clock_domain(:b, clock: :bclk)
        input(:count, clock: :b) |> to_clocked(:b) |> transform(0, &step/2) |> output([:level])
        input(:seen, clock: :b) |> to_clocked(:b) |> output(:led)
        (0 :: u8) |> output(:count)
      end
    """)

    compile!(dir, ["pkg.ex", "circuits.ex"])
    {log, status} = manifest(out)
    assert status != 0 and log =~ ~r/the wire count of vmod\d+ is driven by its Verilog module div \(count\) and by /, log

    # (count read in :sys, not on bclk)
    File.rm_rf!(out)
    File.mkdir_p!(out)

    package(dir, """
      definstance follow, on: :fpga do
        clock_domain(:b, clock: :bclk)
        input(:count, clock: :b) |> to_clocked(:b) |> transform(0, &step/2) |> output(:level)
        input(:seen) |> output(:led)
      end
    """)

    compile!(dir, ["pkg.ex", "circuits.ex"])
    {log, status} = manifest(out)
    assert status != 0 and log =~ ~r/the wire seen of vmod\d+ is driven on the clock bclk \(the Verilog module div\), read on sys/, log

    # (level driven by no circuit)
    File.rm_rf!(out)
    File.mkdir_p!(out)

    package(dir, """
      definstance follow, on: :fpga do
        clock_domain(:b, clock: :bclk)
        input(:seen, clock: :b) |> to_clocked(:b) |> output(:led)
      end
    """)

    compile!(dir, ["pkg.ex", "circuits.ex"])
    {log, status} = manifest(out)
    assert status != 0 and log =~ ~r/the Verilog module div of vmod\d+ reads the wire level \(level\), but no circuit drives it/, log
  end

  test "verilog/1 is checked against the endpoints", %{dir: dir} do
    source = Path.join(dir, "tdiv.v")
    File.write!(source, @tdiv)
    ends = %{bclk: {:clock, :module, 40}, w: {:wire, 8}, dx: {:pads, [p: "A1", n: "A2"], []}, one: {:pads, "B1", []}}
    port = fn ports -> %{m: %{module: "tdiv", sources: [source], ports: ports}} end
    ok = %{clk_out: {:out, :bclk}, dx_p: {:inout, {:pads, :dx, :p}}, dx_n: {:inout, {:pads, :dx, :n}}, cmp: {:in, {:pads, :one}}}

    for {endpoints, modules, message} <- [
          {ends, %{m: %{module: "tdiv", sources: ["tdiv.v"], ports: ok}}, "m: sources: tdiv.v is no absolute path"},
          {ends, %{m: %{module: "tdiv", sources: [source <> ".x"], ports: ok}}, "is no .v or .sv file"},
          {ends, %{m: %{module: "tdiv", sources: [Path.join(dir, "none.v")], ports: ok}}, "none.v does not exist"},
          {ends, %{m: %{module: "t div", sources: [source], ports: ok}}, "m: module: is the Verilog module's name"},
          {ends, %{m: %{module: "tdiv", sources: [source], ports: ok, pins: []}}, "m: unknown keys [:pins]"},
          {ends, %{"M" => %{}}, "\"M\": a module's name is a lowercase identifier"},
          {ends, port.(Map.delete(ok, :clk_out)), "the clock bclk ({:clock, :module, period}) is driven by no module port"},
          {ends, port.(Map.put(ok, :x, {:out, :bclk})), "the clock bclk is driven by m.clk_out, m.x: by one port"},
          {ends, port.(Map.delete(ok, :cmp)), "the pads one go to no module port"},
          {ends, port.(Map.put(ok, :x, {:in, {:pads, :one}})), "the pads one go to two module ports"},
          {ends, port.(Map.put(Map.drop(ok, [:dx_p, :dx_n]), :dx, {:inout, {:pads, :dx}})),
           "the pads dx have subsignals [:p, :n]: {dir, {:pads, :dx, subsignal}}"},
          {ends, port.(Map.put(ok, :x, {:in, {:pads, :dx, :q}})), "x: :q is no subsignal of the pads dx"},
          {ends, port.(Map.put(ok, :x, {:in, :nothing})), "x: {:in, :nothing}: no wire of the package"},
          {ends, port.(Map.put(ok, :x, {:out, :w})), "x: {:out, :w}: give the clock the module drives the wire on"},
          {ends, port.(Map.put(ok, :x, {:out, :w, clock: :w})), "x: {:out, :w, clock: c}: c is :sys or a clock of the package"},
          {ends, port.(Map.merge(ok, %{x: {:out, :w, clock: :sys}, y: {:out, :w, clock: :bclk}})), "the wire w is driven by 2 module ports"},
          {ends, port.(Map.put(ok, :x, {:in, {:clock, :board, 0}})), "x: {:clock, :board, hz}: hz is the board clock's frequency"},
          {ends, port.(Map.put(ok, :x, :w)), "x: :w: {:in, wire}"},
          {ends, port.(Map.put(ok, :"1x", {:in, 0})), "1x: no Verilog port name"},
          {%{p: {:pads, [p: "A1", p: "A2"], []}}, %{}, "p: a subsignal given twice: [:p]"},
          {%{p: {:pads, "A1", drive: "8"}}, %{}, "p: drive: is a current in mA, an integer"},
          {%{p: {:pads, "A1", diff_termination: :on}}, %{}, "p: diff_termination: is :off"},
          {%{p: {:pads, "A1", timing: []}}, %{}, "p: unknown option [:timing] for pads"},
          {%{c: {:clock, :module, 0}}, %{}, "c: a clock's period is in ns"},
          {Map.put(ends, :d, {:pins, :in, "C1", timing: [clock: :bclk, min: 1, max: 2]}), port.(ok),
           "d: timing: clock: :bclk is a clock of a Verilog module; a pin's timing is against a clock pin"}
        ] do
      defmodule BadVerilog do
        @behaviour EHLS.Blocks
        def soc, do: :litex
        def gateware, do: "bad_verilog"
        def blocks, do: %{}
        def peripherals, do: []
        def circuits, do: []
        def endpoints(_), do: Process.get(:endpoints)
        def verilog(_), do: Process.get(:modules)
      end

      Process.put(:endpoints, endpoints)
      Process.put(:modules, modules)
      error = assert_raise ArgumentError, fn -> EHLS.Blocks.describe(BadVerilog, [], __ENV__) end
      assert Exception.message(error) =~ message
    end
  end

  test "verilog/1 needs circuits/0" do
    defmodule NoCircuits do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "no_circuits"
      def blocks, do: %{}
      def peripherals, do: []
      def verilog(_), do: %{}
    end

    error = assert_raise ArgumentError, fn -> EHLS.Blocks.describe(NoCircuits, [], __ENV__) end
    assert Exception.message(error) =~ "verilog/1 is placed beside the package's own circuits; give circuits/0 too"
  end

  # (Migen, LiteX and Icarus: the job that installs test/requirements.txt)
  @tag :circt
  test "the SoC backend: the module instantiated, its pads constrained, its clock driving the circuits", %{dir: dir, out: out} do
    {_pkg, gw, _} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])
    priv = to_string(:code.priv_dir(:elixir_hls))
    assert {_, 0} = manifest(out)

    for mlir <- Path.wildcard(Path.join(out, "*.comb.mlir")) do
      assert {_, 0} = System.cmd("bash", [Path.join(priv, "compile_comb.sh"), mlir, String.replace_suffix(mlir, ".mlir", ".sv")],
                                 stderr_to_stdout: true)
    end

    script = Path.expand("sim_verilog_module.py", __DIR__)
    {log, status} = System.cmd("python3", [script, out, gw], stderr_to_stdout: true)
    assert status == 0, log
    assert log =~ "sim_verilog_module: passed"
  end
end
