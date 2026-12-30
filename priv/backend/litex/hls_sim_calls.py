#!/usr/bin/env python3
"""The circuit of an instance, linked as in the SoC (hls_litex.py Pipeline), and a testbench that calls it (mix ehls.sim --calls): the
elements of each call offered, what comes out compared with what Elixir gave, the data of its memories in one that answers late.
Three times through, each from the initial state: call after call with random gaps; then, unless it writes data, all calls at once, without
gaps and with long ones. When nothing moves any more, which links hold an element that is not taken.
usage: hls_sim_calls.py <hw dir> <dir of calls.json>    writes top.v and bench.v there, and the names of the Verilog files (files.txt).
The simulation runs in that directory."""
import json
import sys
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parent))

from litedram.common import LiteDRAMNativePort
from litex.gen import LiteXModule
from litex.soc.interconnect import stream
from migen import Cat, ClockDomain, Signal
from migen.fhdl import verilog

import hls_litex
from hls_litex_blocks import StorageName

# clocks without anything moving, after which it stands still (a kernel with loops computes long between two elements)
STILL = 100000
# a memory's port: as wide as the KR260's, its addresses of 4 GiB
WIDTH, ADDRESS = 128, 28
PAGE_WORDS = (1 << StorageName.PAGE_BYTES) * 8 // WIDTH


def runs(pipelines, i, found=()):
    """The instance and those a step's value chooses in it, and in those."""
    at = {f"{p['module']}.{p['name']}": j for j, p in enumerate(pipelines)}
    found = [*found, i]
    for st in pipelines[i]["stages"]:
        for c in st.get("calls", []):
            if at[c["call"]] not in found:
                found = runs(pipelines, at[c["call"]], found)
    return found


class Top(LiteXModule):
    def __init__(self, pipelines, kernels):
        self.cd_sys = ClockDomain("sys")
        self.enable, self.stopped = Signal(name_override="enable"), Signal(name_override="stopped")
        self.sources, self.ports, self.names, self.show = [], [], {}, []
        soc = SimpleNamespace(platform=SimpleNamespace(add_source=lambda path: self.sources.append(str(path))), ehls_list_memory=None)
        wires = {}
        for p in pipelines:
            me, wired = f"{p['module']}.{p['name']}", p.get("wired", {})
            wires.update({(me, "in", n): hls_litex._Wire(next(i["type"] for i in p["inputs"] if i["name"] == n)) for n in wired.get("in", [])})
            if wired.get("out"):
                wires[(me, "out")] = hls_litex._Wire(p.get("output_type"))

        def port(mode, k=0):
            way = "read" if mode == "storage" else "write"
            self.ports.append((way, LiteDRAMNativePort(way, ADDRESS, WIDTH)))
            return self.ports[-1][1]

        any_port = LiteDRAMNativePort("read", ADDRESS, WIDTH)

        def lists(kind, n, sizes, lane, **options):
            name = next(st["place"] for p in pipelines for st in p["stages"] if st.get("reader") == n)
            if name not in self.names:
                self.names[name] = StorageName(StorageName.page_bits(any_port))
                setattr(self, f"name{len(self.names)}", self.names[name])
            return kind(self.names[name], sizes, lane, WIDTH // 8, **options)

        # (its ends are the testbench's)
        pipes = []
        for i, p in enumerate(pipelines):
            pipes.append(hls_litex.Pipeline(soc, {**p, "ends": []}, kernels, self.enable, port, wires, None, None, lists))
            setattr(self, f"pipe{i}", pipes[-1])
            # (a function's arguments beside the stream: integers here)
            for st, stage in zip(p["stages"], pipes[-1].stages):
                if "kernel" in st:
                    self.comb += [stage.args[j].eq(a["default"] & 0xFFFFFFFF) for j, a in enumerate(st["args"])]
        hls_litex.add_storage(self, pipelines, pipes, port)
        self.comb += self.stopped.eq(Cat(*[pipe._reset for pipe in pipes]) == 2**len(pipes) - 1)

        p, pipe = pipelines[0], pipes[0]
        self.inputs = []
        for inp in p["inputs"]:
            fields = hls_litex._end_fields(inp["type"])
            end = SimpleNamespace(lane=64, source=stream.Endpoint([("data", 64 * len(fields))]))
            pipe._link(f"link_in_{inp['name']}", end, pipe.stages[inp["to"]], p["stages"][inp["to"]], fields, inp.get("port", 0))
            self.inputs.append((inp["name"], fields, end.source))
        fields = hls_litex._end_fields(p["output_type"])
        out = SimpleNamespace(lane=64, sink=stream.Endpoint([("data", 64 * len(fields))]))
        last = p.get("output_from", len(pipe.stages) - 1)
        st = p["stages"][last]
        made = hls_litex._fields(kernels[st["kernel"]]["ret"]) if "kernel" in st else st["fields"]
        pipe._link("link_out", pipe.stages[last], out, {}, made, 0, p.get("output_port") or 0)
        self.output = (fields, out.sink)

        # every link, and between what it is
        valid, ready = [], []
        for p, pipe in zip(pipelines, pipes):
            def stage(i):
                st = p["stages"][i]
                return st["kernel"] if "kernel" in st else f"{st['block'].removeprefix('hw__')} ({p['name']}'s stage {i})"

            found = [(f"link{k['from']}_{k.get('from_port', 0)}_{k['to']}_{k.get('port', 0)}", f"{stage(k['from'])} -> {stage(k['to'])}, input {k.get('port', 0)}")
                     for k in p["links"]]
            found += [(f"link_in_{i['name']}", f"{i['name']} -> {stage(i['to'])}, input {i.get('port', 0)}") for i in p["inputs"]]
            found += [("link_out", f"{stage(p.get('output_from', len(pipe.stages) - 1))} -> the result")]
            for name, show in found:
                if hasattr(pipe, name):
                    source = getattr(pipe, name).source
                    valid.append(source.valid)
                    ready.append(source.ready)
                    self.show.append(show)
        self.valid, self.ready = Signal(len(valid), name_override="link_valid"), Signal(len(valid), name_override="link_ready")
        self.comb += [self.valid.eq(Cat(*valid)), self.ready.eq(Cat(*ready))]


def signals(top):
    """The signals the testbench drives (reg) and those it sees (wire)."""
    into, out = {top.enable: "enable"}, {top.stopped: "stopped", top.valid: "link_valid", top.ready: "link_ready"}
    for i, (_, _, s) in enumerate(top.inputs):
        into.update({s.valid: f"i{i}_valid", s.data: f"i{i}_data"})
        out[s.ready] = f"i{i}_ready"
    _, s = top.output
    into[s.ready] = "o_ready"
    out.update({s.valid: "o_valid", s.data: "o_data"})
    for i, (way, p) in enumerate(top.ports):
        out.update({p.cmd.valid: f"p{i}_cmd_valid", p.cmd.addr: f"p{i}_cmd_addr"})
        into[p.cmd.ready] = f"p{i}_cmd_ready"
        if way == "read":
            into.update({p.rdata.valid: f"p{i}_rdata_valid", p.rdata.data: f"p{i}_rdata_data"})
            out[p.rdata.ready] = f"p{i}_rdata_ready"
        else:
            into[p.wdata.ready] = f"p{i}_wdata_ready"
            out.update({p.wdata.valid: f"p{i}_wdata_valid", p.wdata.data: f"p{i}_wdata_data", p.wdata.we: f"p{i}_wdata_we"})
    for i, n in enumerate(top.names.values()):
        into.update({n.page_index.storage: f"n{i}_index", n.page.storage: f"n{i}_page", n.page.re: f"n{i}_page_re", n.size.storage: f"n{i}_size",
                     n.size.re: f"n{i}_size_re", n.hold.storage: f"n{i}_hold"})
        out[n.busy.status] = f"n{i}_busy"
        out[n.missed.status] = f"n{i}_missed"
    for s, name in {**into, **out}.items():
        s.name_override = name
    return into, out


def bench(top, into, out, spec):
    calls, L = spec["calls"], []
    a = L.append
    data = lambda m, name: f'"data{m}_{spec["order"].index(name)}.bin"'
    names = list(top.names)
    # each name's pages one after the other in `mem`; for the circuit page k of it is the memory's 2k + 3: they do not follow each other
    pages, first = {}, 0
    for n in names:
        pages[n] = (first, max(1, -(-spec["names"][n] // (1 << StorageName.PAGE_BYTES))))
        first += pages[n][1]
    words = max(first, 1) * PAGE_WORDS if names else 1
    many = len(top.inputs)

    a("`timescale 1ns/1ps\nmodule bench;")
    a("  reg clk = 0, rst = 1; always #5 clk = ~clk;")
    for s, name in into.items():
        a(f"  reg [{len(s) - 1}:0] {name} = 0;")
    for s, name in out.items():
        a(f"  wire [{len(s) - 1}:0] {name};")
    a("  top dut(.sys_clk(clk), .sys_rst(rst), " + ", ".join(f".{n}({n})" for n in [*into.values(), *out.values()]) + ");")
    a("  integer way = 0, call = 0, given = 0, still = 0, most = 0, now = 0, errors = 0, held = 0, k; reg [2:0] pass = 0; reg running = 0, moves;")
    # how often something is offered or taken: the first time through at random, then always, then seldom
    a("  function go(input integer seldom); go = pass == 1 || (pass == 0 ? ($urandom % 3) != 0 : ($urandom % seldom) == 0); endfunction")
    for i, (_, _, s) in enumerate(top.inputs):
        n = calls[-1]["in"][i]
        a(f"  reg [{len(s.data) - 1}:0] in{i} [0:{max(n, 1) - 1}]; integer upto{i} [0:{len(calls)}]; integer g{i} = 0;")
    s = top.output[1]
    a(f"  reg [{len(s.data) - 1}:0] want [0:{max(calls[-1]['out'], 1) - 1}]; integer upto [0:{len(calls)}];")
    mask = sum(((1 << bits) - 1) << 64 * i for i, (bits, _) in enumerate(top.output[0]))
    a(f"  localparam [{len(s.data) - 1}:0] MASK = {len(s.data)}'h{mask:x};")
    # (of an output of lists, {x, some, last}: an empty one has no x to compare)
    n = len(top.output[0])
    none = f"want[given][{64 * (n - 2)}] ? MASK : {{MASK[{64 * n - 1}:{64 * (n - 2)}], {64 * (n - 2)}'b0}}" if spec.get("gives_lists") else "MASK"
    a(f"  wire [{len(s.data) - 1}:0] see = {none};")
    a(f"  reg [{WIDTH - 1}:0] mem [0:{words - 1}];")
    if names:
        a(f"  reg [{WIDTH - 1}:0] left [0:{words - 1}];")
    a("  integer fd, n;")
    # (the longest that nothing moved, and went on)
    a("  task moved; begin if (still > most) most = still; still = 0; end endtask")

    a("  task stands; begin")
    a(f'    $display("STALL pass %0d, call %0d of {len(calls)}: %0d of its %0d elements came out", pass + 1, call + 1, given - (call == 0 || pass != 0 && ALL ? 0 : upto[call - 1]), upto[call] - (call == 0 || pass != 0 && ALL ? 0 : upto[call - 1]));')
    for i, (name, _, _) in enumerate(top.inputs):
        a(f'    if (g{i} < upto{i}[call]) $display("STALL   {name}: %0d of its elements are not taken", upto{i}[call] - g{i});')
    for i, show in enumerate(top.show):
        a(f'    if (link_valid[{i}] && !link_ready[{i}]) $display("STALL   not taken: {show}");')
    a(f"    $finish; end endtask")
    a(f"  localparam ALL = {int(not spec['writes'] and len({c['before'] for c in calls}) == 1)};")

    a("  always @(posedge clk) begin")
    a("    now = now + 1; moves = |(link_valid & link_ready);")
    for i in range(many):
        a(f"    if (i{i}_valid[0] && i{i}_ready[0]) begin g{i} = g{i} + 1; moves = 1; end")
        a(f"    if (!i{i}_valid[0] || i{i}_ready[0]) begin i{i}_valid <= 0;")
        a(f"      if (running && g{i} < upto{i}[call] && go({7 + 6 * i})) begin i{i}_valid <= 1; i{i}_data <= in{i}[g{i}]; end end")
    a("    o_ready <= running && go(5);")
    a("    if (o_valid[0] && o_ready[0]) begin moves = 1;")
    a('      if (given >= upto[call]) begin errors = errors + 1; if (errors <= 5) $display("MISMATCH pass %0d, call %0d: more came out than Elixir gave: %h", pass + 1, call + 1, o_data & MASK); end')
    a('      else if ((o_data & see) !== (want[given] & see)) begin errors = errors + 1; if (errors <= 5) $display("MISMATCH pass %0d, element %0d of all: %h, expected %h", pass + 1, given, o_data & MASK, want[given] & MASK); end')
    a("      given = given + 1; end")
    a("    if (moves) moved; else still = still + 1;")
    a("  end")

    # the memory: words asked for, answered in order, 5 to 60 clocks late
    if names:
        a("  function integer place(input [31:0] a); begin")
        a(f"    place = (a / {PAGE_WORDS} - 3) / 2 * {PAGE_WORDS} + a % {PAGE_WORDS};")
        a(f'    if (a / {PAGE_WORDS} < 3 || (a / {PAGE_WORDS}) % 2 == 0 || place >= {words}) begin $display("MISMATCH the memory asked for word %h, which is no data\'s", a); errors = errors + 1; place = 0; end')
        a("  end endfunction")
    for i, (way, p) in enumerate(top.ports):
        a(f"  integer q{i} [0:63], d{i} [0:63], h{i} = 0, t{i} = 0, b{i};")
        a("  always @(posedge clk) begin")
        if way == "write":
            a(f"    if (p{i}_wdata_valid[0] && p{i}_wdata_ready[0]) begin moved;")
            a(f"      for (b{i} = 0; b{i} < {WIDTH // 8}; b{i} = b{i} + 1) if (p{i}_wdata_we[b{i}]) mem[q{i}[h{i} % 64]][8 * b{i} +: 8] = p{i}_wdata_data[8 * b{i} +: 8]; h{i} = h{i} + 1; end")
        else:
            a(f"    if (p{i}_rdata_valid[0] && p{i}_rdata_ready[0]) begin h{i} = h{i} + 1; moved; end")
        a(f"    if (p{i}_cmd_valid[0] && p{i}_cmd_ready[0]) begin q{i}[t{i} % 64] = place(p{i}_cmd_addr); d{i}[t{i} % 64] = now + 5 + (pass == 1 ? 0 : $urandom % 56); t{i} = t{i} + 1; moved; end")
        a(f"    p{i}_cmd_ready <= t{i} - h{i} < 32 && go(3);")
        if way == "write":
            a(f"    p{i}_wdata_ready <= h{i} < t{i} && d{i}[h{i} % 64] <= now;")
        else:
            a(f"    p{i}_rdata_valid <= h{i} < t{i} && d{i}[h{i} % 64] <= now; if (h{i} < t{i}) p{i}_rdata_data <= mem[q{i}[h{i} % 64]];")
        a("  end")

    if names:
        a("  // the data as before a call: its bytes and how many")
        a("  task put(input integer m); begin")
        a("    " + " ".join(f"n{i}_hold = 1;" for i in range(len(names))) + " @(negedge clk);")
        for i in range(len(names)):
            a(f"    while (n{i}_busy[0]) begin @(negedge clk); if (still > {STILL}) stands; end")
        a("    case (m)")
        for m, sizes in enumerate(spec["memories"]):
            a(f"      {m}: begin")
            for i, n in enumerate(names):
                a(f"        n{i}_size = {sizes[n]};")
                if sizes[n]:
                    a(f'        fd = $fopen({data(m, n)}, "rb"); n = $fread(mem, fd, {pages[n][0] * PAGE_WORDS}); $fclose(fd);')
            a("      end")
        a("    endcase")
        a("    " + " ".join(f"n{i}_size_re = 1;" for i in range(len(names))) + " @(negedge clk);")
        a("    " + " ".join(f"n{i}_size_re = 0; n{i}_hold = 0;" for i in range(len(names))))
        a("    held = m; end endtask")
        a("  // what a call left there")
        a("  task compare(input integer m); begin")
        a("    case (m)")
        for m, sizes in enumerate(spec["memories"]):
            a(f"      {m}: begin")
            for n in names:
                if sizes[n]:
                    at0, whole = pages[n][0] * PAGE_WORDS, -(-sizes[n] // (WIDTH // 8))
                    a(f'        fd = $fopen({data(m, n)}, "rb"); n = $fread(left, fd, {at0}); $fclose(fd);')
                    a(f"        for (k = {at0}; k < {at0 + whole}; k = k + 1) if (mem[k] !== left[k]) begin errors = errors + 1;")
                    a(f'          if (errors <= 5) $display("MISMATCH pass %0d, call %0d: :{n} from byte %0d on: %h, expected %h (the last byte first)", pass + 1, call + 1, (k - {at0}) * {WIDTH // 8}, mem[k], left[k]); end')
            a("      end")
        a("    endcase held = m; end endtask")

    a("  integer had [0:%d], leaves [0:%d];" % (len(calls), len(calls)))
    a("  initial begin")
    for i in range(many):
        a(f'    $readmemh("in{i}.hex", in{i});')
    a('    $readmemh("out.hex", want);')
    for c, call in enumerate(calls):
        a("    " + " ".join([f"upto{i}[{c}] = {n};" for i, n in enumerate(call["in"])] + [f"upto[{c}] = {call['out']}; had[{c}] = {call['before']}; leaves[{c}] = {call['after']};"]))
    a("    repeat (8) @(negedge clk); rst = 0; @(negedge clk);")
    for i, n in enumerate(names):
        a(f"    for (k = 0; k < {pages[n][1]}; k = k + 1) begin n{i}_index = k; n{i}_page = 2 * (k + {pages[n][0]}) + 3; n{i}_page_re = 1; @(negedge clk); end n{i}_page_re = 0;")
    a("    for (way = 0; way < 3; way = way + 1) begin")
    a("      enable = 0; repeat (4) @(negedge clk); while (!stopped[0]) @(negedge clk); repeat (4) @(negedge clk);")
    a("      " + " ".join(f"g{i} = 0;" for i in range(many)) + f" pass = way; given = 0; still = 0; call = way != 0 && ALL ? {len(calls) - 1} : 0;")
    if names:
        a("      put(had[0]);")
    a("      enable = 1; @(negedge clk);")
    a(f"      while (call < {len(calls)}) begin")
    if names:
        a("        if (had[call] != held) put(had[call]);")
    a("        running = 1; still = 0;")
    # as many out, and everything in: what one input has more may wait for the next call, but not where every one has some
    a(f"        while (given < upto[call] || " + " && ".join(f"g{i} < upto{i}[call]" for i in range(many)) + f") begin @(negedge clk); if (still > {STILL}) stands; end")
    # (more than Elixir gave comes no later than anything before it)
    a(f"        if (call == {len(calls) - 1} || upto[call] == (call == 0 ? 0 : upto[call - 1])) while (still < 2000 || still < 2 * most) @(negedge clk);")
    if names and spec["writes"]:
        a("        compare(leaves[call]);")
    a("        call = call + 1;")
    a("      end")
    # (offered, not taken: gone with the stop)
    a("      running = 0; " + " ".join(f"i{i}_valid = 0;" for i in range(many)))
    a("    end")
    a(f'    $display("RESULT {spec["name"]}: calls={len(calls)} elements={calls[-1]["out"]} errors=%0d (linked, %0d clocks)", errors, now);')
    a("    $finish;")
    a("  end")
    a("endmodule")
    return "\n".join(L) + "\n"


def main():
    hw, at = Path(sys.argv[1]), Path(sys.argv[2])
    spec = json.load(open(at / "calls.json"))
    pipelines = json.load(open(hw / "pipelines.json"))
    kernels = {k["kernel"]: k for k in json.load(open(hw / "kernels.json"))}
    top = Top([pipelines[i] for i in runs(pipelines, spec["pipeline"])], kernels)
    into, out = signals(top)
    converted = verilog.convert(top, {top.cd_sys.clk, top.cd_sys.rst, *into, *out}, name="top")
    (at / "top.v").write_text(converted.main_source)
    for name, content in converted.data_files.items():
        (at / name).write_text(content)
    (at / "bench.v").write_text(bench(top, into, out, spec), encoding="utf-8")
    blocks = Path(hls_litex.VERILOG_DIR)
    (at / "files.txt").write_text("\n".join(dict.fromkeys([*top.sources, *(str(blocks / f"hls_{n}_adapter.v") for n in ("stream", "state", "level"))])), encoding="utf-8")


if __name__ == "__main__":
    main()
