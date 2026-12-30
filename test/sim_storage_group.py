#!/usr/bin/env python3
"""Readers and writers of data by its name on engines they share (hls_litex_blocks.py StorageGroup) in simulation (Migen), no FPGA: three
instances with elements of different sizes, one copying lists of `a` to `b`, one two lists at once from `a` and `b` to `a`, one only reading; each step
one of them, the next one begun as soon as its output is there, with lists nobody has read to the end yet. Against the data as Python has it.
Then a stop in the middle, and steps again. On one port to read, and on two of them, each at its own pace.
usage: test/sim_storage_group.py  (with LiteX importable)"""
import os
import random
import sys
from multiprocessing import Pool

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "priv", "backend", "litex"))

from litedram.common import LiteDRAMNativePort
from litex.gen import LiteXModule
from migen import passive, run_simulation

from hls_litex_blocks import ReadLists, SharedPort, StorageGroup, StorageName, WriteLists, end_port

PAGE = 1 << StorageName.PAGE_BYTES
SIZE = 6000


def check(what, cond, info=""):
    print(("ok  " if cond else "FAIL") + f" {what} {info}")
    if not cond:
        sys.exit(1)


class Three(LiteXModule):
    def __init__(self, width, n=1):
        self.rs, self.w = [LiteDRAMNativePort("read", 28, width) for _ in range(n)], LiteDRAMNativePort("write", 28, width)
        for i, r in enumerate(self.rs):
            r.reads = 16
            setattr(self, f"r{i}", r)
        bits, word = StorageName.page_bits(self.w), width // 8
        self.a, self.b = StorageName(bits), StorageName(bits)
        L = 32
        reads = [[ReadLists(self.a, [2], L, word)], [ReadLists(self.a, [2] * 8, L, word), ReadLists(self.b, [1, 2], L, word)], [ReadLists(self.b, [4] * 8, L, word)]]
        writes = [[WriteLists(self.b, [2], L, word)], [WriteLists(self.a, [2] * 8, L, word)], []]
        self.users = list(zip(reads, writes))
        for i, f in enumerate(f for rs, ws in self.users for f in rs + ws):
            setattr(self, f"lists{i}", f)
        ports = [[] for _ in self.rs + [self.w]]

        def port(mode, k):
            its = k % n if mode == "read" else n
            ports[its].append(end_port((self.rs + [self.w])[its]))
            return ports[its][-1]
        self.group = StorageGroup(self.users, port)
        self.engines = {"read": sum(len(p) for p in ports[:n]), "write": len(ports[n])}
        for i, (its, p) in enumerate(zip(self.rs + [self.w], ports)):
            if p:
                setattr(self, f"share{i}", SharedPort(its, p))


def bench(width, latency, seed, n=1):
    rnd = random.Random(seed)
    dut, word = Three(width, n), width // 8
    pages = {"a": 5, "b": 9}
    truth = {n: bytearray(rnd.randrange(256) for _ in range(SIZE)) for n in pages}
    memory = {p * PAGE + i: v for n, p in pages.items() for i, v in enumerate(truth[n])}
    fails, strays = [], []

    @passive
    def ram(port):
        waiting, t = [], 0
        while True:
            yield port.cmd.ready.eq(rnd.random() < 0.8)
            due = bool(waiting) and waiting[0][0] <= t
            if port.mode == "read":
                yield port.rdata.valid.eq(due)
                if due:
                    yield port.rdata.data.eq(waiting.pop(0)[1])
            else:
                yield port.wdata.ready.eq(due)
            yield
            t += 1
            if port.mode == "write" and due and (yield port.wdata.valid):
                at, d, we = waiting.pop(0)[1], (yield port.wdata.data), (yield port.wdata.we)
                memory.update({at + j: d >> 8 * j & 255 for j in range(word) if we >> j & 1})
            if (yield port.cmd.valid) and (yield port.cmd.ready):
                at = word * (yield port.cmd.addr)
                if at // PAGE not in pages.values():
                    strays.append(at)
                waiting.append((t + latency, at if port.mode == "write" else sum(memory.get(at + j, 0) << 8 * j for j in range(word))))

    def offer(sink, items):
        for d in items:
            yield sink.data.eq(d)
            yield sink.valid.eq(1)
            yield
            while not (yield sink.ready):
                yield
            yield sink.valid.eq(0)
            while rnd.random() < 0.2:
                yield

    # what the steps ask of the sinks and the sources, each by a process of its own
    fronts = [f for rs, ws in dut.users for f in rs + ws]
    queues = {id(s): [] for f in fronts for s in getattr(f, "sinks", [f.sink])}
    got = {id(f): [] for f in fronts}

    @passive
    def feed(sink):
        while True:
            if queues[id(sink)]:
                yield from offer(sink, [queues[id(sink)].pop(0)])
            else:
                yield

    @passive
    def take(f):
        while True:
            yield f.source.ready.eq(rnd.random() < 0.7)
            yield
            if (yield f.source.valid) and (yield f.source.ready):
                got[id(f)].append((yield f.source.data))

    def values(f, n, at, count, sizes):
        raw = truth[n]
        out = []
        for i in range(count):
            p, d = (at + i) * sum(sizes), 0
            for j, s in enumerate(sizes):
                d |= int.from_bytes(raw[p:p + s], "little") << 32 * j
                p += s
            out.append(d | 1 << 32 * len(sizes) | int(i == count - 1) << 32 * (len(sizes) + 1))
        return out or [1 << 32 * (len(sizes) + 1)]

    sizes = {id(f): s for f, s in zip(fronts, [[2], [2], [2] * 8, [1, 2], [2] * 8, [4] * 8])}
    names = {id(f): n for f, n in zip(fronts, "ababab")}

    def reading(f):
        n = sum(sizes[id(f)])
        count = rnd.choice([0, 1, 2, rnd.randrange(30)])
        count = min(count, SIZE // n)
        at = rnd.randrange(SIZE // n - count + 1)
        queues[id(f.sink)].append(at | count << 32)
        return f, values(f, names[id(f)], at, count, sizes[id(f)])

    def writing(f):
        s = sizes[id(f)]
        n, count = sum(s), rnd.randrange(20)
        at = rnd.randrange(SIZE // n - count + 1)
        xs = [[rnd.getrandbits(8 * b) for b in s] for _ in range(count)]
        es = [sum(v << 32 * j for j, v in enumerate(x)) | 1 << 32 * len(s) | int(i == count - 1) << 32 * (len(s) + 1) for i, x in enumerate(xs)]
        queues[id(f.sinks[0])].extend(es or [1 << 32 * (len(s) + 1)])
        queues[id(f.sinks[1])].append(at | count << 32)
        return f, count, at * n, b"".join(v.to_bytes(b, "little") for x in xs for v, b in zip(x, s))

    def step():
        """One instance's lists, done once its writer has counted, or without one its lists are there."""
        reads, writes = rnd.choice(dut.users)
        want = [reading(f) for f in reads]
        # (what it writes, only once its lists are read: which comes first is nobody's to say)
        for t in range(20000):
            if all(len(got[id(f)]) >= len(w) for f, w in want):
                break
            yield
        for f, w in want:
            if got[id(f)] != w:
                fails.append(("read", dut.users.index((reads, writes)), len(got[id(f)]), len(w)))
            got[id(f)].clear()
        for f in writes:
            _, count, at, raw = writing(f)
            for t in range(20000):
                if got[id(f)]:
                    break
                yield
            if got[id(f)] != [count]:
                fails.append(("count", got[id(f)], count))
            got[id(f)].clear()
            truth[names[id(f)]][at:at + len(raw)] = raw
            there = bytes(memory.get(pages[names[id(f)]] * PAGE + i, 0) for i in range(SIZE))
            if there != bytes(truth[names[id(f)]]):
                fails.append(("written", count, at))

    out = {}

    def script():
        for n, name in (("a", dut.a), ("b", dut.b)):
            yield from name.page_index.write(0)
            yield from name.page.write(pages[n])
            yield from name.size.write(SIZE)
        for _ in range(14):
            yield from step()
            if fails:
                return
        # two of them ask at once, as when one's reads come after its output: each gets its own
        want = [reading(f) for reads, _ in dut.users for f in reads]
        for _ in range(20000):
            if all(len(got[id(f)]) >= len(w) for f, w in want):
                break
            yield
        for f, w in want:
            if got[id(f)] != w:
                fails.append(("at once", len(got[id(f)]), len(w)))
            got[id(f)].clear()
        out["missed"] = (yield dut.a.missed.status) | (yield dut.b.missed.status)
        # a stop in the middle: all of them, as called_by_steps does
        for reads, _ in dut.users:
            for f in reads:
                queues[id(f.sink)].append(0 | 100 << 32)
        for _ in range(40):
            yield
        for f in fronts:
            yield f.stop.eq(1)
        yield
        yield
        t = 0
        while t < 2000 and (yield dut.a.busy.status) | (yield dut.b.busy.status):
            yield
            t += 1
        for q in queues.values():
            q.clear()
        for f in fronts:
            for s in getattr(f, "sinks", [f.sink]):
                yield s.valid.eq(0)
        for _ in range(40):
            yield
        out["stopped"] = t
        out["halted"] = True

    run_simulation(dut, [script()] + [ram(p) for p in dut.rs + [dut.w]] + [feed(s) for f in fronts for s in getattr(f, "sinks", [f.sink])] + [take(f) for f in fronts])
    return fails, strays, out, dut.engines


def run(case):
    return case, bench(*case)


if __name__ == "__main__":
    cases = [(width, latency, seed) for seed, (width, latency) in enumerate((w, l) for w in (32, 64, 128, 256) for l in (2, 9, 25))]
    cases += [(width, latency, 20 + i, n) for i, (width, latency, n) in enumerate((w, l, n) for w in (32, 256) for l in (2, 25) for n in (2, 3))]
    with Pool() as pool:
        for (width, latency, seed, *n), (fails, strays, out, engines) in pool.imap(run, cases):
            name = f"words of {width} bits, a memory of {latency} clocks, {(n or [1])[0]} port(s) to read, {seed}:"
            check(f"{name} engines as the one with the most", engines == {"read": 2, "write": 1}, engines)
            check(f"{name} every list and every byte", not fails, fails[:3])
            check(f"{name} nothing outside the pages, nothing missed", not strays and out["missed"] == 0, strays[:3])
            check(f"{name} stopped", out["stopped"] < 200, out["stopped"])
    print("OK")
