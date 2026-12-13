#!/usr/bin/env python3
"""Exercise explicit clock crossings using two asynchronous clocks."""
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "priv/backend/litex"))

from migen import ClockDomain, Module, Signal

from hls_wiring import LevelWiring
from sim_gowin import convert


def port(name):
    return {"provider": "test", "name": name}


def input_node(name, width):
    return {"op": "input", "ports": [port(name)], "domain": "aux", "width": width}


top = Module()
top.clock_domains.cd_sys = ClockDomain("sys")
widths = dict(aux_clock=1, aux_reset=1, board_clock=1, board_counter=4,
              data=2, bit_input=1, bit_out=1,
              snapshot=2, events=3)
pins = {name: Signal(width, name=name) for name, width in widths.items()}
# The board's CRG and a separate consumer both use the public name "aux".
top.submodules.crg = crg = Module()
crg.clock_domains.cd_aux = ClockDomain("aux")
crg.comb += [crg.cd_aux.clk.eq(pins["board_clock"]), crg.cd_aux.rst.eq(top.cd_sys.rst)]
top.sync.aux += pins["board_counter"].eq(pins["board_counter"] + 1)
provider = SimpleNamespace(level_input=lambda soc, name: pins[name],
                           level_output=lambda soc, name: pins[name])
description = {
    "name": "Test.cdc",
    "domains": {"aux": {"clock": port("aux_clock"), "reset": port("aux_reset")}},
    "nodes": [
        input_node("data", 2),
        input_node("bit_input", 1),
        {"op": "cdc_bit", "source": 1, "domain": "sys", "width": 1},
        {"op": "cdc_queue", "source": 0, "from": "aux", "domain": "sys", "depth": 4, "width": 2, "reset": True},
        {"op": "to_event", "source": 0, "domain": "aux", "width": 2, "edge": "change"},
        {"op": "cdc_queue", "source": 4, "from": "aux", "domain": "sys",
         "depth": 4, "width": 2, "event": True, "reset": True},
        {"op": "clock_event", "source": 5, "domain": "sys", "width": 3, "initial": 0},
    ],
    "outputs": [
        {"ports": [port(name)], "source": index}
        for name, index in (("bit_out", 2), ("snapshot", 3), ("events", 6))
    ],
}

with TemporaryDirectory() as work:
    root = Path(work)
    top.submodules.wiring = LevelWiring(None, description, {"test": provider}, root)
    ios = {*pins.values(), top.cd_sys.clk, top.cd_sys.rst}
    (root / "top.v").write_text(convert(top, ios)[1])
    (root / "bench.v").write_text("""
module bench;
    reg sys_clk = 0, sys_rst = 1, aux_clock = 0, aux_reset = 1;
    reg board_clock = 0;
    wire [3:0] board_counter;
    reg [1:0] data = 0;
    reg bit_input = 0;
    wire bit_out;
    wire [1:0] snapshot;
    wire [2:0] events;
    integer seen = 0;
    reg [3:0] previous_count;

    always #5 sys_clk = ~sys_clk;
    always #7 aux_clock = ~aux_clock;
    always #9 board_clock = ~board_clock;
    top dut(.sys_clk(sys_clk), .sys_rst(sys_rst), .aux_clock(aux_clock),
            .aux_reset(aux_reset), .board_clock(board_clock), .board_counter(board_counter),
            .data(data), .bit_input(bit_input),
            .bit_out(bit_out), .snapshot(snapshot), .events(events));

    always @(negedge sys_clk) begin
        if (!sys_rst) begin
            if (snapshot !== 0 && snapshot !== 3) $fatal(1, "torn snapshot %b", snapshot);
            if (events[0]) begin
                if ((seen == 0 && events[2:1] !== 3) ||
                    (seen == 1 && events[2:1] !== 0) || seen > 1)
                    $fatal(1, "unexpected event %b at %0d", events, seen);
                seen = seen + 1;
            end
        end
    end

    initial begin
        #42;
        sys_rst = 0; aux_reset = 0;
        #60;
        @(negedge aux_clock);
        data = 3; bit_input = 1;
        #99;
        if (snapshot !== 3 || bit_out !== 1 || seen != 1)
            $fatal(1, "first crossing failed");
        @(negedge aux_clock);
        data = 0; bit_input = 0;
        #99;
        if (snapshot !== 0 || bit_out !== 0 || seen != 2)
            $fatal(1, "second crossing failed");
        @(negedge board_clock);
        previous_count = board_counter;
        @(posedge board_clock);
        #1;
        if (^previous_count === 1'bx || board_counter !== previous_count + 4'd1)
            $fatal(1, "board clock domain stopped or used the wrong source");
        $display("Bit, snapshot and event clock crossings and board domain isolation passed");
        $finish;
    end
endmodule
""")
    subprocess.run(["iverilog", "-g2012", "-s", "bench", "-o", "sim", "top.v", "bench.v"],
                   cwd=root, check=True)
    subprocess.run(["vvp", "sim"], cwd=root, check=True)
