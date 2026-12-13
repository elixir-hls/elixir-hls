#!/usr/bin/env python3
"""Check a tuple of values, a transform with output: :comb, a register outside reset (reg ...,
reset: false) and transforms outside reset (transform ..., reset: false) in LiteX wiring with Icarus Verilog."""
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))

from migen import ClockDomain, Module, Signal
from migen.fhdl import verilog

from hls_wiring import LevelWiring


def port(name):
    return {"provider": "test", "name": name}


def stage(output, reset=True, source=4):
    node = {"op": "clocked_transform", "source": source, "width": 2, "module": "step",
            "initial": 2, "state_width": 1, "state_initial": 0,
            "input_fields": [1, 1], "state_fields": [1], "output_fields": [2]}
    if output:
        node["output"] = output
    if not reset:
        node["reset"] = False
    return node


top = Module()
top.clock_domains.cd_sys = ClockDomain("sys")
inputs = {"a": Signal(name="a"), "b": Signal(name="b")}
outputs = {"comb": Signal(2, name="comb"), "registered": Signal(2, name="registered"),
           "kept": Signal(name="kept"), "cleared": Signal(name="cleared"),
           "comb_kept": Signal(2, name="comb_kept"), "registered_kept": Signal(2, name="registered_kept"),
           "synced_kept": Signal(2, name="synced_kept")}
provider = SimpleNamespace(level_input=lambda soc, name: inputs[name],
                           level_output=lambda soc, name: outputs[name])
soc = SimpleNamespace(sys_clk_freq=8, platform=SimpleNamespace(add_source=lambda path: None))
nodes = [
    {"op": "input", "ports": [port("a")], "width": 1},
    {"op": "input", "ports": [port("b")], "width": 1},
    {"op": "to_clocked", "source": 0, "width": 1, "clock": "sys"},
    {"op": "to_clocked", "source": 1, "width": 1, "clock": "sys"},
    {"op": "tuple", "sources": [2, 3], "fields": [1, 1], "width": 2, "clock": "sys"},
    stage("comb"),
    stage(None),
    {"op": "reg", "source": 0, "width": 1, "initial": 1, "reset": False},
    {"op": "reg", "source": 0, "width": 1, "initial": 1},
    stage("comb", reset=False),
    stage(None, reset=False),
    {"op": "sync", "source": 0, "width": 1},                                          # 11
    {"op": "sync", "source": 1, "width": 1},                                          # 12
    {"op": "tuple", "sources": [11, 12], "fields": [1, 1], "width": 2, "clock": "sys"},
    stage("comb", reset=False, source=13),                                            # 14
]
description = {"name": "comb_transform", "nodes": nodes, "outputs": [
    {"ports": [port("comb")], "source": 5},
    {"ports": [port("registered")], "source": 6},
    {"ports": [port("kept")], "source": 7},
    {"ports": [port("cleared")], "source": 8},
    {"ports": [port("comb_kept")], "source": 9},
    {"ports": [port("registered_kept")], "source": 10},
    {"ports": [port("synced_kept")], "source": 14},
]}

with TemporaryDirectory() as work:
    root = Path(work)
    top.submodules.wiring = LevelWiring(soc, description, {"test": provider}, root)
    ios = {*inputs.values(), *outputs.values(), top.cd_sys.clk, top.cd_sys.rst}
    (root / "top.v").write_text(str(verilog.convert(top, ios, name="top")))
    # step({a, b}, s) = {{b, a ^ s}, a}: arg0 = a, arg1 = b (the tuple's fields in order), arg2 = the state
    (root / "bench.v").write_text("""
module step(input [63:0] arg0, arg1, arg2, output [63:0] value0, value1);
    assign value0 = {62'd0, arg1[0], arg0[0] ^ arg2[0]};
    assign value1 = {63'd0, arg0[0]};
endmodule

module bench;
    reg clk = 0, rst = 1, a = 0, b = 0;
    integer i;
    wire [1:0] comb, registered, comb_kept, registered_kept, synced_kept;
    wire kept, cleared;
    top dut(.sys_clk(clk), .sys_rst(rst), .a(a), .b(b), .comb(comb), .registered(registered),
            .kept(kept), .cleared(cleared), .comb_kept(comb_kept), .registered_kept(registered_kept),
            .synced_kept(synced_kept));

    task check_kept(input [1:0] c, input [1:0] r);
        begin
            #1;
            if (comb_kept !== c || registered_kept !== r)
                $fatal(1, "reset: false comb %b registered %b, expected %b %b at %0t",
                       comb_kept, registered_kept, c, r, $time);
        end
    endtask

    task check(input [1:0] c, input [1:0] r);
        begin
            #1;
            if (comb !== c || registered !== r)
                $fatal(1, "comb %b registered %b, expected %b %b at %0t", comb, registered, c, r, $time);
        end
    endtask

    task tick;
        begin #4; clk = 1; #5; clk = 0; end
    endtask

    initial begin
        a = 1; b = 1;
        check(2'b11, 2'b10);      // power-on: the comb output from the initial state and the input
        tick;                     // in reset: the state stays initial, the registered output takes its initial value
        check(2'b11, 2'b10);
        rst = 0;
        b = 0;
        check(2'b01, 2'b10);      // the comb output follows the input in the same cycle
        tick;                     // the state takes a = 1; the registered output the comb one before the edge
        check(2'b00, 2'b01);
        a = 0;
        check(2'b01, 2'b01);
        tick;
        check(2'b00, 2'b01);
        rst = 1;
        check(2'b00, 2'b01);      // reset takes effect at the edge, for the state as for the registered output
        tick;
        check(2'b00, 2'b10);
        a = 1; b = 1;
        check(2'b11, 2'b10);      // the state stays initial in reset
        tick;
        check(2'b11, 2'b10);
        // a register outside reset keeps capturing; one inside it holds its initial value
        a = 0;
        tick;
        #1;
        if (kept !== 0 || cleared !== 1) $fatal(1, "reset: false kept %b cleared %b in reset", kept, cleared);
        a = 1;
        tick;
        #1;
        if (kept !== 1 || cleared !== 1) $fatal(1, "reset: false kept %b cleared %b in reset", kept, cleared);
        rst = 0;
        a = 0;
        tick;
        #1;
        if (kept !== 0 || cleared !== 0) $fatal(1, "out of reset kept %b cleared %b", kept, cleared);
        // transforms outside reset: the state and the registered output go on stepping in reset
        a = 1; b = 1;
        tick;                     // state <- 1; registered <- {1, 1 ^ 0}
        check_kept(2'b10, 2'b11);
        rst = 1;
        a = 0; b = 0;
        check_kept(2'b01, 2'b11); // in reset: the comb output from the kept state, not the initial one
        tick;                     // in reset the state takes a = 0 and the registered output {0, 0 ^ 1}
        check_kept(2'b00, 2'b01);
        check(2'b00, 2'b10);      // the transforms inside reset meanwhile hold their initial values
        a = 1;
        tick;                     // state <- 1; registered <- {0, 1 ^ 0}
        check_kept(2'b00, 2'b01);
        rst = 0;
        tick;                     // out of reset as before: state <- 1; registered <- {0, 1 ^ 1}
        check_kept(2'b00, 2'b00);
        // outside reset behind sync: in reset the input is not available, so the state holds from the first edge
        // in reset on and the comb output is initial (10) as soon as reset is asserted
        a = 1; b = 0;
        tick; tick; tick; tick;   // settled: state 1, output {0, 1 ^ 1}
        #1;
        if (synced_kept !== 2'b00) $fatal(1, "synced reset: false %b, expected 00", synced_kept);
        a = 0;
        tick; tick;               // the synchronised a turns 0 after this edge; the state still 1
        #1;
        if (synced_kept !== 2'b01) $fatal(1, "synced reset: false %b, expected 01", synced_kept);
        rst = 1;
        #1;
        if (synced_kept !== 2'b10) $fatal(1, "synced reset: false %b once reset is asserted, expected initial 10",
                                          synced_kept);
        tick;                     // the first edge in reset: no step, the state stays 1 (not a = 0)
        tick;
        rst = 0;
        // after reset, the first output from the step shows the kept state: {0, 0 ^ 1}
        i = 0;
        #1;
        while (synced_kept === 2'b10 && i < 8) begin tick; #1; i = i + 1; end
        if (synced_kept !== 2'b01) $fatal(1, "synced reset: false %b after reset, expected 01 (state kept)",
                                          synced_kept);
        $display("Tuple of values, combinational transform output and transforms outside reset passed");
        $finish;
    end
endmodule
""")
    subprocess.run(["iverilog", "-g2012", "-s", "bench", "-o", "sim", "top.v", "bench.v"],
                   cwd=root, check=True)
    subprocess.run(["vvp", "sim"], cwd=root, check=True)
