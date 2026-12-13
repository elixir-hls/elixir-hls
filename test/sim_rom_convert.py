#!/usr/bin/env python3
"""A clocked transform with a table in block RAM converts to Verilog in a resetless domain, and the
memory's name is a Verilog identifier whatever the table's Elixir name (@t? is one)."""
import re
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))

from migen import ClockDomain, Module, Signal
from migen.fhdl import verilog

from hls_wiring import LevelWiring

top = Module()
top.clock_domains.cd_sys = ClockDomain("sys", reset_less=True)
a, out = Signal(name="a"), Signal(8, name="out")
pins = {"a": a, "out": out}
provider = SimpleNamespace(level_input=lambda soc, name: pins[name], level_output=lambda soc, name: pins[name])
soc = SimpleNamespace(platform=SimpleNamespace(add_source=lambda path: None), sys_clk_freq=50e6)
description = {
    "name": "Test.rom",
    "nodes": [
        {"op": "input", "ports": [{"provider": "test", "name": "a"}], "width": 1, "synchronous": True},
        {"op": "to_clocked", "source": 0, "clock": "sys", "width": 1, "synchronous": True},
        {"op": "clocked_transform", "source": 1, "clock": "sys", "module": "step", "initial": 0,
         "width": 8, "input_fields": [1], "output_fields": [8], "state_fields": [2], "state_width": 2,
         "state_initial": 1, "synchronous": True,
         "roms": [{"name": "Test.rom.t?", "field": 0, "width": 8, "depth": 3, "address_width": 2,
                   "sign_extend": False, "init": [7, 8, 9]}]},
    ],
    "outputs": [{"ports": [{"provider": "test", "name": "out"}], "source": 2}],
}

with TemporaryDirectory() as work:
    top.submodules.wiring = LevelWiring(soc, description, {"test": provider}, work)
    converted = verilog.convert(top, {a, out, top.cd_sys.clk}, name="top")

names = re.findall(r"reg \[7:0\] (\S+)\[0:\d+\]", converted.main_source)
assert names and all(re.fullmatch(r"[A-Za-z_][A-Za-z0-9_$]*", n) for n in names), names
assert "?" not in "".join(converted.data_files), converted.data_files.keys()
print(f"sim_rom_convert: resetless domain and memory name {names[0]} passed")
