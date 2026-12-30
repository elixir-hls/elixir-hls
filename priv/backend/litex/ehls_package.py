"""
A block package written in elixir-hls (EHLS.Blocks circuits/0): its circuits are wiring of the application
(wirings.json, built by LevelWiring); this joins their ends (EHLS.Blocks endpoints/1, in packages.json) to
the SoC in place of a Python module of the package:

  * a register the CPU writes (`mode` "w"): a CSRStorage `<gateware>_<name>`, its value a level in :sys;
    its `written` event a level that is 1 in the cycle the written value is new in (each write by the CPU);
  * a register the CPU reads ("r"): a CSRStatus `<gateware>_<name>`, driven by the circuit's output;
  * a source (`kind` "source"): the package's source block, a FIFO of the events the circuit outputs to it
    (tap `<gateware>.<name>`), `buffer` deep, emptied while the instance using it is stopped (EventStream); an
    async FIFO to :sys when the tap is in another domain. Without `ready` a new event is dropped while it is
    full; with it (a waiting source) the level `ready` names, read by the circuits, is 1 while it takes a word
    (1 too while the instance using it is stopped, or if no pipeline uses the source: every word dropped);
  * a sink (`kind` "sink"): the package's sink block, `name()` at the end of a pipeline, that takes a value a cycle:
    an event in :sys the package's circuits read (input(name)), the value taken and a level that is 1 in the cycle
    it is new in; no event if no pipeline ends in it;
  * a port (`kind` "port", `mode` "in" or "out" as the application sees it): one level in :sys, driven by the
    package's circuits and read by the application's ("in"), or the other way round ("out"); 0 if nothing
    drives it. The reading side gets it registered, a cycle later: no combinational path crosses the package's
    edge, so the two sides' circuits cannot make a loop through two ports;
  * a memory (`kind` "memory", `mode` "w" the CPU writes, "r" it reads): block RAM of 32-bit words, the
    elements packed little-endian, at `offset` bytes in the package's Wishbone window `<gateware>_mem`
    (uncached; a read acknowledged with the word, one cycle after it is asked for; a write to a "w" memory
    writes the whole word if any byte select is set, one to an "r" memory nothing). The package's
    circuits have the other port, read(name, at) or write(name, at, data, when: we), in their domain
    (hls_wiring.py). Zeros at power-on, kept through resets.
  * a wire (`kind` "wire"): one level between the package's own circuits, in the same cycle;
  * pins (`kind` "pins", `mode` "in" or "out"), a bus ("bus") and a clock pin ("clock"): the package's pads,
    their timing and the build-time checks (balls, resources, clock names) in platform.extra_sdc, which
    elixir-hls' Gowin device backend (priv/backend/gowin/gowin_litex.py) writes and runs,
    the SDC naming their ports and the clocks as the Verilog does (functions of its namespace in extra_sdc),
    requested from the platform as `<gateware>_<name>` (its `io_standard`, an input's `pull` by the device
    backend's pin_pull). An input is read as it is (the circuits read it in a clock domain, timing: tells its
    clock); an output is driven by the circuits, 0 if none does; a bus is read on its pins and driven with
    its data while its enable (an endpoint of its own) is 1 (a Tristate), an input while nothing drives it. A clock pin gets its period
    (asynchronous to the other clocks: the circuits cross with cdc); `timing` puts the
    arrival window of an input (set_input_delay min / max) and the setup / hold of the device an output
    drives (set_output_delay) against that clock, and their paths in the timing report (platform.extra_sdc).

  * pads (`kind` "pads") and the package's Verilog modules (`verilog`, EHLS.Blocks verilog/1): the pads requested as
    the pins are (a keyword's subsignals as Subsignals of one resource: a differential pair), with their I/O standard
    and pull, and `drive`, `vccio`, `diff_termination` from the device backend (hls_litex.add_hls's device,
    pad_constraints(platform, balls, endpoint)); no tristate, no register: each module an Instance `<gateware>_<name>`
    with its parameters, its ports bound to the pads, the wires (its level, as the circuits'), the board's clock
    (the platform's default clock, its frequency checked) or constants; its sources added; its SDC lines with
    `{instance}` its name in the Verilog. A clock a module drives (`kind` "clock", `module`) is the level its port
    drives, constrained by the module's lines only.

Every register is made, wired or not, so that the runtime's register numbers (packages.json) all exist.
"""
import re

from migen import Constant, Instance, Memory, Mux, Signal
from migen.fhdl.specials import Tristate
from litex.build.generic_platform import IOStandard, Pins, Subsignal
from litex.gen import LiteXModule
from litex.soc.interconnect import wishbone
from litex.soc.interconnect.csr import CSRStatus, CSRStorage

from hls_wiring import EventStream, StreamHold


class _Registers(LiteXModule):
    def __init__(self, endpoints):
        self.written = {}
        self.csrs = {}
        for e in endpoints:
            if e["kind"] != "register":
                continue
            if e["mode"] == "w":
                csr = CSRStorage(e["width"], name=e["name"])
                if e.get("written"):
                    # (re: registered by the CSR, 1 in the cycle its storage is new in)
                    self.written[e["written"]] = csr.re
            else:
                csr = CSRStatus(e["width"], name=e["name"])
            # (attributes apart from the module's own: a register may be named "written"; the CSR's name is its own)
            setattr(self, f"endpoint_{e['name']}", csr)
            self.csrs[e["name"]] = csr


class _Memories(LiteXModule):
    """The package's memories behind one Wishbone slave (word addresses within the window)."""

    def __init__(self, memories):
        end = max(e["offset"] + e["depth"] * e["width"] // 8 for e in memories)
        # (8 bytes at least: the slave decodes the word address's low bits, at least one)
        self.size = 8
        while self.size < end:
            self.size *= 2
        self.bus = bus = wishbone.Interface(data_width=32, address_width=32, addressing="word")
        self.memories = {}
        bits = max((self.size // 4 - 1).bit_length(), 1)
        adr = bus.adr[:bits]
        ack = Signal()
        self.sync += ack.eq(bus.cyc & bus.stb & ~ack)
        self.comb += bus.ack.eq(ack)
        data = 0
        for e in memories:
            words = e["depth"] * e["width"] // 32
            base = e["offset"] // 4
            # (one word is two in the memory: Migen's port wants an address bit)
            memory = Memory(32, max(words, 2), init=[0] * max(words, 2), name=f"ehls_mem_{e['name']}")
            # the CPU's side of a memory the CPU writes: one port in the normal mode of a dual-port block (no read
            # while it writes), written out as a read port that does not read while the CPU writes and a write port
            # that never reads; the tools take the two, on one clock at one address, as one port. LiteX writes every
            # port of a memory with ports on several clocks as read-first, and one port that writes and reads so is
            # read-before-write, no mode of a dual-port block of the GW5A (PA2122). The CPU does not use the data of
            # its write cycle, so its reads are the same
            hit = Signal(name=f"hit_{e['name']}")
            port = memory.get_port(has_re=e["mode"] == "w", clock_domain="sys")
            self.specials += memory, port
            self.comb += [hit.eq((adr >= base) & (adr < base + words)), port.adr.eq(adr - base)]
            if e["mode"] == "w":
                wport = memory.get_port(write_capable=True, has_re=True, clock_domain="sys")
                self.specials += wport
                # once per access, the cycle before its ack
                we = Signal(name=f"we_{e['name']}")
                self.comb += [we.eq(hit & bus.cyc & bus.stb & bus.we & ~ack & (bus.sel != 0)),
                              port.re.eq(~we),
                              wport.adr.eq(adr - base), wport.we.eq(we), wport.dat_w.eq(bus.dat_w), wport.re.eq(0)]
            data = Mux(hit, port.dat_r, data)
            self.memories[e["name"]] = memory
        self.comb += bus.dat_r.eq(data)


class Package:
    """The provider of one package (in place of its module: level_input, level_output, BLOCKS)."""

    def __init__(self, description):
        self.gateware = description["gateware"]
        self.endpoints = {e["name"]: e for e in description.get("endpoints", [])}
        # (a bus's enable: an endpoint of the bus's description)
        self._enables = {e["enable"]: e["name"] for e in self.endpoints.values() if e["kind"] == "bus"}
        self.BLOCKS = {name: self._source(name) for name, e in self.endpoints.items() if e["kind"] == "source"}
        self.BLOCKS.update({name: self._sink(name) for name, e in self.endpoints.items() if e["kind"] == "sink"})
        self.PERIPHERALS = {}
        self._taken = {}           # a sink -> 1 in the cycle its value (_levels) is new in
        self._levels = {}          # name -> the Signal of a sink's value or of a port (one per SoC: one build)
        # a source's ready level -> the source
        self._ready = {e["ready"]: name for name, e in self.endpoints.items() if e["kind"] == "source" and e.get("ready")}
        self._read = {}            # name -> a port's value registered, the side reading it
        self._pads = None          # name -> (the level read, the level driven): add_to_soc
        self.verilog = description.get("verilog", [])
        self._clocks = {}          # name -> the clock a module's port drives
        self._modules = None       # the Verilog modules' Instances: add_to_soc

    def _registers(self, soc):
        # (names the builder gives its own modules later: hls_litex.add_hls)
        if self.gateware in ("hwstream", "ehls_level_taps", "ehls_stream_holds", "ehls_pin_pull") \
                or re.fullmatch(r"level_wiring\d+", self.gateware):
            raise SystemExit(f"{self.gateware}: a name of the SoC backend's; give the package another gateware name")
        if not hasattr(soc, self.gateware):
            setattr(soc, self.gateware, _Registers(self.endpoints.values()))
        registers = getattr(soc, self.gateware)
        if not isinstance(registers, _Registers):
            raise SystemExit(f"{self.gateware}: the SoC has another {self.gateware}; give the package another gateware name")
        return registers

    def add_to_soc(self, soc, level_outputs=()):
        self._registers(soc)
        self._memories(soc)
        self._add_pads(soc, level_outputs)
        self._add_modules(soc)

    def _pad(self, name):
        # (made by add_to_soc, which knows the outputs the circuits drive: before the circuits are built)
        if self._pads is None:
            raise SystemExit(f"{self.gateware}: its pins are made by add_to_soc, before the circuits are built")
        return self._pads[name]

    def _add_pads(self, soc, level_outputs):
        pads = [e for e in self.endpoints.values() if e["kind"] in ("pins", "bus", "clock", "pads") and not e.get("module")]
        if not pads or self._pads is not None:
            return
        import ehls_gpio
        platform = soc.platform
        gw = self.gateware
        # (a resource of the same name, the board's or another package's: request would take the first)
        taken = {r[0] for r in platform.constraint_manager.available + [m[0] for m in platform.constraint_manager.matched]}
        for e in pads:
            if f"{gw}_{e['name']}" in taken:
                raise SystemExit(f"{gw}: the pins {e['name']} are the platform's resource {gw}_{e['name']}, which it "
                                 f"has already; give the package another gateware name or the pins another name")
        platform.add_extension([
            (f"{gw}_{e['name']}", 0, *self._pins(e), IOStandard(e.get("io_standard", "LVCMOS33")),
             *([] if e["kind"] == "clock" or e.get("mode") == "out" or (e["kind"] == "pads" and e.get("pull") is None)
               else ehls_gpio._pull(soc, e.get("pull") or "none")),
             *(self._pad_constraints(soc, e) if e["kind"] == "pads" else []))
            for e in pads])
        registers = self._registers(soc)
        sdc = []
        self._pads = {}
        requested = {}

        # (a clock pin's name in the SDC, as the toolchain gives it: a name given to its period constraint (by
        # the board, later), else its port's)
        def clock_name(vns, pad):
            clocks = getattr(getattr(platform, "toolchain", None), "clocks", {})
            given = next((name for clk, (_, name) in clocks.items() if clk is pad), None)
            return given if given is not None else vns.get_name(pad)

        # (the ports' names in the Verilog: the namespace's, known when the SDC is written)
        def ports(e):
            return lambda vns: vns.get_name(requested[e["name"]]) + ("[*]" if e["width"] > 1 else "")

        for e in pads:
            name, pad = e["name"], platform.request(f"{gw}_{e['name']}")
            requested[name] = pad
            if e["kind"] == "pads":
                # (a Verilog module's: the record or the signal as requested)
                self._pads[name] = (pad, None)
                continue
            if e["kind"] == "clock":
                # (the clock named as its port in the Verilog, by the namespace, as the toolchain names it)
                platform.add_period_constraint(pad, e["period"])
                # (its domains meet the others' only through cdc)
                sdc.append(lambda vns, pad=pad: [f"set_clock_groups -asynchronous -group [get_clocks {{{clock_name(vns, pad)}}}]"])
                self._pads[name] = (pad, None)
            elif e["kind"] == "pins" and e["mode"] == "in":
                self._pads[name] = (pad, None)
            elif e["kind"] == "pins":
                driven = Signal(e["width"], name=f"{gw}_{name}_out")
                registers.comb += pad.eq(driven if name in level_outputs else 0)
                self._pads[name] = (None, driven)
            else:
                # (a bus: its data, and its enable, an endpoint of its own; signals of their own, as a device's lowering
                # indexes them per bit (Gowin's IOBUF each))
                enable = e["enable"]
                read, driven = Signal(e["width"], name=f"{gw}_{name}_in"), Signal(e["width"], name=f"{gw}_{name}_out")
                enabled, oe = Signal(name=f"{gw}_{enable}_out"), Signal(name=f"{gw}_{name}_oe")
                registers.comb += oe.eq(enabled if enable in level_outputs else 0)
                registers.specials += Tristate(pad, driven, oe, read)
                self._pads[enable] = (None, enabled)
                self._pads[name] = (read, driven)
            timing = e.get("timing")
            if timing:
                sdc.append(self._timing_sdc(lambda vns, c=timing["clock"]: clock_name(vns, requested[c]), timing, ports(e)))
        sdc.append(self._unique(platform, requested, clock_name))
        platform.extra_sdc = getattr(platform, "extra_sdc", []) + sdc

    @staticmethod
    def _pins(e):
        """A pad's pins as LiteX takes them: Pins, or a Subsignal each (a pads endpoint's subsignals)."""
        if e.get("subsignals"):
            return [Subsignal(sub, Pins(pin)) for sub, pin in e["subsignals"]]
        return [Pins(*e["pins"])]

    def _pad_constraints(self, soc, e):
        """The device's constraints of a pads endpoint (drive, the bank's VCCIO, the differential termination), from
        the device backend, which knows the balls' banks."""
        wanted = {k: e[k] for k in ("drive", "vccio", "diff_termination") if e.get(k) is not None}
        if not wanted:
            return []
        constraints = getattr(soc, "ehls_pad_constraints", None)
        if constraints is None:
            raise SystemExit(f"{self.gateware}: the pads {e['name']} ask for {', '.join(sorted(wanted))}: the target gave "
                             "add_hls no device backend that knows them (device=)")
        pins = [pin for _, pin in e["subsignals"]] if e.get("subsignals") else e["pins"]
        balls = soc.platform.constraint_manager.connector_manager.resolve_identifiers(pins)
        return constraints(soc.platform, balls, e)

    def _clock(self, name):
        """The clock a module's port drives, one Signal."""
        if name not in self._clocks:
            self._clocks[name] = Signal(name=f"{self.gateware}_{name}")
        return self._clocks[name]

    def _board_clock(self, soc, hz):
        """The board's clock (the platform's default clock), its frequency checked; a simulation's platform without
        one gets a pin of its own, board_clk."""
        platform = soc.platform
        name = getattr(platform, "default_clk_name", None)
        if name is None:
            # (one pin for every package that asks: the platform's)
            board = getattr(platform, "ehls_board_clk", None)
            if board is None:
                platform.add_extension([("board_clk", 0, Pins(1))])
                board = platform.ehls_board_clk = platform.request("board_clk")
            return board
        period = getattr(platform, "default_clk_period", None)
        if period is None or abs(1e9 / period - hz) > hz * 1e-6:
            raise SystemExit(f"{self.gateware}: its Verilog module takes the board's clock at {hz} Hz; the board's "
                             f"{name} is {'of no known period' if period is None else f'{1e9 / period:.0f} Hz'}")
        clk = platform.lookup_request(name, loose=True)
        return clk if clk is not None else platform.request(name)

    def _add_modules(self, soc):
        """The package's Verilog modules (verilog), each an Instance beside the circuits."""
        if self._modules is not None or not self.verilog:
            return
        registers = self._registers(soc)
        self._modules = {}
        sdc = []
        for m in self.verilog:
            items = {f"p_{k}": v for k, v in m["parameters"]}
            for p in m["ports"]:
                prefix = {"in": "i_", "out": "o_", "inout": "io_"}[p["direction"]]
                kind = p["kind"]
                if kind == "constant":
                    value = p["value"]
                elif kind == "board_clock":
                    value = self._board_clock(soc, p["hz"])
                elif kind == "pads":
                    record = self._pad(p["endpoint"])[0]
                    value = getattr(record, p["subsignal"]) if p.get("subsignal") else record
                elif kind == "clock":
                    value = self._clock(p["endpoint"])
                else:
                    value = self._level(p["endpoint"])
                items[prefix + p["port"]] = value
            instance = Instance(m["module"], name=m["instance"], **items)
            registers.specials += instance
            self._modules[m["name"]] = instance
            for path in m["sources"]:
                soc.platform.add_source(path)
            if m["sdc"]:
                sdc.append(lambda vns, lines=m["sdc"], instance=instance:
                           [line.replace("{instance}", vns.get_name(instance)) for line in lines])
        if sdc:
            soc.platform.extra_sdc = getattr(soc.platform, "extra_sdc", []) + sdc

    def _unique(self, platform, requested, clock_name):
        """At the build, every request made: no other port on a ball of the package's pins, no other request of a
        resource of its name, no other clock of the name the toolchain gives a clock pin (a function of the namespace
        giving no lines)."""
        gw = self.gateware

        def check(vns):
            ours = {id(pad): name for name, pad in requested.items()}
            # (a pads' subsignals: the signals the constraints name)
            for name, pad in requested.items():
                if hasattr(pad, "layout"):
                    for field in pad.layout:
                        ours[id(getattr(pad, field[0]))] = name
            # (each ball, the ports' bits on it)
            balls = {}
            for sig, pins, _, _ in platform.constraint_manager.get_sig_constraints():
                # (X: a pin left unplaced, on no ball)
                for bit, pin in enumerate(pins):
                    if pin != "X":
                        balls.setdefault(pin, []).append((sig, bit))
            for pin, bits in balls.items():
                mine = [ours[id(sig)] for sig, _ in bits if id(sig) in ours]
                if len(bits) > 1 and mine:
                    names = [vns.get_name(sig) + (f"[{bit}]" if len(sig) > 1 else "") for sig, bit in bits]
                    raise SystemExit(f"{gw}: the pin {pin} of {mine[0]} is on more than one port bit: {', '.join(names)}")
            # (a resource of the package's name requested once: the package's)
            for name in requested:
                key = (f"{gw}_{name}", 0)
                if sum(1 for resource, *_ in platform.constraint_manager.matched if resource[:2] == key) > 1:
                    raise SystemExit(f"{gw}: the resource {gw}_{name} of its pins {name} is requested again")
            # (every clock by the name the SDC gives it, as the toolchain has them, the package's among them; the SDC
            # lines a board writes itself are its own to keep apart)
            toolchain = getattr(platform, "toolchain", None)
            named = [(clk, explicit) for clk, (_, explicit) in getattr(toolchain, "clocks", {}).items()] + \
                [(clk, explicit) for clk, _, _, _, explicit in getattr(toolchain, "generated_clocks", [])]
            names = [(clk, explicit if explicit is not None else vns.get_name(clk)) for clk, explicit in named]
            for name, pad in requested.items():
                if not any(clk is pad for clk, _ in named):
                    continue
                # (its own declaration once; any other of that name, on another signal or on it again)
                mine = clock_name(vns, pad)
                if sum(1 for _, other in names if other == mine) > 1:
                    raise SystemExit(f"{gw}: the clock {name} would be named {mine} in the SDC, another clock's name")
            return []
        return check

    @staticmethod
    def _timing_sdc(clock, timing, port):
        """A pad's timing as SDC lines, a function of the namespace (its port's final name)."""
        def lines(vns):
            p, clock_name = port(vns), clock(vns)
            out = []
            if "max" in timing:
                out += [f"set_input_delay -clock {clock_name} -max {timing['max']:.3f} [get_ports {{{p}}}]",
                        f"set_input_delay -clock {clock_name} -min {timing['min']:.3f} [get_ports {{{p}}}]",
                        f"report_timing -setup -max_paths 40 -from [get_ports {{{p}}}]",
                        f"report_timing -hold -max_paths 40 -from [get_ports {{{p}}}]"]
            if "setup" in timing:
                out += [f"set_output_delay -clock {clock_name} -max {timing['setup']:.3f} [get_ports {{{p}}}]",
                        f"set_output_delay -clock {clock_name} -min {-timing['hold']:.3f} [get_ports {{{p}}}]",
                        f"report_timing -setup -max_paths 40 -to [get_ports {{{p}}}]",
                        f"report_timing -hold -max_paths 40 -to [get_ports {{{p}}}]"]
            return out
        return lines

    def _memories(self, soc):
        memories = [e for e in self.endpoints.values() if e["kind"] == "memory"]
        if not memories:
            return None
        name = f"{self.gateware}_mem"
        if hasattr(soc, name) and not isinstance(getattr(soc, name), _Memories):
            raise SystemExit(f"{self.gateware}: the SoC has another {name}; give the package another gateware name")
        if not hasattr(soc, name):
            window = _Memories(memories)
            setattr(soc, name, window)
            if hasattr(soc, "bus"):
                from litex.soc.integration.soc import SoCRegion
                soc.bus.add_slave(name=name, slave=window.bus, region=SoCRegion(size=window.size, cached=False))
        return getattr(soc, name)

    def memory(self, soc, name):
        """A memory of the package (32-bit words) and its endpoint, for the circuits' port."""
        e = self.endpoints.get(name)
        if e is None or e["kind"] != "memory":
            raise SystemExit(f"{self.gateware}: no memory {name}")
        return self._memories(soc).memories[name], e

    def _level(self, name):
        """The level of a sink's value, a port or a wire: one Signal, whoever asks first (wiring or pipeline)."""
        if name in self._ready:
            # (1 unless the source's FIFO, built with the pipeline that uses it, drives it)
            if name not in self._levels:
                self._levels[name] = Signal(reset=1, name=f"{self.gateware}_{name}")
            return self._levels[name]
        e = self.endpoints[name]
        if name not in self._levels:
            width = sum(w for w, _ in e["fields"]) if e["kind"] == "sink" else e["width"]
            self._levels[name] = Signal(width, name=f"{self.gateware}_{name}")
        return self._levels[name]

    def event_input(self, soc, name):
        """1 in the cycle a sink's value (level_input) is new in."""
        if name not in self._taken:
            self._taken[name] = Signal(name=f"{self.gateware}_{name}_taken")
        return self._taken[name]

    def level_input(self, soc, name):
        registers = self._registers(soc)
        if name in registers.written:
            return registers.written[name]
        if name in self._ready:
            return self._level(name)
        e = self.endpoints.get(name)
        if e is not None and e["kind"] == "clock" and e.get("module"):
            return self._clock(name)
        if e is not None and e["kind"] in ("pins", "bus", "clock"):
            return self._pad(name)[0]
        if e is not None and e["kind"] in ("sink", "wire"):
            # (a wire: the level its driver outputs, in the same cycle)
            return self._level(name)
        if e is not None and e["kind"] == "port":
            if name not in self._read:
                read = Signal(e["width"], name=f"{self.gateware}_{name}_read")
                registers.sync += read.eq(self._level(name))
                self._read[name] = read
            return self._read[name]
        if e is None or e["kind"] != "register" or e["mode"] != "w":
            raise SystemExit(f"{self.gateware}: no register {name} the CPU writes")
        return registers.csrs[name].storage

    def level_output(self, soc, name):
        e = self.endpoints.get(name)
        if (e is not None and e["kind"] in ("pins", "bus")) or name in self._enables:
            return self._pad(name)[1]
        if e is not None and e["kind"] in ("port", "wire"):
            return self._level(name)
        if e is None or e["kind"] != "register" or e["mode"] != "r":
            raise SystemExit(f"{self.gateware}: no register {name} the CPU reads")
        return self._registers(soc).csrs[name].status

    def _sink(self, name):
        e = self.endpoints[name]

        def build(soc, enable):
            value = self._level(name)
            fields = [w for w, _ in e["fields"]]
            lane = 64 if len(fields) == 1 and fields[0] > 32 else 32
            # (nothing taken while the pipeline is stopped, what its links still hold)
            return StreamHold(value, Constant(0, 1), self.event_input(soc, name), fields, lane, takes=enable)

        return build

    def _source(self, name):
        e = self.endpoints[name]
        tap = f"{self.gateware}.{name}"

        def build(soc, enable):
            if tap not in soc.ehls_level_taps:
                raise SystemExit(f"{self.gateware}: the source {name} is used, but no circuit of the package outputs to it")
            payload, occurs = soc.ehls_level_taps[tap]
            fields = [tuple(f) for f in e["fields"]]
            signed = len(fields) == 1 and fields[0][1]
            domain = getattr(soc, "ehls_level_tap_domains", {}).get(tap, "sys")
            ready = self._level(e["ready"]) if e.get("ready") else None
            return EventStream(payload, occurs, enable, ~enable, e["buffer"], signed, fields, ready=ready, domain=domain)

        return build
