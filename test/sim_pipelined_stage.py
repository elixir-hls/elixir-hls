#!/usr/bin/env python3
"""A pipelined kernel (priv/pipeline_hw.py) as a stage of an instance (hls_litex.KernelStage), in Icarus: the CPU's hold,
which lets the elements in it out before the state and the memory's words are read; a word read while it runs; a stop
with elements in it, and the start after it from the initial state. The kernel is PipelineCases.comb
(test/cases/pipeline_cases.ex), its model here in Verilog. Argument: the hw directory of mix ehls.compile."""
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
k = next(k for k in json.load(open(hw / "kernels.json")) if k["kernel"] == "pipeline_cases_comb__m_line")
assert k["schedule"] == "pipelined", k["schedule"]
sources = []


class Top(LiteXModule):
    def __init__(self):
        self.cd_sys = ClockDomain("sys")
        self.enable = Signal()
        platform = SimpleNamespace(add_source=lambda path: sources.append(path))
        self.stage = hls_litex.KernelStage(platform, k, self.enable)


top = Top()
st, kn = top.stage, top.stage.kernel
names = {top.enable: "enable", st.hold: "hold", st.busy: "busy", st.state: "state", st.sink.valid: "s_valid", st.sink.ready: "s_ready",
         st.sink.data: "s_data", st.source.valid: "m_valid", st.source.ready: "m_ready", st.source.data: "m_data",
         kn.mem_addr: "mem_addr", kn.mem_req: "mem_req", kn.mem_q: "mem_q", kn.mem_done: "mem_done"}
for signal, name in names.items():
    signal.name_override = name
work = hw / "sim_pipelined_stage"
work.mkdir(exist_ok=True)
(work / "top.v").write_text(verilog.convert(top, {top.cd_sys.clk, top.cd_sys.rst, *names}, name="top").main_source)
aw = len(kn.mem_addr)
(work / "bench.v").write_text(f"""
`timescale 1ns/1ps
module bench;
  reg clk = 0, rst = 1, enable = 0, hold = 0, m_ready = 0, s_valid = 0, mem_req = 0;
  reg [31:0] s_data = 0; reg [{aw - 1}:0] mem_addr = 0;
  wire s_ready, m_valid, busy, mem_done; wire [31:0] m_data, state, mem_q;
  always #5 clk = ~clk;
  top dut(.sys_clk(clk), .sys_rst(rst), .enable(enable), .hold(hold), .busy(busy), .state(state), .s_valid(s_valid), .s_ready(s_ready),
          .s_data(s_data), .m_valid(m_valid), .m_ready(m_ready), .m_data(m_data), .mem_addr(mem_addr), .mem_req(mem_req),
          .mem_q(mem_q), .mem_done(mem_done));
  // the model: comb/2, an element at a time
  reg signed [15:0] line [0:63]; integer pos = 0, taken = 0, given = 0, runs = 0, holds = 0, words = 0, i, r;
  reg signed [31:0] want [0:65535]; reg signed [15:0] x;
  task zero; begin pos = 0; taken = 0; given = 0; for (i = 0; i < 64; i = i + 1) line[i] = 0; end endtask
  // (sampled before the clock edge: what moves in it)
  reg was = 0;
  always @(posedge clk) begin
    was <= enable;
    if (enable && !was) zero;
    if (enable && s_valid && s_ready) begin
      x = s_data[15:0];
      want[taken] = x * 5 - line[(pos - 7) & 63] * 3 + line[pos] * 11;
      line[pos] = x; pos = (pos + 1) & 63; taken = taken + 1;
    end
    if (enable && m_valid && m_ready) begin
      if (given >= taken || m_data !== want[given]) $fatal(1, "run %0d output %0d: %h, expected %h (taken %0d)", runs, given, m_data, want[given], taken);
      given = given + 1;
    end
  end
  always @(negedge clk) begin
    m_ready <= ($random % 3) != 0;
    if (!s_valid || s_was) begin s_valid <= ($random % 5) != 0; s_data <= $random; end
  end
  reg s_was = 0; always @(posedge clk) s_was <= s_valid && s_ready;
  task word(input integer a, output [31:0] q); begin
    @(negedge clk) mem_addr = a; mem_req = 1; @(negedge clk) mem_req = 0;
    i = 0; while (!mem_done) begin @(negedge clk); i = i + 1; if (i > 500) $fatal(1, "a word is never read"); end
    q = mem_q;
  end endtask
  reg [31:0] q; integer n, a;
  initial begin
    repeat (4) @(negedge clk); rst = 0;
    for (runs = 0; runs < 12; runs = runs + 1) begin
      @(negedge clk) enable = 1;
      for (n = 0; n < 6; n = n + 1) begin
        repeat (80 + ($random & 63)) @(negedge clk);
        // while it runs: the word of some step, and the elements go on
        word($random & 63, q);
        hold = 1; @(negedge clk);
        r = 0; while (busy) begin @(negedge clk); r = r + 1; if (r > 500) $fatal(1, "held, and never done"); end
        if (given != taken) $fatal(1, "held with %0d of %0d out", given, taken);
        if (state !== pos) $fatal(1, "the state held: %0d, expected %0d", state, pos);
        for (a = 0; a < 64; a = a + 5) begin
          word(a, q);
          if (q[15:0] !== line[a]) $fatal(1, "word %0d: %h, expected %h", a, q[15:0], line[a]);
          words = words + 1;
        end
        if (given != taken || state !== pos) $fatal(1, "an element went in while held");
        holds = holds + 1; hold = 0;
      end
      // a stop with elements in it, for one clock and for more
      repeat ($random & 31) @(negedge clk);
      enable = 0; repeat (1 + ($random & 7)) @(negedge clk);
    end
    if (holds != 72 || words != 72 * 13) $fatal(1, "holds %0d words %0d", holds, words);
    $display("PASS holds=%0d words=%0d", holds, words); $finish;
  end
  initial begin #20000000 $fatal(1, "timeout"); end
endmodule
""")
adapters = Path(hls_litex.VERILOG_DIR)
subprocess.run(["iverilog", "-g2012", "-o", str(work / "sim"), str(work / "bench.v"), str(work / "top.v"), *dict.fromkeys(sources),
                str(adapters / "hls_state_adapter.v")], check=True)
sys.exit(subprocess.run(["vvp", "-n", str(work / "sim")]).returncode)
