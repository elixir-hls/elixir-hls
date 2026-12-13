#!/usr/bin/env python3
"""A package's pads (EHLS.Blocks endpoints/1: pins, a bus, a clock pin), joined by ehls_package.py from what mix
ehls.compile wrote (test/pads_test.exs): a device on a clock pin that takes a byte from the bus while dir is 1 and
drives it back plus one while dir is 0, with stp, as a ULPI link turns its bus around. Checked:
  * the pads requested with their pins and I/O standards, the bus an inout of the top module;
  * the clock pin's period, asynchronous to the other clocks; the inputs' arrival windows and the outputs' setup and
    hold against it, and their paths in the timing report (platform.extra_sdc);
  * in Icarus, on every falling edge of the clock over many turnarounds: while the other side drives the bus, the
    circuits do not (no X), and stp is 0; in the turnaround cycle after dir rises nobody drives it (Z); once dir is 0, the circuits drive
    the byte they took plus one, with stp 1; led, driven by no circuit, is 0.
Arguments: the hw directory, the package's gateware name."""
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))

from migen import ClockDomain, Signal
from migen.fhdl import verilog
from litex.build.generic_platform import GenericPlatform, Pins, Subsignal
from litex.gen import LiteXModule

import ehls_package
from hls_wiring import LevelWiring

hw, gw = Path(sys.argv[1]), sys.argv[2]
[entry] = [p for p in json.load(open(hw / "packages.json")) if p["gateware"] == gw]
wirings = [w for w in json.load(open(hw / "wirings.json"))
           if any(p["provider"] == gw for o in w["outputs"] for p in o["ports"])]
assert len(wirings) == 1, [w["name"] for w in wirings]
assert sorted(entry["level_outputs"]) == ["data", "data_oe", "stp"], entry["level_outputs"]

# (a resource of the same name already on the platform: refused, not taken in its place)
clash = GenericPlatform("sim", [(f"{gw}_dir", 0, Pins("X1"))])
try:
    ehls_package.Package(entry).add_to_soc(SimpleNamespace(platform=clash, ehls_pin_pull=lambda pull: []))
    sys.exit("sim_pads: a resource of the same name was taken")
except SystemExit as e:
    assert f"the pins dir are the platform's resource {gw}_dir" in str(e), e
# (a board resource whose subsignal is named as the package's pin in the Verilog: the SDC names the package's port
# as the namespace renamed it)
board = GenericPlatform("sim", [(gw, 0, Subsignal("dir", Pins("X1")), Subsignal("dclk", Pins("X2")))])
board_clocks = {}
board.toolchain = SimpleNamespace(
    clocks=board_clocks,
    add_period_constraint=lambda platform, clk, period, keep=True, name=None: board_clocks.__setitem__(clk, [period, name]))
soc = SimpleNamespace(platform=board, ehls_pin_pull=lambda pull: [])
resource = board.request(gw)
theirs, their_clock = resource.dir, resource.dclk
ehls_package.Package(entry).add_to_soc(soc, level_outputs=entry["level_outputs"])
ns = verilog.convert(getattr(soc, gw), ios={theirs, their_clock, *board.constraint_manager.get_io_signals()}).ns
ours = [line for e in board.extra_sdc if callable(e) for line in e(ns) if "set_input_delay" in line and "_data" not in line]
# (the board's, made first, is {gw}_dir, the package's {gw}_dir_1: the package's lines name its own)
assert ns.get_name(theirs) == f"{gw}_dir" and len(ours) == 2 and all(f"{{{ns.get_name(theirs)}}}" not in line for line in ours), (ns.get_name(theirs), ours)
# (the clock too: the board's {gw}_dclk, the package's {gw}_dclk_1, its delays and group against its own)
assert ns.get_name(their_clock) == f"{gw}_dclk" and all(f"-clock {gw}_dclk_1 " in line for line in ours), ours
groups = [line for e in board.extra_sdc if callable(e) for line in e(ns) if "set_clock_groups" in line]
assert f"set_clock_groups -asynchronous -group [get_clocks {{{gw}_dclk_1}}]" in groups, groups

# (the Gowin backend writes them into the build's SDC, after LiteX's own lines)
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/gowin"))
import gowin_litex
from litex.build.gowin.common import gowin_special_overrides
with TemporaryDirectory() as work:
    toolchain = SimpleNamespace(platform=board, clocks=board_clocks, generated_clocks=[], false_paths=[],
                                named_sc=board.resolve_signals(ns)[0], _build_name="top")
    here = os.getcwd()
    os.chdir(work)
    try:
        name, kind = gowin_litex._build_timing_constraints(toolchain, ns)
    finally:
        os.chdir(here)
    written = (Path(work) / name).read_text().splitlines()
    every = [line for e in board.extra_sdc if callable(e) for line in e(ns)]
    # (LiteX's clock lines, the package's clock by its port's name, then the package's lines)
    clocks = [f"create_clock -name {gw}_dclk_1 -period 16.667 [get_ports {{{gw}_dclk_1}}]",
              f"create_clock -name {gw}_oclk -period 10 [get_ports {{{gw}_oclk}}]"]
    assert kind == "SDC" and sorted(written[:2]) == sorted(clocks) and written[2:] == every, written
    assert set(ours + groups) <= set(every), every
# (a pin asked for before add_to_soc made them: refused)
try:
    ehls_package.Package(entry).level_input(SimpleNamespace(), "dir")
    sys.exit("sim_pads: a pin made before add_to_soc")
except SystemExit as e:
    assert "its pins are made by add_to_soc" in str(e), e


# (at the build, every request made: a ball another port has, a clock name another clock has, refused)
def build(resources, clocks=None, before=lambda platform: [], generated=(), description=entry):
    platform = GenericPlatform("sim", resources)
    clocks = clocks if clocks is not None else {}
    platform.toolchain = SimpleNamespace(
        clocks=clocks, generated_clocks=generated,
        add_period_constraint=lambda platform, clk, period, keep=True, name=None: clocks.__setitem__(clk, [period, name]))
    soc = SimpleNamespace(platform=platform, ehls_pin_pull=lambda pull: [])
    others = before(platform)
    ehls_package.Package(description).add_to_soc(soc, level_outputs=entry["level_outputs"])
    ns = verilog.convert(getattr(soc, gw), ios={*others, *platform.constraint_manager.get_io_signals()}).ns
    try:
        for e in platform.extra_sdc:
            if callable(e):
                e(ns)
    except SystemExit as error:
        return str(error)


assert build([("other", 0, Pins("X1"))], before=lambda p: [p.request("other")]) is None
message = build([("other", 0, Pins("A2"))], before=lambda p: [p.request("other")])
assert message in (f"{gw}: the pin A2 of dir is on more than one port bit: other, {gw}_dir",
                   f"{gw}: the pin A2 of dir is on more than one port bit: {gw}_dir, other"), message
# (unplaced pins, X: on no ball)
unplaced = json.loads(json.dumps(entry))
[data] = [e for e in unplaced["endpoints"] if e["name"] == "data"]
data["pins"] = ["X"] * len(data["pins"])
assert build([("other", 0, Pins("X"))], before=lambda p: [p.request("other")], description=unplaced) is None
# (two bits of the bus on one ball)
twice = json.loads(json.dumps(entry))
[data] = [e for e in twice["endpoints"] if e["name"] == "data"]
data["pins"] = ["B1", "B1"] + data["pins"][2:]
message = build([], description=twice)
assert message == f"{gw}: the pin B1 of data is on more than one port bit: {gw}_data[0], {gw}_data[1]", message
clocks = {}


def board_clock(platform):
    clk = platform.request("board_clk")
    clocks[clk] = [20, f"{gw}_dclk"]
    return [clk]


message = build([("board_clk", 0, Pins("Z1"))], clocks, board_clock)
assert message == f"{gw}: the clock dclk would be named {gw}_dclk in the SDC, another clock's name", message
# (the package's clock named by the board, later: its lines by that name)
renamed = GenericPlatform("sim", [])
renamed_clocks = {}
renamed.toolchain = SimpleNamespace(
    clocks=renamed_clocks, generated_clocks=[],
    add_period_constraint=lambda platform, clk, period, keep=True, name=None: renamed_clocks.__setitem__(clk, [period, name]))
renamed_soc = SimpleNamespace(platform=renamed, ehls_pin_pull=lambda pull: [])
ehls_package.Package(entry).add_to_soc(renamed_soc, level_outputs=entry["level_outputs"])
renamed_clocks[renamed.lookup_request(f"{gw}_dclk")][1] = "external"
renamed_ns = verilog.convert(getattr(renamed_soc, gw), ios=set(renamed.constraint_manager.get_io_signals())).ns
renamed_lines = [line for e in renamed.extra_sdc if callable(e) for line in e(renamed_ns)]
assert "set_clock_groups -asynchronous -group [get_clocks {external}]" in renamed_lines and     all("-clock external " in line for line in renamed_lines if "_delay" in line), renamed_lines
# (a generated clock on the package's clock, unnamed: the same name)
again_clock = GenericPlatform("sim", [])
again_clocks = {}
again_generated = []
again_clock.toolchain = SimpleNamespace(
    clocks=again_clocks, generated_clocks=again_generated,
    add_period_constraint=lambda platform, clk, period, keep=True, name=None: again_clocks.__setitem__(clk, [period, name]))
again_clock_soc = SimpleNamespace(platform=again_clock, ehls_pin_pull=lambda pull: [])
ehls_package.Package(entry).add_to_soc(again_clock_soc, level_outputs=entry["level_outputs"])
dclk = again_clock.lookup_request(f"{gw}_dclk")
again_generated.append((dclk, dclk, 2, 1, None))
again_clock_ns = verilog.convert(getattr(again_clock_soc, gw), ios=set(again_clock.constraint_manager.get_io_signals())).ns
try:
    [e(again_clock_ns) for e in again_clock.extra_sdc if callable(e)]
    sys.exit("sim_pads: a clock declared twice under one name")
except SystemExit as error:
    assert str(error) == f"{gw}: the clock dclk would be named {gw}_dclk in the SDC, another clock's name", error
# (two clocks of the package given one name by the board)
both = GenericPlatform("sim", [])
both_clocks = {}
both.toolchain = SimpleNamespace(
    clocks=both_clocks, generated_clocks=[],
    add_period_constraint=lambda platform, clk, period, keep=True, name=None: both_clocks.__setitem__(clk, [period, name]))
both_soc = SimpleNamespace(platform=both, ehls_pin_pull=lambda pull: [])
ehls_package.Package(entry).add_to_soc(both_soc, level_outputs=entry["level_outputs"])
for clk in both_clocks:
    both_clocks[clk][1] = "external"
both_ns = verilog.convert(getattr(both_soc, gw), ios=set(both.constraint_manager.get_io_signals())).ns
try:
    [e(both_ns) for e in both.extra_sdc if callable(e)]
    sys.exit("sim_pads: two clocks of one name")
except SystemExit as error:
    assert " would be named external in the SDC, another clock's name" in str(error), error
# (the resource of a pin requested again by the board)
again = GenericPlatform("sim", [])
again.toolchain = SimpleNamespace(clocks={}, generated_clocks=[], add_period_constraint=lambda *args, **kwargs: None)
again_soc = SimpleNamespace(platform=again, ehls_pin_pull=lambda pull: [])
ehls_package.Package(entry).add_to_soc(again_soc, level_outputs=entry["level_outputs"])
again.add_extension([(f"{gw}_led", 0, Pins("Q9"))])
second = again.request(f"{gw}_led")
again_ns = verilog.convert(getattr(again_soc, gw), ios={second, *again.constraint_manager.get_io_signals()}).ns
try:
    [e(again_ns) for e in again.extra_sdc if callable(e)]
    sys.exit("sim_pads: a resource requested again")
except SystemExit as error:
    assert str(error) == f"{gw}: the resource {gw}_led of its pins led is requested again", error
# (a generated clock of that name)
made = []
message = build([("board_clk", 0, Pins("Z1"))], None, lambda p: made.append(p.request("board_clk")) or made,
                generated=[(Signal(name="pll_out"), None, 1, 1, f"{gw}_dclk")])
assert message == f"{gw}: the clock dclk would be named {gw}_dclk in the SDC, another clock's name", message

periods = []


class Top(LiteXModule):
    def __init__(self, record=True):
        self.cd_sys = ClockDomain("sys")
        self.sys_clk_freq = 100
        self.platform = platform = GenericPlatform("sim", [])
        platform.toolchain = SimpleNamespace(
            add_period_constraint=lambda platform, clk, period, keep=True, name=None:
                record and periods.append((clk, period, name)))
        self.sources = []
        platform.add_source = lambda path, *args, **kwargs: self.sources.append(str(path))
        # (the device backend's pin_pull: the pulls asked for)
        self.pulls = []
        self.ehls_pin_pull = lambda pull: self.pulls.append(pull) or []
        package = ehls_package.Package(entry)
        package.add_to_soc(self, level_outputs=entry["level_outputs"])
        self.wiring = LevelWiring(self, wirings[0], {gw: package}, str(hw))


top = Top()
platform = top.platform
assert sorted(top.pulls) == ["down", "none", "none"], top.pulls
assert sorted(p[1:] for p in periods) == [(10, None), (16.667, None)], periods
# (each pad: its pins, its I/O standard)
pads = {key[0]: (pins, [o.name for o in others if type(o).__name__ == "IOStandard"])
        for _, pins, others, key in platform.constraint_manager.get_sig_constraints()}
assert pads == {f"{gw}_dclk": (["A1"], ["LVCMOS33"]), f"{gw}_dir": (["A2"], ["LVCMOS33"]),
                f"{gw}_data": ([f"B{i}" for i in range(1, 9)], ["LVCMOS33"]), f"{gw}_stp": (["A3"], ["LVCMOS33"]),
                f"{gw}_led": (["A4"], ["LVCMOS18"]), f"{gw}_oclk": (["A5"], ["LVCMOS33"]), f"{gw}_gp": (["C1"], ["LVCMOS33"])}, pads
# (the SDC as the Gowin backend writes it: functions of the namespace for the ports' final names)
converted = verilog.convert(top, ios={top.cd_sys.clk, top.cd_sys.rst, *platform.constraint_manager.get_io_signals()},
                            name="top")
namespace = converted.ns
sdc = [line for entry in platform.extra_sdc for line in (entry(namespace) if callable(entry) else [entry])]
# (every line, exactly: the clock pins asynchronous, the inputs' arrival windows, the outputs' setup and hold, their
# paths in the report)
def inputs(port, low, high):
    return [f"set_input_delay -clock {gw}_dclk -max {high:.3f} [get_ports {{{port}}}]",
            f"set_input_delay -clock {gw}_dclk -min {low:.3f} [get_ports {{{port}}}]",
            f"report_timing -setup -max_paths 40 -from [get_ports {{{port}}}]",
            f"report_timing -hold -max_paths 40 -from [get_ports {{{port}}}]"]


def outputs(port, setup, hold):
    return [f"set_output_delay -clock {gw}_dclk -max {setup:.3f} [get_ports {{{port}}}]",
            f"set_output_delay -clock {gw}_dclk -min {-hold:.3f} [get_ports {{{port}}}]",
            f"report_timing -setup -max_paths 40 -to [get_ports {{{port}}}]",
            f"report_timing -hold -max_paths 40 -to [get_ports {{{port}}}]"]


expected = [f"set_clock_groups -asynchronous -group [get_clocks {{{gw}_{c}}}]" for c in ("dclk", "oclk")] + \
    inputs(f"{gw}_dir", 1.5, 5.5) + inputs(f"{gw}_data[*]", 1.5, 5.5) + outputs(f"{gw}_data[*]", 5.5, 0.5) + \
    outputs(f"{gw}_stp", 5.5, 0.5)
assert sorted(sdc) == sorted(expected), (sorted(set(sdc) ^ set(expected)))
assert not any(f"{gw}_led" in line for line in sdc), sdc
print("sim_pads: constraints", len(sdc), "lines")

BENCH = """`timescale 1ns/1ps
module bench;
    reg dclk = 0, sys_clk = 0, sys_rst = 0, dir = 1;
    reg [7:0] drive = 0;
    reg driving = 0;
    wire [7:0] data;
    wire stp, led, gp;
    assign data = driving ? drive : 8'bz;
    always #8.333 dclk = ~dclk;
    always #5 sys_clk = ~sys_clk;
    top dut(.sys_clk(sys_clk), .sys_rst(sys_rst), .{gw}_dclk(dclk), .{gw}_dir(dir), .{gw}_data(data),
            .{gw}_stp(stp), .{gw}_led(led), .{gw}_oclk(1'b0), .{gw}_gp(gp));
    // the levels of a phase are set on the falling edge before it, taken on the rising edge it starts with; the
    // circuits' outputs follow that edge (registered). Phase 0: dir 1, the turnaround (the circuits have let go of
    // the bus, the other side drives it from the next phase on); 1, 2: the other side drives v (taken); 3 .. 6: dir
    // 0, the circuits drive v + 1 at once
    integer phase = 0, turns = 0, seed = 3;
    reg [7:0] v = 0, taken = 0;
    always @(posedge dclk) begin
        phase <= (phase + 1) % 7;
    end
    always @(negedge dclk) begin
        if (turns > 1) begin
            if (led !== 0) $fatal(1, "led %b", led);
            // (a bus no circuit drives: let go)
            if (gp !== 1'bz) $fatal(1, "gp %b", gp);
            if ((phase == 1 || phase == 2) && (data !== v || stp !== 0))
                $fatal(1, "phase %0d: data %h stp %b, the other side drives %h", phase, data, stp, v);
            if (phase == 0 && (data !== 8'bz || stp !== 0)) $fatal(1, "turnaround: data %h stp %b", data, stp);
            if (phase >= 3 && (data !== taken + 8'd1 || stp !== 1))
                $fatal(1, "phase %0d: data %h stp %b, expected %h", phase, data, stp, taken + 8'd1);
        end
        // (the next phase's levels, set away from the rising edge; dir rising: the bus let go before that edge)
        case ((phase + 1) % 7)
            0: begin
                dir = 1; driving = 0;
                #2 if (turns > 1 && data !== 8'bz) $fatal(1, "dir rose: the bus not let go in that cycle, data %h", data);
            end
            1: begin v = $random(seed); drive = v; driving = 1; end
            3: begin dir = 0; driving = 0; taken = v; turns = turns + 1; end
            default: ;
        endcase
    end
    initial begin
        wait (turns == 300);
        $display("%0d turnarounds checked", turns);
        $finish;
    end
endmodule
"""

# (Gowin's lowering of the bus: an IOBUF per bit, its OEN low to drive)
IOBUF = """
module IOBUF(inout IO, output O, input I, input OEN);
    assign IO = OEN ? 1'bz : I;
    assign O = IO;
endmodule
"""
gowin = Top(record=False)
gowin_text = str(verilog.convert(gowin, ios={gowin.cd_sys.clk, gowin.cd_sys.rst,
                                              *gowin.platform.constraint_manager.get_io_signals()},
                                 name="top", special_overrides=gowin_special_overrides))
assert gowin_text.count("IOBUF") >= 9, "the Gowin lowering: no IOBUF per bit"

for lowering, text, sources, extra in [("generic", str(converted), top.sources, ""), ("gowin", gowin_text, gowin.sources, IOBUF)]:
    with TemporaryDirectory() as work:
        root = Path(work)
        assert re.search(rf"inout\s+(wire\s+)?\[7:0\]\s+{gw}_data", text), "the bus is no inout of the top"
        (root / "top.v").write_text(text + extra)
        (root / "bench.v").write_text(BENCH.replace("{gw}", gw))
        sv = [s for s in sources if s.endswith(".sv")]
        compiled = subprocess.run(["iverilog", "-g2012", "-s", "bench", "-o", "sim", "top.v", "bench.v", *sv], cwd=root,
                                  capture_output=True, text=True)
        if compiled.returncode != 0:
            sys.exit(f"sim_pads ({lowering}): iverilog: {compiled.stdout}{compiled.stderr}")
        out = subprocess.run(["vvp", "-n", "sim"], cwd=root, capture_output=True, text=True)
        print(lowering, out.stdout.strip())
        if out.returncode != 0 or "fatal" in out.stdout.lower():
            sys.exit(f"sim_pads ({lowering}): failed")
print("sim_pads: passed")
