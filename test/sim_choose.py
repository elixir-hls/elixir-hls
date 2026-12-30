#!/usr/bin/env python3
"""flat_map over instances (hls_litex.py Choose, elixir-hls EHLS.Calls) in simulation (Migen), no FPGA: steps for three instances of
different arguments, outputs and speeds, offered and taken at random. Each instance must get its arguments once, in order, and only while
no other works; what they give must come out in the steps' order, sign-extended; a step for none gives nothing. Then a stop in the middle,
and a step no clause took, which stays.
usage: test/sim_choose.py  (with LiteX importable)"""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "priv", "backend", "litex"))

from litex.gen import LiteXModule
from migen import ResetInserter, Signal, passive, run_simulation

from hls_litex import Choose, _Wire, called_by_steps

# instance 0: (s16, {u8, u40}) -> s17, one a step; 1: s16 -> s17, three; 2: u8 -> u8, one
CALLS = [dict(places=[0, 1, 2], gives=1), dict(places=[0], gives=3), dict(places=[1], gives=1)]
INS, OUTS = [["s16", ["u8", "u40"]], ["s16"], ["u8"]], ["s17", "s17", "u8"]
NONE, LOST = 3, 4


def check(what, cond, info=""):
    print(("ok  " if cond else "FAIL") + f" {what} {info}")
    if not cond:
        sys.exit(1)


class Top(LiteXModule):
    def __init__(self):
        self.wires = [([_Wire(t) for t in ts], _Wire(o)) for ts, o in zip(INS, OUTS)]
        self.stop = Signal()
        self.dut = ResetInserter()(Choose(64, 32, CALLS, self.wires, 4, 1))
        self.comb += self.dut.reset.eq(self.stop)


def signed(x, bits):
    return x - (1 << bits) if x >> (bits - 1) else x


def args_of(which, v):
    # what instance `which` gets of a step's values {s16, u8, u40}, each input's lanes
    return [[[v[0]], [v[1], v[2]]], [[v[0]]], [[v[1]]]][which]


def given(which, v):
    return [[v[0] - v[1]], [v[0], -v[0], v[0] // 2], [v[1] ^ 255]][which]


def bench(seed, speed, n=300, stop_at=None, lost=False):
    rnd = random.Random(seed)
    top = Top()
    d = top.dut
    steps = [(rnd.choice([0, 1, 2, 2, NONE]), (rnd.randrange(-2**15, 2**15), rnd.randrange(256), rnd.randrange(2**40))) for _ in range(n)]
    if lost:
        steps[n // 2] = (LOST, (1, 2, 3))
    begun, out, state = [], [], dict(at=0, busy=set(), stopped=False)
    now = lambda: speed == 1 or rnd.random() < speed

    def feed():
        while state["at"] < n:
            which, v = steps[state["at"]]
            while not now():
                yield
            word = which | (v[0] & (2**64 - 1)) << 64 | v[1] << 128 | v[2] << 192
            yield d.sink.data.eq(word)
            yield d.sink.valid.eq(1)
            yield
            while not ((yield d.sink.ready) and not (yield top.stop)):
                yield
            state["at"] += 1
            yield d.sink.valid.eq(0)
        for _ in range(100):
            yield

    @passive
    def instance(i):
        ins, w = top.wires[i]
        while True:
            got = [None] * len(ins)
            # the inputs taken in any order, none of them twice
            while None in got and not (yield top.stop):
                for p, s in enumerate(ins):
                    yield s.sink.ready.eq(got[p] is None and now())
                yield
                for p, s in enumerate(ins):
                    if (yield s.sink.valid) and (yield s.sink.ready):
                        if got[p] is not None:
                            check(f"instance {i}: input {p} once a step", False)
                        word = yield s.sink.data
                        lanes = [word >> (s.lane * k) & (2**s.lane - 1) for k in range(len(s.fields))]
                        got[p] = [signed(x, s.lane) if sg else x for x, (_, sg) in zip(lanes, s.fields)]
                        state["busy"].add(i)
                        if len(state["busy"]) > 1:
                            check("one instance at a time", False, state["busy"])
            for s in ins:
                yield s.sink.ready.eq(0)
            if (yield top.stop):
                state["busy"].discard(i)
                yield
                continue
            begun.append((i, got))
            v = [got[0][0], got[1][0] if i == 0 else 0, 0] if i < 2 else [0, got[0][0], 0]
            for y in given(i, v):
                for _ in range(0 if speed == 1 else rnd.randrange(6)):
                    yield
                if (yield top.stop):
                    break
                yield w.source.data.eq(y & (2**w.lane - 1))
                yield w.source.valid.eq(1)
                yield
                while not (yield w.source.ready) and not (yield top.stop):
                    yield
                yield w.source.valid.eq(0)
            state["busy"].discard(i)

    @passive
    def take():
        while True:
            yield d.source.ready.eq(now())
            yield
            if (yield d.source.valid) and (yield d.source.ready):
                out.append(signed((yield d.source.data) & 0xFFFFFFFF, 32))

    @passive
    def stopper():
        for _ in range(stop_at or 0):
            yield
        if stop_at:
            yield top.stop.eq(1)
            for _ in range(20):
                yield
            state["mark"] = (len(begun), len(out), state["at"])
            yield top.stop.eq(0)
        while True:
            yield

    @passive
    def limit():
        for _ in range(60000 if not lost else 4000):
            yield
        state["late"] = True
        state["at"] = n
        while True:
            yield

    def main():
        yield from feed()

    def lost_main():
        for _ in range(12000):
            yield

    gens = [take(), stopper()] + [instance(i) for i in range(3)]
    if lost:
        @passive
        def fed():
            yield from feed()
        run_simulation(top, gens + [fed(), lost_main()])
    else:
        run_simulation(top, gens + [main(), limit()])
    return steps, begun, out, state


def expected(steps):
    calls = [(w, args_of(w, v)) for w, v in steps if w < NONE]
    return calls, [y for w, v in steps if w < NONE for y in given(w, v)]


for seed, speed in enumerate([1, 1, 0.7, 0.4, 0.2]):
    steps, begun, out, state = bench(seed, speed)
    calls, ys = expected(steps)
    check(f"{len(steps)} steps, speed {speed}", begun == calls and out == ys and "late" not in state, f"{len(begun)} calls, {len(out)} elements")

for seed in range(4):
    steps, begun, out, state = bench(10 + seed, 0.6, stop_at=200 + 13 * seed)
    b, o, at = state["mark"]
    # the step offered while it was stopped begins again after it
    calls, ys = expected(steps[at:])
    check("after a stop the next step begins anew", begun[b:] == calls and out[o:] == ys and "late" not in state, f"from step {at}")

steps, begun, out, state = bench(20, 1, n=40, lost=True)
calls, ys = expected(steps[:20])
check("a step no clause took stays", begun == calls and out == ys and state["at"] == 20)

# the instances it calls run while it does, those they call too, and it is stopped once all of them are
ps = [dict(module="M", name=n, stages=st) for n, st in [("a", []), ("b", [dict(calls=[dict(call="M.a")])]), ("run", [dict(), dict(calls=[dict(call="M.b"), dict(call="M.c")])]), ("c", []), ("d", [])]]
own = [Signal() for _ in ps]
on, below = called_by_steps(ps, own)
seen = []


def each():
    for i in range(len(ps)):
        for j, s in enumerate(own):
            yield s.eq(j != i)
        yield
        now = ""
        for x in on:
            now += str((yield x))
        seen.append(now)


top = LiteXModule()
shown = [Signal() for _ in on]
top.comb += [s.eq(x) for s, x in zip(shown, on)]
on = shown
run_simulation(top, each())
check("called instances run while the calling one does", seen == ["01111", "00111", "00001", "11101", "11110"] and below == [[0], [1, 0], [2, 1, 0, 3], [3], [4]], seen)
