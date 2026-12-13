#!/usr/bin/env python3
"""The whole design as a SoC without a CPU, written by mix ehls.verilog --soc:

    hls_soc.py HW_DIR OUT_DIR SYS_CLK_HZ

HW_DIR is mix ehls.compile's hw/; the block packages written in Python come from EHLS_BLOCKS (their roots,
separated by ':'), as in a board build. The SoC is the board's one without a CPU (cpu_type=None): the CSRs at
0xf0000000, the packages' memories as bus windows, and a Wishbone master (32-bit data, word addresses) brought out
as the ports wb_adr, wb_dat_w, wb_dat_r, wb_sel, wb_cyc, wb_stb, wb_ack and wb_we, with sys_clk and sys_rst.
A pipeline with CPU ends (fed by DMA from the CPU's memory) is refused: there is no memory. SYS_CLK_HZ is the nominal
frequency the circuits are built for (a testbench shortens a "second" with a small one).
The pins the packages ask for are top ports; a simulation has no board, so each connector named in a pin
("j4:3"), in packages.json or a package's Python gateware, is made when asked for; a board's resource is refused.
A package's Verilog module (EHLS.Blocks verilog/1) is instantiated with its sources in sources.txt; the board's
clock it takes is the top port board_clk (the testbench drives it at the frequency the module asks for).

Writes OUT_DIR/top.v (with the memories' contents, top_*.init, next to it, read by absolute path), OUT_DIR/sources.txt (the Verilog the
top instantiates, one absolute path per line) and OUT_DIR/csr.vh: `define CSR_<REGION>_<NAME> for each CSR's byte
address (the C's CSR_<REGION>_<NAME>_ADDR) and `define MEM_<REGION> for each bus window's.

The reset synchronizers are flip-flops, as in LiteX's simulation. For simulators: LiteX's Gray decoder (a
combinational block that reads what it assigns, with non-blocking assignments) retriggers forever in iverilog, so it
gets blocking ones (only it: in a block LiteX could not order, blocking assignments in the written order could read
stale values; another such block of a package's gateware is still to be seen); and every combinational block runs
once at the start (comb_at_start)."""
import json
import os
import re
import sys
from types import SimpleNamespace

from migen import ClockDomain
from litex.build.generic_platform import ConstraintError, GenericPlatform, IOStandard, Pins, Subsignal
from litex.build.sim.common import sim_special_overrides
from litex.gen import LiteXModule
from litex.soc.integration.soc_core import SoCCore
from litex.soc.interconnect import wishbone

import hls_litex

_io = [
    ("sys_clk", 0, Pins(1), IOStandard("LVCMOS33")),
    ("sys_rst", 0, Pins(1), IOStandard("LVCMOS33")),
    ("wb", 0,
     Subsignal("adr", Pins(30)), Subsignal("dat_w", Pins(32)), Subsignal("dat_r", Pins(32)),
     Subsignal("sel", Pins(4)), Subsignal("cyc", Pins(1)), Subsignal("stb", Pins(1)),
     Subsignal("ack", Pins(1)), Subsignal("we", Pins(1)),
     IOStandard("LVCMOS33")),
]

def connectors_on_lookup(platform):
    """A connector pin ("j4:3"), asked for by a package (in packages.json or its Python gateware), made when asked:
    the connector grown to it, its pins named <CONNECTOR>_<n> (a simulation has no board)."""
    manager = platform.constraint_manager.connector_manager
    resolve = manager.resolve_identifiers

    def resolve_growing(identifiers):
        for identifier in identifiers:
            conn, _, pin = identifier.partition(":")
            if pin.isdigit():
                table = manager.connector_table.setdefault(conn, [])
                table.extend(f"{conn.upper()}_{i}" for i in range(len(table), int(pin) + 1))
        return resolve(identifiers)

    manager.resolve_identifiers = resolve_growing


class _CRG(LiteXModule):
    def __init__(self, platform):
        self.cd_sys = ClockDomain()
        self.comb += [self.cd_sys.clk.eq(platform.request("sys_clk")),
                      self.cd_sys.rst.eq(platform.request("sys_rst"))]


class SoC(SoCCore):
    # (the CSRs where the boards have them, apart from the windows the bus allocates)
    mem_map = {**SoCCore.mem_map, "csr": 0xf0000000}

    def __init__(self, platform, sys_clk_hz):
        SoCCore.__init__(self, platform, sys_clk_hz, cpu_type=None, integrated_rom_size=0,
                         integrated_sram_size=0, with_uart=False, with_timer=False, ident="")
        self.crg = _CRG(platform)
        # (the events of the queues and broadcasts: their CSRs as on a board, no CPU to take the interrupt)
        self.irq.enable()
        pads = platform.request("wb")
        wb = wishbone.Interface(data_width=32, address_width=32, addressing="word")
        self.bus.add_master("wb", wb)
        self.comb += [wb.adr.eq(pads.adr), wb.dat_w.eq(pads.dat_w), pads.dat_r.eq(wb.dat_r),
                      wb.sel.eq(pads.sel), wb.cyc.eq(pads.cyc), wb.stb.eq(pads.stb), pads.ack.eq(wb.ack),
                      wb.we.eq(pads.we), wb.cti.eq(0), wb.bte.eq(0)]


def csr_defines(soc):
    """Each CSR's byte address, `define CSR_<REGION>_<NAME>, its words after the one before (32-bit bus words)."""
    lines = []
    for name, region in sorted(soc.csr_regions.items(), key=lambda kv: kv[1].origin):
        if not isinstance(region.obj, list):
            continue
        address = region.origin
        for csr in region.obj:
            # (named as LiteX's C header names it: the region, then the CSR's own name)
            lines.append(f"`define CSR_{name.upper()}_{csr.name.upper()} 32'h{address:08x}")
            address += 4 * ((csr.size + region.busword - 1) // region.busword)
    return lines


def mem_defines(soc):
    """Each bus window's byte address, `define MEM_<REGION> (the CSR bank's is CSR_BASE)."""
    lines = []
    for name, region in sorted(soc.bus.regions.items(), key=lambda kv: kv[1].origin):
        key = "CSR_BASE" if name == "csr" else f"MEM_{name.upper()}"
        lines.append(f"`define {key} 32'h{region.origin:08x}")
    return lines


def comb_at_start(text):
    """Each combinational block evaluated once at the start of a simulation. LiteX writes `always @(*)` blocks, which
    a simulator first runs when an input changes: a decoder whose address is still 0 then selects nothing (the first
    bus access to a window at 0 hangs until the bus times out). A signal of the simulation only, 0 from the start,
    read by every block, runs each once (as Migen's own Verilog does)."""
    blocks = text.count("always @(*) begin\n")
    if not blocks:
        return text
    text = text.replace("always @(*) begin\n", "always @(*) begin\n// synthesis translate_off\n\tehls_start_d = ehls_start;\n"
                        "// synthesis translate_on\n")
    declare = ("// synthesis translate_off\nreg ehls_start;\nreg ehls_start_d;\ninitial ehls_start <= 1'd0;\n"
               "// synthesis translate_on\n\n")
    head, sep, body = text.partition(");\n")
    return head + sep + "\n" + declare + body


def main():
    hw, out, sys_clk_hz = sys.argv[1], os.path.abspath(sys.argv[2]), float(sys.argv[3])
    os.makedirs(out, exist_ok=True)
    load = lambda name: json.load(open(os.path.join(hw, name))) if os.path.exists(os.path.join(hw, name)) else []
    # (a pipeline with CPU ends reads and writes the CPU's memory by DMA; one of blocks alone is built)
    with_ends = sorted(p["name"] for p in load("pipelines.json") if p.get("ends"))
    if with_ends:
        raise SystemExit(f"pipelines with CPU ends ({', '.join(with_ends)}): they take and give data in the CPU's "
                         "memory by DMA, and a SoC without a CPU has none; --soc builds the circuits, packages "
                         "(registers, memories, pins) and pipelines of blocks alone")
    platform = GenericPlatform("ehls_soc", _io)
    connectors_on_lookup(platform)
    # (the options a device's toolchain has, set by the backend)
    platform.toolchain.options = {}
    soc = SoC(platform, sys_clk_hz)
    blocks = [d for d in os.environ.get("EHLS_BLOCKS", "").split(":") if d]
    try:
        # (a pin's pull, a pads' drive or termination: pad constraints, none in a simulation)
        device = SimpleNamespace(pin_pull=lambda pull: [], pad_constraints=lambda platform, balls, endpoint: [])
        hls_litex.add_hls(soc, hw, blocks, device=device)
    except ConstraintError as error:
        raise SystemExit(f"a package asks for what a board has ({error}): a SoC without a board has connector pins "
                         "(\"j4:3\") only")
    verilog = platform.get_verilog(soc, name="top", special_overrides=sim_special_overrides)
    # (written from out: the memories' contents, top_*.init, go where top.v reads them)
    cwd = os.getcwd()
    os.chdir(out)
    try:
        verilog.write("top.v")
    finally:
        os.chdir(cwd)
    top = os.path.join(out, "top.v")
    with open(top) as f:
        text = f.read()
    # (the memories' contents by absolute path: a simulator run from anywhere finds them)
    text = re.sub(r'\$readmemh\("([^"/]+)"', lambda m: f'$readmemh("{os.path.join(out, m.group(1))}"', text)
    text = re.sub(r"(gray_decoder_o_comb(\[\d+\])?) <= ", r"\1 = ", text)
    text = comb_at_start(text)
    with open(top, "w") as f:
        f.write(text)
    with open(os.path.join(out, "sources.txt"), "w") as f:
        for path, *_ in platform.sources:
            f.write(os.path.abspath(path) + "\n")
    with open(os.path.join(out, "csr.vh"), "w") as f:
        f.write("\n".join(csr_defines(soc) + mem_defines(soc)) + "\n")


if __name__ == "__main__":
    main()
