#!/usr/bin/env python3
"""A package's sources that wait (EHLS.Blocks endpoints/1, ready:), joined by ehls_package.py from what
mix ehls.compile wrote (test/waiting_source_test.exs): `near` in :sys (a FIFO 4 deep), `far` on the clock of a
pin (8 deep, its FIFO crossing to :sys). Their circuits offer a 16-bit count, each held until the source takes it.
In Icarus, at several clock ratios, the application's side takes the words when it is ready (at random) and stops
and starts each stream now and then. Like the runtime, a stream starts again once its stop is through (busy 0). Checked on sys's clock, against what
went into the FIFO (seen on the write side's clock):
  * what comes out is what went in since the stream started (a model of the FIFO): nothing lost, nothing twice,
    nothing from before a start or a reset of :sys in the traffic;
  * on the write side's clock, while it takes words (the start seen there), each word the circuits hand over
    (offered, ready) goes in, and nothing else; nothing while stopped;
  * what goes in is the counts one after the other, as the circuits hand them over: after a stop (the words offered
    while it was stopped were taken and dropped, some at least) or a reset of the circuits, anything; nothing goes in
    twice while they are in reset;
  * stopped (the stop through), the source takes every word;
  * before some stops the circuits stop offering (go 0): then all that went in comes out (none lost at the end);
  * the source's ready was 0 sometimes (its FIFO full: the circuits held the word), and near's is 1 while its
    stream is stopped.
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
           if any(t["name"].startswith(f"{gw}.") for t in w.get("taps", []))]
assert len(wirings) == 2, [w["name"] for w in wirings]

# (sys period, fast period, fast's start) in ns
# (61.7: the write side's two clocks of synchronizing longer than the read side's wait for a stop)
RATIOS = [(10, 3.3, 1.7), (10, 10, 0), (10, 10, 4.1), (10, 27.1, 2.3), (10, 61.7, 5.3), (10, 151.3, 7.1),
          (20, 13.7, 0.9)]


class Top(LiteXModule):
    def __init__(self):
        self.cd_sys = ClockDomain("sys")
        self.sys_clk_freq = 100
        # (the circuits' modules, CIRCT's Verilog)
        self.sources = []
        self.platform = SimpleNamespace(add_source=lambda path, *args, **kwargs: self.sources.append(str(path)))
        self.pins = pins = {name: Signal(name=name) for name in ("fclk", "frst", "ngo", "fgo")}
        gpio = SimpleNamespace(level_input=lambda soc, name: pins[name])
        package = ehls_package.Package(entry)
        package.add_to_soc(self)
        providers = {p["provider"]: gpio for w in wirings for d in w.get("domains", {}).values() for p in d.values()}
        providers[gw] = package
        self.ehls_level_taps, self.ehls_level_tap_domains = {}, {}
        for index, wiring in enumerate(wirings):
            circuit = LevelWiring(self, wiring, providers, str(hw))
            setattr(self, f"wiring{index}", circuit)
            self.ehls_level_taps.update(circuit.taps)
            self.ehls_level_tap_domains.update(circuit.tap_domains)
        self.io = {}
        for name in ("near", "far"):
            enable = Signal(name=f"{name}_en")
            stream = package.BLOCKS[name](self, enable)
            setattr(self, f"{name}_stream", stream)
            valid, ready, data = Signal(name=f"{name}_valid"), Signal(name=f"{name}_ready"), Signal(16, name=f"{name}_data")
            taking = Signal(name=f"{name}_taking")
            # what goes into the FIFO (on the write side's clock), and whether a stop is still under way
            # (run: the stream running, once a cross-clock FIFO is drained after a reset of :sys)
            acc, acc_k, busy = Signal(name=f"{name}_acc"), Signal(16, name=f"{name}_acc_k"), Signal(name=f"{name}_busy")
            run = Signal(name=f"{name}_run")
            # what the circuits offer (the tap), and whether the write side takes words (the start seen there)
            offer, writing = Signal(name=f"{name}_offer"), Signal(name=f"{name}_writing")
            fifo = stream.fifo
            if hasattr(fifo, "we"):
                self.comb += [acc.eq(fifo.we & fifo.writable), acc_k.eq(fifo.din), busy.eq(stream.busy),
                              run.eq(stream.running), writing.eq(stream.writing)]
            else:
                self.comb += [acc.eq(fifo.sink.valid & fifo.sink.ready), acc_k.eq(fifo.sink.data), busy.eq(0),
                              run.eq(enable), writing.eq(enable)]
            self.comb += offer.eq(self.ehls_level_taps[f"{gw}.{name}"][1])
            self.comb += [valid.eq(stream.source.valid), stream.source.ready.eq(ready), data.eq(stream.source.data),
                          taking.eq(package.level_input(self, f"{name}_ready"))]
            self.io[name] = [enable, valid, ready, data, taking, acc, acc_k, busy, run, offer, writing]


def build(root):
    top = Top()
    ios = {top.cd_sys.clk, top.cd_sys.rst, *top.pins.values(), *(s for v in top.io.values() for s in v)}
    (root / "top.v").write_text(str(verilog.convert(top, ios, name="top")))
    return sorted(set(top.sources))


# one stream's consumer and checks, on sys's clock; what goes into its FIFO, on the write side's clock {wclk}
STREAM = """
    reg {s}_en = 0, {s}_ready = 0;
    // go 0: the circuits offer nothing new; before some stops, until all that went in has come out
    reg {s}_go = 1;
    integer {s}_draining = 0, {s}_drains = 0, {s}_quiet = 0;
    reg {s}_impatient = 0, {s}_finish = 0, {s}_done = 0;
    wire {s}_valid, {s}_taking, {s}_acc, {s}_busy, {s}_run, {s}_offer, {s}_writing;
    // the circuits hand a word over where they offer it and it is taken; while the write side takes words, each
    // one handed over goes in, and nothing else
    always @(posedge {wclk}) begin
        if ({s}_writing && ({s}_offer && {s}_taking) != {s}_acc)
            $fatal(1, "{s}: handed over %b, went in %b (%0d)", {s}_offer && {s}_taking, {s}_acc, {s}_acc_k);
        if (!{s}_writing && {s}_acc) $fatal(1, "{s}: %0d went in while stopped", {s}_acc_k);
    end
    wire [15:0] {s}_data, {s}_acc_k;
    integer {s}_words = 0, {s}_dropped = 0, {s}_full = 0, {s}_runs = 0, {s}_left = 0, {s}_seed = {seed};
    // what went into the FIFO, in order (a model of it: what comes out is its head); emptied when the stream starts
    // (what the FIFO still had is dropped by then)
    reg [15:0] {s}_q [0:65535];
    integer {s}_head = 0, {s}_tail = 0, {s}_previous = -1;
    // fresh: the next word in may follow anything (after a stop, or a reset of the circuits)
    reg {s}_fresh = 1;
    always @(posedge {wclk}) if ({s}_acc) begin
        if (!{s}_fresh && {s}_acc_k != (({s}_previous + 1) & 16'hffff))
            $fatal(1, "{s}: %0d went in after %0d: twice, or one the circuits did not hand over", {s}_acc_k, {s}_previous);
        if ({s}_fresh && {s}_previous >= 0 && {s}_acc_k != (({s}_previous + 1) & 16'hffff)) {s}_dropped = {s}_dropped + 1;
        {s}_q[{s}_tail % 65536] = {s}_acc_k;
        {s}_tail = {s}_tail + 1;
        {s}_previous = {s}_acc_k;
        {s}_fresh = 0;
    end
    // (seen between the edges: before the edge that takes the first word in)
    reg {s}_run_d = 0;
    always @(negedge sys_clk) begin
        // (and the next word in may follow anything: the circuits went on while it was stopped)
        if ({s}_run && !{s}_run_d) begin {s}_head = {s}_tail; {s}_fresh = 1; end
        {s}_run_d = {s}_run;
    end
    // (the consumer changes after the edge; the checks see what the next edge takes)
    always @(posedge sys_clk) if (running) begin
        #1;
        if ({s}_left == 0) begin
            // (as the runtime: a start once the stop is through)
            // (at the end of the test, each stream taken out to the end too)
            if ({s}_en && {s}_draining == 0 && ({s}_finish || $unsigned($random({s}_seed)) % 2 == 0)) begin
                {s}_go = 0;
                {s}_draining = 1;
            end else if ({s}_en && {s}_draining > 0) begin
                // (taken out: nothing left in the FIFO, nothing offered, for a while)
                {s}_quiet = ({s}_head == {s}_tail && !{s}_valid) ? {s}_quiet + 1 : 0;
                {s}_draining = {s}_draining + 1;
                if ({s}_draining > 5000)
                    $fatal(1, "{s}: %0d went in and never came out", {s}_tail - {s}_head);
                if ({s}_quiet > 20 && {s}_finish) begin
                    {s}_done = 1; {s}_left = -1;
                end else if ({s}_quiet > 20) begin
                    {s}_en = 0; {s}_go = 1; {s}_draining = 0; {s}_drains = {s}_drains + 1; {s}_impatient = 0;
                    {s}_left = 40 + $unsigned($random({s}_seed)) % 80;
                end
            end else if ({s}_en) begin
                {s}_en = 0;
                {s}_impatient = $unsigned($random({s}_seed)) % 8 == 0;
                // (now and then started again as soon as the stop is through)
                {s}_left = ($unsigned($random({s}_seed)) % 4 == 0) ? 0 : 40 + $unsigned($random({s}_seed)) % 80;
            // (one start in eight not waiting for the stop, as the runtime after a timeout: the stream starts once
            // it is through)
            end else if (!{s}_busy || {s}_impatient) begin
                {s}_en = 1;
                // (now and then a run of a few cycles: stopped before the start is through to the write side)
                {s}_left = ($unsigned($random({s}_seed)) % 4 == 0) ? $unsigned($random({s}_seed)) % 4
                                                                     : 300 + $unsigned($random({s}_seed)) % 600;
                {s}_runs = {s}_runs + 1;
            end
        end else
            {s}_left = {s}_left - 1;
        // (a stopped stream takes nothing: what is dropped then, the source drops)
        {s}_ready = {s}_en && ({s}_draining > 0 || ($unsigned($random({s}_seed)) % 8) < {s}_rate);
    end
    // (the rate of the consumer: often slower than the circuits, sometimes all ready)
    integer {s}_rate = 3;
    always @(posedge sys_clk) if (running && $unsigned($random({s}_seed)) % 500 == 0) {s}_rate = ($unsigned($random({s}_seed)) % 3) * 4;
    always @(negedge sys_clk) if (running && !sys_rst) begin
        if (!{s}_taking) {s}_full = {s}_full + 1;
        // (stopped, the stop through: every word taken)
        // (not while its circuits are in reset: then it takes nothing)
        if (!{s}_en && !{s}_busy && !{s}_taking && !{wrst}) $fatal(1, "{s}: not taking while stopped");
        if ({s}_en && {s}_valid && {s}_ready) begin
            if ({s}_head == {s}_tail) $fatal(1, "{s}: %0d, but nothing went in since the start", {s}_data);
            if ({s}_data != {s}_q[{s}_head % 65536])
                $fatal(1, "{s}: %0d, but %0d went in first (since the start)", {s}_data, {s}_q[{s}_head % 65536]);
            {s}_head = {s}_head + 1;
            {s}_words = {s}_words + 1;
        end
    end
"""


def bench(sys_period, fast_period, fast_start):
    streams = (STREAM.format(s="near", seed=1, wclk="sys_clk", wrst="sys_rst")
               + STREAM.format(s="far", seed=2, wclk="fclk", wrst="frst"))
    return f"""
`timescale 1ns/1ps
module bench;
    reg sys_clk = 0, sys_rst = 1, fclk = 0, frst = 1, running = 0;
    integer round;
    initial begin #(100000 * {sys_period} + 200000 * {fast_period}); $fatal(1, "the test did not end"); end
    always #({sys_period / 2}) sys_clk = ~sys_clk;
    initial begin #{fast_start}; forever #({fast_period / 2}) fclk = ~fclk; end
{streams}
    top dut(.sys_clk(sys_clk), .sys_rst(sys_rst), .fclk(fclk), .frst(frst), .ngo(near_go), .fgo(far_go),
            .near_en(near_en), .near_valid(near_valid), .near_ready(near_ready), .near_data(near_data), .near_taking(near_taking),
            .near_acc(near_acc), .near_acc_k(near_acc_k), .near_busy(near_busy), .near_run(near_run),
            .near_offer(near_offer), .near_writing(near_writing),
            .far_en(far_en), .far_valid(far_valid), .far_ready(far_ready), .far_data(far_data), .far_taking(far_taking),
            .far_acc(far_acc), .far_acc_k(far_acc_k), .far_busy(far_busy), .far_run(far_run),
            .far_offer(far_offer), .far_writing(far_writing));
    initial begin
        #(20 * {max(sys_period, fast_period)});
        sys_rst = 0; frst = 0;
        #(10 * {max(sys_period, fast_period)});
        running = 1;
        for (round = 0; round < 6; round = round + 1) begin
            #(3000 * {sys_period} + 0.3);
            if (round == 2) begin
                // a reset of :sys in the traffic (near's circuits with it, far's not): nothing from before it comes
                // after it (near's FIFO with it, far's drained before the stream starts again)
                sys_rst = 1; near_fresh = 1;
                #(5 * {sys_period});
                sys_rst = 0;
                near_head = near_tail;
            end else begin
                // a reset of far's circuits (its step's state kept through it): what went in stays, nothing goes in
                // while in reset, the count goes on
                frst = 1;
                #(5 * {fast_period});
                frst = 0;
            end
        end
        // (each stream taken out to the end: none lost at the very end)
        near_finish = 1; far_finish = 1;
        if (near_left > 0) near_left = 0;
        if (far_left > 0) far_left = 0;
        wait (near_done && far_done);
        running = 0;
        // (far's at least a twentieth of its clocks)
        if (near_words < 1000 || far_words < 18000 * {sys_period} / {fast_period} / 20)
            $fatal(1, "too few words: %0d %0d", near_words, far_words);
        if (near_runs < 5 || far_runs < 5) $fatal(1, "too few runs");
        if (near_drains < 2 || far_drains < 2) $fatal(1, "too few runs taken out to the end");
        if (near_dropped == 0 || far_dropped == 0) $fatal(1, "nothing dropped while stopped");
        if (near_full == 0 || far_full == 0) $fatal(1, "never full: the waiting not tried");
        $display("sys %0.1f ns, fast %0.1f ns (+%0.1f): near %0d words, %0d stops dropping, full %0d; far %0d, %0d, %0d",
                 {sys_period}, {fast_period}, {fast_start}, near_words, near_dropped, near_full, far_words, far_dropped, far_full);
        $finish;
    end
endmodule
"""


with TemporaryDirectory() as work:
    root = Path(work)
    sources = build(root)
    for ratio in RATIOS:
        (root / "bench.v").write_text(bench(*ratio))
        compiled = subprocess.run(["iverilog", "-g2012", "-s", "bench", "-o", "sim", "top.v", "bench.v", *sources], cwd=root,
                                  capture_output=True, text=True)
        if compiled.returncode != 0:
            sys.exit(f"sim_waiting_source: iverilog: {compiled.stdout}{compiled.stderr}")
        out = subprocess.run(["vvp", "-n", "sim"], cwd=root, capture_output=True, text=True)
        print(out.stdout.strip())
        if out.returncode != 0 or "fatal" in out.stdout.lower():
            sys.exit(f"sim_waiting_source: failed at {ratio}")
print("sim_waiting_source: passed")
