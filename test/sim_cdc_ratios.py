#!/usr/bin/env python3
"""The clock crossings (cdc mode: :bit, :snapshot, :fifo) between sys and another domain, both ways, at clock
ratios from 3.3 : 1 to 1 : 3.7, equal ones with a phase offset among them, in Icarus.

Each side's source word is {k, ~k} for a 16-bit count k that it steps now and then (never wrapping in a run), so
that a word mixed of two of them shows. The receiver checks, on its own clock:
  * snapshot: every word it holds is whole, and k never goes back (a stale word after a reset would); it holds
    its reset value 0 only until the first word after a reset;
  * fifo (events of each change): each event whole and in order; a count missing only if the source offered it
    while its FIFO was full (seen at the FIFO's write side; in a burst, one count each clock, the receiver cannot
    keep up) or around a reset of both domains;
    at the end the events and the missing counts make up every change, so a lost last one shows too;
  * bit: the level follows the source's within a few of the receiver's clocks.
One round of the traffic resets the domains fifteen times, in turn both together, sys alone, aux alone, sys alone while
aux's clock is stopped and aux alone while sys's is (set and cleared before that clock is back), each as short as
allowed (two edges of each running clock) at another phase. Either reset empties the queues of both directions (each side of
a queue is reset when either domain is): no event or word from before a reset comes out after it (the FIFO's pointer
synchronizers keep their state through a reset); a receiver not reset keeps its last word. The design is converted
with Gowin's lowering of the queues' reset synchronizers (sim_gowin). After the traffic the snapshot holds the last word and the bit
the last level.
Argument (optional): a sys period and an aux period in ns[, aux's first edge], for one run; else all the ratios."""
import math
import re
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))

from migen import ClockDomain, Module, Signal

from hls_wiring import LevelWiring
from sim_gowin import convert

# (sys period, aux period, aux's start) in ns
# (the third: the delay before aux starts; (10, 10, 0): both clocks' rising edges together, 0.1 / 9.9: aux's 0.1 ns
# after / before sys's)
RATIOS = [(10, 3.03, 3.7), (10, 7.1, 3.7), (10, 10, 0), (10, 10, 0.1), (10, 10, 3.7), (10, 10, 9.9), (10, 10.37, 3.7), (10, 16.6, 3.7),
          (10, 37.3, 3.7), (20, 16.667, 3.7)]


def port(name):
    return {"provider": "test", "name": name}


def crossings(source, origin, target, base):
    """Nodes from `base` on: the word's snapshot, its changes as events through a FIFO, the bit."""
    word, bit = source, source + 1
    return [
        {"op": "cdc_queue", "source": word, "from": origin, "domain": target, "depth": 4, "width": 32, "reset": True},
        {"op": "to_event", "source": word, "domain": origin, "width": 32, "edge": "change"},
        {"op": "cdc_queue", "source": base + 1, "from": origin, "domain": target, "depth": 8, "width": 32,
         "event": True, "reset": True},
        {"op": "clock_event", "source": base + 2, "domain": target, "width": 33, "initial": 0},
        {"op": "cdc_bit", "source": bit, "domain": target, "width": 1},
    ]


def build(root):
    widths = dict(aux_clock=1, aux_reset=1, a_word=32, a_bit=1, s_word=32, s_bit=1,
                  a2s_snap=32, a2s_event=33, a2s_bit=1, s2a_snap=32, s2a_event=33, s2a_bit=1)
    pins = {name: Signal(width, name=name) for name, width in widths.items()}
    provider = SimpleNamespace(level_input=lambda soc, name: pins[name],
                               level_output=lambda soc, name: pins[name])
    nodes = [
        {"op": "input", "ports": [port("a_word")], "domain": "aux", "width": 32},   # 0
        {"op": "input", "ports": [port("a_bit")], "domain": "aux", "width": 1},     # 1
        {"op": "input", "ports": [port("s_word")], "domain": "sys", "width": 32},   # 2
        {"op": "input", "ports": [port("s_bit")], "domain": "sys", "width": 1},     # 3
    ]
    nodes += crossings(0, "aux", "sys", 4)       # 4..8
    nodes += crossings(2, "sys", "aux", 9)       # 9..13
    description = {
        "name": "Test.ratios",
        "domains": {"aux": {"clock": port("aux_clock"), "reset": port("aux_reset")}},
        "nodes": nodes,
        "outputs": [{"ports": [port(name)], "source": index} for name, index in
                    (("a2s_snap", 4), ("a2s_event", 7), ("a2s_bit", 8),
                     ("s2a_snap", 9), ("s2a_event", 12), ("s2a_bit", 13))],
    }
    top = Module()
    top.clock_domains.cd_sys = cd_sys = ClockDomain("sys")
    top.submodules.wiring = LevelWiring(None, description, {"test": provider}, root)
    _, text = convert(top, {*pins.values(), cd_sys.clk, cd_sys.rst})
    (root / "top.v").write_text(text)
    # each side's event FIFO (its write enable compares the word with the previous one), for the bench to see drops
    fifos = {}
    for side in ("a", "s"):
        [name] = re.findall(rf"assign (\w+)_we = .*\b{side}_word != ", text)
        fifos[side] = name
    return fifos


# one direction's checks, at the receiver's clock
CHECKS = """
    // {dir}: {src} -> {dst}
    integer {dir}_last = {first}, {dir}_next = {first} + 1, {dir}_events = 0, {dir}_missing = 0, {dir}_burst_missing = 0, {dir}_i;
    // the last count offered before the latest reset; whether the snapshot may still hold its reset value 0
    integer {dir}_epoch = {first}, {dir}_fresh = 1;
    // a receiver not reset itself, after a reset: the word it held, then only a word offered from the reset on (an
    // older one still queued would be a replay); checked through the reset too, its clock running
    reg [31:0] {dir}_held;
    integer {dir}_watch = 0;
    always @(negedge {dst_clk}) if (checking && {dir}_watch && {dir}_snap !== {dir}_held) begin
        if ({dir}_snap[15:0] < {dir}_epoch)
            $fatal(1, "{dir}: snapshot %0d from before the reset (at %0d)", {dir}_snap[15:0], {dir}_epoch);
        {dir}_watch = 0;
    end
    always @(negedge {dst_clk}) if (checking && !in_reset) begin
        // (0: the reset value, until the first word after a reset; a mix of two words is never 0)
        if ({dir}_snap === 0 && !{dir}_fresh) $fatal(1, "{dir}: the snapshot fell back to 0");
        if ({dir}_snap !== 0) {dir}_fresh = 0;
        if ({dir}_snap !== 0 && {dir}_snap[31:16] !== ~{dir}_snap[15:0]) $fatal(1, "{dir}: torn snapshot %h", {dir}_snap);
        if ({dir}_snap !== 0 && {dir}_snap[15:0] < {dir}_last)
            $fatal(1, "{dir}: snapshot went back from %0d to %0d", {dir}_last, {dir}_snap[15:0]);
        if ({dir}_snap !== 0) {dir}_last = {dir}_snap[15:0];
        // the bit: the source's level once it has been still for a few of the receiver's clocks
        if ($realtime - {src}_bit_t > 3 * {dst_period} + {src_period} && {dir}_bit !== {src}_bit)
            $fatal(1, "{dir}: the bit %b does not follow the source's %b", {dir}_bit, {src}_bit);
    end
    // the events: through a reset too when the receiver is not reset itself ({dir}_live), its clock running; the
    // only ones from before the reset then: those taken from the FIFO before it, out within two of the receiver's
    // clocks after it (the queue's output register, then the bench's clock_event: {dir}_since counts them), and the
    // source's current count again when the sender was reset ({dir}_resent: its change detection starts again),
    // once, before any newer one, not counted again
    integer {dir}_live = 0, {dir}_since = 2, {dir}_resent = 0;
    always @(negedge {dst_clk}) if (checking) begin
      if (!in_reset || {dir}_live) begin
        if ({dir}_event[0] && {dir}_resent && {dir}_event[16:1] == {dir}_epoch && {dir}_event[16:1] < {dir}_next) begin
            if ({dir}_event[32:17] !== ~{dir}_event[16:1]) $fatal(1, "{dir}: torn event %h", {dir}_event);
            {dir}_resent = 0;
        end else if ({dir}_event[0]) begin
            if ({dir}_event[32:17] !== ~{dir}_event[16:1]) $fatal(1, "{dir}: torn event %h", {dir}_event);
            if ({dir}_event[16:1] <= {dir}_epoch && {dir}_since >= 2
                && !({dir}_resent && {dir}_event[16:1] == {dir}_epoch))
                $fatal(1, "{dir}: event %0d from before the reset (at %0d)", {dir}_event[16:1], {dir}_epoch);
            if ({dir}_event[16:1] < {dir}_next)
                $fatal(1, "{dir}: event %0d again or out of order, after %0d", {dir}_event[16:1], {dir}_next - 1);
            if ({dir}_event[16:1] > {src}_k)
                $fatal(1, "{dir}: event %0d not offered yet (at %0d)", {dir}_event[16:1], {src}_k);
            for ({dir}_i = {dir}_next; {dir}_i < {dir}_event[16:1]; {dir}_i = {dir}_i + 1)
                if (dropped_{src}[{dir}_i] === 1'b1)
                    {dir}_burst_missing = {dir}_burst_missing + 1;
                else if (near_reset_{src}[{dir}_i] !== 1'b1)
                    $fatal(1, "{dir}: event %0d lost, though its FIFO took it", {dir}_i);
            {dir}_missing = {dir}_missing + ({dir}_event[16:1] - {dir}_next);
            {dir}_next = {dir}_event[16:1] + 1;
            {dir}_events = {dir}_events + 1;
            // (once, before any newer one)
            {dir}_resent = 0;
        end
      end
      {dir}_since = {dir}_since + 1;
    end
"""

# one side's traffic on its clock: the word stepped after a gap (a burst: every clock), the bit at random; a count
# is missed only if its FIFO was full when it was offered (dropped, seen at the FIFO's write side) or it was offered
# near a reset
TRAFFIC = """
    integer {side}_k = {first}, {side}_gap = 0, burst_{side} = 0;
    reg dropped_{side} [0:65535];
    reg near_reset_{side} [0:65535];
    real {side}_bit_t = 0;
    always @(posedge {clk}) if (running) begin
        // (at the edge, before the FIFO's registers move: the change of the count offered last)
        if (dut.{fifo}_we && !dut.{fifo}_writable) dropped_{side}[{side}_k] = 1;
        #0.1;
        if ({side}_gap == 0) begin
            {side}_k = {side}_k + 1;
            {side}_word = {{~{side}_k[15:0], {side}_k[15:0]}};
            near_reset_{side}[{side}_k] = resetting;
            {side}_gap = burst_{side} ? 0 : {slow} + ($unsigned($random(seed_{side})) % 4);
        end else
            {side}_gap = {side}_gap - 1;
        if ($unsigned($random(seed_{side})) % 16 == 0) begin {side}_bit = ~{side}_bit; {side}_bit_t = $realtime; end
    end
"""


# the counts start just below 0x8000, so that the top bit changes too
FIRST = 0x7F80


def bench(sys_period, aux_period, aux_offset, fifos):
    # the changes slower than the receiver takes them: a few of its clocks apart, in the source's clocks
    slow_a = math.ceil(4 * sys_period / aux_period) + 1      # aux -> sys
    slow_s = math.ceil(4 * aux_period / sys_period) + 1      # sys -> aux
    slowest = max(sys_period, aux_period)
    fastest = min(sys_period, aux_period)
    checks = (CHECKS.format(dir="a2s", src="a", dst="sys", dst_clk="sys_clk", dst_period=sys_period,
                            src_period=aux_period, first=FIRST)
              + CHECKS.format(dir="s2a", src="s", dst="aux", dst_clk="aux_clock", dst_period=aux_period,
                              src_period=sys_period, first=FIRST))
    traffic = (TRAFFIC.format(side="a", clk="aux_clock", slow=slow_a, fifo=fifos["a"], first=FIRST)
               + TRAFFIC.format(side="s", clk="sys_clk", slow=slow_s, fifo=fifos["s"], first=FIRST))
    baseline = f"{{~16'd{FIRST}, 16'd{FIRST}}}"
    return f"""
`timescale 1ns/1ps
module bench;
    reg sys_clk = 0, sys_rst = 1, aux_clock = 0, aux_reset = 1;
    // (the words' baseline: the first count)
    reg [31:0] a_word = {baseline}, s_word = {baseline};
    reg a_bit = 0, s_bit = 0;
    wire [31:0] a2s_snap, s2a_snap;
    wire [32:0] a2s_event, s2a_event;
    wire a2s_bit, s2a_bit;
    reg running = 0, checking = 0, in_reset = 1, resetting = 0;
    integer seed_a = 1, seed_s = 2, round, r;
    // (a clock stops while its _run is 0)
    reg sys_run = 1, aux_run = 1;
    integer kind;
    always #({sys_period / 2}) if (sys_run) sys_clk = ~sys_clk;
    initial begin #{aux_offset}; forever #({aux_period / 2}) if (aux_run) aux_clock = ~aux_clock; end
    top dut(.sys_clk(sys_clk), .sys_rst(sys_rst), .aux_clock(aux_clock), .aux_reset(aux_reset),
            .a_word(a_word), .a_bit(a_bit), .s_word(s_word), .s_bit(s_bit),
            .a2s_snap(a2s_snap), .a2s_event(a2s_event), .a2s_bit(a2s_bit),
            .s2a_snap(s2a_snap), .s2a_event(s2a_event), .s2a_bit(s2a_bit));
{traffic}
{checks}
    initial begin
        #(10 * {slowest});
        sys_rst = 0; aux_reset = 0; in_reset = 0;
        #(10 * {slowest});
        checking = 1; running = 1;
        for (round = 0; round < 7; round = round + 1) begin
            #(150 * {slowest});
            // a burst from one side, then the normal rate again
            if (round == 2) burst_a = 1;
            if (round == 4) burst_s = 1;
            if (round == 6) begin
                // resets in the traffic, as short as allowed (two edges of each clock), at phases over the faster
                // clock, in turn (kind): both domains, sys alone, aux alone, sys alone while aux's clock is stopped,
                // aux alone while sys's is stopped (the reset set and cleared before the clock is back): what was on
                // its way may be lost in both directions, nothing old comes out after it
                for (r = 0; r < 15; r = r + 1) begin
                    kind = r % 5;
                    // (what was offered shortly before is still on its way)
                    resetting = 1;
                    // (0.137: off the clocks' edges, so that it is clear which edge sees the reset)
                    #(10 * {slowest} + (r % 8) * {fastest} / 8 + 0.137);
                    in_reset = 1;
                    if (kind == 3) aux_run = 0;
                    if (kind == 4) sys_run = 0;
                    if (kind >= 3) #(3 * {slowest});
                    if (kind == 0 || kind == 1 || kind == 3) sys_rst = 1;
                    if (kind == 0 || kind == 2 || kind == 4) aux_reset = 1;
                    a2s_epoch = a_k; s2a_epoch = s_k;
                    // (a receiver reset itself holds its reset value 0 until a word comes)
                    if (sys_rst) a2s_fresh = 1; else begin a2s_held = a2s_snap; a2s_watch = 1; end
                    if (aux_reset) s2a_fresh = 1; else begin s2a_held = s2a_snap; s2a_watch = 1; end
                    a2s_live = !sys_rst; s2a_live = !aux_reset;
                    a2s_resent = aux_reset; s2a_resent = sys_rst;
                    a2s_since = 0; s2a_since = 0;
                    #(2.05 * {slowest});
                    // a receiver reset itself starts again from the words of after the reset; the other keeps its
                    // last word
                    if (sys_rst) a2s_last = a_k;
                    if (aux_reset) s2a_last = s_k;
                    sys_rst = 0; aux_reset = 0;
                    // (the stopped clock back a while after the reset)
                    if (kind >= 3) begin #(5 * {slowest}); aux_run = 1; sys_run = 1; #(5 * {slowest}); end
                    #(0.5 * {fastest}) in_reset = 0;
                    #(10 * {slowest}) resetting = 0;
                    #(20 * {slowest});
                end
            end
            #(20 * {slowest});
            burst_a = 0; burst_s = 0;
            #(40 * {slowest});
        end
        running = 0;
        #(40 * {slowest});
        if (a2s_snap !== a_word || s2a_snap !== s_word)
            $fatal(1, "the snapshots %h %h do not hold the last words %h %h", a2s_snap, s2a_snap, a_word, s_word);
        if (a2s_bit !== a_bit || s2a_bit !== s_bit) $fatal(1, "the bits do not follow");
        if (a2s_events + a2s_missing != a_k - {FIRST} || s2a_events + s2a_missing != s_k - {FIRST})
            $fatal(1, "a2s %0d + %0d of %0d, s2a %0d + %0d of %0d: lost at the end",
                   a2s_events, a2s_missing, a_k, s2a_events, s2a_missing, s_k);
        if (a2s_burst_missing == 0 && {aux_period} < {sys_period} / 2) $fatal(1, "a2s: a burst faster than sys missed nothing");
        if (s2a_burst_missing == 0 && {sys_period} < {aux_period} / 2) $fatal(1, "s2a: a burst faster than aux missed nothing");
        if (a2s_events < 100 || s2a_events < 100) $fatal(1, "too few events");
        if (a_k < 32'h8000 || s_k < 32'h8000) $fatal(1, "the top bit never changed");
        $display("sys %0.2f ns, aux %0.2f ns (+%0.1f): a2s %0d events, %0d missed, of %0d; s2a %0d, %0d, of %0d",
                 {sys_period}, {aux_period}, {aux_offset}, a2s_events, a2s_missing, a_k - {FIRST},
                 s2a_events, s2a_missing, s_k - {FIRST});
        $finish;
    end
endmodule
"""


if len(sys.argv) >= 3:
    ratios = [(float(sys.argv[1]), float(sys.argv[2]), float(sys.argv[3]) if len(sys.argv) > 3 else 3.7)]
else:
    ratios = RATIOS
with TemporaryDirectory() as work:
    root = Path(work)
    fifos = build(root)
    for sys_period, aux_period, aux_offset in ratios:
        (root / "bench.v").write_text(bench(sys_period, aux_period, aux_offset, fifos))
        subprocess.run(["iverilog", "-g2012", "-s", "bench", "-o", "sim", "top.v", "bench.v"], cwd=root, check=True)
        out = subprocess.run(["vvp", "-n", "sim"], cwd=root, capture_output=True, text=True)
        print(out.stdout.strip())
        if out.returncode != 0 or "fatal" in out.stdout.lower():
            sys.exit(f"sim_cdc_ratios: failed at sys {sys_period} ns, aux {aux_period} ns")
print("sim_cdc_ratios: passed")
