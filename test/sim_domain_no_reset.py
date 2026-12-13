#!/usr/bin/env python3
"""A clock domain without a reset (clock_domain(:aux, clock: :clk)), from test/wiring_test.exs: a step on aux
flips its state when `a` is 1 and gives it on to `z` through cdc(:sys, mode: :bit); `b`'s changes cross through a
FIFO (cdc mode: :fifo) to another domain without a reset (`other`, clocked by the pin `reset`), on `w` / `q`.
The state starts at its initial value (1) without any reset, a reset of sys leaves it as it is, and the FIFO
passes events. In Icarus, the three clocks unrelated.
Argument: the wiring's directory (its *.wiring, its *.comb.sv)."""
import json
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))

from migen import ClockDomain, Module, Signal
from migen.fhdl import verilog

from hls_wiring import LevelWiring

hw = Path(sys.argv[1])
[wiring] = hw.glob("*.wiring")
description = json.loads(wiring.read_text())
assert all(set(d) == {"clock"} for d in description["domains"].values()), description["domains"]

pins = {name: Signal(name=name) for name in ("clk", "reset", "a", "b", "z", "w", "q")}
gpio = SimpleNamespace(level_input=lambda soc, name: pins[name], level_output=lambda soc, name: pins[name])
soc = SimpleNamespace(sys_clk_freq=50e6, platform=SimpleNamespace(add_source=lambda path: None))

top = Module()
top.clock_domains.cd_sys = cd_sys = ClockDomain("sys")
top.submodules.wiring = LevelWiring(soc, description, {"ehls_gpio": gpio}, hw)
converted = verilog.convert(top, {cd_sys.clk, cd_sys.rst, *pins.values()}, name="top")
rtl = converted.main_source
# the two domains have no reset signal at all
assert "aux_rst" not in rtl and "other_rst" not in rtl, "a reset in a reset-less domain"

work = hw / "sim_domain_no_reset"
work.mkdir(exist_ok=True)
(work / "top.v").write_text(rtl)
(work / "bench.v").write_text("""
`timescale 1ns/1ps
module bench;
    reg sys_clk = 0, sys_rst = 1, clk = 0, other = 0, a = 0, b = 0;
    wire z, w, q;
    always #5 sys_clk = ~sys_clk;
    always #8.3 clk = ~clk;
    always #6.1 other = ~other;
    top dut(.sys_clk(sys_clk), .sys_rst(sys_rst), .clk(clk), .reset(other), .a(a), .b(b), .z(z), .w(w), .q(q));
    initial begin
        #100 sys_rst = 0;
        #400;
        if (z !== 1) begin $display("FAIL: z = %b, the initial 1 expected", z); $finish; end
        // a for one aux clock: the state flips
        @(negedge clk) a = 1; @(negedge clk) a = 0;
        #300;
        if (z !== 0) begin $display("FAIL: z = %b after one flip", z); $finish; end
        // a reset of sys: the aux state is not reset (still 0, not its initial 1)
        sys_rst = 1; #100 sys_rst = 0; #300;
        if (z !== 0) begin $display("FAIL: z = %b after a sys reset", z); $finish; end
        // b's changes cross through the FIFO between the two domains without a reset
        if (q !== 0) begin $display("FAIL: q = %b before any change", q); $finish; end
        @(negedge clk) b = 1;
        #300;
        if (q !== 1) begin $display("FAIL: q = %b after b rose", q); $finish; end
        @(negedge clk) b = 0;
        #300;
        if (q !== 0) begin $display("FAIL: q = %b after b fell", q); $finish; end
        $display("sim_domain_no_reset: passed");
        $finish;
    end
endmodule
""")
combs = sorted(str(p) for p in hw.glob("*.comb.sv"))
subprocess.run(["iverilog", "-g2012", "-s", "bench", "-o", "sim", "top.v", "bench.v", *combs], cwd=work, check=True)
subprocess.run(["vvp", "sim"], cwd=work, check=True)
