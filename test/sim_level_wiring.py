#!/usr/bin/env python3
"""Simulate the LiteX value graph, including the sampled-level event bridge."""
import os
import sys
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))

from migen import Constant, Module, Signal, run_simulation
from migen.fhdl import verilog

import ehls_gpio
from hls_wiring import EventStream, LevelChanges, LevelWiring, StreamHold


def ref(name):
    return {"provider": "ehls_gpio", "name": name}


def source(name):
    return {"op": "input", "ports": [ref(name)], "width": 1}


def output(name, index):
    return {"ports": [ref(name)], "source": index}


class Fixture(Module):
    def __init__(self, nodes, outputs, taps=()):
        count = 2 + len(outputs)
        names = ["a", "b"] + [p["name"] for out in outputs for p in out["ports"]]
        assert len(names) == count
        pins = [dict(name=name, bit=i, dir="in" if i < 2 else "out", active_low=False)
                for i, name in enumerate(names)]
        self.pads = {name: Signal(name=name) for name in names}
        self.submodules.ehls_gpio = ehls_gpio.GPIO(pins, self.pads, names[2:])
        self.sys_clk_freq = 8
        self.submodules.wiring = LevelWiring(
            self, {"name": "Fixture.panel", "nodes": nodes, "outputs": outputs, "taps": taps},
            {"ehls_gpio": ehls_gpio}, os.getcwd(),
        )


src, dst = Signal(name="src"), Signal(name="dst")
provider = SimpleNamespace(level_input=lambda soc, name: src,
                           level_output=lambda soc, name: dst)
direct = LevelWiring(None, {"nodes": [source("src")], "outputs": [output("dst", 0)]},
                     {"ehls_gpio": provider}, os.getcwd())
rtl = str(verilog.convert(direct, {src, dst}))
assert "assign dst = src;" in rtl
assert "sys_clk" not in rtl and "always" not in rtl

circuit = Fixture(
    [source("a"), source("b"),
     {"op": "reg", "source": 0, "width": 1, "initial": 0},
     {"op": "sample", "source": 1, "width": 1, "initial": 0, "rate": 2}],
    [output("direct", 0), output("registered", 2), output("sampled", 3)],
    [{"name": "button", "source": 3}],
)
level, seen = circuit.wiring.taps["button"]
circuit.submodules.changes = LevelChanges(level, seen, Constant(1), "both")


def bench():
    pads = circuit.pads
    event = circuit.changes.source
    yield pads["a"].eq(1)
    yield pads["b"].eq(1)
    yield
    assert (yield pads["direct"]) == 1
    assert (yield pads["registered"]) == 0
    yield
    assert (yield pads["registered"]) == 1

    for _ in range(12):
        assert (yield event.valid) == 0, "the first sample is the baseline"
        yield
    assert (yield pads["sampled"]) == 1

    yield pads["b"].eq(0)
    for _ in range(10):
        if (yield event.valid):
            break
        yield
    assert (yield event.valid) == 1 and (yield event.data) == 0
    assert (yield pads["sampled"]) == 0

    yield pads["b"].eq(1)
    for _ in range(10):
        assert (yield event.valid) == 1 and (yield event.data) == 0
        yield
    assert (yield pads["sampled"]) == 1, "backpressure must not stall the sampled level"
    yield event.ready.eq(1)
    yield
    yield
    assert (yield event.valid) == 1 and (yield event.data) == 1, "deliver the latest level after the stalled word"
    yield
    assert (yield event.valid) == 0

    print("sim_level_wiring: combinational output, register, sample, and change events passed")


run_simulation(circuit, bench())

try:
    Fixture([source("a"), {"op": "sample", "source": 0, "width": 1, "initial": 0, "rate": 9}],
            [output("sampled", 1)])
except ValueError as error:
    assert str(error) == "Fixture.panel: sample tick rate 9 Hz exceeds the system clock (8 Hz)"
else:
    raise AssertionError("a rate above the system clock was accepted")


def event_nodes(index, edge, initial):
    return [
        {"op": "to_event", "source": 0, "width": 1, "edge": edge},
        {"op": "event_hold", "source": index, "width": 1, "initial": initial},
    ]


events = Fixture(
    [source("a"), *event_nodes(1, "change", 1), *event_nodes(3, "rising", 0),
     *event_nodes(5, "falling", 1),
     {"op": "sample", "source": 6, "width": 1, "initial": 0, "rate": 2},
     {"op": "to_event", "source": 4, "width": 1, "edge": "change"},
     {"op": "event_hold", "source": 8, "width": 1, "initial": 0}],
    [output("changed", 2), output("rising", 4), output("falling", 6),
     output("held_sample", 7), output("held_change", 9)],
)


def event_bench():
    pads = events.pads
    yield
    yield
    assert (yield pads["changed"]) == 1, "the first observed level is only the baseline"
    assert (yield pads["rising"]) == 0
    assert (yield pads["falling"]) == 1

    for _ in range(8):
        yield
    assert (yield pads["held_sample"]) == 1, "sample the event hold's initial value"

    yield pads["a"].eq(1)
    yield
    yield pads["a"].eq(0)
    yield
    assert (yield pads["rising"]) == 1
    assert (yield pads["falling"]) == 1
    yield
    assert (yield pads["changed"]) == 0
    assert (yield pads["rising"]) == 1
    assert (yield pads["falling"]) == 0
    assert (yield pads["held_change"]) == 1, "the first held event changed the initial baseline"
    print("sim_level_wiring: change, rising and falling events passed")


run_simulation(events, event_bench())


payload = Signal(3)
occurs = Signal()
enable = Signal()
reset = Signal()
buffered = EventStream(payload, occurs, enable, reset, depth=2, signed=False)


def buffer_bench():
    yield enable.eq(1)
    yield occurs.eq(1)
    for word in (1, 2, 3):
        yield payload.eq(word)
        yield
    yield occurs.eq(0)
    yield
    assert (yield buffered.source.valid)
    assert (yield buffered.source.data) == 1
    yield
    assert (yield buffered.source.data) == 1, "backpressure must preserve the offered payload"

    yield buffered.source.ready.eq(1)
    yield
    received = []
    for _ in range(4):
        if (yield buffered.source.valid):
            received.append((yield buffered.source.data))
        yield
    assert received == [1, 2], "a full FIFO drops new arrivals and preserves queued order"

    yield buffered.source.ready.eq(0)
    yield occurs.eq(1)
    yield payload.eq(4)
    yield
    yield occurs.eq(0)
    yield
    assert (yield buffered.source.valid)
    yield enable.eq(0)
    yield
    yield
    yield enable.eq(1)
    yield
    assert (yield buffered.source.valid), "a pause before pipeline reset preserves the queue"
    assert (yield buffered.source.data) == 4
    yield enable.eq(0)
    yield reset.eq(1)
    yield
    yield
    yield reset.eq(0)
    yield enable.eq(1)
    yield
    assert not (yield buffered.source.valid), "pipeline reset clears the bridge"
    print("sim_level_wiring: event stream backpressure, overflow, and reset passed")


run_simulation(buffered, buffer_bench())


selected = Fixture(
    [source("a"), source("b"),
     {"op": "sample", "source": 0, "width": 1, "initial": 1, "rate": 2}],
    [],
    [{"name": "selected", "source": 2, "condition": 1}],
)
payload, occurs = selected.wiring.taps["selected"]
selected.submodules.queue = EventStream(payload, occurs, Constant(1), Constant(0),
                                        depth=8, signed=False)


def selection_bench():
    queue = selected.queue.source
    yield selected.pads["b"].eq(1)
    for _ in range(4):
        yield
        assert not (yield queue.valid), "the predicate must wait for startup availability"

    yield selected.pads["b"].eq(0)
    for _ in range(5):
        yield
    assert not (yield queue.valid), "a false predicate must not enqueue a value"

    yield selected.pads["b"].eq(1)
    yield
    yield
    yield selected.pads["b"].eq(0)
    yield
    yield queue.ready.eq(1)
    yield
    received = []
    for _ in range(5):
        if (yield queue.valid):
            received.append((yield queue.data))
        yield
    assert received == [0, 0], "a sustained predicate selects every matching cycle"
    print("sim_level_wiring: clocked stream selection passed")


run_simulation(selected, selection_bench())


held_value = Signal(8, reset=9)
reset_hold = Signal()
accepted = Signal()
receiver = StreamHold(held_value, reset_hold, accepted)


def hold_bench():
    sink = receiver.sink
    assert (yield held_value) == 9
    yield sink.data.eq(17)
    yield sink.valid.eq(1)
    yield
    yield
    assert (yield accepted)
    assert (yield held_value) == 17
    yield sink.valid.eq(0)
    yield sink.data.eq(42)
    yield
    assert (yield accepted), "identical consecutive words both count as accepted"
    assert (yield held_value) == 17
    yield
    assert not (yield accepted)
    assert (yield held_value) == 17

    yield reset_hold.eq(1)
    yield sink.valid.eq(1)
    yield
    assert not (yield sink.ready)
    yield
    assert (yield held_value) == 9, "reset takes priority over a presented word"
    assert not (yield accepted)
    yield reset_hold.eq(0)
    yield
    yield
    assert (yield sink.ready)
    assert (yield held_value) == 42
    print("sim_level_wiring: stream value hold and reset passed")


run_simulation(receiver, hold_bench())


tuple_widths = [3, 5]
tuple_payload = Signal(sum(tuple_widths))
tuple_occurs = Signal()
tuple_result = Signal(sum(tuple_widths), reset=0x11)
tuple_circuit = Module()
tuple_circuit.submodules.queue = tuple_queue = EventStream(
    tuple_payload, tuple_occurs, Constant(1), Constant(0), depth=2, signed=False,
    fields=[(3, False), (5, True)],
)
tuple_circuit.submodules.hold = tuple_hold = StreamHold(
    tuple_result, Constant(0), fields=tuple_widths,
)
tuple_circuit.comb += tuple_queue.source.connect(tuple_hold.sink)


def tuple_bench():
    yield tuple_payload.eq(0xAD)
    yield tuple_occurs.eq(1)
    yield
    yield tuple_occurs.eq(0)
    for _ in range(5):
        yield
    assert (yield tuple_result) == 0xAD, "each field must use its own stream lane"
    print("sim_level_wiring: tuple fields through a stream FIFO passed")


run_simulation(tuple_circuit, tuple_bench())
