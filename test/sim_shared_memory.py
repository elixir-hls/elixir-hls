#!/usr/bin/env python3
"""Memories a package's circuits share with the CPU (EHLS.Blocks endpoints/1 {:memory, ...}), joined by
ehls_package.py and hls_wiring.py from what mix ehls.compile wrote (test/shared_memory_test.exs): the CPU writes
tx over Wishbone (sys), the step on another clock (aux) copies it, plus 1, into rx, and the CPU reads rx back,
handed over by registers (go, done) as a driver does; a reset of aux in a transfer, the CPU's write to rx ignored,
a read between the memories 0. In Icarus, the two clocks unrelated.
Arguments: the hw directory, the package's gateware name[, one_word: tx and rx of one word each; cold_start: the
step's go a pin of its domain, 1 when its clock starts, after the CPU wrote tx]."""
import json
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))

from migen import ClockDomain, Signal
from migen.fhdl import verilog
from litex.gen import LiteXModule

import ehls_package
from hls_wiring import LevelWiring

hw, gw = Path(sys.argv[1]), sys.argv[2]
one_word = sys.argv[3:] == ["one_word"]
cold_start = sys.argv[3:] == ["cold_start"]
# words of tx (u8 at word 0) and of rx (u16 at word 16)
txw, rxw = (1, 1) if one_word else (4, 8)
packages = [p for p in json.load(open(hw / "packages.json")) if p["gateware"] == gw]
wirings = json.load(open(hw / "wirings.json"))
assert len(packages) == 1 and len(wirings) == 1, (packages, wirings)


class SoC(LiteXModule):
    def __init__(self):
        self.sys_clk_freq = 50e6
        self.platform = SimpleNamespace(add_source=lambda path: None)
        self.cd_sys = ClockDomain("sys")
        self.pins = {"clk": Signal(name="clk"), "rst": Signal(name="rst"), "gopin": Signal(name="gopin")}
        gpio = SimpleNamespace(level_input=lambda soc, name: self.pins[name])
        package = ehls_package.Package(packages[0])
        package.add_to_soc(self)
        self.wiring = LevelWiring(self, wirings[0], {gw: package, "ehls_gpio": gpio}, hw)
        self.window = getattr(self, f"{gw}_mem")
        registers = getattr(self, gw)
        self.go = registers.csrs["go"].storage
        self.done = registers.csrs["done"].status


soc = SoC()
bus = soc.window.bus
assert soc.window.size == 128, soc.window.size
ios = {soc.cd_sys.clk, soc.cd_sys.rst, *soc.pins.values(), soc.go, soc.done,
       bus.adr, bus.dat_w, bus.dat_r, bus.sel, bus.cyc, bus.stb, bus.we, bus.ack}
names = {bus.adr: "adr", bus.dat_w: "dat_w", bus.dat_r: "dat_r", bus.sel: "sel", bus.cyc: "cyc", bus.stb: "stb",
         bus.we: "we", bus.ack: "ack", soc.go: "go", soc.done: "done"}
for signal, name in names.items():
    signal.name_override = name
converted = verilog.convert(soc, ios, name="top")
work = hw / "sim_shared_memory"
work.mkdir(exist_ok=True)
(work / "top.v").write_text(converted.main_source)
for name, content in converted.data_files.items():
    (work / name).write_text(content)

aw = len(bus.adr)
(work / "bench.v").write_text(f"""
`timescale 1ns/1ps
module bench;
    reg sys_clk = 0, sys_rst = 1, clk = 0, rst = {0 if cold_start else 1}, go = 0, gopin = 0, clk_on = {0 if cold_start else 1};
    reg [{aw - 1}:0] adr = 0;
    reg [31:0] dat_w = 0;
    reg [3:0] sel = 0;
    reg cyc = 0, stb = 0, we = 0;
    wire [31:0] dat_r;
    wire ack, done;
    reg [31:0] word;
    integer i, k, t;

    always #5 sys_clk = ~sys_clk;
    always #7.3 if (clk_on) clk = ~clk;
    top dut(.sys_clk(sys_clk), .sys_rst(sys_rst), .clk(clk), .rst(rst), .go(go), .gopin(gopin), .done(done),
            .adr(adr), .dat_w(dat_w), .dat_r(dat_r), .sel(sel), .cyc(cyc), .stb(stb), .we(we), .ack(ack));

    // one Wishbone access: asked for after a falling edge, done with its ack
    task access(input w, input [{aw - 1}:0] a, input [31:0] d, input [3:0] s);
        begin
            @(negedge sys_clk);
            adr = a; dat_w = d; sel = s; we = w; cyc = 1; stb = 1;
            @(posedge sys_clk); #1;
            while (!ack) begin @(posedge sys_clk); #1; end
            word = dat_r;
            @(negedge sys_clk);
            cyc = 0; stb = 0; we = 0;
            @(posedge sys_clk); #1;
            if (ack) $fatal(1, "ack held");
        end
    endtask

    task expect_word(input [{aw - 1}:0] a, input [31:0] e);
        begin
            access(0, a, 0, 4'hf);
            if (word !== e) $fatal(1, "word %0d: %h, expected %h", a, word, e);
        end
    endtask

    task wait_done(input v);
        begin
            t = 0;
            while (done !== v) begin
                @(posedge sys_clk);
                t = t + 1;
                if (t > 2000) $fatal(1, "done never %0d", v);
            end
        end
    endtask

    // tx (u8 x 16 at word 0) from bytes base + i; rx (u16 x 16 at word 16) checked to be tx + 1
    task round(input [7:0] base, input reset_in_transfer);
        begin
            go = 0;
            wait_done(0);
            for (k = 0; k < {txw}; k = k + 1)
                access(1, k, {{base + 8'(4 * k + 3), base + 8'(4 * k + 2), base + 8'(4 * k + 1), base + 8'(4 * k)}},
                       k == 1 ? 4'b0001 : 4'hf);
            for (k = 0; k < {txw}; k = k + 1)
                expect_word(k, {{base + 8'(4 * k + 3), base + 8'(4 * k + 2), base + 8'(4 * k + 1), base + 8'(4 * k)}});
            go = 1;
            if (reset_in_transfer) begin
                repeat (9) @(posedge clk);
                rst = 1;
                repeat (3) @(posedge clk);
                rst = 0;
            end
            wait_done(1);
            for (k = 0; k < {rxw}; k = k + 1)
                expect_word(16 + k, {{16'(base + 8'(2 * k + 1)) + 16'd1, 16'(base + 8'(2 * k)) + 16'd1}});
        end
    endtask

    initial begin
        repeat (3) @(posedge sys_clk);
        sys_rst = 0;
        if ({1 if cold_start else 0}) begin
            // tx written while the step's clock is stopped, its go already 1 at the clock's first edge
            for (k = 0; k < 4; k = k + 1)
                access(1, k, {{8'(4 * k + 13), 8'(4 * k + 12), 8'(4 * k + 11), 8'(4 * k + 10)}}, 4'hf);
            gopin = 1;
            #3 clk_on = 1;
            wait_done(1);
            for (k = 0; k < 8; k = k + 1)
                expect_word(16 + k, {{16'(8'(2 * k + 11)) + 16'd1, 16'(8'(2 * k + 10)) + 16'd1}});
            $display("sim_shared_memory: passed");
            $finish;
        end
        repeat (2) @(posedge clk);
        rst = 0;
        // zeros at power-on; nothing between the memories
        expect_word(16, 0);
        expect_word(5, 0);
        round(8'd10, 0);
        round(8'd240, 1);
        // the CPU does not write rx; a write between the memories is nothing
        access(1, 16, 32'hdeadbeef, 4'hf);
        expect_word(16, {{16'd242, 16'd241}});
        access(1, 5, 32'hdeadbeef, 4'hf);
        expect_word(5, 0);
        round(8'd77, 0);
        $display("sim_shared_memory: passed");
        $finish;
    end
endmodule
""")
rtl = sorted(str(p) for p in hw.glob("*.comb.sv"))
subprocess.run(["iverilog", "-g2012", "-s", "bench", "-o", "sim", "top.v", "bench.v", *rtl], cwd=work, check=True)
subprocess.run(["vvp", "sim"], cwd=work, check=True)
