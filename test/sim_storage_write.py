#!/usr/bin/env python3
"""write(lists, ranges, name)'s block (hls_litex_blocks.py StorageWrite) in simulation (Migen), no FPGA: lists and ranges offered at random,
a memory that takes words at random and has them late. Every element must be in its place by the time the count comes, and no other byte
changed: over pages that lie apart, lists longer and shorter than their ranges, none, beyond the data, a list over several ranges; no address outside the pages. Then a
stop in the middle.
usage: test/sim_storage_write.py  (with LiteX importable)"""
import os
import random
import sys
from multiprocessing import Pool

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "priv", "backend", "litex"))

from litedram.common import LiteDRAMNativePort
from litex.gen import LiteXModule
from migen import Signal, passive, run_simulation

from hls_litex_blocks import SharedPort, StorageAlone, StorageName, end_port

PAGE = 1 << StorageName.PAGE_BYTES
PLACES = [77, 5, 1000]                 # the pages' numbers in the memory


def check(what, cond, info=""):
    print(("ok  " if cond else "FAIL") + f" {what} {info}")
    if not cond:
        sys.exit(1)


class Shared(LiteXModule):
    """The block on a port with another writer, a word there only once `written` says so (as an AXI port); or alone on a port whose words
    are there once taken."""
    def __init__(self, port, sizes, lane, confirmed, several):
        self.mine = end_port(port) if confirmed else port
        self.w = StorageAlone(self.mine, "write", sizes, lane, **({"several": True} if several else {}))
        if confirmed:
            self.other = end_port(port)
            self.other.writing = Signal()
            self.shared = SharedPort(port, [self.other, self.mine])


def bench(sizes, lane, seed, speed, width, confirmed, several=False):
    rnd = random.Random(seed)
    n, word = sum(sizes), width // 8
    port = LiteDRAMNativePort("write", 36 - (width // 32).bit_length() + 1, width)
    if confirmed:
        port.written, port.writes = Signal(), 16
    dut = Shared(port, sizes, lane, confirmed, several)
    w = dut.w
    size = (2 * PAGE + 160) // n           # elements: two pages and some
    memory, asked = {}, []                 # byte's number -> byte written; the pages asked for
    other = 3 << 21                        # where the other writer writes

    @passive
    def ram():
        cmds, late, t = [], [], 0
        while True:
            yield port.cmd.ready.eq(speed == 1 or rnd.random() < speed)
            yield port.wdata.ready.eq(bool(cmds) and (speed == 1 or rnd.random() < speed))
            if confirmed:
                due = bool(late) and late[0][0] <= t
                yield port.written.eq(due)
                if due:
                    for at, b in late.pop(0)[1]:
                        memory[at] = b
            yield
            t += 1
            if (yield port.wdata.ready):
                # (data is held from its command on)
                if (yield port.wdata.valid):
                    a, d, we = cmds.pop(0), (yield port.wdata.data), (yield port.wdata.we)
                    bs = [(a * word + i, d >> 8 * i & 255) for i in range(word) if we >> i & 1]
                    if confirmed:
                        late.append((t + 12, bs))
                    else:
                        memory.update(bs)
            if (yield port.cmd.valid) and (yield port.cmd.ready):
                a = yield port.cmd.addr
                if a * word // PAGE != 3:
                    asked.append(a * word // PAGE)
                cmds.append(a)

    @passive
    def another():
        i = 0
        while confirmed:
            yield dut.other.cmd.valid.eq(1)
            yield dut.other.cmd.we.eq(1)
            yield dut.other.cmd.addr.eq(other // word + i % 64)
            yield
            while not (yield dut.other.cmd.ready):
                yield
            yield dut.other.cmd.valid.eq(0)
            yield dut.other.wdata.valid.eq(1)
            yield dut.other.wdata.we.eq(1)
            yield
            while not (yield dut.other.wdata.ready):
                yield
            yield dut.other.wdata.valid.eq(0)
            for _ in range(rnd.randrange(9)):
                yield
            i += 1

    lists, ranges = [], []

    def offer(sink, queue, data):
        while True:
            if not queue:
                yield
                continue
            yield sink.data.eq(data(queue.pop(0)))
            yield sink.valid.eq(1)
            yield
            while not (yield sink.ready):
                yield
            yield sink.valid.eq(0)
            while speed != 1 and rnd.random() < 0.3:
                yield

    def element(e):
        values, some, last = e
        junk = lambda bits: rnd.getrandbits(bits) if bits else 0        # (above a value's bytes: anything)
        d = 0
        for i, (v, s) in enumerate(zip(values, sizes)):
            d |= (v | junk(lane - 8 * s) << 8 * s) << lane * i
        return d | some << lane * len(sizes) | last << lane * (len(sizes) + 1)

    def new():
        return [rnd.getrandbits(8 * s) for s in sizes]

    def give(at, count, length, empty_end=False):
        xs = [new() for _ in range(length)]
        es = [(x, 1, int(i == length - 1 and not empty_end)) for i, x in enumerate(xs)]
        lists.extend(es + ([([0] * len(sizes), 0, 1)] if empty_end or length == 0 else []))
        # (`count` a list of further ranges {at, count}: the list goes on from one into the next)
        parts = [(at, count)] if isinstance(count, int) else [at, *count] if at else []
        if several:
            ranges.extend([(a, c, 1, int(i == len(parts) - 1)) for i, (a, c) in enumerate(parts)] or [(rnd.getrandbits(8), rnd.getrandbits(8), 0, 1)])
        else:
            ranges.append((at, count))
        want, done = {}, 0
        for a, c in parts:
            for i, x in enumerate(xs[:c][:max(size - a, 0)]):
                done += 1
                raw = b"".join(v.to_bytes(s, "little") for v, s in zip(x, sizes))
                for j, b in enumerate(raw):
                    byte = (a + i) * n + j
                    want[PLACES[byte // PAGE] * PAGE + byte % PAGE] = b
            xs = xs[c:]
        return done, want

    out = {"clocks": 0}

    def count_of(limit=20000):
        t = 0
        while t < limit:
            yield w.source.ready.eq(speed == 1 or rnd.random() < 0.6)
            yield
            t += 1
            if (yield w.source.valid):
                # there already, whether taken or not
                there = {a: b for a, b in memory.items() if a // PAGE != 3}
                got = yield w.source.data
                while not (yield w.source.ready):
                    yield w.source.ready.eq(1)
                    yield
                yield w.source.ready.eq(0)
                out["clocks"] = t
                return got, there
        return None, None

    fails = []

    def expect(what, plans, missed):
        yield from w.size.write(size * n)      # clears missed
        givens = [give(*p) for p in plans]
        for p, (fits, want) in zip(plans, givens):
            truth.update(want)
            got, there = yield from count_of()
            # (the lists after it have not begun: one after the other)
            if got != fits or there != truth:
                fails.append((what, p, got, fits, None if there is None else len(set(there.items()) ^ set(truth.items()))))
                return
        yield
        if (yield w.missed.status) != missed:
            fails.append((what, "missed", (yield w.missed.status)))

    truth = {}

    def script():
        for i, p in enumerate(PLACES):
            yield from w.page_index.write(i)
            yield from w.page.write(p)
        edge = PAGE // n
        plans = [(0, 3, 3), (3, 1, 1), (edge - 2, 5, 5), (0, 0, 0), (2 * edge - 3, 7, 7), (7, 2, 2), (7, 2, 2), (5, 0, 0), (size - 2, 2, 2), (4, 3, 3, True)]
        plans += [(at, c, c) for at, c in ((rnd.randrange(size - 30), rnd.randrange(30)) for _ in range(12))]
        yield from expect("as long as their ranges", plans, 0)
        yield from expect("long", [(5, 120, 120)], 0)
        out["rate"] = out["clocks"] / max(120, 120 * n / word)
        yield from expect("longer", [(9, 2, 5), (20, 3, 3)], 1)
        yield from expect("shorter", [(30, 5, 2), (40, 5, 0), (50, 1, 1)], 1)
        yield from expect("beyond", [(size - 2, 5, 5), (size, 1, 1), (size + 9, 2, 2), (0xFFFFFFFF, 3, 3), (1, 2, 2)], 1)
        if several:
            def split(k, length, near=size - 40):
                """A list of `length` over k ranges, some of none, that do not meet."""
                cuts = sorted(rnd.randrange(length + 1) for _ in range(k - 1))
                counts = [b - a for a, b in zip([0, *cuts], [*cuts, length])]
                at, out = rnd.randrange(near - length - 10 * k), []
                for c in counts:
                    out.append((at, c))
                    at += c + rnd.choice((0, 1, rnd.randrange(8)))
                rnd.shuffle(out)
                return out[0], out[1:], length

            plans = [split(rnd.randrange(1, 7), rnd.randrange(60)) for _ in range(25)] + [((9, 0), [(30, 0)], 0), (None, [], 0), ((3, 1), [(5, 1), (7, 1), (9, 1)], 4), ((3, 1), [(5, 4)], 5, False)]
            plans += [((edge - 3, 5), [(2 * edge - 1, 3), (0, 2)], 10), ((0, 100), [(200, 100)], 200)]
            yield from expect("over several ranges", plans, 0)
            yield from expect("over several, longer", [((9, 2), [(20, 3)], 9), ((40, 1), [], 1)], 1)
            yield from expect("over several, shorter", [((9, 4), [(20, 3), (30, 2)], 2), ((40, 2), [(50, 2)], 4)], 1)
            yield from expect("over several, ended with the first", [((9, 4), [(20, 3)], 4), ((40, 2), [(50, 2)], 0), ((60, 2), [(50, 2)], 4)], 1)
            yield from expect("over several, beyond", [((size - 1, 3), [(20, 3)], 6), ((40, 2), [(50, 2)], 4)], 1)
        # hold: no range taken
        yield from w.hold.write(1)
        late = give(60, 2, 2)
        for _ in range(60):
            yield
        if (yield w.busy.status) or (yield w.source.valid):
            fails.append(("held", "busy"))
        yield from w.hold.write(0)
        got, there = yield from count_of()
        truth.update(late[1])
        if got != late[0] or there != truth:
            fails.append(("held", got))
        # a stop in the middle of a long list
        give(*(((100, 20), [(130, 180)], 200) if several else (100, 200, 200)))
        for _ in range(70):
            yield
        yield w.stop.eq(1)
        yield
        yield
        t = 0
        while (yield w.engaged) and t < 2000:
            yield
            t += 1
        out["stopped"] = t
        before = len(memory), len(asked)
        for _ in range(60):
            yield
        if t == 2000 or (len(memory), len(asked)) != before or (yield w.source.valid) or (yield w.busy.status):
            fails.append(("stopped", t))
        lists.clear()
        for s in w.sinks:                  # (the links' contents go too: their reset)
            yield s.valid.eq(0)
        out["halt"] = True

    run_simulation(dut, [script(), passive(lambda: offer(w.sinks[0], lists, element))(), passive(lambda: offer(w.sinks[1], ranges, lambda r: sum(v << 32 * i for i, v in enumerate(r))))(), ram(), another()])
    return fails, out, sorted(set(asked) - set(PLACES))


def instance(width=None, wide=False, counted=False, joined=False):
    """A whole instance (hls_litex.HWStream): lists read by one block, written elsewhere by the other, their ranges and the counts at CPU
    ends, on the CPU ends' ports of 32 bits or on two of `width` bits of the SoC's; stopped in the middle, then used again. `wide`: an element is one value of 64 bits.
    `counted`: a list of ranges for each list, made in the circuit from {at, n}: {at, 0}, {at, 1} .. {at, n - 1}.
    `joined`: the list read twice, side by side, and a kernel of wires taking the second's values: no register from the reads to it."""
    import hls_litex

    class StandIn:
        pass

    shared = {}

    def get_port(name, mode, data_width):
        assert name not in shared, "one port each"
        shared[name] = LiteDRAMNativePort(mode, 36 - (data_width // 32).bit_length() + 1, data_width)
        return shared[name]

    soc = StandIn()
    soc.platform, soc.add_constant, soc.sdram, soc.sdram.crossbar = None, lambda *_: None, StandIn(), StandIn()
    soc.sdram.crossbar.get_port = lambda mode, data_width: get_port(mode, mode, data_width)
    if width:
        soc.sdram.storage = StandIn()
        soc.sdram.storage.get_port = lambda mode: get_port("storage " + mode, mode, width)
    element, bit = [[64, True]] if wide else [[8, True], [8, False], [16, True]], [1, False]
    n = 8 if wide else 4
    p = {"module": "M", "name": "f", "links": [{"from": 0, "to": 1}],
         "stages": [{"block": "hw__read", "args": ["data"], "fields": element + [bit, bit], "reader": 0},
                    {"block": "hw__write", "args": ["there"], "element": element, "fields": [[32, False]], "reader": 1}],
         "inputs": [{"name": "xs", "type": ["u32", "u32"], "to": 0, "port": 0}, {"name": "to", "type": ["u32", "u32"], "to": 1, "port": 1}],
         "output_type": ["u32"], "output": {"buffer": 0, "overflow": "wait"},
         "ends": [{"name": "xs", "dir": "in", "index": 0}, {"name": "to", "dir": "in", "index": 1}, {"name": "out", "dir": "out", "index": 2}]}
    if counted:
        count = [32, False], [33, False], bit, bit
        p["stages"] = [p["stages"][0], {"block": "hw__times", "args": [64, 1], "fields": list(count)}, {**p["stages"][1], "several": True}]
        p["links"] = [{"from": 0, "to": 2}, {"from": 1, "to": 2, "port": 1}]
        p["inputs"][1] = {"name": "to", "type": ["u32", "u33"], "to": 1, "port": 0}
    kernels = []
    if joined:
        k, lane = len(element), 64 if wide else 32
        kernels = [{"kernel": "second", "init": [0], "lane": lane, "in_words": 2 * k + 2, "out_words": k + 2, "ret": [f"{'s' if s else 'u'}{b}" for b, s in element] + ["u1", "u1"],
                    "wires": [[k + i, *f] for i, f in enumerate(element)] + [[2 * k, 1, False], [2 * k + 1, 1, False]]}]
        read, write = p["stages"]
        p["stages"] = [{"block": "hw__fork", "args": [32, 2, 2], "fields": [[32, False]] * 2}, read, read,
                       {"block": "hw__pairs", "args": [lane, k, k], "fields": element * 2 + [bit, bit]}, {"kernel": "second", "args": []}, write]
        p["links"] = [{"from": 0, "to": 1}, {"from": 0, "from_port": 1, "to": 2}, {"from": 1, "to": 3}, {"from": 2, "to": 3, "port": 1}, {"from": 3, "to": 4}, {"from": 4, "to": 5}]
        p["inputs"][1]["to"] = 5
        check("instance: the links from the reads to the kernel of wires are wires, the others registers",
              [r is None for r in hls_litex._ready_links(p, {"second": kernels[0]}).values()] == [False, False, True, True, True, False])
    platform = StandIn()
    platform.add_source = lambda *_: None
    dut = hls_litex.HWStream(platform, soc, kernels, [p])
    pipe, enable = dut.pipe0, dut.pipe_enable.storage
    ends, users = [end for _, end in sorted(pipe.ends, key=lambda e: e[0])], [dut.read0, dut.read1]
    check(f"instance, {width or 'the shared 32'} bits: its ports", set(shared) == {"read", "write"} | ({"storage read", "storage write"} if width else set()))
    memory = {}
    rnd = random.Random(4)
    data = bytes(rnd.randrange(256) for _ in range(n * 100))
    memory.update({3 * PAGE + i: b for i, b in enumerate(data)})
    to_at, xs_at, out_at = 1 << 12, 1 << 13, 1 << 14

    @passive
    def ram(port):
        word, waiting, t = port.data_width // 8, [], 0
        yield port.cmd.ready.eq(1)
        while True:
            due = bool(waiting) and waiting[0][0] <= t
            if port.mode == "read":
                yield port.rdata.valid.eq(due)
                if due:
                    at = word * waiting.pop(0)[1]
                    yield port.rdata.data.eq(sum(memory.get(at + j, 0) << 8 * j for j in range(word)))
            else:
                yield port.wdata.ready.eq(due)
            yield
            t += 1
            if port.mode == "write" and due:
                at, d, we = word * waiting.pop(0)[1], (yield port.wdata.data), (yield port.wdata.we)
                memory.update({at + j: d >> 8 * j & 255 for j in range(word) if we >> j & 1})
            if (yield port.cmd.valid):
                waiting.append((t + 6, (yield port.cmd.addr)))

    def start(end, base, size):
        yield end._base.storage.eq(base)
        yield end._length.storage.eq(size)
        yield end._enable.storage.eq(1)
        yield
        yield

    def words(at, ws):
        memory.update({at + i: b for i, b in enumerate(b"".join(w.to_bytes(4, "little") for w in ws))})

    def call(xs, to):
        words(xs_at, [w for r in xs for w in r])
        words(to_at, [w for r in to for w in [*r, *[0] * counted]])
        yield from start(ends[2], out_at, 4 * len(to))
        yield from start(ends[0], xs_at, 8 * len(xs))
        yield from start(ends[1], to_at, (12 if counted else 8) * len(to))
        for end in reversed(ends):
            for _ in range(3000):
                if (yield end.finished.status):
                    break
                yield
            else:
                check(f"instance, {width}, elements of {n} bytes: the transfer ends", False)
            yield end._enable.storage.eq(0)
            yield
            yield
        return [int.from_bytes(bytes(memory[out_at + 4 * i + j] for j in range(4)), "little") for i in range(len(to))]

    def written(at, count):
        return bytes(memory.get(9 * PAGE + n * at + j, 0) for j in range(n * count))

    def script():
        for user, page in zip(users, (3, 9)):
            yield from user.page_index.write(0)
            yield from user.page.write(page)
            yield from user.size.write(100 * n)
        if counted:
            got = yield from call([(5, 3), (0, 0), (10, 10)], [(1, 3), (50, 0), (30, 5)])
            check(f"instance, {width}, elements of {n} bytes: a list over the ranges counted for it", got == [3, 0, 10] and written(1, 2) == data[6 * n:8 * n]
                  and written(30, 4) == data[16 * n:20 * n] and written(0, 1) + written(3, 27) + written(34, 60) == bytes(n * 88), got)
            return
        got = yield from call([(5, 3), (0, 0), (1, 20)], [(1, 3), (50, 0), (30, 20)])
        check(f"instance, {width}, elements of {n} bytes: each list in its place, counted", got == [3, 0, 20] and written(1, 3) == data[5 * n:8 * n] and written(30, 20) == data[n:21 * n]
              and written(0, 1) + written(4, 26) + written(50, 50) == bytes(n * 77), got)
        # a list under way, then stop
        words(xs_at, [0, 90])
        words(to_at, [10, 90])
        yield from start(ends[0], xs_at, 8)
        yield from start(ends[1], to_at, 8)
        for _ in range(60):
            yield
        for end in ends[:2]:
            yield end._enable.storage.eq(0)
        yield enable.eq(0)
        for _ in range(100):
            yield
        check(f"instance, {width}, elements of {n} bytes: stopped, nothing on its way", not (yield pipe.writes[0].engaged) and (yield pipe._reset) and not (yield users[1].busy.status))
        yield enable.eq(1)
        yield
        got = yield from call([(7, 2)], [(0, 2)])
        check(f"instance, {width}, elements of {n} bytes: started again, nothing left of before", got == [2] and written(0, 2) == data[7 * n:9 * n], got)

    run_simulation(dut, [script()] + [ram(port) for port in shared.values()])


def run(case):
    return case, bench(*case)


SIZES = [([1] * 16, 32), ([2] * 8, 32), ([2] * 16, 32), ([2], 32), ([1], 32), ([4], 32), ([4] * 3, 32), ([1, 2], 32), ([2, 1, 2], 32), ([8, 1], 64)]
CASES = [(sizes, lane, 100 * i + width + 10 * confirmed + int(speed == 1), speed, width, confirmed)
         for i, (sizes, lane) in enumerate(SIZES) for width in (32, 64, 128, 256) for confirmed, speed in ((False, 0.6), (True, 0.6), (True, 1), (False, 1))]
CASES += [(*case, True) for case in CASES if case[3:] in ((0.6, 128, True), (1, 32, False))]


if __name__ == "__main__":
    for width in (None, 64, 128, 256):
        for wide in (False, True):
            instance(width, wide)
            instance(width, wide, True)
            instance(width, wide, joined=True)
    with Pool() as pool:
        results = pool.map(run, CASES, chunksize=1)
    for (sizes, lane, seed, speed, width, confirmed, *several), (fails, out, outside) in results:
        n, word = sum(sizes), width // 8
        name = f"{len(sizes)} value(s) of {n} bytes, words of {width} bits, memory {speed}, {'shared, confirmed late' if confirmed else 'alone'}{', lists of ranges' if several else ''}:"
        check(f"{name} every element there when the count comes, nothing else changed", not fails, fails)
        check(f"{name} no other page written", not outside, outside)
        if speed == 1 and not confirmed:
            check(f"{name} an element or a word a clock", out["rate"] < 1.2, f"{out['rate']:.2f}")
    print("OK")
