#!/usr/bin/env python3
"""The join of zip_with and a fork in simulation (Migen), no FPGA. Zip (hls_litex.py) between two inputs
offered at random and an output taken at random: every output must be one element of each input, in
order, nothing lost or repeated. Fork between an input offered at random and outputs each taken at
random: every output must get every element, in order. A broken join and a broken fork are caught.
usage: test/sim_zip.py  (with LiteX importable; EHLS_DEVICE unset)"""
import os
import random
import re
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "priv", "backend", "litex"))

from litex.gen.fhdl import verilog
from migen import ClockDomain, passive, run_simulation

from hls_litex import Again, Fork, Pairs, Turns, Whole, Zip

N = 500


def bench(dut):
    rnd = random.Random(7)
    a = [rnd.randrange(1 << 16) for _ in range(N)]
    b = [rnd.randrange(1 << 16) for _ in range(N)]
    got = []

    @passive
    def feed(sink, values):
        for v in values:
            while rnd.random() < 0.4:              # gaps before a value
                yield sink.valid.eq(0)
                yield
            yield sink.valid.eq(1)
            yield sink.data.eq(v)
            yield
            while not (yield sink.ready):
                yield
        yield sink.valid.eq(0)

    def take():
        cycles = 0
        while len(got) < N and cycles < 20 * N:
            yield dut.source.ready.eq(rnd.random() < 0.6)
            yield
            cycles += 1
            if (yield dut.source.valid) and (yield dut.source.ready):
                d = yield dut.source.data
                got.append((d & 0xFFFF, d >> 32 & 0xFFFF))

    run_simulation(dut, [feed(dut.sinks[0], a), feed(dut.sinks[1], b), take()])
    return got, list(zip(a, b))


def check(what, cond, info=""):
    print(("ok  " if cond else "FAIL") + f" {what} {info}")
    if not cond:
        sys.exit(1)


got, want = bench(Zip(32, 1, 1))
check("zip: one element of each, in order", got == want, f"({len(got)} of {len(want)})")


class Broken(Zip):
    """An input taken without waiting for the other: must not pass."""
    def __init__(self, lane, k0, k1):
        super().__init__(lane, k0, k1)
        self.comb += self.sinks[1].ready.eq(self.source.ready)


got, want = bench(Broken(32, 1, 1))
check("a broken join is caught", got != want)


def turns_bench(dut):
    """Lists of 1 to 6 elements at both inputs, offered at random: whole lists, in turns, each element as it was."""
    rnd = random.Random(3)

    def lists(k):
        out = []
        for _ in range(60):
            n = rnd.randrange(1, 7)
            out.append([([rnd.randrange(1 << 32) for _ in range(k)], rnd.randrange(2), int(i == n - 1)) for i in range(n)])
        return out

    a, b = lists(2), lists(1)
    want = [e for la, lb in zip(a, b) for e in [(0, *x) for x in la] + [(1, *x) for x in lb]]
    got = []
    word = lambda vs: sum(v << (32 * i) for i, v in enumerate(vs))

    @passive
    def feed(sink, elements):
        for x, some, last in elements:
            while rnd.random() < 0.4:
                yield sink.valid.eq(0)
                yield
            yield sink.valid.eq(1)
            yield sink.data.eq(word([*x, some, last]))
            yield
            while not (yield sink.ready):
                yield
        yield sink.valid.eq(0)

    def take():
        cycles = 0
        while len(got) < len(want) and cycles < 20 * len(want):
            yield dut.source.ready.eq(rnd.random() < 0.6)
            yield
            cycles += 1
            if (yield dut.source.valid) and (yield dut.source.ready):
                d = yield dut.source.data
                v = [d >> (32 * i) & 0xFFFFFFFF for i in range(6)]
                got.append((v[0], v[3:4] if v[0] else v[1:3], v[4], v[5]))

    run_simulation(dut, [feed(dut.sinks[0], sum(a, [])), feed(dut.sinks[1], sum(b, [])), take()])
    return got, want


got, want = turns_bench(Turns(32, 2, 1))
check("turns: whole lists of each input in turns", got == want, f"({len(got)} of {len(want)})")


class BrokenTurns(Turns):
    """An element of the other input taken too: must not pass."""
    def __init__(self, lane, k0, k1):
        super().__init__(lane, k0, k1)
        self.comb += self.sinks[1].ready.eq(self.source.ready)


got, want = turns_bench(BrokenTurns(32, 2, 1))
check("broken turns are caught", got != want)


def lists_bench(dut, inputs, want, values, busy=0.6, gaps=0.4):
    """Lists of elements (values.., some, last) at each input, offered at random: `want` at the output, and the clocks it took."""
    rnd = random.Random(5)
    got, clocks = [], [0]

    @passive
    def feed(sink, elements):
        for e in elements:
            while rnd.random() < gaps:
                yield sink.valid.eq(0)
                yield
            yield sink.valid.eq(1)
            yield sink.data.eq(sum((v & 0xFFFFFFFF) << (32 * i) for i, v in enumerate(e)))
            yield
            while not (yield sink.ready):
                yield
        yield sink.valid.eq(0)

    def take():
        for _ in range(20 * len(want)):
            yield dut.source.ready.eq(rnd.random() < busy)
            yield
            clocks[0] += 1
            if (yield dut.source.valid) and (yield dut.source.ready):
                d = yield dut.source.data
                got.append(tuple(d >> (32 * i) & 0xFFFFFFFF for i in range(values)))
            if len(got) == len(want):
                break
        for _ in range(20):                        # nothing more
            yield
            if (yield dut.source.valid) and (yield dut.source.ready):
                got.append(None)

    run_simulation(dut, [feed(s, es) for s, es in zip(dut.sinks, inputs)] + [take()])
    return got, clocks[0]


def some_lists(sizes, value):
    """Lists of so many elements, each (value().., some, last); an empty one is one element with some 0."""
    return [[(*value(), 1, int(i == n - 1)) for i in range(n)] if n else [(*value(), 0, 1)] for n in sizes]


rnd = random.Random(9)
word = lambda: rnd.randrange(1 << 32)
a = some_lists([rnd.randrange(6) for _ in range(150)], lambda: (word(), word()))
b = some_lists([rnd.randrange(6) for _ in range(150)], lambda: (word(),))
want = []
for la, lb in zip(a, b):
    n = min(len(la), len(lb))
    for i, (x, y) in enumerate(zip(la, lb)):
        want.append((*x[:2], y[0], x[2] & y[1], int(i == n - 1)))
flat = [sum(a, []), sum(b, [])]
got, _ = lists_bench(Pairs(32, 2, 1), flat, want, 5)
check("pairs: two lists in step, to the end of the shorter one", got == want, f"({len(got)} of {len(want)})")


class BrokenPairs(Pairs):
    """What is left of the longer list is not dropped: must not pass."""
    def __init__(self, lane, k0, k1):
        super().__init__(lane, k0, k1)
        self.comb += self.sinks[0].ready.eq(self.sinks[0].valid & self.sinks[1].valid & self.source.ready)


got, _ = lists_bench(BrokenPairs(32, 2, 1), flat, want, 5)
check("broken pairs are caught", got != want)


class OneInput(Whole):
    def __init__(self, *args):
        super().__init__(*args)
        self.sinks = [self.sink]


# without a last part of one element: the one before it ends the list
for n in (2, 3, 9):
    lists = some_lists([1, 0, n + 1, n, 1, 1] + [rnd.randrange(3 * n + 2) for _ in range(120)], lambda: (word(), word()))
    want = []
    for l in lists:
        l = l[:-1] if len(l) > 1 and len(l) % n == 1 else l
        some = 0 if len(l) == 1 and l[0][2] == 1 and n > 1 else 1
        want += [(*e[:2], e[2] & some, int(i == len(l) - 1)) for i, e in enumerate(l)]
    for busy, gaps in ((0.6, 0.4), (1.1, 0)):
        got, clocks = lists_bench(OneInput(32, 2, n), [sum(lists, [])], want, 4, busy, gaps)
        check(f"whole: lists in parts of {n}, none ends with one alone", got == want, f"({len(got)} of {len(want)}, {clocks} clocks)")
        if gaps == 0:
            check("  one a clock", clocks <= sum(map(len, lists)) + 5)


def again_wants(lists):
    return [(which, *((v & 0xFFFFFFFF for v in e[:2]) if e[2] or not which else (None, None)), *e[2:]) for l in lists for which in (0, 1) for e in l]


def same(got, want):
    # (the values of an empty list's one element are any the second time)
    return len(got) == len(want) and all(g is not None and all(w is None or g_ == w for g_, w in zip(g, w)) for g, w in zip(got, want))


class Sinks(Again):
    def __init__(self, *args):
        super().__init__(*args)
        self.sinks = [self.sink]


for n in (1, 5, 8):
    lists = some_lists([0, n, n, 0, 1] + [rnd.randrange(n + 1) for _ in range(120)], lambda: (rnd.randrange(-(1 << 19), 1 << 19), rnd.randrange(1 << 7)))
    want = again_wants(lists)
    for busy, gaps in ((0.6, 0.4), (1.1, 0), (0.2, 0), (1.1, 0.7)):
        got, clocks = lists_bench(Sinks([(20, True), (7, False)], n), [sum(lists, [])], want, 5, busy, gaps)
        check(f"again: each list of up to {n}, twice", same(got, want), f"({len(got)} of {len(want)}, {clocks} clocks)")
long = some_lists([300, 200], lambda: (rnd.randrange(-(1 << 19), 1 << 19), 3))
got, clocks = lists_bench(Sinks([(20, True), (7, False)], 300), [sum(long, [])], again_wants(long), 5, 1.1, 0)
check("again: an element a clock", same(got, again_wants(long)) and clocks < 1000 + 12, f"({clocks} clocks for 1000)")
# a list longer than n: the first n of it the second time, and the next list whole
over = some_lists([9, 3], lambda: (rnd.randrange(1 << 19), 3))
want = [(0, *e) for e in over[0]] + [(1, *e[:3], int(i == 7)) for i, e in enumerate(over[0][:8])] + again_wants(over[1:])
got, _ = lists_bench(Sinks([(20, True), (7, False)], 8), [sum(over, [])], want, 5)
check("again: a list longer than n does not disturb the next one", same(got, want))
# its memory's kind is the device's to say: the attributes in the Verilog, before the memory of that size alone
asked = []
kind = lambda bits, depth: asked.append((bits, depth)) or {("ram_style", "ultra")}


def text(again):
    again.clock_domains.sys = sys_clock = ClockDomain("sys")
    return str(verilog.convert(again, {sys_clock.clk, sys_clock.rst, *again.sink.flatten(), *again.source.flatten()}))


texts = [text(Again([(20, True), (7, False)], 300, *more)) for more in ((kind,), (lambda bits, depth: (),), ())]
# (LiteX writes the memory's description between the attribute and the memory, or before both)
marked = re.findall(r'\(\* ram_style = "ultra" \*\)\s*(?://[^\n]*\n)*reg (.*?) ', texts[0])
check("again: the device says the memory's kind", asked == [(27, 300)] and marked == ["[26:0]"]
      and "ram_style" not in texts[1] + texts[2], str(asked))


def fork_bench(dut, n):
    rnd = random.Random(11)
    xs = [rnd.randrange(1 << 16) for _ in range(N)]
    got = [[] for _ in range(n)]

    @passive
    def feed():
        for v in xs:
            while rnd.random() < 0.3:
                yield dut.sink.valid.eq(0)
                yield
            yield dut.sink.valid.eq(1)
            yield dut.sink.data.eq(v)
            yield
            while not (yield dut.sink.ready):
                yield
        yield dut.sink.valid.eq(0)

    def take():
        cycles = 0
        while min(len(g) for g in got) < N and cycles < 30 * N:
            for src in dut.sources:
                yield src.ready.eq(rnd.random() < 0.5)
            yield
            cycles += 1
            for g, src in zip(got, dut.sources):
                if (yield src.valid) and (yield src.ready):
                    g.append((yield src.data) & 0xFFFF)

    run_simulation(dut, [feed(), take()])
    return got, xs


got, xs = fork_bench(Fork(32, 1, 3), 3)
check("fork: every element to each output, in order", all(g[:N] == xs for g in got), f"({[len(g) for g in got]})")


class BrokenFork(Fork):
    """The input taken once any output took it: the others miss elements."""
    def __init__(self, lane, k, n):
        super().__init__(lane, k, n)
        self.comb += self.sink.ready.eq(self.sources[0].valid & self.sources[0].ready)


got, xs = fork_bench(BrokenFork(32, 1, 3), 3)
check("a broken fork is caught", not all(g[:N] == xs for g in got))
