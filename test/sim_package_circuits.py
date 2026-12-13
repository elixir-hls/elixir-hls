#!/usr/bin/env python3
"""A block package written in elixir-hls (EHLS.Blocks circuits/0), joined to a SoC by ehls_package.py from
what mix ehls.compile wrote (wirings.json, packages.json): the CPU writes a register, the circuits show it in
two registers the CPU reads (the value and the written event) and put its changes into the package's source,
whose FIFO keeps the first ones while nothing reads it, then gives them in order, and is emptied while the
instance using it is stopped.
Arguments: the hw directory, the package's gateware name."""
import json
import sys
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))

from migen import Signal, run_simulation
from litex.gen import LiteXModule

import ehls_package
from hls_wiring import LevelWiring

hw, gw = sys.argv[1], sys.argv[2]
packages = [p for p in json.load(open(Path(hw) / "packages.json")) if p["gateware"] == gw]
wirings = json.load(open(Path(hw) / "wirings.json"))
assert len(packages) == 1 and len(wirings) == 1, (packages, wirings)
assert [r["index"] for r in packages[0]["registers"]] == [0, 1, 2]


class SoC(LiteXModule):
    def __init__(self):
        self.sys_clk_freq = 8
        self.platform = SimpleNamespace(add_source=lambda path: None)
        package = ehls_package.Package(packages[0])
        package.add_to_soc(self)
        self.wiring = LevelWiring(self, wirings[0], {gw: package}, hw)
        self.ehls_level_taps = self.wiring.taps
        self.ehls_level_tap_domains = self.wiring.tap_domains
        self.enable = Signal()
        self.limits = package.BLOCKS["limits"](self, self.enable)
        self.registers = getattr(self, gw)


soc = SoC()
regs = soc.registers
# every register is a CSR of the package, named <gateware>_<name> in the SoC
assert {c.name for c in regs.get_csrs()} == {"limit", "shown", "wrote"}, [c.name for c in regs.get_csrs()]


# the CSRs as the CSR bank makes them (finalized, its submodules: storage and re registered from the bus's strobe)
for csr in regs.csrs.values():
    csr.finalize(32, "big")
    soc.submodules += csr
bus = regs.csrs["limit"].simple_csrs[0]


def write(value):
    # a write on the CSR bus, one cycle (a generator's writes show after the edge); returns in the cycle
    # after it, when the CSR holds the value
    yield bus.wr_data.eq(value)
    yield bus.wr_stb.eq(1)
    yield
    yield bus.wr_stb.eq(0)
    yield


def bench():
    source = soc.limits.source
    yield soc.enable.eq(1)
    for _ in range(3):
        yield
    assert (yield regs.csrs['wrote'].status) == 0
    # the written event: one cycle, with the new value
    yield from write(5)
    assert (yield regs.csrs['wrote'].status) == 1
    assert (yield regs.csrs['shown'].status) == 5
    yield
    assert (yield regs.csrs['wrote'].status) == 0
    # the same value again: written, but no change
    yield from write(5)
    assert (yield regs.csrs['wrote'].status) == 1
    yield
    # writes in consecutive cycles: each pulse with its own value
    yield bus.wr_data.eq(20)
    yield bus.wr_stb.eq(1)
    yield
    yield bus.wr_data.eq(21)
    yield
    yield bus.wr_stb.eq(0)
    seen = []
    for _ in range(3):
        if (yield regs.csrs['wrote'].status):
            seen.append((yield regs.csrs['shown'].status))
        yield
    assert seen == [20, 21], seen
    yield source.ready.eq(1)
    for _ in range(4):
        yield
    yield source.ready.eq(0)
    yield
    # 5 more changes into a FIFO of 4 that nobody reads: the last one dropped
    for v in [6, 7, 8, 9, 10]:
        yield from write(v)
        yield
    yield
    yield source.ready.eq(1)
    got = []
    for _ in range(10):
        if (yield source.valid) and (yield source.ready):
            got.append((yield source.data))
        yield
    assert got == [6, 7, 8, 9], got
    # stopped: the FIFO emptied, nothing offered
    yield source.ready.eq(0)
    yield from write(11)
    yield
    assert (yield source.valid) == 1
    yield soc.enable.eq(0)
    yield
    yield
    yield soc.enable.eq(1)
    yield
    assert (yield source.valid) == 0
    print("sim_package_circuits: passed")


run_simulation(soc, bench())
