#!/usr/bin/env python3
"""Check LiteX clocked wiring startup and system reset with Icarus Verilog."""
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


def stage(source, initial):
    return {"op": "clocked_transform", "source": source, "width": 1,
            "module": "step", "initial": initial, "state_width": 1,
            "state_initial": 0}


top = Module()
top.clock_domains.cd_sys = ClockDomain("sys")
src, sampled, legacy, converted, registered, result, direct = [
    Signal(name=name) for name in ("src", "sampled", "legacy", "converted", "registered", "result", "direct")
]
outputs = dict(sampled=sampled, legacy=legacy, converted=converted,
               registered=registered, result=result, direct=direct, round_trip=Signal(name="round_trip"))
provider = SimpleNamespace(level_input=lambda soc, name: src,
                           level_output=lambda soc, name: outputs[name])
soc = SimpleNamespace(sys_clk_freq=8, platform=SimpleNamespace(add_source=lambda path: None))
nodes = [
    {"op": "input", "ports": [port("src")], "width": 1},
    {"op": "sync", "source": 0, "width": 1},
    {"op": "sample", "source": 1, "width": 1, "initial": 0, "rate": 2},
    {"op": "to_clocked", "source": 2, "width": 1, "clock": "sys"},
    {"op": "to_value", "source": 3, "width": 1},
    {"op": "reg", "source": 4, "width": 1, "initial": 1},
    {"op": "reg", "source": 3, "width": 1, "initial": 1, "clock": "sys"},
    stage(6, 1),
    stage(1, 1),
    {"op": "reg", "source": 2, "width": 1, "initial": 1},
    {"op": "to_value", "source": 1, "width": 1},
    {"op": "to_clocked", "source": 10, "width": 1, "clock": "sys"},
    stage(11, 1),
]
description = {"name": "startup", "nodes": nodes, "outputs": [
    {"ports": [port(name)], "source": index}
    for name, index in zip(outputs, (2, 9, 5, 6, 7, 8, 12))
]}

with TemporaryDirectory() as work:
    root = Path(work)
    top.submodules.wiring = LevelWiring(soc, description, {"test": provider}, root)
    ios = {src, *outputs.values(), top.cd_sys.clk, top.cd_sys.rst}
    (root / "top.v").write_text(str(verilog.convert(top, ios, name="top")))
    (root / "bench.v").write_text("""
module step(input [63:0] arg0, arg1, output [63:0] value0, value1);
    assign value0 = arg1;
    assign value1 = arg0;
endmodule

module bench;
    reg clk = 0, rst = 1, src = 0;
    wire sampled, legacy, converted, registered, result, direct, round_trip;
    top dut(.sys_clk(clk), .sys_rst(rst), .src(src), .sampled(sampled),
            .legacy(legacy), .converted(converted), .registered(registered), .result(result),
            .direct(direct), .round_trip(round_trip));

    task tick;
        #5; clk = 1;
        #1;
        if (round_trip !== direct)
            $fatal(1, "clocked-value round trip differs from direct sync at %0t", $time);
        #4; clk = 0;
    endtask

    task check(input [5:0] expected);
        tick;
        if ({sampled, legacy, converted, registered, result, direct} !== expected)
            $fatal(1, "got %b, expected %b at %0t",
                   {sampled, legacy, converted, registered, result, direct}, expected, $time);
    endtask

    task start;
        rst = 0;
        check(6'b000111);
        check(6'b000111);
        repeat (4) check(6'b000110);
        check(6'b000010);
        check(6'b000000);
    endtask

    initial begin
        check(6'b011111);
        start;
        src = 1;
        repeat (6) tick;
        if (direct !== 1) $fatal(1, "expected the rising input to reach both paths");
        src = 0;
        repeat (6) tick;
        if (direct !== 0) $fatal(1, "expected the falling input to reach both paths");
        rst = 1;
        check(6'b011111);
        start;
        $display("Clocked startup, system reset, and clocked-value round trip passed");
        $finish;
    end
endmodule
""")
    subprocess.run(["iverilog", "-g2012", "-s", "bench", "-o", "sim", "top.v", "bench.v"],
                   cwd=root, check=True)
    subprocess.run(["vvp", "sim"], cwd=root, check=True)
