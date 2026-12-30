"""The lists of a CPU end, the values beside lists and the lists counted from a value (priv/backend/litex/hls_litex.py ListsIn, Beside, Times), in simulation with random
waits. The bytes are those test/finite_list_beside_test.exs expects of EHLS.__packed_lists__."""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../priv/backend/litex"))
from migen import *
from hls_litex import Beside, ListsIn, Times

failed = False


def check(name, ok, info=""):
    global failed
    print(("ok   " if ok else "FAIL ") + name, info)
    failed |= not ok


def bench(dut, inputs, count, busy=0.6, gaps=0.4, seed=5):
    """The words of each input offered at random; `count` words of the output, any beyond them, and the clocks it took."""
    rnd = random.Random(seed)
    sinks = getattr(dut, "sinks", [dut.sink])
    got, clocks = [], [0]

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
        extra = 0
        while extra < 30 and clocks[0] < 40 * count + 200:
            yield dut.source.ready.eq(rnd.random() < busy)
            yield
            if len(got) < count:
                clocks[0] += 1
            else:
                extra += 1
            if (yield dut.source.valid) and (yield dut.source.ready):
                got.append((yield dut.source.data))

    run_simulation(dut, [feed(s, ws) for s, ws in zip(sinks, inputs)] + [take()])
    return got, clocks[0]


def packed(lists, n):
    """Lists of elements of n bytes, as the CPU sends them."""
    places = (n + 3) // n * n
    return b"".join(len(l).to_bytes(4, "little") + bytes(places - 4) + b"".join(l) for l in lists)


def words(b, n):
    return [int.from_bytes(b[i:i + n], "little") for i in range(0, len(b), n)]


def wanted(lists, n):
    out = []
    for l in lists:
        for i, e in enumerate(l):
            out.append(int.from_bytes(e, "little") | 1 << 8 * n | int(i == len(l) - 1) << 8 * (n + 1))
        if not l:
            out.append(None)
    return out


def same(got, want, n):
    # (what stands in an empty list's element is any)
    return len(got) == len(want) and all(g >> 8 * n == 0x100 if w is None else g == w for g, w in zip(got, want))


# the bytes of the test in Elixir
check("the bytes of three lists", packed([[b"\x01\x00", b"\xfe\xff"], [], [b"\x03\x00"]], 2) ==
      bytes([2, 0, 0, 0, 1, 0, 254, 255, 0, 0, 0, 0, 1, 0, 0, 0, 3, 0]))
check("the bytes of an element of five", packed([[b"\x01\x00\x00\x00\x02"]], 5) == bytes([1, 0, 0, 0, 0, 1, 0, 0, 0, 2]))
check("the bytes of an element of three", packed([[b"\x01\x00\x02"]], 3) == bytes([1, 0, 0, 0, 0, 0, 1, 0, 2]))

rnd = random.Random(9)
for n in (1, 2, 3, 4, 5, 16):
    lists = [[bytes(rnd.randrange(256) for _ in range(n)) for _ in range(k)] for k in [0, 1, 300, 0, 0, 2] + [rnd.randrange(6) for _ in range(60)]]
    want = wanted(lists, n)
    for busy, gaps in ((0.6, 0.4), (1.1, 0), (0.2, 0)):
        got, clocks = bench(ListsIn(n), [words(packed(lists, n), n)], len(want), busy, gaps)
        check(f"lists of elements of {n} bytes", same(got, want, n), f"({len(got)} of {len(want)}, {clocks} clocks)")
        if gaps == 0 and busy > 1:
            check("  an element a clock", clocks <= len(want) + (n + 3) // n * len(lists) + 5)

# a list broken off (the CPU's call timed out): it ends, and the next list is whole
for n in (1, 2, 4, 16):
    dut, got = ListsIn(n), []
    one = [bytes([i + 1] * n) for i in range(6)]
    for cut in range(1, (n + 3) // n + 6):
        dut, got = ListsIn(n), []

        def drive():
            for w in words(packed([one], n), n)[:cut]:
                yield dut.sink.valid.eq(1)
                yield dut.sink.data.eq(w)
                yield
            yield dut.sink.valid.eq(0)
            yield dut.cancelled.eq(1)
            yield
            yield dut.cancelled.eq(0)
            for w in words(packed([one[:2]], n), n):
                yield dut.sink.valid.eq(1)
                yield dut.sink.data.eq(w)
                yield
                while not (yield dut.sink.ready):
                    yield
            yield dut.sink.valid.eq(0)
            for _ in range(5):
                yield

        @passive
        def watch():
            yield dut.source.ready.eq(1)
            while True:
                yield
                if (yield dut.source.valid) and (yield dut.source.ready):
                    got.append((yield dut.source.data))

        run_simulation(dut, [drive(), watch()])
        had = cut - (n + 3) // n
        want = wanted([one], n)[:max(had, 0)] + ([None] if had >= 0 else []) + wanted([one[:2]], n)
        if had >= 0:
            # (what stands beside the end is any)
            ok = len(got) == len(want) and got[had] >> 8 * n == 0x100 and got[:had] + got[had + 1:] == want[:had] + want[had + 1:]
        else:
            ok = got == want
        check(f"a list of elements of {n} bytes broken off after {cut}", ok, f"{len(got)} of {len(want)}" if not ok else "")

# {v, n}: {v, i, some, last} n times
for lane, kv in ((64, 1), (64, 3)):
    values = [(rnd.getrandbits(lane * kv), n) for n in [0, 1, 200, 0, 0, 2] + [rnd.randrange(6) for _ in range(60)]]
    want = [v | i << lane * kv | int(n > 0) << lane * (kv + 1) | int(i >= n - 1) << lane * (kv + 2) for v, n in values for i in range(max(n, 1))]
    for busy, gaps in ((0.6, 0.4), (1.1, 0), (0.2, 0)):
        got, clocks = bench(Times(lane, kv), [[v | n << lane * kv for v, n in values]], len(want), busy, gaps)
        check(f"{kv} value(s) of {lane} bits so many times", got == want, f"({len(got)} of {len(want)}, {clocks} clocks)")
        if gaps == 0 and busy > 1:
            check("  one a clock", clocks <= len(want) + len(values) + 5)

# a value beside its list: {v, x, some, last}, and beside {which, x, some, last}, one for both times
L = 32
join = lambda *vs: sum((v & 0xFFFFFFFF) << L * i for i, v in enumerate(vs))
for twice in (False, True):
    values, elements, want = [], [], []
    for _ in range(150):
        n, v = rnd.randrange(5), (rnd.randrange(1 << 32), rnd.randrange(1 << 32))
        values.append(join(*v))
        for which in ((0, 1) if twice else (None,)):
            for i in range(max(n, 1)):
                e = ((which,) if twice else ()) + (rnd.randrange(1 << 32), int(n > 0), int(i == max(n, 1) - 1))
                elements.append(join(*e))
                want.append(join(*v, *e))
    make = lambda: Beside(L, 2, 4 if twice else 3, 0 if twice else None)
    for busy, gaps in ((0.6, 0.4), (1.1, 0)):
        got, clocks = bench(make(), [values, elements], len(want), busy, gaps)
        check(f"a value beside a list{', twice' if twice else ''}", got == want, f"({len(got)} of {len(want)}, {clocks} clocks)")

    class Broken(Beside):
        """The value taken with every element: must not pass."""
        def __init__(self, *args):
            super().__init__(*args)
            self.comb += self.sinks[0].ready.eq(self.source.valid & self.source.ready)

    got, _ = bench(Broken(L, 2, 4 if twice else 3, 0 if twice else None), [values, elements], len(want))
    check("  a broken one is caught", got != want)

sys.exit(failed)
