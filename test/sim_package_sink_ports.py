#!/usr/bin/env python3
"""A block package written in elixir-hls with a sink and ports (EHLS.Blocks endpoints/1), joined to a SoC by
ehls_package.py from what mix ehls.compile wrote (wirings.json, packages.json, pipelines.json):

  * the sink stage (`leds()` in the application's pipeline) gives an event for each 64-bit value it takes, equal ones
    in a row too; the package's circuit holds the last in a 64-bit port (`to_value(initial: 5)`), 5 from the reset, kept
    while the pipeline is stopped, and gives {valid, value} (`to_clocked(:sys, initial: 9)`);
  * the CPU writes `button`, the circuit drives the port `start`, the application's circuit drives `lamp` from
    it, and the package's circuit shows `lamp` in the register `lit`.
Arguments: the hw directory, the package's gateware name."""
import json
import sys
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))

from migen import Signal, passive, run_simulation
from litex.gen import LiteXModule

import ehls_package
from hls_wiring import LevelWiring

hw, gw = sys.argv[1], sys.argv[2]
packages = [p for p in json.load(open(Path(hw) / "packages.json")) if p["gateware"] == gw]
wirings = json.load(open(Path(hw) / "wirings.json"))
pipelines = json.load(open(Path(hw) / "pipelines.json"))
assert len(packages) == 1 and len(wirings) == 2, (packages, wirings)
[stage] = [st for p in pipelines for st in p["stages"] if st.get("block") == "leds"]


class SoC(LiteXModule):
    def __init__(self):
        self.sys_clk_freq = 8
        self.platform = SimpleNamespace(add_source=lambda path: None)
        self.package = package = ehls_package.Package(packages[0])
        package.add_to_soc(self)
        for i, w in enumerate(wirings):
            setattr(self, f"wiring{i}", LevelWiring(self, w, {gw: package}, hw))
        self.enable = Signal()
        # the sink stage, as the pipeline builds it
        assert stage["args"] == []
        self.leds = package.BLOCKS["leds"](self, self.enable)
        self.registers = getattr(self, gw)


soc = SoC()
regs = soc.registers
for csr in regs.csrs.values():
    csr.finalize(32, "big")
    soc.submodules += csr
bus = regs.csrs["button"].simple_csrs[0]
mirror = soc.package._levels["mirror"]
assert soc.leds.in_lane == 64 and len(soc.leds.sink.data) == 64


def write(value):
    yield bus.wr_data.eq(value)
    yield bus.wr_stb.eq(1)
    yield
    yield bus.wr_stb.eq(0)
    yield


def bench():
    sink = soc.leds.sink
    yield
    # the initial value, before any
    assert (yield mirror) == 5, (yield mirror)
    assert (yield regs.csrs["lit"].status) == 0
    # a 64-bit value taken: held, also once nothing more comes
    big = (1 << 63) | 0x1234_5678_9ABC
    yield soc.enable.eq(1)
    yield sink.data.eq(big)
    yield sink.valid.eq(1)
    yield
    assert (yield sink.ready) == 1
    yield sink.valid.eq(0)
    yield sink.data.eq(7)
    for _ in range(4):
        yield
    assert (yield mirror) == big, hex((yield mirror))
    # (once, though the sink still has it; the initial value of to_clocked is no event)
    expected = [big]
    assert arrived == [big], arrived
    # equal values, in cycles in a row and apart: each arrives
    for v, times, gap in [(0x55, 2, 0), (0x55, 3, 2), (0, 2, 0), (0x55, 1, 0)]:
        for _ in range(times):
            yield sink.data.eq(v)
            yield sink.valid.eq(1)
            yield
            if gap:
                yield sink.valid.eq(0)
                for _ in range(gap):
                    yield
        expected += [v] * times
    yield sink.valid.eq(0)
    for _ in range(4):
        yield
    assert arrived == expected, (arrived, expected)
    assert (yield mirror) == 0x55
    # stopped: kept, and nothing more taken (what a link still offers)
    yield soc.enable.eq(0)
    yield sink.data.eq(9)
    yield sink.valid.eq(1)
    yield
    yield
    assert (yield sink.ready) == 0
    for _ in range(4):
        yield
    assert (yield mirror) == 0x55 and arrived == expected
    yield sink.valid.eq(0)
    # the ports: button -> start (package) -> lamp (application) -> lit (package)
    yield from write(1)
    for _ in range(3):
        yield
    assert (yield regs.csrs["lit"].status) == 1
    yield from write(0)
    for _ in range(3):
        yield
    assert (yield regs.csrs["lit"].status) == 0
    print("sim_package_sink_ports: passed")


@passive
def watch():
    new, now = soc.package._levels["new"], soc.package._levels["now"]
    assert (yield new) == 0 and (yield now) == 9
    while True:
        yield
        if (yield new):
            arrived.append((yield now))


arrived = []
run_simulation(soc, [bench(), watch()])
