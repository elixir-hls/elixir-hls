#!/usr/bin/env python3
"""Shared registers in LiteX value wiring: which bits become one flip-flop, and that the circuit with
shared registers runs as the one without, clock for clock, through resets (Icarus Verilog)."""
import json
import random
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))

from migen import ClockDomain, Module, Signal
from migen.fhdl import verilog
from migen.fhdl.tools import list_targets

from hls_wiring import LevelWiring

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv"))
from comb_drivers import drivers  # noqa: E402

# a wire read back into itself is a value of its own, not a loop of the analysis
LOOP = """hw.module @m(in %arg0 : i64, out value0 : i64, out value1 : i64) {
    %w = sv.wire : !hw.inout<i2>
    %r = sv.read_inout %w : !hw.inout<i2>
    sv.assign %w, %r : i2
    %c0_i62 = hw.constant 0 : i62
    %x = comb.concat %c0_i62, %r : i62, i2
    %lo = comb.extract %arg0 from 1 : (i64) -> i1
    %y = comb.replicate %lo : (i1) -> i64
    hw.output %x, %y : i64, i64
  }
"""
loop = drivers(LOOP)
assert loop[0][:3] == [["v", "%r", 0], ["v", "%r", 1], [0]], loop[0][:3]
assert loop[1] == [["in", 0, 1]] * 64

STEP = """
module step(input [63:0] arg0, arg1, output [63:0] value0, value1);
    wire [7:0] n = arg1[7:0] + {7'd0, arg0[0]};
    assign value0 = {60'd0, n[3:0]};
    assign value1 = {56'd0, n};
endmodule
"""
# what comb_drivers.py writes for STEP: n is a value of the module's own
N = [["v", "%n", b] for b in range(8)]
DRIVERS = {"outputs": [N[:4] + [[0]] * 60, N + [[0]] * 56]}


def port(name):
    return {"provider": "test", "name": name}


def stage(source, initial):
    return {"op": "clocked_transform", "source": source, "width": 4, "module": "step",
            "initial": initial, "state_width": 8, "state_initial": 5,
            "output_fields": [4], "state_fields": [8], "input_fields": [1]}


NODES = [
    {"op": "input", "ports": [port("a")], "width": 1},                       # 0
    {"op": "sync", "source": 0, "width": 1},                                 # 1
    {"op": "to_clocked", "source": 1, "width": 1, "clock": "sys"},           # 2
    stage(2, 5),        # 3: the output's initial value is the state's: the output is the state's low bits
    stage(2, 4),        # 4: bit 0 starts apart: it keeps its own flip-flop, bits 1-3 are the state's
    {"op": "reg", "source": 0, "width": 1, "initial": 0},                    # 5
    {"op": "reg", "source": 0, "width": 1, "initial": 0},                    # 6: another node, as 5
    {"op": "reg", "source": 0, "width": 1, "initial": 1},                    # 7: another reset value
    {"op": "reg", "source": 2, "width": 1, "initial": 0, "clock": "sys"},    # 8: updated as the input settles
    {"op": "to_value", "source": 2, "width": 1},                             # 9
    {"op": "reg", "source": 9, "width": 1, "initial": 0},                    # 10: same D as 8, every clock
]
OUTPUTS = {"x": (3, 4), "y": (4, 4), "r5": (5, 1), "r6": (6, 1), "r7": (7, 1), "r8": (8, 1), "r10": (10, 1)}


def build(merge, root, name, recorded=None):
    top = Module()
    top.clock_domains.cd_sys = ClockDomain("sys")
    a = Signal(name="a")
    outs = {k: Signal(w, name=k) for k, (_, w) in OUTPUTS.items()}
    provider = SimpleNamespace(level_input=lambda soc, n: a, level_output=lambda soc, n: outs[n])
    soc = SimpleNamespace(sys_clk_freq=8, platform=SimpleNamespace(add_source=lambda path: None))
    description = {"name": name, "nodes": NODES, **({} if recorded is None else {"merge_registers": recorded}),
                   "outputs": [{"ports": [port(k)], "source": i} for k, (i, _) in OUTPUTS.items()]}
    top.submodules.wiring = LevelWiring(soc, description, {"test": provider}, root, merge_registers=merge)
    flops = sum(len(t) for t in list_targets(top.wiring._fragment.sync["sys"]))
    rtl = str(verilog.convert(top, {a, *outs.values(), top.cd_sys.clk, top.cd_sys.rst}, name=name))
    return flops, rtl


with TemporaryDirectory() as work:
    root = Path(work)
    (root / "step.comb.drivers.json").write_text(json.dumps(DRIVERS))
    apart, apart_rtl = build(False, root, "apart")
    shared, shared_rtl = build(True, root, "shared")
    # 4 output bits of stage 3, 3 of stage 4, the update flags of stage 4 and reg 8 (stage 3's), reg 6
    # (reg 5's); reg 7 starts at 1, reg 10 is updated at every clock, not only as the input settles
    assert apart - shared == 10, (apart, shared)
    # without an argument, as the .wiring says (EHLS.merge_registers?/0), shared when it does not say
    assert build(None, root, "off", recorded=False)[0] == apart
    assert build(None, root, "on", recorded=True)[0] == build(None, root, "default")[0] == shared
    # a table that does not fit the instance's lanes (left from other RTL) is refused, not trusted
    (root / "step.comb.drivers.json").write_text(json.dumps({"outputs": [N[:4], N]}))
    try:
        build(True, root, "stale")
    except ValueError as error:
        assert "does not fit step's output lanes" in str(error)
    else:
        raise AssertionError("a drivers table of other lanes was used")
    assert build(False, root, "off_stale")[0] == apart, "with sharing off the table is not read"
    (root / "step.comb.sv").write_text(STEP)
    (root / "step.comb.drivers.json").write_text(json.dumps({**DRIVERS, "rtl_sha256": "0" * 64}))
    try:
        build(True, root, "other_rtl")
    except ValueError as error:
        assert "made for other RTL than step.comb.sv" in str(error)
    else:
        raise AssertionError("a drivers table of other RTL was used")
    (root / "step.comb.sv").unlink()
    (root / "step.comb.drivers.json").unlink()
    without, _ = build(True, root, "without")
    assert apart - without == 3, "without a drivers table only reg 6 and the update flags are shared"

    random.seed(144)
    stimulus = "\n".join(
        f"        a = {random.getrandbits(1)}; rst = {int(i in (0, 1, 2, 70, 71) or random.random() < 0.02)}; tick;"
        for i in range(400))
    ports = ", ".join(f".{k}({k}_%s)" for k in OUTPUTS)
    wires = "\n".join(f"    wire [{w - 1}:0] {k}_a, {k}_s;" for k, (_, w) in OUTPUTS.items())
    same = " && ".join(f"{k}_a === {k}_s" for k in OUTPUTS)
    (root / "apart.v").write_text(apart_rtl)
    (root / "shared.v").write_text(shared_rtl)
    (root / "bench.v").write_text(STEP + f"""
module bench;
    reg clk = 0, rst = 1, a = 0;
{wires}
    apart  a_(.sys_clk(clk), .sys_rst(rst), .a(a), {ports % tuple("a" * len(OUTPUTS))});
    shared s_(.sys_clk(clk), .sys_rst(rst), .a(a), {ports % tuple("s" * len(OUTPUTS))});
    integer cycle = 0;

    task tick;
        begin
            #5; clk = 1; #1;
            if (!({same})) $fatal(1, "shared registers differ at clock %0d", cycle);
            #4; clk = 0; cycle = cycle + 1;
        end
    endtask

    initial begin
{stimulus}
        $display("shared registers run as separate ones for %0d clocks", cycle);
        $finish;
    end
endmodule
""")
    subprocess.run(["iverilog", "-g2012", "-s", "bench", "-o", "sim", "apart.v", "shared.v", "bench.v"],
                   cwd=root, check=True)
    subprocess.run(["vvp", "-n", "sim"], cwd=root, check=True)
    print(f"sim_register_merge: {apart} flip-flops apart, {shared} shared, {without} without drivers")
