#!/usr/bin/env python3
"""A clock domain reset by a level of :sys (a register the CPU writes) and by the SoC's reset (elixir-hls-dev#177):
a counter on a clock pin, its domain reset by the register `hold`. Simulated in Icarus with Gowin's lowering of the
reset synchronizer (its DFFP modelled): the reset is there at the first edge after the clock comes back (the
register written while the clock was stopped), it is let go two edges after the register is cleared, and the SoC's
reset alone resets the domain too. Or the domain reset by a pin (the package's `rst`): in reset while it is 1, let go
at the next edge. A second counter (`kept`), outside the reset (reset: false), clears itself on the
domain's reset read as a level (reset(:dev), elixir-hls-dev#183): equal to the first after every edge, while the
same step's count of edges (`ticks`) goes on through every reset. And reset(:sys), the SoC's reset as it is
(`soc_rst`).
Arguments: the hw directory, the package's gateware name."""
import json
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))

from migen import ClockDomain
from litex.build.generic_platform import GenericPlatform
from litex.gen import LiteXModule

import ehls_package
from hls_wiring import LevelWiring
from sim_gowin import convert

hw, gw = Path(sys.argv[1]), sys.argv[2]
[entry] = [p for p in json.load(open(hw / "packages.json")) if p["gateware"] == gw]
wirings = [w for w in json.load(open(hw / "wirings.json"))
           if any(p["provider"] == gw for o in w["outputs"] for p in o["ports"])]
assert len(wirings) == 3, [w["name"] for w in wirings]
domains = [d for w in wirings for d in w["domains"].values()]
assert len(domains) == 2 and len({d.get("reset_sys") for d in domains}) == 1, domains
# the domain reset by the register `hold` (synchronized, with the SoC's reset), or by the pin `rst` as it is
by_pin = not domains[0].get("reset_sys")


class Top(LiteXModule):
    def __init__(self):
        self.cd_sys = ClockDomain("sys")
        self.sys_clk_freq = 100
        self.platform = platform = GenericPlatform("sim", [])
        platform.toolchain = SimpleNamespace(add_period_constraint=lambda *args, **kwargs: None)
        self.sources = []
        platform.add_source = lambda path, *args, **kwargs: self.sources.append(str(path))
        self.ehls_pin_pull = lambda pull: []
        package = ehls_package.Package(entry)
        package.add_to_soc(self, level_outputs=entry["level_outputs"])
        for i, wiring in enumerate(wirings):
            setattr(self, f"wiring{i}", LevelWiring(self, wiring, {gw: package}, str(hw)))
        # the CSR as the CSR bank makes it, its bus's write strobe and data the bench's
        regs = getattr(self, gw)
        for csr in regs.csrs.values():
            csr.finalize(32, "big")
            self.submodules += csr
        self.bus = regs.csrs["hold"].simple_csrs[0]


top = Top()
ios = {top.cd_sys.clk, top.cd_sys.rst, top.bus.wr_stb, top.bus.wr_data,
       *top.platform.constraint_manager.get_io_signals()}
converted, text = convert(top, ios)
assert by_pin or text.count("DFFP") >= 3, "no reset synchronizer"
stb, data = converted.ns.get_name(top.bus.wr_stb), converted.ns.get_name(top.bus.wr_data)

BENCH = f"""`timescale 1ns/1ps
module bench;
    reg sys_clk = 0, sys_rst = 1, dclk = 0, running = 1, stb = 0, rst = 0;
    reg [31:0] data = 0;
    wire [7:0] cnt, kept, ticks;
    wire soc_rst, dev_rst;
    always #5 sys_clk = ~sys_clk;
    always #8 if (running) dclk = ~dclk;
    top dut(.sys_clk(sys_clk), .sys_rst(sys_rst), .{gw}_dclk(dclk), .{gw}_tick(1'b1), .{gw}_cnt(cnt), .{gw}_kept(kept), .{gw}_ticks(ticks), .{gw}_soc_rst(soc_rst), .{gw}_dev_rst(dev_rst),
            .{gw}_rst(rst),
            .{stb}(stb), .{data}(data));
    // a write of the register on the CSR bus, one sys cycle
    task write(input [31:0] v);
        begin
            @(posedge sys_clk) #1; data = v; stb = 1;
            @(posedge sys_clk) #1; stb = 0;
        end
    endtask
    // the counter at the next edges of dclk: still, or one up each
    task edges(input integer n, input integer up);
        integer i; reg [7:0] was;
        begin
            for (i = 0; i < n; i = i + 1) begin
                was = cnt;
                @(posedge dclk) #1;
                if (up && cnt !== was + 8'd1) $fatal(1, "edge %0d: %0d after %0d, counting", i, cnt, was);
                if (!up && cnt !== 8'd0) $fatal(1, "edge %0d: %0d in reset", i, cnt);
            end
        end
    endtask
    // the counter outside the reset, cleared by reset(:dev): the same after every edge
    // the step's count of edges, kept through the resets: one up at every edge
    integer compared = 0;
    reg [7:0] ticks_was;
    always @(posedge dclk) begin
        ticks_was = ticks;
        #1;
        if (kept !== cnt) $fatal(1, "kept %0d, cnt %0d", kept, cnt);
        if (compared > 0 && ticks !== ticks_was + 8'd1) $fatal(1, "ticks %0d after %0d", ticks, ticks_was);
        compared = compared + 1;
    end
    // reset(:sys): the SoC's reset as it is
    always @(sys_rst or soc_rst) #0.1 if (soc_rst !== sys_rst) $fatal(1, "soc_rst %b, sys_rst %b", soc_rst, sys_rst);
    integer k;
    initial if (BY_PIN) begin
        repeat (5) @(posedge sys_clk);
        #1 sys_rst = 0;
        // the pin alone: in reset at each edge while it is 1, counting from the edge after it falls (the state before:
        // 0, then 1)
        rst = 1;
        @(negedge dclk);
        edges(6, 0);
        @(negedge dclk) rst = 0;
        edges(1, 0);
        edges(8, 1);
        if (cnt === 8'd0) $fatal(1, "not counting");
        @(negedge dclk) rst = 1;
        edges(5, 0);
        @(negedge dclk) rst = 0;
        edges(1, 0);
        edges(5, 1);
        // the level follows the pin between edges, the clock stopped: the state does not
        @(negedge dclk) running = 0;
        #3 if (dev_rst !== 0) $fatal(1, "dev_rst %b before the pulse", dev_rst);
        rst = 1;
        #1 if (dev_rst !== 1) $fatal(1, "dev_rst %b, the pin 1", dev_rst);
        #20 rst = 0;
        #1 if (dev_rst !== 0) $fatal(1, "dev_rst %b, the pin back to 0", dev_rst);
        if (cnt === 8'd0) $fatal(1, "a pulse while the clock is stopped cleared the counter");
        #10 running = 1;
        edges(3, 1);
        // the SoC's reset does not reset a domain reset by a pin
        @(posedge sys_clk) #1 sys_rst = 1;
        #1 if (dev_rst !== 0) $fatal(1, "dev_rst %b in the SoC's reset", dev_rst);
        edges(4, 1);
        @(posedge sys_clk) #1 sys_rst = 0;
        $display("kept equal to cnt at %0d edges", compared);
        $display("sim_domain_reset: passed");
        $finish;
    end else begin
        repeat (5) @(posedge sys_clk);
        #1 sys_rst = 0;
        // out of the SoC's reset: two edges more, then counting
        @(posedge dclk) #1;
        @(posedge dclk) #1;
        @(posedge dclk) #1;
        edges(10, 1);
        if (cnt === 8'd0) $fatal(1, "not counting");
        // the device stops its clock; the CPU holds the domain in reset meanwhile
        @(negedge dclk) running = 0;
        if (dev_rst !== 0) $fatal(1, "dev_rst %b while counting", dev_rst);
        write(1);
        // asserted at once, the clock stopped
        #2 if (dev_rst !== 1) $fatal(1, "dev_rst %b after the write, the clock stopped", dev_rst);
        repeat (20) @(posedge sys_clk);
        // the clock is back: in reset from its first edge
        running = 1;
        edges(8, 0);
        // let go: two edges in reset still; the step runs from the third (its output the state before: 0), 1 on the
        // fourth
        write(0);
        edges(3, 0);
        @(posedge dclk) #1;
        if (cnt !== 8'd1) $fatal(1, "fourth edge after the release: %0d", cnt);
        edges(6, 1);
        // a reset written and cleared while the clock is stopped: still reset when the clock is back (the request
        // held by the synchronizer, not sampled on the clock)
        if (cnt === 8'd0) $fatal(1, "not counting before the second stop");
        @(negedge dclk) running = 0;
        write(1);
        repeat (5) @(posedge sys_clk);
        write(0);
        repeat (20) @(posedge sys_clk);
        running = 1;
        edges(3, 0);
        @(posedge dclk) #1;
        if (cnt !== 8'd1) $fatal(1, "after a reset while stopped: %0d on the fourth edge", cnt);
        edges(4, 1);
        // the SoC's reset alone, while the clock is stopped: reset from the first edge when it is back
        if (cnt === 8'd0) $fatal(1, "not counting before the SoC's reset");
        @(negedge dclk) running = 0;
        @(posedge sys_clk) #1 sys_rst = 1;
        repeat (20) @(posedge sys_clk);
        running = 1;
        edges(4, 0);
        @(posedge sys_clk) #1 sys_rst = 0;
        repeat (3) @(posedge dclk);
        #1 edges(6, 1);
        $display("kept equal to cnt at %0d edges", compared);
        $display("sim_domain_reset: passed");
        $finish;
    end
endmodule
"""

with TemporaryDirectory() as work:
    root = Path(work)
    (root / "top.v").write_text(text)
    (root / "bench.v").write_text(BENCH.replace("BY_PIN", "1" if by_pin else "0"))
    sv = [s for s in top.sources if s.endswith(".sv")]
    compiled = subprocess.run(["iverilog", "-g2012", "-s", "bench", "-o", "sim", "top.v", "bench.v", *sv], cwd=root,
                              capture_output=True, text=True)
    if compiled.returncode != 0:
        sys.exit(f"sim_domain_reset: iverilog: {compiled.stdout}{compiled.stderr}")
    out = subprocess.run(["vvp", "-n", "sim"], cwd=root, capture_output=True, text=True)
    print(out.stdout.strip())
    if out.returncode != 0 or "passed" not in out.stdout:
        sys.exit("sim_domain_reset: failed")
