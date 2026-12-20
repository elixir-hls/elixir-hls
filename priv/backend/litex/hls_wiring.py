"""Connect named FPGA level ports without stream framing.

The registers of the value graph (a clocked transform's output and state, reg, events, samples) are
collected first and made at the end, so that bits which always hold the same value are one flip-flop:
see LevelWiring._registers. Synchronizer chains and FIFOs are not among them and are never shared.
"""
import json
import re
from hashlib import sha256
from pathlib import Path

from litex.gen import LiteXModule
from litex.soc.interconnect import stream
from migen import (Case, Cat, ClockDomain, ClockDomainsRenamer, ClockSignal, Constant, If, Instance, Memory, Mux,
                   Replicate, ResetInserter, ResetSignal, Signal)
from migen.fhdl.structure import _Slice
from migen.genlib.cdc import MultiReg
from migen.genlib.fifo import AsyncFIFO
from migen.genlib.resetsync import AsyncResetSynchronizer

from hls_litex_blocks import Ticks


def _lane(value):
    if len(value) < 64:
        return Cat(value, Constant(0, 64 - len(value)))
    return value


def _input_lanes(value, fields):
    offset = 0
    for width in fields:
        yield _lane(value[offset:offset + width])
        offset += width


def _output_lanes(widths):
    lanes = [Signal(64) for _ in widths]
    return lanes, Cat(*(lane[:width] for lane, width in zip(lanes, widths)))


class LevelWiring(LiteXModule):
    def __init__(self, soc, description, providers, hw_dir, merge_registers=None):
        values = []
        available = []
        self.stream_holds = {}
        if merge_registers is None:
            # EHLS.merge_registers?/0 where the wiring was compiled (config :elixir_hls, merge_registers:)
            merge_registers = description.get("merge_registers", True)
        self._merge = merge_registers
        self._requests = []      # (domain, register, next value, update condition): see _register
        self._held = {}          # id(register) -> its index in _requests
        self._lanes = {}         # id(output lane) -> (instance, its bits' drivers, the instance's inputs)
        self._keep = []          # what the tables refer to by id(), kept alive while they are in use
        self._queues = 0         # cdc queues with their own reset domains

        def endpoint(spec):
            return providers[spec["provider"]].level_input(soc, spec["name"])

        domains = {"sys": "sys"}
        prefix = sha256(description.get("name", "").encode()).hexdigest()[:16]
        for name, spec in description.get("domains", {}).items():
            domains[name] = f"ehls_{prefix}_{name}"
            # (no reset: a domain without one, its registers' values from power-on only)
            domain = ClockDomain(domains[name], reset_less="reset" not in spec)
            self.clock_domains += domain
            self.comb += domain.clk.eq(endpoint(spec["clock"]))
            if spec.get("reset_sys"):
                # (a level of :sys, with the SoC's reset: asserted at once, released on the domain's clock, so that
                # it reaches the domain while that clock is stopped)
                self.specials += AsyncResetSynchronizer(domain, endpoint(spec["reset"]) | ResetSignal("sys"))
            elif "reset" in spec:
                self.comb += domain.rst.eq(endpoint(spec["reset"]))

        for node in description["nodes"]:
            op = node["op"]
            domain_name = domains[node.get("domain", "sys")]
            sync = getattr(self.sync, domain_name)
            if op == "input":
                observed = 1
                ports = [providers[p["provider"]].level_input(soc, p["name"]) for p in node["ports"]]
                value = ports[0] if len(ports) == 1 else Cat(*ports)
            elif op == "const":
                observed = 1
                value = Constant(node["value"], node["width"])
            elif op == "reset":
                # the domain's reset as the domain has it (a level of :sys synchronized for it, a pin as it is)
                observed = 1
                value = ResetSignal(domain_name)
            elif op == "stream_hold":
                payload = Signal(node["width"], reset=node["initial"])
                mode = node.get("mode", "value")
                accepted = None if mode == "value" else Signal()
                value = Cat(accepted, payload) if mode == "clocked" else payload
                observed = accepted if mode == "event" else 1
                self.stream_holds[node["name"]] = (payload, accepted, node.get("fields"))
            elif op == "tuple":
                # the fields side by side, the first in the least-significant bits
                sources = node["sources"]
                value = Cat(*(values[s][:width] for s, width in zip(sources, node["fields"])))
                observed = 1
                for s in sources:
                    if not isinstance(available[s], int):
                        observed = available[s] if isinstance(observed, int) else observed & available[s]
            else:
                source = values[node["source"]]
                observed = available[node["source"]]
                if op in ("to_clocked", "to_value"):
                    value = source
                elif op == "clock_event":
                    payload = Signal(len(source), reset=node["initial"])
                    valid = Signal()
                    self._register(domain_name, valid, observed)
                    self._register(domain_name, payload, source, observed)
                    value = Cat(valid, payload)
                    observed = 1
                elif op == "to_event":
                    seen = Signal()
                    previous = Signal(node["width"])
                    self._register(domain_name, previous, source, observed)
                    self._register(domain_name, seen, Constant(1, 1), observed)
                    edge = node["edge"]
                    changed = source != previous
                    if edge == "rising":
                        changed = source & ~previous
                    elif edge == "falling":
                        changed = ~source & previous
                    value = source
                    observed = observed & seen & changed
                elif op in ("comb", "clocked_transform"):
                    module = node["module"]
                    inputs = list(_input_lanes(source, node.get("input_fields", [len(source)])))
                    output_fields = node.get("output_fields", [node["width"]])
                    outputs, result = _output_lanes(output_fields)
                    if op == "clocked_transform":
                        # reset: false, the state (and a registered output) outside the domain's reset: its
                        # initial value at power-on only, the step going on through reset
                        kept = node.get("reset", True) is False
                        if kept and not isinstance(observed, int):
                            # an input waiting for startup is not available in reset: its flag goes low only at
                            # the first edge in reset, so the step must not take that edge
                            observed = observed & ~ResetSignal(domain_name, allow_reset_less=True)
                        state_fields = node.get("state_fields", [node["state_width"]])
                        # (an input always available: its registered output too, only one edge later at the start)
                        always = isinstance(observed, int) and observed == 1
                        if any("shared" in rom for rom in node.get("roms", [])):
                            # a memory shared with the CPU holds what the CPU wrote, no content known here: the
                            # step waits for the read port's first edge (its address taken), its output the
                            # initial value till then
                            ready = Signal(reset_less=True)
                            sync += ready.eq(1)
                            observed = ready if isinstance(observed, int) else observed & ready
                        # a memory's write {we, addr, data} (memory: [...], EHLS.ClockedMemory) is a part of the state
                        # that is no register: the step receives it as zeros, its next value drives the write port
                        writes = {rom["write"]["field"] + i for rom in node.get("roms", []) if "write" in rom
                                  for i in range(3)}
                        # (a memory shared with the CPU, memory: [part: endpoint]: its part is such a write too, zeros
                        # for one the step only reads)
                        writes |= {shared["field"] + i for shared in node.get("shared", []) for i in range(3)}
                        if writes:
                            registers, register_initial, offset = [], 0, 0
                            for k, width in enumerate(state_fields):
                                if k not in writes:
                                    part = (node["state_initial"] >> offset) & ((1 << width) - 1)
                                    register_initial |= part << sum(registers)
                                    registers.append(width)
                                offset += width
                            stored = Signal(max(sum(registers), 1), reset=register_initial, reset_less=kept)
                            pieces, at = [], 0
                            for k, width in enumerate(state_fields):
                                if k in writes:
                                    pieces.append(Constant(0, width))
                                else:
                                    pieces.append(stored[at:at + width])
                                    at += width
                            state = Cat(*pieces)
                            value = Signal(node["width"], reset=node["initial"], reset_less=kept)
                        else:
                            state = stored = Signal(node["state_width"], reset=node["state_initial"], reset_less=kept)
                        value = Signal(node["width"], reset=node["initial"], reset_less=kept)
                        inputs.extend(_input_lanes(state, state_fields))
                        state_outputs, next_state = _output_lanes(state_fields)
                        outputs.extend(state_outputs)
                        if writes:
                            following = Cat(*(lane[:width] for k, (lane, width) in enumerate(zip(state_outputs, state_fields))
                                              if k not in writes))
                        else:
                            following = next_state
                        for rom in node.get("roms", []):
                            inputs.append(_lane(self._rom(prefix, domain_name, rom, state, next_state,
                                                          state_fields, node["state_initial"], observed, kept,
                                                          soc, providers)))
                        for shared in node.get("shared", []):
                            if shared["side"] == "write":
                                memory, e = providers[shared["provider"]].memory(soc, shared["name"])
                                self._shared_write(domain_name, memory, e, shared["field"], next_state, state_fields,
                                                   observed, kept)
                        if node.get("output") == "comb":
                            # only the state registered: the output from the current input and state, in the
                            # same cycle (a field of the state comes out as the register itself, nothing between
                            # it and a pad); the initial value only while the input is not available yet
                            if isinstance(observed, int):
                                self.comb += value.eq(result)
                            else:
                                self.comb += If(observed, value.eq(result)).Else(value.eq(node["initial"]))
                            self._capture(domain_name, observed, (stored, following))
                        else:
                            observed = self._capture(domain_name, observed, (value, result), (stored, following))
                        if always:
                            # (behind the shared read's gate, a power-on flag: the output still always available,
                            # its initial value till the gate opens)
                            observed = 1
                    else:
                        value = result
                    args = {f"i_arg{i}": lane for i, lane in enumerate(inputs)}
                    if len(outputs) == 1:
                        args["o_value"] = outputs[0]
                    else:
                        args.update({f"o_value{i}": lane for i, lane in enumerate(outputs)})
                    instance = Instance(module, **args)
                    self.specials += instance
                    rtl = Path(hw_dir) / (module + ".comb.sv")
                    self._drive(instance, Path(hw_dir) / (module + ".comb.drivers.json"), rtl, outputs, inputs)
                    soc.platform.add_source(str(rtl))
                elif op in ("sync", "cdc_bit"):
                    value = Signal()
                    depth = 2
                    settled = Signal(depth)
                    self.specials += MultiReg(source, value, domain_name, n=depth)
                    if op == "cdc_bit" and not isinstance(observed, int):
                        ready = Signal()
                        self.specials += MultiReg(observed, ready, domain_name, n=depth)
                        observed = ready
                    sync += settled.eq(Cat(observed, settled[:-1]))
                    observed = settled[-1]
                elif op == "cdc_related":
                    # between domains of related clocks (one source, edges coinciding; the paths between them
                    # timed): one register in the receiving domain, and the source's readiness through one the same way
                    value = Signal(node["width"])
                    sync += value.eq(source)
                    if not isinstance(observed, int):
                        ready = Signal()
                        sync += ready.eq(observed)
                        observed = ready
                elif op in ("cdc_queue", "cdc_snapshot"):
                    # cdc_queue: an event FIFO (mode: :fifo); cdc_snapshot: the latest whole word (mode: :snapshot),
                    # by a handshake, with no queue
                    origin = domains[node["from"]]
                    write_side, read_side = origin, domain_name
                    if node.get("reset"):
                        # the crossing's own domains on the two clocks, both reset when either domain is, so that the
                        # domains may reset apart. A side's reset (raw) is asserted at once and released on its clock
                        # two edges after both domains are out of theirs; its pointer (or toggle) is cleared on those
                        # edges. A side's own domain is out of reset once its own and the other side's raw resets are:
                        # a side whose clock is stopped clears its state only when it is back, and until then the
                        # other side neither reads its old state nor writes against it
                        self._queues += 1
                        either = ResetSignal(origin) | ResetSignal(domain_name)
                        sides = {}
                        for side, clock in (("write", origin), ("read", domain_name)):
                            # (ehlsq_: apart from the declared domains' ehls_<prefix>_<name>)
                            raw = ClockDomain(f"ehlsq_{prefix}_{self._queues}_{side}_raw")
                            queue = ClockDomain(f"ehlsq_{prefix}_{self._queues}_{side}")
                            self.clock_domains += raw, queue
                            self.comb += [raw.clk.eq(ClockSignal(clock)), queue.clk.eq(ClockSignal(clock))]
                            self.specials += AsyncResetSynchronizer(raw, either)
                            sides[side] = raw, queue
                        for side, other in (("write", "read"), ("read", "write")):
                            raw, queue = sides[side]
                            other_in_reset = Signal()
                            self.specials += MultiReg(sides[other][0].rst, other_in_reset, raw.name, reset=1)
                            self.comb += queue.rst.eq(raw.rst | other_in_reset)
                        write_side, read_side = sides["write"][1].name, sides["read"][1].name
                    # (the synchronizers keep their state through a reset: with the crossing's own reset they are
                    # refilled while a side waits for the other's raw reset to fall (two stages, as theirs), with
                    # pointers and toggles cleared before it fell; without a reset, after power-on, the reader waits
                    # until they hold the other side's state)
                    readable = Signal()
                    settled = 1
                    if not node.get("reset"):
                        settling = Signal(3, reset=0b111)
                        sync += settling.eq(settling >> 1)
                        settled = settling == 0
                    value = Signal(node["width"])
                    if op == "cdc_snapshot":
                        # The write side takes the source into `hold` and flips `request` when the read side has
                        # answered the previous word (its `answer` seen equal to `request`); the read side, seeing the
                        # request differ from its answer two of its clocks later, takes `hold` (still, the write side
                        # waits for the answer) and flips `answer`, seen by the write side two of its clocks later.
                        # One word per round trip; a source word in between is skipped
                        hold = Signal(node["width"])
                        request, answer = Signal(), Signal()
                        request_seen, answer_seen = Signal(), Signal()
                        self.specials += MultiReg(request, request_seen, read_side)
                        self.specials += MultiReg(answer, answer_seen, write_side)
                        take = Signal()
                        self.comb += [
                            take.eq((request == answer_seen) & observed
                                    & ~ResetSignal(write_side, allow_reset_less=True)),
                            readable.eq((request_seen != answer) & settled
                                        & ~ResetSignal(read_side, allow_reset_less=True)),
                        ]
                        write_sync, read_sync = getattr(self.sync, write_side), getattr(self.sync, read_side)
                        write_sync += If(take, hold.eq(source), request.eq(~request))
                        read_sync += If(readable, answer.eq(~answer))
                        observed = self._capture(domain_name, readable, (value, hold))
                    else:
                        fifo = ClockDomainsRenamer({"write": write_side, "read": read_side})(
                            AsyncFIFO(node["width"], node["depth"])
                        )
                        self.submodules += fifo
                        self.comb += [
                            readable.eq(fifo.readable & settled & ~ResetSignal(read_side, allow_reset_less=True)),
                            fifo.din.eq(source),
                            fifo.we.eq(observed & ~ResetSignal(write_side, allow_reset_less=True)),
                            fifo.re.eq(readable),
                        ]
                        if node.get("event"):
                            occurs = Signal()
                            self._register(domain_name, occurs, readable)
                            self._register(domain_name, value, fifo.dout, readable)
                            observed = occurs
                        else:
                            observed = self._capture(domain_name, readable, (value, fifo.dout))
                else:
                    # reset: false, a register outside the domain's reset (initial at power-on only)
                    value = Signal(node["width"], reset=node["initial"],
                                   reset_less=node.get("reset", True) is False)
                    if op == "event_hold":
                        # The reset value is a usable level before any event arrives.
                        self._register(domain_name, value, source, observed)
                        observed = 1
                    elif op == "reg" and node.get("clock"):
                        observed = self._capture(domain_name, observed, (value, source))
                    elif op == "reg":
                        self._register(domain_name, value, source)
                        if not isinstance(observed, int):
                            registered = Signal()
                            self._register(domain_name, registered, observed)
                            observed = registered
                    elif op == "sample":
                        sampled = Signal()
                        if node["rate"] > soc.sys_clk_freq:
                            raise ValueError(
                                f"{description['name']}: sample tick rate {node['rate']} Hz "
                                f"exceeds the system clock ({soc.sys_clk_freq:g} Hz)"
                            )
                        ticks = Ticks(soc, Constant(1), node["rate"])
                        self.submodules += ticks
                        self.comb += ticks.source.ready.eq(1)
                        tick = ticks.source.valid & observed
                        self._register(domain_name, value, source, tick)
                        self._register(domain_name, sampled, Constant(1, 1), tick)
                        observed = sampled
                    else:
                        raise ValueError(f"unknown level operation {op}")
            values.append(value)
            available.append(observed)

        self._make_registers(merge_registers)

        self.taps = {}
        # (the Migen domain of a tap not in :sys: a package's source in another clock domain)
        self.tap_domains = {}
        for tap in description.get("taps", []):
            source = tap["source"]
            occurs = available[source]
            if "condition" in tap:
                # (the condition counts once it is available too: e.g. a synchronized signal settling)
                condition = available[tap["condition"]]
                occurs = values[tap["condition"]] & occurs & (1 if isinstance(condition, int) else condition)
            # (nothing offered while the domain is in reset: its circuits hold their reset state, no new word)
            domain = domains[tap.get("domain", "sys")]
            in_reset = ResetSignal(domain, allow_reset_less=True)
            if in_reset is not None:
                occurs = occurs & ~in_reset
            self.taps[tap["name"]] = (values[source], occurs)
            self.tap_domains[tap["name"]] = domain

        for output in description["outputs"]:
            value = values[output["source"]]
            offset = 0
            for port in output["ports"]:
                target = providers[port["provider"]].level_output(soc, port["name"])
                part = value if offset == 0 and len(target) == len(value) else value[offset:offset + len(target)]
                self.comb += target.eq(part)
                offset += len(target)


    def _write_enable(self, domain, enable, update, kept):
        # a memory's write at the edge the step takes (in reset only with the state outside it)
        if isinstance(update, int):
            enable = enable if update else Constant(0, 1)
        else:
            enable = enable & update
        if not kept:
            enable = enable & ~ResetSignal(domain, allow_reset_less=True)
        return enable

    def _shared_write(self, domain, memory, e, field, next_state, fields, update, kept):
        """The step's write {we, addr, data} into a memory it shares with the CPU (32-bit words, the elements
        packed little-endian): the element's lane of its word."""
        at = sum(fields[:field])
        width = e["width"]
        lanes = 32 // width
        shift = (lanes - 1).bit_length()
        enable = self._write_enable(domain, next_state[at], update, kept)
        waddr = next_state[at + 1:at + 1 + fields[field + 1]]
        wdata = next_state[at + 1 + fields[field + 1]:at + 1 + fields[field + 1] + fields[field + 2]]
        port = memory.get_port(write_capable=True, we_granularity=width if lanes > 1 else 0, clock_domain=domain)
        self.specials += port
        lane = waddr[:shift] if shift else 0
        # (a memory of one word: every bit of the index a lane)
        self.comb += [port.adr.eq(waddr[shift:] if len(waddr) > shift else 0),
                      port.dat_w.eq(Replicate(wdata[:width], lanes))]
        if lanes > 1:
            self.comb += port.we.eq(Cat(*(enable & (lane == i) for i in range(lanes))))
        else:
            self.comb += port.we.eq(enable)

    def _rom(self, prefix, domain, rom, state, next_state, fields, initial, update, kept=False, soc=None, providers=None):
        """A table of a clocked transform in block RAM: a Memory with one synchronous read port,
        as LiteX's Memory with init. The table is read at a field of the state, so the port's address
        register is made to hold what that field holds: at each edge it takes the value the field
        takes (its reset value in reset, the next state when the transform updates, else the field as
        it is; with kept, a state outside the reset, the same in reset too), and the word after the edge
        is the entry at the field. An index past the last entry
        reads 0, as on the CPU: one flip-flop notes it at the same edge. Before the first edge the
        word is the entry at the field's initial value."""
        k = rom["field"]
        offset = sum(fields[:k])
        width = rom["address_width"]
        signed = rom.get("sign_extend", False)

        # the field's value as the step reads it, cut or extended to the address
        def low(value, w):
            if w >= width:
                return value[:width]
            return Cat(value, Replicate(value[w - 1] if signed else 0, width - w))

        current = low(state[offset:offset + fields[k]], fields[k])
        following = low(next_state[offset:offset + fields[k]], fields[k])
        reset = (initial >> offset) & ((1 << fields[k]) - 1)
        if signed and reset >> (fields[k] - 1):
            reset -= 1 << fields[k]
        reset &= (1 << width) - 1
        address = Signal(width)
        taken = (following if update else current) if isinstance(update, int) else Mux(update, following, current)
        if kept:
            self.comb += address.eq(taken)
        else:
            self.comb += address.eq(Mux(ResetSignal(domain, allow_reset_less=True), reset, taken))

        if "shared" in rom:
            # a memory shared with the CPU (the package's, 32-bit words, the elements packed little-endian): the
            # word at the element's address, and its lane, registered at the same edge as the port's address
            memory, e = providers[rom["shared"]["provider"]].memory(soc, rom["shared"]["name"])
            lanes = 32 // e["width"]
            shift = (lanes - 1).bit_length()
            port = memory.get_port(clock_domain=domain)
            self.specials += port
            self.comb += port.adr.eq(address[shift:] if len(address) > shift else 0)
            out = Signal(rom["width"])
            if lanes > 1:
                lane = Signal(shift, reset_less=True)
                sync = getattr(self.sync, domain)
                sync += lane.eq(address[:shift])
                self.comb += Case(lane, {i: out.eq(port.dat_r[i * e["width"]:(i + 1) * e["width"]])
                                         for i in range(lanes)})
            else:
                self.comb += out.eq(port.dat_r)
            # (before the first edge, when the step takes nothing: zeros)
            started = Signal(reset_less=True)
            sync = getattr(self.sync, domain)
            sync += started.eq(1)
            word = Signal(rom["width"])
            self.comb += word.eq(Mux(started, out, 0))
            return word

        label = re.sub(r"[^A-Za-z0-9_]", "_", rom["name"].rsplit(".", 1)[-1])
        # one entry is two in the memory (Migen's port wants an address bit): the second reads 0, as past the end
        depth = max(rom["depth"], 2)
        init = rom["init"] + [0] * (depth - rom["depth"])
        memory = Memory(rom["width"], depth, init=init, name=f"ehls_{prefix}_rom_{label}")
        port = memory.get_port(clock_domain=domain)
        self.specials += memory, port
        self.comb += port.adr.eq(address[:len(port.adr)])
        sync = getattr(self.sync, domain)
        word = port.dat_r
        if "write" in rom:
            # a memory: written at the edge from the step's next state {we, addr, data} (in reset only outside it).
            # The read port reads at its registered address after the edge (Migen: dat_r = mem[adr_r]), so a read at
            # the address written at that edge already sees the word written, as the step's next call does
            at = sum(fields[:rom["write"]["field"]])
            enable = self._write_enable(domain, next_state[at], update, kept)
            waddr = next_state[at + 1:at + 1 + fields[rom["write"]["field"] + 1]]
            wdata = next_state[at + 1 + fields[rom["write"]["field"] + 1]:
                               at + 1 + fields[rom["write"]["field"] + 1] + fields[rom["write"]["field"] + 2]]
            wport = memory.get_port(write_capable=True, clock_domain=domain)
            self.specials += wport
            self.comb += [wport.adr.eq(waddr), wport.dat_w.eq(wdata), wport.we.eq(enable)]
        if 1 << width != depth:
            inside = Signal(reset_less=True)
            sync += inside.eq(address < rom["depth"])
            word = Mux(inside, word, 0)
        # before the first edge the port's address register has taken nothing (a start without a reset): the
        # entry at the field's initial value, which the state's register holds from configuration
        started = Signal(reset_less=True)
        sync += started.eq(1)
        out = Signal(rom["width"])
        self.comb += out.eq(Mux(started, word, init[reset] if reset < depth else 0))
        return out

    def _capture(self, domain, observed, *pairs):
        for register, value in pairs:
            self._register(domain, register, value, observed)
        if isinstance(observed, int):
            return observed

        updated = Signal()
        self._register(domain, updated, Constant(1, 1), observed)
        return updated

    def _register(self, domain, register, value, when=1):
        """`register` (a Signal, its reset value its initial value) takes `value` at each clock of
        `domain` in which `when` is 1. Made by _make_registers."""
        if isinstance(value, int):
            value = Constant(value, len(register))
        self._held[id(register)] = len(self._requests)
        self._requests.append((domain, register, value, when))
        self._keep.append(register)

    def _drive(self, instance, table, rtl, outputs, inputs):
        """Note what drives each bit of the combinational instance's output lanes, from the table
        compile_comb.sh writes next to its RTL (without it, each lane is a signal of its own). A table
        made for other RTL than the one beside it is refused."""
        if not self._merge or not table.exists():
            return
        table_data = json.loads(table.read_text())
        drivers = table_data["outputs"]
        made_for = table_data.get("rtl_sha256")
        if made_for is not None and rtl.exists() and made_for != sha256(rtl.read_bytes()).hexdigest():
            raise ValueError(f"{table}: made for other RTL than {rtl.name}; compile the circuits again")
        if len(drivers) != len(outputs) or any(len(d) != len(lane) for d, lane in zip(drivers, outputs)):
            raise ValueError(f"{table}: does not fit {instance.of}'s output lanes (made for another RTL?)")
        for lane, bits in zip(outputs, drivers):
            self._lanes[id(lane)] = (id(instance), bits, inputs)
        self._keep += [instance, *outputs, *inputs]

    def _make_registers(self, merge):
        """Make the registers asked for with _register, one flip-flop for bits that always hold the
        same value: the same domain, update condition and initial (= reset) value, and a next value
        that is the same bit (of a signal, of a combinational instance's output as its drivers table
        says, or of registers already found to be one), and both in or both outside the reset. Bits are first all apart and joined while
        that finds more, so only bits that are equal at every clock end up together."""
        requests = self._requests
        bits = [(r, b) for r, req in enumerate(requests) for b in range(len(req[1]))]
        parent = {bit: bit for bit in bits}

        def find(bit):
            while parent[bit] != bit:
                parent[bit] = parent[parent[bit]]
                bit = parent[bit]
            return bit

        def key(e, i):
            """What bit i of expression e is, as far as can be told by its structure."""
            if isinstance(e, int):
                return ("const", (e >> i) & 1)
            if isinstance(e, Constant):
                return ("const", (e.value >> i) & 1 if i < len(e) else 0)
            if isinstance(e, _Slice):
                return key(e.value, e.start + i) if i < e.stop - e.start else ("const", 0)
            if isinstance(e, Cat):
                for part in e.l:
                    if i < len(part):
                        return key(part, i)
                    i -= len(part)
                return ("const", 0)
            if isinstance(e, Signal):
                if id(e) in self._held:
                    return ("reg",) + find((self._held[id(e)], i)) if i < len(e) else ("const", 0)
                if id(e) in self._lanes:
                    instance, drivers, inputs = self._lanes[id(e)]
                    if i >= len(drivers):
                        return ("const", 0)
                    d = drivers[i]
                    if len(d) == 1:
                        return ("const", d[0])
                    if d[0] == "in":
                        return key(inputs[d[1]], d[2])
                    return ("comb", instance, d[1], d[2])
                return ("signal", id(e), i)
            return ("expr", id(e), i)

        while merge:
            groups = {}
            for r, b in bits:
                domain, register, value, when = requests[r]
                groups.setdefault((domain, key(when, 0), (register.reset.value >> b) & 1,
                                   register.reset_less, key(value, b)),
                                  []).append((r, b))
            joined = False
            for group in groups.values():
                first = find(group[0])
                for bit in group[1:]:
                    other = find(bit)
                    if other != first:
                        parent[max(first, other)] = min(first, other)
                        first = min(first, other)
                        joined = True
            if not joined:
                break

        flops = {}
        for r, (domain, register, value, when) in enumerate(requests):
            kept = [b for b in range(len(register)) if find((r, b)) == (r, b)]
            if len(kept) == len(register):
                flop, update = register, register.eq(value)
            else:
                if not kept:
                    continue
                flop = Signal(len(kept), reset=sum(((register.reset.value >> b) & 1) << k
                                                    for k, b in enumerate(kept)),
                              reset_less=register.reset_less)
                update = flop.eq(Cat(*(value[b] for b in kept)))
            for k, b in enumerate(kept):
                flops[(r, b)] = flop[k] if flop is not register else register[b]
            sync = getattr(self.sync, domain)
            sync += update if isinstance(when, int) else If(when, update)
        for r, (_, register, _, _) in enumerate(requests):
            if not all(find((r, b)) == (r, b) for b in range(len(register))):
                self.comb += register.eq(Cat(*(flops[find((r, b))] for b in range(len(register)))))
        self._requests, self._held, self._lanes, self._keep = [], {}, {}, []


class StreamHold(LiteXModule):
    """The last value a stream gave, in `value` (its fields' widths: `fields`, each in a `lane` bits wide lane of
    the link), back to value's reset while `reset` is set; a value taken only while `takes` is."""
    def __init__(self, value, reset, accepted=None, fields=None, lane=32, takes=1):
        widths = fields or [len(value)]
        self.in_lane = lane
        self.sink = stream.Endpoint([("data", lane * len(widths))])
        self.comb += self.sink.ready.eq(~reset & takes)
        transfer = self.sink.valid & self.sink.ready
        data = Cat(*(self.sink.data[lane * i:lane * i + width] for i, width in enumerate(widths)))
        self.sync += If(reset, value.eq(value.reset)).Elif(transfer, value.eq(data))
        if accepted is not None:
            self.sync += accepted.eq(transfer)


class EventStream(LiteXModule):
    """The events of a tap as a stream in :sys, through a FIFO `depth` deep: an event in a cycle where `occurs`.

    ready (a package's waiting source): a Signal this drives, 1 while the FIFO takes a word (a word offered while it
    is 0 is not taken: the circuits hold it); without it, an event that comes while the FIFO is full is dropped.
    While the stream is stopped every word is taken and dropped (ready 1).
    domain: the Migen domain of the tap; if not "sys", the FIFO crosses to :sys, and `ready` is in that domain. The
    async FIFO is out of every reset: the stream's enable crosses to the write side (nothing goes in while it is
    stopped), the read side drains it, and `busy` (the pipeline's stop waits for it) is 1 until the write side has
    seen the stop and the FIFO is empty. After a stop or a reset of :sys the stream starts only once it is so
    (`primed`): what it held from before is gone. (The write side's clock runs: a stop waits for it.)
    While the circuits' domain is in reset, `ready` is 0 and nothing is offered."""
    _crossings = 0

    def __init__(self, payload, occurs, enable, reset, depth, signed, fields=None, ready=None, domain="sys"):
        self.source_width = len(payload)
        self.source_signed = signed
        layout = [("data", len(payload))]
        taken = Signal()       # (the stream's ready)
        # (the circuits' domain in reset: no word taken, so a step that runs through its reset holds its word)
        in_reset = ResetSignal(domain, allow_reset_less=True)
        if ready is not None and in_reset is not None:
            taking = Signal()
            self.comb += ready.eq(taking & ~in_reset)
            ready = taking
        if domain == "sys":
            self.fifo = fifo = ResetInserter()(stream.SyncFIFO(layout, depth))
            self.comb += [
                fifo.reset.eq(reset),
                fifo.sink.data.eq(payload),
                fifo.sink.valid.eq(enable & occurs),
                fifo.source.ready.eq(enable & taken),
            ]
            if ready is not None:
                # (while stopped: the FIFO held empty, every word taken)
                self.comb += ready.eq(fifo.sink.ready | ~enable)
            valid, packed = fifo.source.valid, fifo.source.data
        else:
            # (its own reset-less domains on the two clocks)
            EventStream._crossings += 1
            n = EventStream._crossings
            write = ClockDomain(f"ehls_source{n}_write", reset_less=True)
            read = ClockDomain(f"ehls_source{n}_read", reset_less=True)
            self.clock_domains += write, read
            self.comb += [write.clk.eq(ClockSignal(domain)), read.clk.eq(ClockSignal("sys"))]
            self.fifo = fifo = ClockDomainsRenamer({"write": write.name, "read": read.name})(
                AsyncFIFO(len(payload), depth))
            # the stream's enable, once the FIFO has been drained since the stream stopped (or :sys was reset): a start
            # after a stop that was not waited for waits for it
            primed = Signal()
            running = Signal()
            self.comb += running.eq(enable & primed)
            # ... asked of the write side (req, out of the reset: it falls only once the write side has seen it 1, so
            # a stop is never taken for one before a start that has not got there yet); seen there (writing), back on
            # the read side (echo, one stage more than the FIFO's pointers: a word written in the write side's last
            # cycle with it is seen before it is seen gone)
            req = Signal(reset_less=True)
            writing = Signal()
            echo = Signal()
            self.specials += [MultiReg(req, writing, write.name), MultiReg(writing, echo, "sys", n=3)]
            # (drained: nothing asked or written any more, nothing to read, for a few cycles)
            quiet = Signal(3)
            drained = Signal()
            self.sync += [
                If(running, req.eq(1)).Elif(echo, req.eq(0)),
                If(req | echo | fifo.readable, quiet.eq(0)).Elif(quiet != 7, quiet.eq(quiet + 1)),
                primed.eq(drained | (primed & enable)),
            ]
            self.comb += drained.eq(~req & ~echo & ~fifo.readable & (quiet == 7))
            self.busy = Signal()
            self.comb += [
                self.busy.eq(~drained),
                fifo.din.eq(payload),
                fifo.we.eq(occurs & writing),
                # (drained while stopped)
                fifo.re.eq(fifo.readable & (taken | ~running)),
            ]
            if ready is not None:
                # (while stopped: every word taken, none written)
                self.comb += ready.eq(fifo.writable | ~writing)
            enable = self.running = running
            self.writing = writing
            valid, packed = fifo.readable, fifo.dout
        if fields and len(fields) > 1:
            offset = 0
            lanes = []
            for width, _ in fields:
                lanes.append(Cat(packed[offset:offset + width], Constant(0, 32 - width))
                             if width < 32 else packed[offset:offset + width])
                offset += width
            data = Cat(*lanes)
        else:
            data = packed
        self.source = stream.Endpoint([("data", len(data))])
        self.comb += [
            self.source.data.eq(data),
            self.source.valid.eq(enable & valid),
            taken.eq(self.source.ready),
        ]


class LevelChanges(LiteXModule):
    source_width = 1

    def __init__(self, level, observed, enable, edge):
        self.source = stream.Endpoint([("data", 32)])
        seen, previous = Signal(), Signal()
        latest, latest_valid = Signal(), Signal()
        fired = {"rising": level & ~previous, "falling": ~level & previous,
                 "both": level ^ previous}[edge]
        # Keep an offered word stable until it is accepted. Coalesce any
        # additional edges into a second slot holding the newest level.
        self.sync += If(~enable,
            seen.eq(0),
            self.source.valid.eq(0),
            latest_valid.eq(0),
        ).Else(
            If(self.source.ready,
                self.source.valid.eq(latest_valid),
                If(latest_valid, self.source.data.eq(latest)),
                latest_valid.eq(0),
            ),
            If(observed,
                seen.eq(1), previous.eq(level),
                If(seen & fired,
                    If(~self.source.valid | (self.source.ready & ~latest_valid),
                        self.source.valid.eq(1), self.source.data.eq(level),
                    ).Else(latest.eq(level), latest_valid.eq(1)),
                ),
            ),
        )
