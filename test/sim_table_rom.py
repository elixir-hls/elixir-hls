#!/usr/bin/env python3
"""A table read in logic against the same table in block RAM (transform(..., rom: [:t])).

usage: sim_table_rom.py DIR LOGIC.wiring RAM.wiring CYCLES

Both wirings come from EHLS.WiringTest, their steps' circuits compiled next to them (<module>.comb.sv).
They take the same input, a u1 pin `a`, and drive an 8-bit output; Icarus runs them side by side with a
random input and a reset now and then, and every output is compared on every clock. The memory's
init file and its port are LiteX's own (LevelWiring), not a model of them.

Each runs twice: as built, its input synchronized (sync, not available in a reset), and with the input
taken as already synchronous (always available), where the memory's address must follow the state's
reset on its own."""
import copy
import json
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))

from migen import ClockDomain, Module, Signal
from migen.fhdl import verilog

from hls_wiring import LevelWiring

work = Path(sys.argv[1])
soc = SimpleNamespace(platform=SimpleNamespace(add_source=lambda path: None), sys_clk_freq=50e6)
cycles = int(sys.argv[4])
top = Module()
top.clock_domains.cd_sys = ClockDomain("sys")
a = Signal(name="a")
outs = {}
built = [(tag, json.loads(Path(path).read_text())) for tag, path in (("logic", sys.argv[2]), ("ram", sys.argv[3]))]
for tag, description in list(built):
    direct = copy.deepcopy(description)
    direct["name"] += ".direct"
    for node in direct["nodes"]:
        if node["op"] == "sync":
            node["op"] = "to_clocked"
    built.append((tag + "_direct", direct))
for tag, description in built:
    out = Signal(8, name=f"{tag}_out")
    outs[tag] = out
    pins = {"a": a, **{f"p{i}": out[i] for i in range(8)}}
    provider = SimpleNamespace(level_input=lambda soc, name, pins=pins: pins[name],
                               level_output=lambda soc, name, pins=pins: pins[name])
    setattr(top.submodules, tag, LevelWiring(soc, description, {"ehls_gpio": provider}, work))
    for node in description["nodes"]:
        if node["op"] == "clocked_transform":
            assert ("roms" in node) == tag.startswith("ram"), node

converted = verilog.convert(top, {a, *outs.values(), top.cd_sys.clk, top.cd_sys.rst}, name="top")
(work / "top.v").write_text(converted.main_source)
for name, content in converted.data_files.items():
    (work / name).write_text(content)
assert len(converted.data_files) == 2, converted.data_files.keys()

(work / "bench.v").write_text(f"""
module bench;
    reg sys_clk = 0, sys_rst = 1, a = 0;
    wire [7:0] logic_out, ram_out, logic_direct_out, ram_direct_out;
    integer i, changes = 0;
    reg [7:0] last = 0;
    top dut(.sys_clk(sys_clk), .sys_rst(sys_rst), .a(a), .logic_out(logic_out), .ram_out(ram_out),
            .logic_direct_out(logic_direct_out), .ram_direct_out(ram_direct_out));
    initial begin
        for (i = 0; i < {cycles}; i = i + 1) begin
            a = $random;
            // no reset at the start (the registers from their initial values), then now and then
            sys_rst = (i % 997 == 500) || (i % 1999 == 1500) || (i % 1999 == 1501);
            #1 sys_clk = 1;
            #1 sys_clk = 0;
            if (logic_out !== ram_out)
                $fatal(1, "cycle %0d: logic %h, block RAM %h", i, logic_out, ram_out);
            if (logic_direct_out !== ram_direct_out)
                $fatal(1, "cycle %0d, input synchronous: logic %h, block RAM %h", i, logic_direct_out, ram_direct_out);
            if (ram_out !== last) changes = changes + 1;
            last = ram_out;
        end
        if (changes < {cycles} / 4) $fatal(1, "the output changed only %0d times", changes);
        $display("sim_table_rom: %0d cycles equal, %0d changes", {cycles}, changes);
        $finish;
    end
endmodule
""")
rtl = sorted(str(p) for p in work.glob("*.comb.sv"))
subprocess.run(["iverilog", "-g2012", "-s", "bench", "-o", "sim", "top.v", "bench.v", *rtl], cwd=work, check=True)
subprocess.run(["vvp", "sim"], cwd=work, check=True)
