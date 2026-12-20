#!/usr/bin/env python3
"""One placed circuit (a definstance's wiring, mix ehls.compile's hw/wirings.json) as one self-contained Verilog
module, written by mix ehls.verilog --instance:

    hls_verilog.py HW_DIR WIRING MODULE TARGET SYS_CLK_HZ

The module MODULE is the wiring WIRING built with the LiteX wiring (hls_wiring.LevelWiring) and the circuits it
instantiates after it. Its ports:

  * the plain value ports of the packages the wiring's inputs and outputs are wired to (level_ports/1 in
    packages.json, an input or an output with one of `ports:`, its name; an output the wiring does not drive is 0),
    its clocks and resets among them; a CPU register, source, sink, pin or wire is the SoC's, refused when used;
  * each memory a package of the wiring shares with the CPU (an endpoint {:memory, ...}): one Migen Memory of 32-bit
    words, the elements packed little-endian, as the SoC backend makes it, its CPU port on sys_clk as plain ports: a
    word address, the data written (any bit of `we` writes the whole word, as the bus window does) or read (a clock
    later), named by the package's memory_ports/1 or <name>_adr, _dat_w, _we, _dat_r; sys_clk with them, and
    sys_rst when the wiring uses the sys domain otherwise.

The file is Verilog-2005 (CIRCT's lowering options in compile_comb.sh); an AsyncResetSynchronizer is an instance of
<MODULE>_reset_sync, a module written into the file. Taps (values to the CPU) and stream holds are refused too, and so are two ports of one name (Migen would rename one).

A memory's initial content is written into the file (no $readmemh data file) and CIRCT's source locations, which
name temporary paths, are dropped: the file depends on the sources only."""
import json
import re
import sys
from pathlib import Path
from types import SimpleNamespace

from migen import ClockDomain, Instance, Memory, Module, Signal
from migen.genlib.resetsync import AsyncResetSynchronizer
from migen.fhdl.visit import NodeVisitor
from migen.fhdl import verilog

from hls_wiring import LevelWiring


def providers_of(value, found):
    """The providers (gateware names) a wiring description names."""
    if isinstance(value, dict):
        if isinstance(value.get("provider"), str):
            found.add(value["provider"])
        for v in value.values():
            providers_of(v, found)
    elif isinstance(value, list):
        for v in value:
            providers_of(v, found)
    return found


# the markers of a level port that is not a plain value port (blocks.ex endpoint_ports/1): a CPU register (clock
# "sys"), a written: pulse, a source or its ready, a sink, an application port, pins, a bus, a pad clock, a wire, a
# memory; such a port needs the SoC, or is not a port at all
NOT_PLAIN = ("source", "ready", "sink", "wire", "pad", "inner", "memory", "event")


def not_plain(spec):
    """Why a level port cannot be a port of the module by itself, or None."""
    for key in NOT_PLAIN:
        if key in spec:
            return f"a {key} level port"
    if spec.get("clock") == "sys":
        return "a CPU register"
    if len(spec["ports"]) != 1:
        return f"{len(spec['ports'])} ports (a module port has one)"
    if spec["width"] <= 0:
        return "no width"
    return None


RESET_SYNC = """module {name}(input clk, input async_reset, output rst);
\treg r1 = 1'b1, r2 = 1'b1;
\talways @(posedge clk or posedge async_reset)
\t\tif (async_reset) begin r1 <= 1'b1; r2 <= 1'b1; end
\t\telse begin r1 <= 1'b0; r2 <= r1; end
\tassign rst = r2;
endmodule
"""


class SysResets(NodeVisitor):
    """Whether an expression uses the system reset."""
    found = False

    def visit_ResetSignal(self, node):
        if node.cd == "sys":
            self.found = True


def uses_sys(fragment):
    """Whether the wiring uses the sys domain beyond the memories' CPU ports: logic in it or its reset."""
    if fragment.sync.get("sys"):
        return True
    visitor = SysResets()
    visitor.visit(fragment.comb)
    for statements in fragment.sync.values():
        visitor.visit(statements)
    for special in fragment.specials:
        for obj, attr, _ in special.iter_expressions():
            visitor.visit(getattr(obj, attr))
    return visitor.found


def main():
    hw_dir, wiring_name, name, target, sys_clk_hz = sys.argv[1:6]
    hw = Path(hw_dir)
    [description] = [w for w in json.loads((hw / "wirings.json").read_text()) if w["name"] == wiring_name]
    packages = {p["gateware"]: p for p in json.loads((hw / "packages.json").read_text())}
    instance = wiring_name.rsplit(".", 1)[1]

    top = Module()
    # every port: its signal => the name it must have
    ios = {}
    outputs = []
    driven = set()
    has_memories = False
    providers = {}
    # the packages' wires and the clocks their modules drive: ports only where the instance uses them (by itself the
    # module has no other side for them), a wire it reads or a module clock an input, a wire it drives an output
    inner, used_inner = {}, {}
    for gateware in sorted(providers_of(description, set())):
        package = packages.get(gateware)
        if package is None:
            raise SystemExit(f"{wiring_name}: the provider {gateware} is not in packages.json")
        signals = {}
        all_ports = package.get("level_ports", {})
        # (the wiring asks for a level port by its provider port, an entry of its ports:)
        by_port = {p: key for key, spec in sorted(all_ports.items()) for p in spec["ports"] if len(spec["ports"]) == 1}
        by_port.update({p: key for key, spec in sorted(all_ports.items()) for p in spec["ports"] if p not in by_port})
        # (inputs first, then outputs, each by name: Migen lists the ports in the order they were made)
        module_clocks = {e["name"] for e in package.get("endpoints", []) if e["kind"] == "clock" and e.get("module")}
        for port, spec in sorted(all_ports.items(), key=lambda kv: (kv[1]["direction"] != "in", kv[0])):
            if not_plain(spec) is None and spec["direction"] in ("in", "out"):
                signals[port] = Signal(spec["width"], name=spec["ports"][0])
                ios[signals[port]] = spec["ports"][0]
                if spec["direction"] == "out":
                    outputs.append((gateware, port, signals[port]))
            elif len(spec["ports"]) == 1 and (spec["direction"] == "wire" or port in module_clocks):
                signals[port] = inner[(gateware, port)] = Signal(spec["width"], name=spec["ports"][0])
        # a memory shared with the CPU: its word port on sys_clk, made when the instance uses the memory
        shared = {e["name"]: e for e in package.get("endpoints", []) if e["kind"] == "memory"}
        memories = {}

        def make_memory(e, package=package, memories=memories):
            nonlocal has_memories
            has_memories = True
            names = package.get("memory_ports", {}).get(e["name"], {})
            port_name = lambda key: names.get(key, f"{e['name']}_{key}")
            words = max(e["depth"] * e["width"] // 32, 2)
            memory = Memory(32, words, init=[0] * words, name=f"{instance}_{e['name']}")
            port = memory.get_port(write_capable=e["mode"] == "w", clock_domain="sys")
            top.specials += memory, port
            adr = Signal(len(port.adr), name=port_name("adr"))
            top.comb += port.adr.eq(adr)
            ios[adr] = port_name("adr")
            if e["mode"] == "w":
                dat_w, we = Signal(32, name=port_name("dat_w")), Signal(4, name=port_name("we"))
                top.comb += [port.dat_w.eq(dat_w), port.we.eq(we != 0)]
                ios[dat_w], ios[we] = port_name("dat_w"), port_name("we")
            else:
                dat_r = Signal(32, name=port_name("dat_r"))
                top.comb += dat_r.eq(port.dat_r)
                ios[dat_r] = port_name("dat_r")
            memories[e["name"]] = (memory, e)

        def level_key(port, gateware=gateware, all_ports=all_ports, by_port=by_port):
            key = by_port.get(port, port if port in all_ports else None)
            if key is None:
                raise SystemExit(f"{wiring_name}: {gateware} has no level port {port}")
            return key

        def level(port, signals=signals, gateware=gateware, all_ports=all_ports, level_key=level_key):
            key = level_key(port)
            if (gateware, key) in inner:
                used_inner[(gateware, key)] = all_ports[key]["ports"][0]
            if key not in signals:
                raise SystemExit(f"{wiring_name}: {gateware}'s level port {key} is {not_plain(all_ports[key]) or 'not a value port'}: "
                                 "the instance needs a SoC (mix ehls.verilog --instance writes level ports and shared memories only)")
            return signals[key]

        def level_output(soc, port, gateware=gateware, level=level, level_key=level_key):
            driven.add((gateware, level_key(port)))
            return level(port)

        def memory(soc, n, memories=memories, shared=shared, gateware=gateware, make_memory=make_memory):
            if n not in shared:
                raise SystemExit(f"{wiring_name}: {gateware} has no memory {n}")
            if n not in memories:
                make_memory(shared[n])
            return memories[n]

        providers[gateware] = SimpleNamespace(level_input=lambda soc, port, level=level: level(port),
                                              level_output=level_output, memory=memory)

    sources = []
    soc = SimpleNamespace(sys_clk_freq=float(sys_clk_hz), platform=SimpleNamespace(add_source=sources.append))
    try:
        top.submodules.link = link = LevelWiring(soc, description, providers, hw_dir)
    except AttributeError as error:
        raise SystemExit(f"{wiring_name}: uses what a module by itself does not have ({error}): "
                         "only level ports and shared memories are its ports")
    # (values to the CPU, streams from it: the SoC's)
    for kind, found in [("sends values to the CPU (taps)", getattr(link, "taps", None)),
                        ("takes streams (stream holds)", getattr(link, "stream_holds", None))]:
        if found:
            raise SystemExit(f"{wiring_name} {kind}: {', '.join(sorted(found))}: the instance needs a SoC")
    # an output of a package the instance does not drive: 0, so that it is still an output
    for gateware, port, signal in outputs:
        if (gateware, port) not in driven:
            top.comb += signal.eq(0)

    for k in sorted(used_inner, key=lambda k: used_inner[k]):
        ios[inner[k]] = used_inner[k]

    fragment = top.get_fragment()
    if has_memories:
        # (the CPU's clock of the memories' ports; a reset too when the wiring uses sys otherwise, as on a board)
        cd_sys = ClockDomain("sys", reset_less=not uses_sys(fragment))
        fragment.clock_domains.append(cd_sys)
        ios[cd_sys.clk] = "sys_clk"
        if cd_sys.rst is not None:
            ios[cd_sys.rst] = "sys_rst"
    # (a domain's reset synchronizer, of a clock_domain with reset_sys or a queue's side: a module of the file's own,
    # the reset asserted at once and released two of the domain's clocks later, as the boards' primitives do)
    reset_sync = f"{name}_reset_sync"
    used = []

    class ResetSync:
        @staticmethod
        def lower(dr):
            used.append(dr)
            m = Module()
            m.specials += Instance(reset_sync, i_clk=dr.cd.clk, i_async_reset=dr.async_reset, o_rst=dr.cd.rst)
            return m

    converted = verilog.convert(fragment, set(ios), name=name, special_overrides={AsyncResetSynchronizer: ResetSync})
    # (Migen renames a port whose name is taken: two ports of one name, or a port named as a clock or reset)
    renamed = sorted(f"{want} (written as {converted.ns.get_name(sig)})" for sig, want in ios.items()
                     if converted.ns.get_name(sig) != want)
    if renamed:
        raise SystemExit(f"{wiring_name}: ports of one name: {', '.join(renamed)}")
    rtl = converted.main_source + "\n"

    # a memory's initial content in the file itself, not in a $readmemh data file: zero, then its other words, each
    # a literal of the memory's width
    def inline_init(match):
        init, mem = match.group(1), match.group(2)
        declared = re.search(r"reg\s+(?:\[(\d+):0\]\s+)?" + re.escape(mem) + r"\s*\[", rtl)
        width = int(declared.group(1)) + 1 if declared and declared.group(1) else 1
        words = [int(w, 16) for w in converted.data_files[init].split()]
        lines = [f"\tbegin : {mem}_init",
                 "\t\tinteger i;",
                 f"\t\tfor (i = 0; i < {len(words)}; i = i + 1) {mem}[i] = 0;"]
        lines += [f"\t\t{mem}[{k}] = {width}'h{w:x};" for k, w in enumerate(words) if w != 0]
        return "\n".join(lines + ["\tend"])

    rtl = re.sub(r'\t\$readmemh\("([^"]+)", (\w+)\);', inline_init, rtl)

    # the circuits it instantiates, each once, CIRCT's source locations (temporary paths) dropped
    circuits = [re.sub(r"[ \t]*// [^\n]*\.mlir:[^\n]*", "", Path(s).read_text()) for s in dict.fromkeys(sources)]

    if used:
        circuits.append(RESET_SYNC.format(name=reset_sync))

    Path(target).write_text(
        f"// {name}: {wiring_name} as one module, written by mix ehls.verilog (elixir-hls); do not edit.\n"
        + rtl + "\n" + "\n".join(circuits))


if __name__ == "__main__":
    main()
