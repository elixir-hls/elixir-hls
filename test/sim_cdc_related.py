#!/usr/bin/env python3
"""The crossing between domains of related clocks (cdc mode: :related, elixir-hls-dev#237): one source, edges
coinciding, an integer ratio (as a PLL's outputs or a divider's), both ways, in Icarus.
Each side counts on its own clock; the receiver checks at each of its edges that it holds what the source held just
before that edge: one register, no synchronizer, nothing older. A count from the slower side is seen on every faster
edge it lasts; the faster side's counts are taken at the slower edges. In the run each domain is reset once (the
crossing's register is the receiving domain's: 0 while it is in reset, the source's count again after it; a source
in reset holds its count).
Argument (optional): a sys period and an aux period in ns, for one run; else all the ratios."""

import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))
from migen import ClockDomain, Module, Signal
from hls_wiring import LevelWiring
from sim_gowin import convert

# (sys period, aux period) in ns: aux 2 and 3 times slower, and 2 times faster
RATIOS = [(10, 20), (10, 30), (20, 10)]


def port(name):
    return {"provider": "test", "name": name}


def build(root):
    widths = dict(aux_clock=1, aux_reset=1, a_count=16, s_count=16, a2s=16, s2a=16)
    pins = {name: Signal(width, name=name) for name, width in widths.items()}
    provider = SimpleNamespace(level_input=lambda soc, name: pins[name],
                               level_output=lambda soc, name: pins[name])
    nodes = [
        {"op": "input", "ports": [port("a_count")], "domain": "aux", "width": 16},   # 0
        {"op": "input", "ports": [port("s_count")], "domain": "sys", "width": 16},   # 1
        {"op": "cdc_related", "source": 0, "from": "aux", "domain": "sys", "width": 16},   # 2
        {"op": "cdc_related", "source": 1, "from": "sys", "domain": "aux", "width": 16},   # 3
    ]
    description = {
        "name": "Test.related",
        "domains": {"aux": {"clock": port("aux_clock"), "reset": port("aux_reset")}},
        "nodes": nodes,
        "outputs": [{"ports": [port("a2s")], "source": 2}, {"ports": [port("s2a")], "source": 3}],
    }
    top = Module()
    top.clock_domains.cd_sys = cd_sys = ClockDomain("sys")
    top.submodules.wiring = LevelWiring(None, description, {"test": provider}, root)
    _, text = convert(top, {*pins.values(), cd_sys.clk, cd_sys.rst})
    (root / "top.v").write_text(text)


def bench(sys_period, aux_period):
    slowest = max(sys_period, aux_period)
    return f"""
`timescale 1ns/1ps
module bench;
    reg sys_clk = 0, sys_rst = 1, aux_clock = 0, aux_reset = 1;
    reg [15:0] a_count = 0, s_count = 0;
    wire [15:0] a2s, s2a;
    // what each receiver should hold after an edge: the source as it was just before it
    reg [15:0] a2s_want = 0, s2a_want = 0;
    reg checking = 0;
    integer errors = 0, a2s_seen = 0, s2a_seen = 0, a2s_changes = 0, s2a_changes = 0;
    reg [15:0] a2s_last = 0, s2a_last = 0;
    // (both rising at 0, then every period: the edges coincide at the slower clock's)
    initial forever begin sys_clk = 1; #({sys_period / 2}); sys_clk = 0; #({sys_period / 2}); end
    initial forever begin aux_clock = 1; #({aux_period / 2}); aux_clock = 0; #({aux_period / 2}); end
    top dut(.sys_clk(sys_clk), .sys_rst(sys_rst), .aux_clock(aux_clock), .aux_reset(aux_reset),
            .a_count(a_count), .s_count(s_count), .a2s(a2s), .s2a(s2a));
    // each side's count, a register on its own clock
    always @(posedge aux_clock) if (!aux_reset) a_count <= a_count + 1;
    always @(posedge sys_clk) if (!sys_rst) s_count <= s_count + 1;
    always @(posedge sys_clk) a2s_want <= sys_rst ? 16'd0 : a_count;
    always @(posedge aux_clock) s2a_want <= aux_reset ? 16'd0 : s_count;
    // checked a little after each receiver edge
    always @(posedge sys_clk) if (checking) begin
        #0.1;
        if (a2s !== a2s_want) begin errors = errors + 1; if (errors < 10) $display("a2s at %t: %d, want %d", $time, a2s, a2s_want); end
        if (sys_rst) a2s_last = 0;
        else begin
            if (a2s < a2s_last) begin errors = errors + 1; $display("a2s went back at %t", $time); end
            if (!aux_reset) begin
                if (a2s != a2s_last) a2s_changes = a2s_changes + 1;
                a2s_seen = a2s_seen + 1;
            end
            a2s_last = a2s;
        end
    end
    always @(posedge aux_clock) if (checking) begin
        #0.1;
        if (s2a !== s2a_want) begin errors = errors + 1; if (errors < 10) $display("s2a at %t: %d, want %d", $time, s2a, s2a_want); end
        if (aux_reset) s2a_last = 0;
        else begin
            if (s2a < s2a_last) begin errors = errors + 1; $display("s2a went back at %t", $time); end
            if (!sys_rst) begin
                if (s2a != s2a_last) s2a_changes = s2a_changes + 1;
                s2a_seen = s2a_seen + 1;
            end
            s2a_last = s2a;
        end
    end
    initial begin
        #(4 * {slowest} + 0.3);
        sys_rst = 0; aux_reset = 0;
        #(4 * {slowest});
        checking = 1;
        #(150 * {slowest});
        // each domain reset once, for a few of the slower clock's edges (set and cleared off the edges)
        sys_rst = 1; #(3 * {slowest}); sys_rst = 0;
        #(100 * {slowest});
        aux_reset = 1; #(3 * {slowest}); aux_reset = 0;
        #(150 * {slowest});
        checking = 0;
        // the slower side's count changes at each of its edges, seen on the faster side; the faster side's is taken at
        // each slower edge, so it changes there too
        if (a2s_changes < (a2s_seen * {sys_period}) / {slowest} - 4 || s2a_changes < (s2a_seen * {aux_period}) / {slowest} - 4) begin
            errors = errors + 1;
            $display("too few changes: a2s %d of %d, s2a %d of %d", a2s_changes, a2s_seen, s2a_changes, s2a_seen);
        end
        if (errors == 0) $display("PASS {sys_period} / {aux_period}: a2s %0d edges, s2a %0d edges", a2s_seen, s2a_seen);
        else $display("FAIL {sys_period} / {aux_period}: %0d errors", errors);
        $finish;
    end
endmodule
"""


def run(sys_period, aux_period):
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        build(root)
        (root / "bench.v").write_text(bench(sys_period, aux_period))
        subprocess.run(["iverilog", "-g2012", "-o", str(root / "sim"), str(root / "bench.v"), str(root / "top.v")],
                       check=True)
        out = subprocess.run(["vvp", "-n", str(root / "sim")], check=True, capture_output=True, text=True).stdout
        print(out.strip())
        return "PASS" in out and "FAIL" not in out


if __name__ == "__main__":
    ratios = [tuple(float(a) for a in sys.argv[1:3])] if len(sys.argv) >= 3 else RATIOS
    ok = all([run(*r) for r in ratios])
    sys.exit(0 if ok else 1)
