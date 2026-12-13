#!/usr/bin/env python3
"""A package's Verilog module (EHLS.Blocks verilog/1) joined by ehls_package.py from what mix ehls.compile wrote
(test/verilog_module_test.exs): tdiv halves the board's clock into bclk, a clock of the package; on bclk it counts
(the wire count), the circuits give back count + 1 registered (the wire level), whose bit 0 tdiv drives on a
differential pair; a comparator's pin comes back through tdiv (seen) to a pin of the circuits (led). Checked:
  * the pads requested as the pins are: the pair as two subsignals of one resource, the I/O standards, and from the
    Gowin device backend DRIVE, BANK_VCCIO and DIFF_RESISTOR=OFF (only on balls of banks with the termination); no
    device backend, or a device without a bank table: refused;
  * the module's SDC with {instance} its instance's name, its sources added;
  * the board's clock: the platform's default clock, its frequency checked; a platform without one: a pin board_clk;
  * in Icarus, from the board's clock alone: the pair's two lines always complementary, the level toggling every bclk
    (every second board clock) once running, led following the comparator's pin.
Arguments: the hw directory, the package's gateware name."""
import json
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/gowin"))

from migen import ClockDomain
from migen.fhdl import verilog
from litex.build.generic_platform import GenericPlatform, Pins
from litex.gen import LiteXModule

import ehls_package
import gowin_litex
from hls_wiring import LevelWiring

hw, gw = Path(sys.argv[1]), sys.argv[2]
[entry] = [p for p in json.load(open(hw / "packages.json")) if p["gateware"] == gw]
wirings = [w for w in json.load(open(hw / "wirings.json"))
           if any(p["provider"] == gw for o in w["outputs"] for p in o["ports"])]
assert len(wirings) == 1, [w["name"] for w in wirings]
[module] = entry["verilog"]
TANG25K = "GW5A-LV25MG121NC1/I0"


def toolchain():
    return SimpleNamespace(clocks={}, generated_clocks=[], add_period_constraint=lambda *args, **kwargs: None)


def gowin_soc(description=entry, device=TANG25K, default_clk=None):
    """The package on a platform of the device, through the Gowin device backend."""
    resources = [] if default_clk is None else [("clk50", 0, Pins("V1"))]
    platform = GenericPlatform(device, resources)
    platform.toolchain = toolchain()
    if default_clk is not None:
        platform.default_clk_name, platform.default_clk_period = "clk50", default_clk
    soc = SimpleNamespace(platform=platform, ehls_pin_pull=gowin_litex.pin_pull,
                          ehls_pad_constraints=gowin_litex.pad_constraints)
    package = ehls_package.Package(description)
    package.add_to_soc(soc, level_outputs=entry["level_outputs"])
    return soc, package


def constraints(platform):
    """Each pad: its pins, its constraints by name."""
    found = {}
    for _, pins, others, key in platform.constraint_manager.get_sig_constraints():
        name = key[0] + (f".{key[2]}" if key[2] else "")
        found[name] = (pins, sorted(getattr(o, "name", None) or getattr(o, "misc", None) for o in others))
    return found


soc, package = gowin_soc(default_clk=20.0)
pads = constraints(soc.platform)
pair = ["BANK_VCCIO=3.3", "DIFF_RESISTOR=OFF", "DRIVE=8", "LVCMOS33D", "PULL_MODE=NONE"]
assert pads[f"{gw}_dx.p"] == (["F5"], pair) and pads[f"{gw}_dx.n"] == (["G5"], pair), pads
# (no pull asked for: no PULL_MODE)
assert pads[f"{gw}_cmp"] == (["B1"], ["LVDS25"]), pads
assert pads[f"{gw}_led"] == (["C1"], ["LVCMOS33"]), pads
# (the board's clock: its default clock, looked up)
assert soc.platform.lookup_request("clk50", loose=True) is not None
# (the module's SDC: its instance's name in the Verilog; its sources)
written = verilog.convert(getattr(soc, gw), ios=set(soc.platform.constraint_manager.get_io_signals()))
ns, text = written.ns, str(written)
sdc = [line for e in soc.platform.extra_sdc if callable(e) for line in e(ns)]
assert f"create_clock -name tdiv_b -period 40 [get_pins {{{gw}_div/clk_out}}]" in sdc, sdc
assert [str(path) for path, *_ in soc.platform.sources] == module["sources"], soc.platform.sources
assert f"tdiv #(\n\t.STEP(1'd1)\n) {gw}_div (" in text, text

# (a ball of a bank without the termination: no DIFF_RESISTOR there)
moved = json.loads(json.dumps(entry))
[dx] = [e for e in moved["endpoints"] if e["name"] == "dx"]
dx["subsignals"] = [["p", "A3"], ["n", "A2"]]
pads = constraints(gowin_soc(moved, default_clk=20.0)[0].platform)
assert pads[f"{gw}_dx.p"][1] == ["BANK_VCCIO=3.3", "DRIVE=8", "LVCMOS33D", "PULL_MODE=NONE"], pads
# (a device without a table of its banks)
try:
    gowin_soc(device="GW1NR-LV9QN88PC6/I5", default_clk=20.0)
    sys.exit("sim_verilog_module: a device without a bank table took diff_termination")
except SystemExit as e:
    assert "dx: diff_termination: no table of the banks with the differential termination for the device" in str(e), e
# (no device backend)
bare = GenericPlatform("sim", [])
bare.toolchain = toolchain()
try:
    ehls_package.Package(entry).add_to_soc(SimpleNamespace(platform=bare, ehls_pin_pull=lambda pull: []))
    sys.exit("sim_verilog_module: drive taken without a device backend")
except SystemExit as e:
    assert f"{gw}: the pads dx ask for diff_termination, drive, vccio: the target gave add_hls no device backend" in str(e), e
# (a ball of the pair taken by another port: refused, as for pins)
taken = GenericPlatform(TANG25K, [("other", 0, Pins("F5"))])
taken.toolchain = toolchain()
other = taken.request("other")
taken_soc = SimpleNamespace(platform=taken, ehls_pin_pull=gowin_litex.pin_pull, ehls_pad_constraints=gowin_litex.pad_constraints)
taken.default_clk_name, taken.default_clk_period = None, None
ehls_package.Package(entry).add_to_soc(taken_soc, level_outputs=entry["level_outputs"])
taken_ns = verilog.convert(getattr(taken_soc, gw), ios={other, *taken.constraint_manager.get_io_signals()}).ns
try:
    [e(taken_ns) for e in taken.extra_sdc if callable(e)]
    sys.exit("sim_verilog_module: a ball of the pair on another port")
except SystemExit as e:
    assert f"{gw}: the pin F5 of dx is on more than one port bit" in str(e), e
# (two packages taking the board's clock on a platform without one: one pin board_clk for both)
shared = GenericPlatform("sim", [])
shared.toolchain = toolchain()
second = json.loads(json.dumps(entry))
second["gateware"] = gw + "b"
for e in second["endpoints"]:
    if e["kind"] == "pads":
        e.update({"pins": ["K5"]} if e.get("pins") else {"subsignals": [["p", "K7"], ["n", "K8"]]})
    if e["kind"] == "pins":
        e["pins"] = ["K9"]
second["verilog"][0]["instance"] = gw + "b_div"
shared_soc = SimpleNamespace(platform=shared, ehls_pin_pull=lambda pull: [], ehls_pad_constraints=lambda *a: [])
first, other_package = ehls_package.Package(entry), ehls_package.Package(second)
first.add_to_soc(shared_soc, level_outputs=entry["level_outputs"])
other_package.add_to_soc(shared_soc, level_outputs=entry["level_outputs"])
clocks = [first._modules["div"], other_package._modules["div"]]
assert all(dict((i.name, i.expr) for i in c.items if getattr(i, "name", None) == "clk_in")["clk_in"] is shared.ehls_board_clk
           for c in clocks)
# (the board's clock at another frequency)
try:
    gowin_soc(default_clk=40.0)
    sys.exit("sim_verilog_module: a board clock of another frequency taken")
except SystemExit as e:
    assert f"{gw}: its Verilog module takes the board's clock at 50000000 Hz; the board's clk50 is 25000000 Hz" in str(e), e


class Top(LiteXModule):
    """The package and its circuits on a platform without a board: the board's clock a pin, board_clk."""

    def __init__(self):
        self.cd_sys = ClockDomain("sys")
        self.sys_clk_freq = 100
        self.platform = platform = GenericPlatform("sim", [])
        platform.toolchain = toolchain()
        self.sources = []
        platform.add_source = lambda path, *args, **kwargs: self.sources.append(str(path))
        self.ehls_pin_pull = lambda pull: []
        self.ehls_pad_constraints = lambda platform, balls, endpoint: []
        package = ehls_package.Package(entry)
        package.add_to_soc(self, level_outputs=entry["level_outputs"])
        self.wiring = LevelWiring(self, wirings[0], {gw: package}, str(hw))


top = Top()
assert top.sources[0] == module["sources"][0], top.sources
converted = verilog.convert(top, ios={top.cd_sys.clk, top.cd_sys.rst, *top.platform.constraint_manager.get_io_signals()},
                            name="top")

BENCH = """`timescale 1ns/1ps
module bench;
    reg board_clk = 0, sys_clk = 0, sys_rst = 0, cmp = 0;
    wire dx_p, dx_n, led;
    always #10 board_clk = ~board_clk;
    always #5 sys_clk = ~sys_clk;
    top dut(.sys_clk(sys_clk), .sys_rst(sys_rst), .board_clk(board_clk), .{gw}_dx_p(dx_p), .{gw}_dx_n(dx_n),
            .{gw}_cmp(cmp), .{gw}_led(led));
    integer edges = 0, toggles = 0;
    reg h1 = 0, h2 = 0;   // dx_p one and two falling edges of board_clk before
    // (bclk rises on every second rising edge of board_clk; the level, registered on bclk, toggles with each: dx_p
    // is the opposite of what it was two board clocks before)
    always @(negedge board_clk) begin
        edges = edges + 1;
        if (edges > 8) begin
            if (dx_p === 1'bx || dx_n !== ~dx_p) $fatal(1, "edge %0d: dx_p %b dx_n %b", edges, dx_p, dx_n);
            if (dx_p !== ~h2) $fatal(1, "edge %0d: dx_p %b, two edges before %b: no toggle every bclk", edges, dx_p, h2);
            if (dx_p != h1) toggles = toggles + 1;
        end
        h2 = h1;
        h1 = dx_p;
    end
    initial begin
        #400 cmp = 1;
        #200 if (led !== 1) $fatal(1, "led %b after cmp rose", led);
        cmp = 0;
        #200 if (led !== 0) $fatal(1, "led %b after cmp fell", led);
        #2000 if (toggles < 40) $fatal(1, "%0d toggles", toggles);
        $display("%0d toggles", toggles);
        $finish;
    end
endmodule
"""

with TemporaryDirectory() as work:
    root = Path(work)
    (root / "top.v").write_text(str(converted))
    (root / "bench.v").write_text(BENCH.replace("{gw}", gw))
    compiled = subprocess.run(["iverilog", "-g2012", "-s", "bench", "-o", "sim", "top.v", "bench.v", *top.sources],
                              cwd=root, capture_output=True, text=True)
    if compiled.returncode != 0:
        sys.exit(f"sim_verilog_module: iverilog: {compiled.stdout}{compiled.stderr}")
    out = subprocess.run(["vvp", "-n", "sim"], cwd=root, capture_output=True, text=True)
    print(out.stdout.strip())
    if out.returncode != 0 or "fatal" in out.stdout.lower():
        sys.exit("sim_verilog_module: failed")
print("sim_verilog_module: passed")
