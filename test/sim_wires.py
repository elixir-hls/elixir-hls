#!/usr/bin/env python3
"""A package's wires (EHLS.Blocks endpoints/1, {:wire, width}), joined by ehls_package.py from what mix ehls.compile
wrote (test/wire_test.exs): an asker (its count k from its state, output: :comb, counting on when ack is 1) and an
answerer (ack registered, 1 in the cycle after it saw a new k), joined both ways by wires, in :sys and again on a
pin's clock. In Icarus, at several clock ratios, with resets of each domain during the run, checked in every
cycle after a reset (t from 0): k is t / 2, ack is t mod 2, seen is k of two cycles before (the answerer's
registered output of its state): each wire in the same cycle, no register added.
Arguments: the hw directory, the package's gateware name."""
import json
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))

from migen import ClockDomain, Signal
from migen.fhdl import verilog
from litex.gen import LiteXModule

import ehls_package
from hls_wiring import LevelWiring

hw, gw = Path(sys.argv[1]), sys.argv[2]
[entry] = [p for p in json.load(open(hw / "packages.json")) if p["gateware"] == gw]
wirings = [w for w in json.load(open(hw / "wirings.json"))
           if any(p["provider"] == gw for o in w["outputs"] for p in o["ports"])]
assert len(wirings) == 4, [w["name"] for w in wirings]

# (sys period, fast period, fast's start) in ns
RATIOS = [(10, 3.3, 1.7), (10, 10, 0), (10, 27.1, 2.3)]
WIRES = ["k", "ack", "seen", "fk", "fack", "fseen"]


class Top(LiteXModule):
    def __init__(self):
        self.cd_sys = ClockDomain("sys")
        self.sys_clk_freq = 100
        self.sources = []
        self.platform = SimpleNamespace(add_source=lambda path, *args, **kwargs: self.sources.append(str(path)))
        self.pins = pins = {name: Signal(name=name) for name in ("fclk", "frst", "pin")}
        gpio = SimpleNamespace(level_input=lambda soc, name: pins[name])
        package = ehls_package.Package(entry)
        package.add_to_soc(self)
        providers = {p["provider"]: gpio for w in wirings for d in w.get("domains", {}).values() for p in d.values()}
        providers[gw] = package
        for index, wiring in enumerate(wirings):
            setattr(self, f"wiring{index}", LevelWiring(self, wiring, providers, str(hw)))
        # the wires, seen from outside
        self.io = {}
        for name in WIRES:
            out = Signal(len(package._level(name)), name=f"w_{name}")
            self.comb += out.eq(package._level(name))
            self.io[name] = out


def build(root):
    top = Top()
    ios = {top.cd_sys.clk, top.cd_sys.rst, top.pins["fclk"], top.pins["frst"], top.pins["pin"], *top.io.values()}
    verilog.convert(top, ios=ios, name="top").write(str(root / "top.v"))
    return [s for s in top.sources if s.endswith(".sv")]


CHECK = """
    // (the reset as the clock's last rising edge saw it: after one in reset, the circuits' reset state, t = 0)
    integer {d}_t = 0, {d}_cycles = 0;
    reg {d}_edge_rst = 0, {d}_started = 0;
    // (k one and two cycles before; seen, the answerer's registered output of its state: 0 at first, its initial
    // value, then 255, its initial state, then k two cycles before)
    reg [7:0] {d}_k1 = 255, {d}_k2 = 0, {d}_seen;
    always @(posedge {clk}) {d}_edge_rst = {rst};
    always @(negedge {clk}) begin
        if ({d}_edge_rst) begin
            {d}_t = 0; {d}_k1 = 255; {d}_k2 = 0; {d}_started = 1;
        end
        if ({d}_started) begin
            {d}_seen = {d}_t == 0 ? 0 : {d}_t == 1 ? 255 : {d}_k2;
            if (w_{p}k !== ({d}_t >> 1) % 256 || w_{p}ack !== {d}_t % 2 || w_{p}seen !== {d}_seen)
                $fatal(1, "{d}: cycle %0d after the reset: k %0d ack %0d seen %0d, expected %0d %0d %0d", {d}_t,
                       w_{p}k, w_{p}ack, w_{p}seen, ({d}_t >> 1) % 256, {d}_t % 2, {d}_seen);
            {d}_k2 = {d}_k1; {d}_k1 = w_{p}k;
            {d}_t = {d}_t + 1; {d}_cycles = {d}_cycles + 1;
        end
    end
"""


def bench(sys_period, fast_period, fast_start):
    return f"""`timescale 1ns/1ps
module bench;
    reg sys_clk = 0, sys_rst = 1, fclk = 0, frst = 1;
    wire [7:0] w_k, w_seen, w_fk, w_fseen;
    wire w_ack, w_fack;
    always #({sys_period / 2}) sys_clk = ~sys_clk;
    initial begin #{fast_start}; forever #({fast_period / 2}) fclk = ~fclk; end
    top dut(.sys_clk(sys_clk), .sys_rst(sys_rst), .fclk(fclk), .frst(frst), .pin(1'b0),
            .w_k(w_k), .w_ack(w_ack), .w_seen(w_seen), .w_fk(w_fk), .w_fack(w_fack), .w_fseen(w_fseen));
{CHECK.format(d="sys", clk="sys_clk", rst="sys_rst", p="")}
{CHECK.format(d="fast", clk="fclk", rst="frst", p="f")}
    integer round, seed = 7;
    initial begin
        // (k past 255: the count wraps)
        for (round = 0; round < 4; round = round + 1) begin
            // (the resets released on their clock's negedge, at different times)
            @(negedge sys_clk); sys_rst = 0;
            @(negedge fclk); frst = 0;
            #(600 * {sys_period} + $unsigned($random(seed)) % 97);
            @(negedge sys_clk); sys_rst = 1;
            #($unsigned($random(seed)) % 50);
            @(negedge fclk); frst = 1;
            #(3 * {sys_period} + 3 * {fast_period});
        end
        if (sys_cycles < 2000 || fast_cycles < 200) $fatal(1, "too few cycles: %0d %0d", sys_cycles, fast_cycles);
        $display("sys %0.1f ns, fast %0.1f ns: %0d and %0d cycles checked", {sys_period}, {fast_period}, sys_cycles,
                 fast_cycles);
        $finish;
    end
endmodule
"""


with TemporaryDirectory() as work:
    root = Path(work)
    sources = build(root)
    for ratio in RATIOS:
        (root / "bench.v").write_text(bench(*ratio))
        compiled = subprocess.run(["iverilog", "-g2012", "-s", "bench", "-o", "sim", "top.v", "bench.v", *sources],
                                  cwd=root, capture_output=True, text=True)
        if compiled.returncode != 0:
            sys.exit(f"sim_wires: iverilog: {compiled.stdout}{compiled.stderr}")
        out = subprocess.run(["vvp", "-n", "sim"], cwd=root, capture_output=True, text=True)
        print(out.stdout.strip())
        if out.returncode != 0 or "fatal" in out.stdout.lower():
            sys.exit(f"sim_wires: failed at {ratio}")
print("sim_wires: passed")
