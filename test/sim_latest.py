#!/usr/bin/env python3
"""latest(n) in simulation (Migen), no FPGA. Latest (hls_litex.py) fed frames of n elements at random gaps (it must
never hold the input back), taken slowly or quickly at random: what comes out must be whole frames, in order, each
the newest complete one when it began, and with a consumer keeping up, every frame. Each element is the frame's
number and the element's position (signed, to check the values come back with their sign).
usage: test/sim_latest.py  (with LiteX importable; EHLS_DEVICE unset)"""
import os
import random
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "priv", "backend", "litex"))

from migen import passive, run_simulation

from hls_litex import Latest

N = 37          # elements a frame (not a power of two)
FRAMES = 60
FIELDS = [(16, False), (9, True)]


def bench(take_p, gap_p, seed):
    dut = Latest(FIELDS, N)
    rnd = random.Random(seed)
    done_at = []              # the cycle each frame was complete
    got = []                  # (cycle, frame, position)
    stalled = []
    t = [0]

    @passive
    def clock():
        while True:
            yield
            t[0] += 1

    @passive
    def feed():
        for f in range(FRAMES):
            for p in range(N):
                while rnd.random() < gap_p:
                    yield dut.sink.valid.eq(0)
                    yield
                yield dut.sink.valid.eq(1)
                yield dut.sink.data.eq(f | (((p - 18) & 0xFFFFFFFF) << 32))
                yield
                if not (yield dut.sink.ready):
                    stalled.append((f, p))
            done_at.append(t[0])
        yield dut.sink.valid.eq(0)

    def take():
        for _ in range(FRAMES * N * 40):
            yield dut.source.ready.eq(rnd.random() < take_p)
            yield
            if (yield dut.source.valid) and (yield dut.source.ready):
                d = yield dut.source.data
                v = d >> 32
                got.append((t[0], d & 0xFFFF, v - (1 << 32) if v >> 31 else v))

    run_simulation(dut, [clock(), feed(), take()])
    return got, done_at, stalled, dut


def check(what, cond, info=""):
    print(("ok  " if cond else "FAIL") + f" {what} {info}")
    if not cond:
        sys.exit(1)


def frames_of(got):
    return [got[i:i + N] for i in range(0, len(got) - len(got) % N, N)]


RUNS = [(37, "slow output", 0.05, 0.3), (37, "quick output", 1.0, 0.3), (37, "random output", 0.7, 0.1),
        (37, "quick output, no gaps", 1.0, 0.0), (1, "n = 1, quick output, no gaps", 1.0, 0.0),
        (2, "n = 2, quick output, no gaps", 1.0, 0.0), (2, "n = 2, slow output", 0.05, 0.3)]
for N, label, take_p, gap_p in RUNS:
    got, done_at, stalled, dut = bench(take_p, gap_p, 11)
    frames = frames_of(got)
    check(f"{label}: the input never waits", stalled == [], f"({len(stalled)} stalls)")
    check(f"{label}: whole frames", all(len({f for _, f, _ in fr}) == 1 for fr in frames) and len(got) % N == 0,
          f"({len(got)} elements)")
    check(f"{label}: each frame in order, its values signed", all([p for _, _, p in fr] == list(range(-18, N - 18)) for fr in frames))
    numbers = [fr[0][1] for fr in frames]
    check(f"{label}: newer frames each time", all(a < b for a, b in zip(numbers, numbers[1:])), f"{numbers[:12]}...")
    # the newest complete one: none newer was complete a few clocks before the frame began, when the last word of
    # the frame before was read, right after the word before it was taken (or, waiting for one, when it was complete)
    begun = [max(prev[-2][0] if N >= 2 else 0, done_at[fr[0][1]]) for prev, fr in zip(frames, frames[1:])]
    fresh = all(not any(d < b - 3 for d in done_at[fr[0][1] + 1:]) for b, fr in zip(begun, frames[1:]))
    # (a frame of one or two: too short to tell from the words taken when the next one began)
    if N >= 3:
        check(f"{label}: each the newest complete one when it began", fresh)
    if take_p == 1.0:
        check(f"{label}: every frame", numbers == list(range(FRAMES)), f"({len(numbers)} of {FRAMES})")
    if take_p < 0.1:
        check(f"{label}: frames replaced while one waited", len(numbers) < FRAMES // 2, f"({len(numbers)} of {FRAMES} out)")
