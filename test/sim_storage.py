#!/usr/bin/env python3
"""read(ranges, name)'s block (hls_litex_blocks.py StorageRead) in simulation (Migen), no FPGA: ranges offered at random, a
memory that answers late and at random, an output taken at random. Every range must give its list: over pages that lie apart, one
after the other, none, beyond the data; nothing outside the pages read. Then the data changed, and a stop in the middle. Then a whole instance of it with its CPU ends.
usage: test/sim_storage.py  (with LiteX importable)"""
import os
import random
import sys
from multiprocessing import Pool

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "priv", "backend", "litex"))

from litedram.common import LiteDRAMNativePort
from migen import passive, run_simulation

from hls_litex_blocks import StorageAlone, StorageName

PW = StorageName.PAGE_BYTES - 2      # a page, in bits of the number of 32 of its bits


def check(what, cond, info=""):
    print(("ok  " if cond else "FAIL") + f" {what} {info}")
    if not cond:
        sys.exit(1)


def content(page, low):
    """The word in the memory: its place in the data, so that a wrong page shows."""
    return (page * 0x9E3779B1 + low * 0x01000193 + 5) & 0xFFFFFFFF


def bench(sizes, lane, seed, speed, width=32):
    rnd = random.Random(seed)
    parts = width // 32                                  # of 32 bits, in a word of the port
    port = LiteDRAMNativePort("read", 36 - parts.bit_length() + 1, width)
    port.reads = 16
    dut = StorageAlone(port, "read", sizes, lane)
    n = sum(sizes)
    places = [77, 5, 1000]                              # the pages' numbers in the memory
    size = (8 * (1 << PW) + 160) // n                    # elements: two pages and some
    asked = []
    edge = (4 << PW) // n

    def element(i, places):
        words = range(i * n // 4, (i * n + n + 3) // 4)
        raw = sum(content(places[w >> PW], w & ((1 << PW) - 1)) << (32 * j) for j, w in enumerate(words))
        raw, out = raw >> (8 * (i * n % 4)), []
        for s in sizes:
            out.append(raw & ((1 << 8 * s) - 1))
            raw >>= 8 * s
        return out

    def wanted(ranges, places, size):
        out = []
        for at, count in ranges:
            if count == 0:
                out.append(([0] * len(sizes), 0, 1))
            for i in range(count):
                out.append((element(at + i, places) if at + i < size else [0] * len(sizes), 1, int(i == count - 1)))
        return out

    @passive
    def memory():
        waiting, t = [], 0
        while True:
            yield port.cmd.ready.eq(speed == 1 or rnd.random() < speed)
            give = waiting and waiting[0][0] <= t and (speed == 1 or rnd.random() < speed)
            yield port.rdata.valid.eq(bool(give))
            if give:
                yield port.rdata.data.eq(waiting[0][1])
            yield
            t += 1
            if give:
                assert (yield port.rdata.ready)
                waiting.pop(0)
            if (yield port.cmd.valid) and (yield port.cmd.ready):
                a = parts * (yield port.cmd.addr)
                asked.append(a >> PW)
                waiting.append((t + 9, sum(content(a >> PW, (a & ((1 << PW) - 1)) + j) << (32 * j) for j in range(parts))))

    def load(places, size, over=0):
        yield from dut.hold.write(1)
        while (yield dut.busy.status):
            yield
        for i, p in enumerate(places):
            yield from dut.page_index.write(i)
            yield from dut.page.write(p)
        yield from dut.size.write(size * n + over)
        yield from dut.hold.write(0)

    @passive
    def feed(ranges):
        for at, count in ranges:
            while speed != 1 and rnd.random() < 0.3:
                yield
            yield dut.sink.data.eq(at | count << 32)
            yield dut.sink.valid.eq(1)
            yield
            while not (yield dut.sink.ready):
                yield
            yield dut.sink.valid.eq(0)

    def take(n, got, clocks=None):
        t = 0
        while len(got) < n and t < 200 * n + 5000:
            yield dut.source.ready.eq(speed == 1 or rnd.random() < 0.6)
            yield
            t += 1
            if (yield dut.source.valid) and (yield dut.source.ready):
                d = yield dut.source.data
                v = [d >> (lane * i) & ((1 << lane) - 1) for i in range(len(sizes) + 2)]
                got.append((v[:-2], v[-2], v[-1]))
                if clocks is not None:
                    clocks.append(t)
        yield dut.source.ready.eq(0)

    results = {}

    def main():
        # nothing loaded: zeros, and said
        got = []
        yield dut.sink.data.eq(3 | 2 << 32)
        yield dut.sink.valid.eq(1)
        yield
        while not (yield dut.sink.ready):
            yield
        yield dut.sink.valid.eq(0)
        yield from take(2, got)
        results["empty"] = (got, [([0] * len(sizes), 1, 0), ([0] * len(sizes), 1, 1)], (yield dut.missed.status), list(asked))
        yield from load(places, size)
        ranges = [(0, 3), (3, 1), (edge - 2, 5), (0, 0), (2 * edge - 3, 7), (7, 2), (0, 0), (0, 0), (size - 2, 2)]
        ranges += [(rnd.randrange(size - 30), rnd.randrange(30)) for _ in range(40)]
        results["plan"] = ranges

    # the ranges to feed
    queue = []

    @passive
    def feeder():
        while True:
            if queue:
                yield from feed([queue.pop(0)])
            else:
                yield

    def script():
        yield from main()
        plan = results["plan"]
        queue.extend(plan)
        want, got = wanted(plan, places, size), []
        yield from take(len(want), got)
        results["ranges"] = (got, want, (yield dut.missed.status))
        # one long range, how many clocks a word
        long, clocks, got = [(5, 300)], [], []
        queue.extend(long)
        yield from take(300, got, clocks)
        results["long"] = (got, wanted(long, places, size), (clocks[-1] - clocks[0]) / (299 * max(n / (4 * parts), 1)))
        beyond = [(size - 2, 5), (size + 9, 2), (0xFFFFFFFF, 3), (1, 2)]
        queue.extend(beyond)
        want, got = wanted(beyond, places, size), []
        yield from take(len(want), got)
        results["beyond"] = (got, want, (yield dut.missed.status))
        # other data, smaller, its end within an element: that one is none
        yield from load([9], 50, rnd.randrange(1, n) if n > 1 else 0)
        results["cleared"] = yield dut.missed.status
        queue.extend([(48, 3), (0, 4)])
        want, got = wanted([(48, 3), (0, 4)], [9], 50), []
        yield from take(len(want), got)
        results["other"] = (got, want)
        # a stop in the middle of a long range nobody takes
        queue.append((0, 45))
        got = []
        yield from take(7, got)
        for _ in range(30):
            yield
        yield dut.stop.eq(1)
        yield
        t = 0
        while (yield dut.engaged) and t < 2000:
            yield
            t += 1
        for _ in range(3):
            yield
        results["stopped"] = t
        yield dut.stop.eq(0)
        queue.append((10, 5))
        want, got = wanted([(10, 5)], [9], 50), []
        yield from take(5, got)
        for _ in range(60):
            yield
        results["after"] = (got, want, (yield dut.source.valid), (yield dut.busy.status))

    run_simulation(dut, [script(), feeder(), memory()])
    return results, asked, places


def run(case):
    return case, bench(*case)


CASES = [(sizes, lane, 20 + 2 * i + (width == 64), speed, width) for width in (64, 128, 256) for i, (sizes, lane, speed) in enumerate(
    [([1] * 16, 32, 1), ([1] * 16, 32, 0.6), ([2], 32, 1), ([2], 32, 0.6), ([1], 32, 0.6), ([4] * 8, 32, 1), ([4] * 8, 32, 0.6),
     ([4] * 3, 32, 1), ([4] * 3, 32, 0.6), ([1, 2], 32, 1), ([1, 2], 32, 0.6), ([8, 1], 64, 0.5)])]
CASES += [([4], 32, 1, 0.6), ([1] * 16, 32, 2, 0.6), ([2, 1, 1, 8], 64, 3, 0.5), ([4], 32, 4, 1), ([1] * 16, 32, 5, 1),
         ([1], 32, 6, 0.6), ([1], 32, 7, 1), ([2], 32, 8, 1), ([1, 2], 32, 9, 0.6), ([2, 1, 2], 32, 10, 1), ([8, 1], 64, 11, 0.5)]


def instance(width=None, ports=None):
    """A whole instance of it (hls_litex.HWStream): ranges from the CPU's end, the lists' elements to the other, both and the
    reads on one port, or the reads on one of `width` bits of the SoC's, the first of a list of `ports` if given; stopped while the output waits, then used again."""
    import hls_litex

    class StandIn:
        pass

    shared, parts = {}, (width or 32) // 32

    def get_port(name, mode, data_width):
        assert name not in shared, "one port each"
        shared[name] = LiteDRAMNativePort(mode, 36 - (data_width // 32).bit_length() + 1, data_width)
        return shared[name]

    soc = StandIn()
    soc.platform, soc.add_constant, soc.sdram, soc.sdram.crossbar = None, lambda *_: None, StandIn(), StandIn()
    soc.sdram.crossbar.get_port = lambda mode, data_width: get_port(mode, mode, data_width)
    if width:
        soc.sdram.storage = StandIn()
        soc.sdram.storage.get_port = lambda mode: get_port("storage", mode, width)
        if ports:
            soc.sdram.storage = [soc.sdram.storage] + [StandIn() for _ in range(ports - 1)]       # (not asked for any)
    bit = [1, False]
    p = {"module": "M", "name": "f", "stages": [{"block": "hw__read", "args": ["data"], "fields": [[8, True], [8, False], [16, True], bit, bit], "reader": 0}],
         "links": [], "inputs": [{"name": "ranges", "type": ["u32", "u32"], "to": 0, "port": 0}],
         "output_type": ["s8", "u8", "s16", "u1", "u1"], "output": {"buffer": 0, "overflow": "wait"},
         "ends": [{"name": "ranges", "dir": "in", "index": 0}, {"name": "out", "dir": "out", "index": 1}]}
    platform = StandIn()
    platform.add_source = lambda *_: None
    dut = hls_litex.HWStream(platform, soc, [], [p])
    names = [c.name for c in dut.get_csrs()]
    check(f"instance, {width}: the data's registers once, by the name's number (EHLS.Nerves.Map)",
          [x for x in names if x.endswith("page_index")] == ["read0_page_index"] and len(set(names)) == len(names), names)
    pipe, enable = dut.pipe0, dut.pipe_enable.storage
    ein, eout, reader, reads = pipe.ends[0][1], pipe.ends[1][1], dut.read0, pipe.reads[0]
    check(f"instance, reads on {width or 'the shared 32'} bits: its ports", set(shared) == {"read", "write"} | ({"storage"} if width else set()))
    words = {(3 << PW) + i: content(0, i) for i in range(100 + parts)}
    out_at, in_at = 1 << 12, 1 << 13

    @passive
    def memory(mode):
        prt, waiting, writes, t = shared[mode], [], [], 0
        yield prt.cmd.ready.eq(1)
        while True:
            due = bool(waiting) and waiting[0][0] <= t
            if mode != "write":
                yield prt.rdata.valid.eq(due)
                if due:
                    n = prt.data_width // 32
                    at = n * waiting.pop(0)[1]
                    yield prt.rdata.data.eq(sum(words[at + j] << 32 * j for j in range(n)))
            else:
                yield prt.wdata.ready.eq(due)
            yield
            t += 1
            if mode == "write" and due:
                words[waiting.pop(0)[1]] = yield prt.wdata.data
            if (yield prt.cmd.valid):
                waiting.append((t + 6, (yield prt.cmd.addr)))

    def start(end, base, size):
        yield end._base.storage.eq(4 * base)
        yield end._length.storage.eq((size + 3) // 4 * 4 | -size % 4)
        yield end._enable.storage.eq(1)
        yield
        yield

    def finish(end):
        for _ in range(3000):
            if (yield end.finished.status):
                break
            yield
        else:
            check(f"instance, {width}: the transfer ends", False)
        yield end._enable.storage.eq(0)
        yield
        yield

    def call(ranges, n):
        for i, w in enumerate(x for r in ranges for x in r):
            words[in_at + i] = w
        yield from start(eout, out_at, 6 * n)
        yield from start(ein, in_at, 8 * len(ranges))
        yield from finish(eout)
        yield from finish(ein)
        raw = b"".join(words[out_at + i].to_bytes(4, "little") for i in range((6 * n + 3) // 4))
        return [(int.from_bytes(raw[6 * i:6 * i + 4], "little"), raw[6 * i + 4], raw[6 * i + 5]) for i in range(n)]

    def script():
        yield from reader.page_index.write(0)
        yield from reader.page.write(3)
        yield from reader.size.write(400)
        got = yield from call([(5, 3), (0, 0), (98, 3)], 7)
        w = lambda i: content(0, i)
        check(f"instance, {width}: a list for each range", got == [(w(5), 1, 0), (w(6), 1, 0), (w(7), 1, 1), (0, 0, 1), (w(98), 1, 0), (w(99), 1, 0), (0, 1, 1)], got)
        # 60 elements nobody takes, then stop
        words[in_at], words[in_at + 1] = 0, 60
        yield from start(ein, in_at, 8)
        for _ in range(100):
            yield
        yield ein._enable.storage.eq(0)
        yield enable.eq(0)
        for _ in range(100):
            yield
        check(f"instance, {width}: stopped, nothing on its way", not (yield reads.engaged) and (yield pipe._reset) and not (yield reader.busy.status))
        yield enable.eq(1)
        yield
        got = yield from call([(1, 2)], 2)
        check(f"instance, {width}: started again, nothing left of before", got == [(w(1), 1, 0), (w(2), 1, 1)], got)

    run_simulation(dut, [script()] + [memory(mode) for mode in shared])


if __name__ == "__main__":
    for width in (None, 64, 128, 256):
        instance(width)
    instance(128, 2)
    with Pool(len(CASES)) as pool:
        results = pool.map(run, CASES)
    for (sizes, lane, seed, speed, *width), (r, asked, places) in results:
        name = f"{len(sizes)} value(s) of {sum(sizes)} bytes, words of {(width or [32])[0]} bits, memory {speed}:"
        word = (width or [32])[0] // 8
        got, want, missed, reads = r["empty"]
        check(f"{name} nothing loaded gives zeros, reads nothing, and says so", got == want and missed == 1 and reads == [])
        got, want, missed = r["ranges"]
        check(f"{name} every range its list, over pages apart", got == want and missed == 0, f"({len(got)} of {len(want)})")
        got, want, rate = r["long"]
        check(f"{name} a long range", got == want, f"{rate:.2f} clocks a word")
        if speed == 1:
            check(f"{name} a word, or an element, a clock", rate < (1.1 if word % sum(sizes) == 0 or sum(sizes) % word == 0 else 1.4), f"{rate:.2f}")
        got, want, missed = r["beyond"]
        check(f"{name} beyond the data: zeros, and said", got == want and missed == 1)
        got, want = r["other"]
        check(f"{name} other data in its place", got == want and r["cleared"] == 0)
        got, want, valid, busy = r["after"]
        check(f"{name} stopped in the middle, then right again", got == want and r["stopped"] < 2000 and not valid and not busy, f"({r['stopped']} clocks)")
        check(f"{name} no other page read", set(asked) <= set(places + [9]))
    print("OK")
