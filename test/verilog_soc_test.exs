defmodule EHLS.VerilogSoCTest do
  # mix ehls.verilog --soc: the whole design as a SoC without a CPU, its bus brought out as wb_*, csr.vh with the
  # CSRs' and the windows' addresses, the packages' pins as top ports (their connectors made from the names)
  use ExUnit.Case

  @moduletag timeout: 600_000

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_verilog_soc_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    previous = System.get_env("EHLS_SOC")

    on_exit(fn ->
      if previous, do: System.put_env("EHLS_SOC", previous), else: System.delete_env("EHLS_SOC")
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  # a package with registers (go, done) and memories (tx, rx at 0x40); its circuit, on a clock from a pin (its reset
  # one with a pull, a pad constraint the simulation leaves out), copies
  # each byte of tx plus 1 into rx while go is 1, then says done
  defp files(dir) do
    n = System.unique_integer([:positive])
    pkg = "VerilogSoC#{n}"

    File.write!(Path.join(dir, "pkg.ex"), """
    defmodule #{pkg} do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "vsoc#{n}"
      def blocks, do: %{}
      def peripherals, do: []
      def circuits, do: [#{pkg}.Circuits]
      def endpoints(_options),
        do: %{tx: {:memory, :w, :u8, 16}, rx: {:memory, :r, :u16, 16, at: 0x40}, go: {:register, :w, 1},
              done: {:register, :r, 1}}
    end
    """)

    File.write!(Path.join(dir, "circuits.ex"), """
    defmodule #{pkg}.Circuits do
      use EHLS, blocks: [#{pkg}, {EHLS.GPIO, in: [clk: "j5:0", rst: {"j5:3", pull: :up}]}]

      @spec count(u1, u5) :: {[{u4, u1, u1}], u5}
      def count(go, n) do
        if go == 1, do: {[{n &&& 15, n < 16, n == 16}], if(n == 16, do: n, else: n + 1)}, else: {[{0, 0, 0}], 0}
      end

      @spec at({u4, u1, u1}) :: u4
      def at({i, _, _}), do: i
      @spec run({u4, u1, u1}) :: u1
      def run({_, r, _}), do: r
      @spec done({u4, u1, u1}) :: u1
      def done({_, _, d}), do: d
      @spec next(u8) :: u16
      def next(w), do: w + 1

      definstance copy, on: :fpga do
        clock_domain(:aux, clock: :clk, reset: :rst)
        c = input(:go) |> cdc(:aux, mode: :bit) |> transform(0, &count/2)
        write(:rx, c |> at() |> reg(:aux), read(:tx, c |> at()) |> next(), when: c |> run() |> reg(:aux))
        c |> done() |> reg(:aux) |> cdc(:sys, mode: :bit) |> output(:done)
      end
    end
    """)

    {"vsoc#{n}", [Path.join(dir, "pkg.ex"), Path.join(dir, "circuits.ex")]}
  end

  defp tb(gw) do
    up = String.upcase(gw)

    """
    `timescale 1ns / 1ps
    `include "csr.vh"
    module tb;
      reg sys_clk = 0, sys_rst = 1, clk = 0, rst = 1;
      always #5 sys_clk = ~sys_clk;
      always #7 clk = ~clk;
      reg [29:0] wb_adr = 0;
      reg [31:0] wb_dat_w = 0;
      wire [31:0] wb_dat_r;
      reg [3:0] wb_sel = 0;
      reg wb_cyc = 0, wb_stb = 0, wb_we = 0;
      wire wb_ack;
      top dut (.sys_clk(sys_clk), .sys_rst(sys_rst), .ehls_gpio_clk(clk), .ehls_gpio_rst(rst),
               .wb_adr(wb_adr), .wb_dat_w(wb_dat_w), .wb_dat_r(wb_dat_r), .wb_sel(wb_sel), .wb_cyc(wb_cyc),
               .wb_stb(wb_stb), .wb_ack(wb_ack), .wb_we(wb_we));

      task wb_write(input [31:0] a, input [31:0] d);
        begin
          @(posedge sys_clk);
          wb_adr <= a[31:2]; wb_dat_w <= d; wb_sel <= 4'hf; wb_we <= 1'b1; wb_cyc <= 1'b1; wb_stb <= 1'b1;
          @(posedge sys_clk);
          while (!wb_ack) @(posedge sys_clk);
          wb_cyc <= 1'b0; wb_stb <= 1'b0; wb_we <= 1'b0;
        end
      endtask

      task wb_read(input [31:0] a, output [31:0] d);
        begin
          @(posedge sys_clk);
          wb_adr <= a[31:2]; wb_sel <= 4'hf; wb_we <= 1'b0; wb_cyc <= 1'b1; wb_stb <= 1'b1;
          @(posedge sys_clk);
          while (!wb_ack) @(posedge sys_clk);
          d = wb_dat_r;
          wb_cyc <= 1'b0; wb_stb <= 1'b0;
        end
      endtask

      function [7:0] byte_of(input integer i);
        byte_of = 3 * i + 5;
      endfunction

      integer i, t, errors = 0;
      reg [31:0] v;
      initial begin
        repeat (8) @(posedge sys_clk);
        sys_rst = 0;
        repeat (8) @(posedge clk);
        rst = 0;
        // (the first access at address 0, the window's: the bus's decoder must have run from the start)
        for (i = 0; i < 4; i = i + 1)
          wb_write(`MEM_#{up}_MEM + 4 * i, {byte_of(4 * i + 3), byte_of(4 * i + 2), byte_of(4 * i + 1), byte_of(4 * i)});
        wb_write(`CSR_#{up}_GO, 1);
        v = 0;
        for (t = 0; t < 1000 && !v[0]; t = t + 1) wb_read(`CSR_#{up}_DONE, v);
        if (!v[0]) begin errors = errors + 1; $display("done never came"); end
        for (i = 0; i < 8; i = i + 1) begin
          wb_read(`MEM_#{up}_MEM + 32'h40 + 4 * i, v);
          if (v !== {8'd0, byte_of(2 * i + 1) + 8'd1, 8'd0, byte_of(2 * i) + 8'd1}) begin
            errors = errors + 1; $display("rx word %0d %h", i, v);
          end
        end
        // (no access waited for the bus's timeout)
        if ($time > 1000000) begin errors = errors + 1; $display("slow: %0t", $time); end
        if (errors == 0) $display("PASS"); else $display("FAIL %0d", errors);
        $finish;
      end
    endmodule
    """
  end

  @tag :circt
  test "the SoC without a CPU: a testbench writes and reads the registers and memories at csr.vh's addresses",
       %{dir: dir} do
    {gw, files} = files(dir)
    out = Path.join(dir, "build")
    Mix.Tasks.Ehls.Verilog.run(["--soc", "--sys-clk-hz", "1000000", "--out", out | files])
    v = Path.join(out, "verilog")

    csr = File.read!(Path.join(v, "csr.vh"))
    up = String.upcase(gw)
    for name <- ["CSR_#{up}_GO", "CSR_#{up}_DONE", "MEM_#{up}_MEM", "CSR_BASE"], do: assert(csr =~ "`define #{name} 32'h")

    sources = v |> Path.join("sources.txt") |> File.read!() |> String.split("\n", trim: true)
    assert Enum.all?(sources, &(Path.type(&1) == :absolute and File.exists?(&1)))

    File.write!(Path.join(dir, "tb.v"), tb(gw))
    vvp = Path.join(dir, "tb.vvp")
    {log, status} = System.cmd("iverilog", ["-g2012", "-I", v, "-o", vvp, Path.join(dir, "tb.v"), Path.join(v, "top.v") | sources],
                               stderr_to_stdout: true)
    assert status == 0, log
    # (from another directory: the memories' contents by absolute path)
    {log, status} = System.cmd("vvp", ["-n", vvp], cd: dir, stderr_to_stdout: true)
    assert status == 0, log
    assert log =~ "PASS", log
  end

  @tag :circt
  test "a pipeline with CPU ends (DMA from the CPU's memory) stops it: a SoC without a CPU has no memory", %{dir: dir} do
    n = System.unique_integer([:positive])

    File.write!(Path.join(dir, "cut.ex"), """
    defmodule VerilogSoCCut#{n} do
      use EHLS

      @spec inc(u32) :: u32
      def inc(x) do
        x + 1 &&& 0xFFFF_FFFF
      end

      @spec big(u32) :: u32
      def big(x) do
        x * 3 &&& 0xFFFF_FFFF
      end

      @spec cut(stream(u32)) :: stream(u32)
      definstance cut(words) do
        words |> map(&inc/1) |> map(&big/1, on: :cpu) |> map(&inc/1)
      end
    end
    """)

    out = Path.join(dir, "build")
    error = assert_raise Mix.Error, fn -> Mix.Tasks.Ehls.Verilog.run(["--soc", "--out", out, Path.join(dir, "cut.ex")]) end
    assert Exception.message(error) =~ ~r/pipelines with CPU ends \(.*cut.*\): they take and give data in the CPU's memory by DMA/
  end

  @tag :circt
  test "events (a broadcast) without CPU ends: their CSRs as on a board, a testbench polls them", %{dir: dir} do
    n = System.unique_integer([:positive])

    File.write!(Path.join(dir, "presses.ex"), """
    defmodule VerilogSoCPresses#{n} do
      use EHLS

      @spec count(u32, u16) :: {[u16], u16}
      def count(_t, n) do
        {[n + 1], n + 1}
      end

      definstance presses do
        ticks(10) |> transform(0, &count/2) |> EHLS.PubSub.broadcast(:presses)
      end
    end
    """)

    out = Path.join(dir, "build")
    Mix.Tasks.Ehls.Verilog.run(["--soc", "--out", out, Path.join(dir, "presses.ex")])
    v = Path.join(out, "verilog")
    assert File.read!(Path.join(v, "csr.vh")) =~ "`define CSR_HWSTREAM_EV_PENDING 32'h"
    sources = v |> Path.join("sources.txt") |> File.read!() |> String.split("\n", trim: true)
    {log, status} = System.cmd("iverilog", ["-g2012", "-o", Path.join(dir, "presses.vvp"), Path.join(v, "top.v") | sources],
                               stderr_to_stdout: true)
    assert status == 0, log
  end

  test "--soc writes the whole design: with --instance or --module it stops", %{dir: dir} do
    {_, files} = files(dir)

    for flag <- [["--instance", "copy"], ["--module", "m"]] do
      error = assert_raise Mix.Error, fn -> Mix.Tasks.Ehls.Verilog.run(["--soc" | flag ++ files]) end
      assert Exception.message(error) =~ "--soc writes the whole design: no --instance, --module"
    end

    error = assert_raise Mix.Error, fn -> Mix.Tasks.Ehls.Verilog.run(files) end
    assert Exception.message(error) =~ "usage: mix ehls.verilog --instance NAME"
  end
end
