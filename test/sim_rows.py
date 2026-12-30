"""A list in parts, each with an element of a second list, then the places (priv/backend/litex/hls_litex.py Rows), in simulation with
random waits, against what Elixir's chunk_every and zip_reduce do with the lists."""
import multiprocessing
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../priv/backend/litex"))
from migen import *
from hls_litex import Rows

failed = False
L = 32
rnd = random.Random(7)


def check(name, ok, info=""):
    global failed
    print(("ok   " if ok else "FAIL ") + name, info, flush=True)
    failed |= not ok


def tokens(xs, k):
    """A list as {x.., some, last}."""
    every = [(*x, 1, int(i == len(xs) - 1)) for i, x in enumerate(xs)] or [(*[0] * k, 0, 1)]
    return [sum(v << L * i for i, v in enumerate(t)) for t in every]


def wanted(xs, ps, n):
    """[(which, x, p, row, place, first)] of the elements there, what stands beside one that is not there None"""
    parts = [xs[i:i + n] for i in range(0, len(xs), n)]
    out = []
    for r in range(max(len(parts), len(ps))):
        part, p = parts[r] if r < len(parts) else [], ps[r] if r < len(ps) else None
        both = bool(part) and p is not None
        for i, x in enumerate(part):
            out.append((0, x, p if both and i == 0 else None, int(both), i if both else None, int(r == 0) if both else None))
        if not part:
            out.append((0, None, p, 0, None, None))
    used = min(len(parts), len(ps))
    size = len(parts[used - 1]) if used else n
    return out + [(1, None, None, 0, i, int(used == 0), int(i == size - 1)) for i in range(size)]


def run(make, given, cases, bits, busy=0.6, gaps=0.4, count=None):
    dut, got, clocks = make(), [], [0]
    inputs = [[t for xs, _, _ in cases for t in tokens(xs, 1)], [t for _, ps, _ in cases for t in tokens(ps, 2)]] + ([[n for _, _, n in cases]] if given else [])
    count = count or sum(len(wanted(*c)) for c in cases)

    @passive
    def feed(sink, words):
        for w in words:
            while rnd.random() < gaps:
                yield sink.valid.eq(0)
                yield
            yield sink.valid.eq(1)
            yield sink.data.eq(w)
            yield
            while not (yield sink.ready):
                yield
        yield sink.valid.eq(0)

    def take():
        after = 0
        while after < 20 and clocks[0] < 12 * count + 300:
            after += len(got) >= count
            yield dut.source.ready.eq(rnd.random() < busy)
            yield
            clocks[0] += len(got) < count
            if (yield dut.source.valid) and (yield dut.source.ready):
                d = yield dut.source.data
                v = [d >> L * i & 0xFFFFFFFF for i in range(11 + given)]
                which, n = v[0], v[1] if given else None
                x, p0, p1, some_x, some_p, row, place, first, last = v[1 + given:10 + given]
                if which or some_x or some_p:
                    got.append((which, (x,) if some_x else None, (p0, p1) if some_p else None, row, place if which or row else None,
                                first if which or row else None, *([last] if which else [])))
                elif last:
                    got.append("an end")

    run_simulation(dut, [feed(s, ws) for s, ws in zip(dut.sinks, inputs)] + [take()])
    return got, [t for c in cases for t in wanted(*c)] if all(n for _, _, n in cases) else None, clocks[0]


word = lambda: rnd.randrange(1 << 32)


def one(size, bits):
    cases = []
    for _ in range(40):
        n = size or rnd.randrange(1, 1 << bits)
        rows = rnd.randrange(5)
        nx = max(rows * n - rnd.choice((0, 0, rnd.randrange(n))), 0)
        cases.append(([(word(),) for _ in range(nx)], [(word(), word()) for _ in range(max(rows + rnd.randrange(-2, 3), 0))], n))
    make = lambda: Rows(L, 1, 2, size, bits)
    for busy, gaps in ((0.6, 0.4), (1.1, 0)):
        got, want, clocks = run(make, size is None, cases, bits, busy, gaps)
        # (one more for an empty list, which gives a place and no element)
        empty = sum(not xs or not ps for xs, ps, _ in cases)
        fast = busy < 1 or clocks <= len(want) + empty + 20
        check(f"parts of {size or f'up to {(1 << bits) - 1}'}", got == want and fast, f"({len(got)} of {len(want)}, {clocks} clocks)")

    # a size of 0, which Elixir refuses: as 1, and the next lists are right
    if size is None:
        got, want, _ = run(make, True, [([], [], 1), ([(3,)], [(4, 5)], 1), *cases[:5]], bits)
        zero = Rows(L, 1, 2, None, bits)
        inputs = [([], [], 0), ([(3,)], [(4, 5)], 0), *cases[:5]]
        check("  a size of 0", got == want and run(lambda: zero, True, inputs, bits, count=len(want))[0] == want)

    # a broken one is caught: the second list's element taken with each of the first's
    if size != 1 and bits > 1:
        dut = make()
        dut.comb += dut.sinks[1].ready.eq(dut.sinks[0].ready)
        got, want, _ = run(lambda: dut, size is None, cases, bits)
        check("  a broken one is caught", got != want)
    return failed


if __name__ == "__main__":
    # (a process each: a simulation takes long)
    with multiprocessing.Pool(3) as pool:
        sys.exit(any(pool.starmap(one, ((None, 4), (None, 1), (1, 1), (5, 3), (8, 3)), chunksize=1)))
