#!/usr/bin/env python3
"""An instance of levels on a pipelined kernel (hls_litex.LevelInstance), in Icarus: stopped and started at every clock of
a computation, it computes what is asked next; the result of before the stop is not taken for it. The instance is
PipelineCases.curve_level (test/cases/pipeline_cases.ex). Argument: the hw directory of mix ehls.compile."""
import json
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))

from migen import ClockDomain, Signal
from migen.fhdl import verilog
from litex.gen import LiteXModule

import hls_litex

hw = Path(sys.argv[1])
p = next(p for p in json.load(open(hw / "pipelines.json")) if p["name"] == "curve_level")
k = next(k for k in json.load(open(hw / "kernels.json")) if k["kernel"] == p["stages"][0]["kernel"])
assert k["schedule"] == "pipelined", k["schedule"]
sources = []


class Top(LiteXModule):
    def __init__(self):
        self.cd_sys = ClockDomain("sys")
        self.enable, self.wr, self.index, self.data, self.start = Signal(), Signal(), Signal(8), Signal(32), Signal()
        platform = SimpleNamespace(add_source=lambda path: sources.append(path))
        self.level = hls_litex.LevelInstance(platform, p, k, self.enable, self.wr, self.index, self.data, self.start)


top = Top()
names = {top.enable: "enable", top.wr: "wr", top.index: "index", top.data: "data", top.start: "start",
         top.level.issued: "issued", top.level.done: "done", top.level.result: "result"}
for signal, name in names.items():
    signal.name_override = name
work = hw / "sim_pipelined_level"
work.mkdir(exist_ok=True)
(work / "top.v").write_text(verilog.convert(top, {top.cd_sys.clk, top.cd_sys.rst, *names}, name="top").main_source)
(work / "bench.v").write_text("""
`timescale 1ns/1ps
module bench;
  reg clk = 0, rst = 1, enable = 1, wr = 0, start = 0; reg [7:0] index = 0; reg [31:0] data = 0;
  wire [31:0] issued, done, result;
  integer stop, len, t, x, checks = 0;
  always #5 clk = ~clk;
  top dut(.sys_clk(clk), .sys_rst(rst), .enable(enable), .wr(wr), .index(index), .data(data), .start(start),
          .issued(issued), .done(done), .result(result));
  function signed [31:0] want(input integer x, input integer g); want = ((x * 7919) % 65536) * g; endfunction
  task ask(input integer x, input integer g); begin
    @(negedge clk) wr = 1; index = 0; data = x; @(negedge clk) index = 1; data = g;
    @(negedge clk) wr = 0; start = 1; @(negedge clk) start = 0;
  end endtask
  task answer(input integer x, input integer g); begin
    t = 0; while (done !== issued) begin @(negedge clk); t = t + 1; if (t > 100) $fatal(1, "stop %0d for %0d: no answer", stop, len); end
    if (result !== want(x, g)) $fatal(1, "stop %0d for %0d: %0d, expected %0d", stop, len, $signed(result), want(x, g));
    checks = checks + 1;
  end endtask
  initial begin
    repeat (3) @(negedge clk); rst = 0;
    ask(3, -7); answer(3, -7);
    for (stop = 0; stop < 12; stop = stop + 1) for (len = 1; len < 8; len = len + 1) begin
      x = 10 * stop + len;
      ask(x, 1000); repeat (stop) @(negedge clk);
      enable = 0; repeat (len) @(negedge clk); enable = 1;
      ask(x + 1, -5); answer(x + 1, -5);
    end
    $display("PASS checks=%0d", checks); $finish;
  end
endmodule
""")
files = [str(work / "bench.v"), str(work / "top.v"), *dict.fromkeys(sources), str(Path(hls_litex.VERILOG_DIR) / "hls_level_adapter.v")]
subprocess.run(["iverilog", "-g2012", "-o", str(work / "sim"), *files], check=True)
sys.exit(subprocess.run(["vvp", "-n", str(work / "sim")]).returncode)
