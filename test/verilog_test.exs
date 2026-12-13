defmodule EHLS.VerilogTest do
  # mix ehls.verilog --instance: one definstance as one Verilog module, its ports the level ports of the packages it
  # is wired to and the word ports of the memories it shares with the CPU (EHLS.Blocks memory_ports/1)
  use ExUnit.Case

  @moduletag timeout: 600_000

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_verilog_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    previous = System.get_env("EHLS_SOC")
    on_exit(fn ->
      if previous, do: System.put_env("EHLS_SOC", previous), else: System.delete_env("EHLS_SOC")
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  # a buffer the CPU writes (tx) and one it reads (rx), 8 bytes each; the circuit reads tx at the address of the
  # cycle before and writes rx where told, its ports those of a hand-written module (Ports)
  defp files(dir, memory_ports) do
    n = System.unique_integer([:positive])
    m = "VerilogBuf#{n}"

    File.write!(Path.join(dir, "pkg.ex"), """
    defmodule #{m}.Package do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "vbuf#{n}"
      def blocks, do: %{ev: {:source, 0}}
      def types, do: %{ev: {nil, :u8}}
      def peripherals, do: []
      def circuits, do: [#{m}.Circuit]
      # (ctrl, a CPU register, and ev, a source: no ports of the module; vbuf uses neither, vctrl reads ctrl)
      def endpoints(_options),
        do: %{tx: {:memory, :w, :u8, 8}, rx: {:memory, :r, :u8, 8}, ctrl: {:register, :w, 4, nil}, ev: {:source, :u8, buffer: 16}}
      def memory_ports(_options), do: #{memory_ports}
    end

    defmodule #{m}.Ports do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "vbuf#{n}_ports"
      def blocks, do: %{}
      def peripherals, do: []
      def level_ports(_options) do
        ports =
          for {dir, ports} <- [in: [clk: 1, raddr: 3, we: 1, waddr: 3, wbyte: 8, spare: 4, rst: 1], out: [rbyte: 8, status: 4, flag: 1]],
              {name, width} <- ports, into: %{},
              do: {name, %{direction: dir, width: width, ports: [name]}}

        ports
        |> Map.delete(:rbyte)
        |> Map.put(:rbyte_level, %{direction: :out, width: 8, ports: [:rbyte]})
      end
    end
    """)

    File.write!(Path.join(dir, "circuit.ex"), """
    defmodule #{m}.Circuit do
      use EHLS, blocks: [#{m}.Package, #{m}.Ports]

      defhls step({raddr, we, waddr, wbyte} :: {u3, u1, u3, u8},
                  {addr, tx, rx} :: {u3, tuple(u8, 8), tuple(u8, 8)}) :: {u8, {u3, tuple(u8, 8), tuple(u8, 8)}} do
        rx2 = if we == 1, do: put_elem(rx, waddr, wbyte), else: rx
        {elem(tx, addr), {raddr, tx, rx2}}
      end

      definstance vbuf, on: :fpga do
        clock_domain(:io, clock: :clk)

        {input(:raddr, clock: :io), input(:we, clock: :io), input(:waddr, clock: :io), input(:wbyte, clock: :io)}
        |> to_clocked(:io)
        |> transform({0, Tuple.duplicate(0, 8), Tuple.duplicate(0, 8)}, &step/2, output: :comb, memory: [tx: :tx, rx: :rx])
        |> output(:rbyte_level)
      end

      definstance vctrl, on: :fpga do
        input(:ctrl) |> output(:status)
      end

      # a queue into sys: a reset synchronizer of the queue's side
      definstance vcdc, on: :fpga do
        clock_domain(:io, clock: :clk, reset: :rst)
        input(:we, clock: :io) |> to_clocked(:io) |> cdc(:sys, mode: :snapshot) |> output(:flag)
      end
    end
    """)

    [Path.join(dir, "pkg.ex"), Path.join(dir, "circuit.ex")]
  end

  # the CPU writes tx's two words, the circuit reads each byte back; the circuit writes rx, the CPU reads its words
  @tb """
  `timescale 1ns / 1ps
  module tb;
    reg sys_clk = 0, clk = 0;
    always #5 sys_clk = ~sys_clk;
    always #7 clk = ~clk;
    reg [2:0] raddr = 0, waddr = 0;
    reg we = 0;
    reg [7:0] wbyte = 0;
    reg [0:0] cpu_waddr = 0;
    reg [31:0] cpu_wdata = 0;
    reg [3:0] cpu_we = 0;
    reg [0:0] rx_adr = 0;
    wire [31:0] rx_dat_r;
    wire [7:0] rbyte;
    integer i, errors = 0;
    vbuf_v dut (.sys_clk(sys_clk), .clk(clk), .raddr(raddr), .we(we), .waddr(waddr), .wbyte(wbyte), .spare(4'd0),
                .rbyte(rbyte), .cpu_waddr(cpu_waddr), .cpu_wdata(cpu_wdata), .cpu_we(cpu_we), .rx_adr(rx_adr),
                .rx_dat_r(rx_dat_r));
    initial begin
      @(posedge sys_clk) #1 cpu_waddr = 0; cpu_wdata = 32'h44332211; cpu_we = 4'b0001;
      @(posedge sys_clk) #1 cpu_waddr = 1; cpu_wdata = 32'h88776655;
      @(posedge sys_clk) #1 cpu_we = 0;
      for (i = 0; i < 8; i = i + 1) begin
        @(posedge clk) #1 raddr = i;
        @(posedge clk) #1;
        if (rbyte !== 8'h11 * (i + 1)) begin errors = errors + 1; $display("tx[%0d] read %h", i, rbyte); end
      end
      for (i = 0; i < 8; i = i + 1) begin
        @(posedge clk) #1 we = 1; waddr = i; wbyte = 3 * i + 1;
      end
      @(posedge clk) #1 we = 0;
      @(posedge sys_clk) #1 rx_adr = 0;
      @(posedge sys_clk) #1;
      if (rx_dat_r !== 32'h0a070401) begin errors = errors + 1; $display("rx word 0 %h", rx_dat_r); end
      rx_adr = 1;
      @(posedge sys_clk) #1;
      if (rx_dat_r !== 32'h1613100d) begin errors = errors + 1; $display("rx word 1 %h", rx_dat_r); end
      if (errors == 0) $display("PASS"); else $display("FAIL %0d", errors);
      $finish;
    end
  endmodule
  """

  @tag :circt
  test "the instance as one module: the packages' level ports and the memories' word ports, run in iverilog",
       %{dir: dir} do
    files = files(dir, ~s|%{tx: %{adr: "cpu_waddr", dat_w: "cpu_wdata", we: "cpu_we"}}|)
    out = Path.join(dir, "build")
    Mix.Tasks.Ehls.Verilog.run(["--instance", "vbuf", "--module", "vbuf_v", "--out", out | files])

    v = File.read!(Path.join([out, "verilog", "vbuf_v.v"]))
    header = v |> String.split("\n);", parts: 2) |> hd()
    # every level port (spare too, though the circuit does not use it), tx as memory_ports/1 names it, rx by default
    for port <- ["input clk", "input [2:0] raddr", "input we", "input [2:0] waddr", "input [7:0] wbyte",
                 "input [3:0] spare", "output [7:0] rbyte", "output [3:0] status", "input sys_clk", "input cpu_waddr",
                 "input [31:0] cpu_wdata", "input [3:0] cpu_we", "input rx_adr", "output [31:0] rx_dat_r"],
        do: assert(header =~ ~r/\t#{Regex.escape(port)},?(\n|$)/, "#{port} in\n#{header}")

    # status, which vbuf does not drive, an output still (0); the package's register and source no ports
    refute header =~ ~r/\b(ctrl|ev)\b/

    # self-contained: no $readmemh, no temporary paths of CIRCT
    refute v =~ "$readmemh"
    refute v =~ ".mlir:"

    tb = Path.join(dir, "tb.v")
    File.write!(tb, @tb)
    vvp = Path.join(dir, "tb.vvp")
    assert {log, 0} = System.cmd("iverilog", ["-g2005", "-o", vvp, tb, Path.join([out, "verilog", "vbuf_v.v"])], stderr_to_stdout: true)
    assert {log, 0} = System.cmd("vvp", ["-n", vvp], stderr_to_stdout: true), log
    assert log =~ "PASS", log

    # by Module.name too; an instance not in the files stops it
    Mix.Tasks.Ehls.Verilog.run(["--instance", wiring_name(v), "--module", "vbuf_v", "--out", out | files])
    error = assert_raise Mix.Error, fn -> Mix.Tasks.Ehls.Verilog.run(["--instance", "nope", "--out", out | files]) end
    assert Exception.message(error) =~ ~r/no definstance nope on: :fpga in the files \(.*\.vbuf, .*\.vcdc, .*\.vctrl\)/
  end

  # the wiring's name from the file's first line ("// vbuf_v: <Module>.vbuf as one module, ...")
  defp wiring_name(v), do: v |> String.split(" ", parts: 4) |> Enum.at(2)

  @tag :circt
  test "an instance that reaches more than level ports and memories needs a SoC; ports of one name stop it",
       %{dir: dir} do
    out = Path.join(dir, "build")
    files = files(dir, "%{}")
    error = assert_raise Mix.Error, fn -> Mix.Tasks.Ehls.Verilog.run(["--instance", "vctrl", "--out", out | files]) end
    assert Exception.message(error) =~ ~r/level port ctrl is a CPU register: the instance needs a SoC/

    files = files(dir, ~s|%{tx: %{adr: "raddr"}}|)
    error = assert_raise Mix.Error, fn -> Mix.Tasks.Ehls.Verilog.run(["--instance", "vbuf", "--out", out | files]) end
    assert Exception.message(error) =~ ~r/ports of one name: raddr \(written as raddr_\d+\)/
  end

  @tag :circt
  test "a crossing's reset synchronizer is a module of the file's own, Verilog-2005", %{dir: dir} do
    out = Path.join(dir, "build")
    files = files(dir, "%{}")
    Mix.Tasks.Ehls.Verilog.run(["--instance", "vcdc", "--module", "vcdc_v", "--out", out | files])
    v = File.read!(Path.join([out, "verilog", "vcdc_v.v"]))
    assert v =~ "module vcdc_v_reset_sync("
    assert v =~ ~r/^vcdc_v_reset_sync \w+\(/m
    assert v =~ ~r/\toutput flag/
    {log, status} = System.cmd("iverilog", ["-g2005", "-o", Path.join(dir, "vcdc.vvp"), Path.join([out, "verilog", "vcdc_v.v"])],
                               stderr_to_stdout: true)
    assert status == 0, log
  end

  test "an instance by its whole name, or by the end of it when that is one instance", %{dir: dir} do
    names = ["Radio.rx", "App.Radio.rx", "App.Tv.rx", "App.Tv.tx"]
    File.write!(Path.join(dir, "wirings.json"), JSON.encode!(Enum.map(names, &%{name: &1})))
    assert Mix.Tasks.Ehls.Verilog.wiring!(dir, "Radio.rx") == "Radio.rx"
    assert Mix.Tasks.Ehls.Verilog.wiring!(dir, "App.Radio.rx") == "App.Radio.rx"
    assert Mix.Tasks.Ehls.Verilog.wiring!(dir, "tx") == "App.Tv.tx"
    assert Mix.Tasks.Ehls.Verilog.wiring!(dir, "Tv.rx") == "App.Tv.rx"
    error = assert_raise Mix.Error, fn -> Mix.Tasks.Ehls.Verilog.wiring!(dir, "rx") end
    assert Exception.message(error) =~ "rx is several instances (Radio.rx, App.Radio.rx, App.Tv.rx)"
  end

  test "memory_ports/1 names memories of endpoints/1, the ports of their mode", %{dir: dir} do
    for {ports, message} <- [
          {~s|%{go: %{adr: "a"}}|, ~r/names :go, not a memory of endpoints/},
          {~s|%{tx: %{dat_r: "d"}}|, ~r/for :tx \(:w\): a map of :adr, :dat_w, :we to strings/},
          {~s|%{rx: %{adr: :a}}|, ~r/for :rx \(:r\): a map of :adr, :dat_r to strings/}
        ] do
      [pkg, circuit] = files(dir, ports)
      Code.compile_file(pkg)
      error = assert_raise CompileError, fn -> Code.compile_file(circuit) end
      assert Exception.message(error) =~ message
    end
  end

  test "a bad module name or another SoC backend stops it", %{dir: dir} do
    files = files(dir, "%{}")

    error = assert_raise Mix.Error, fn -> Mix.Tasks.Ehls.Verilog.run(["--instance", "vbuf", "--module", "a-b" | files]) end
    assert Exception.message(error) =~ "a Verilog module name"

    System.put_env("EHLS_SOC", "none")
    error = assert_raise Mix.Error, fn -> Mix.Tasks.Ehls.Verilog.run(["--instance", "vbuf" | files]) end
    assert Exception.message(error) =~ "the SoC backend is LiteX, not EHLS_SOC=none"
  end
end
