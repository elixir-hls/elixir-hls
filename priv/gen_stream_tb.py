#!/usr/bin/env python3
"""Generate an iverilog testbench for a stateful kernel behind hls_state_adapter.v.

usage: gen_stream_tb.py <top> <ns> <init words, comma separated hex> <vectors> <out_tb.sv> [list] [sig]
(list: the bound n of an output list, list(t, n), 0 for none)
(sig: the kernel's .sig; with a memory space, its module <top>_space is wired to the kernel)

Vectors: one line per stream element "<x hex> <y hex>" (with an output list its elements joined by ";",
"<x hex> -" for none; a tuple element is its values joined by ","), or "R" = restart the
state before the next element (the testbench waits for all earlier outputs first), or
"M <memory> <words hex, joined by ,>": the memory as the state holds it after the elements so
far, read through the memory space's CPU port once their outputs are out. Input and output are stalled at random
(EHLS_STALLS=0: never, clocks/word is then the kernel's own). Prints "RESULT <top>: vectors=N errors=E" (or TIMEOUT).
"""
import os
import sys

stalls = os.environ.get("EHLS_STALLS") != "0"
top, ns, init, vec_path, out = sys.argv[1:6]
nl = int(sys.argv[6]) if len(sys.argv) > 6 else 0
import json
sig = json.load(open(sys.argv[7])) if len(sys.argv) > 7 else {}
space = sig.get("space")
ni, nyw = sig.get("in_words", 1), sig.get("out_words", 1)     # values per input / output element
W = sig.get("lane", 32)                                        # bits per value at the kernel's ports
ns = int(ns)
init = [int(w, 16) for w in init.split(",")] if init else []
assert len(init) == ns

xs, ys, marks, before = [], [], [], []      # before[i]: outputs expected before word i
mchecks = []                                  # (elements before, outputs before, address, word, width)
# a fixed-schedule kernel's memories are inside it, with the space's CPU read and restart ports (static_hw.py)
smem = sig.get("static_mem")
regions = {r["name"]: r for r in (space or smem or {}).get("regions", [])}
restart_next = False
for line in open(vec_path):
    f = line.split()
    if not f:
        continue
    if f[0] == "R":
        restart_next = True
        continue
    if f[0] == "M":
        r = regions.get(f[1]) or regions[f"hw__m_{f[1]}"]   # a tuple of the state: its memory, hw__m_<name>
        # the CPU reads a memory's words in 32 bits (the low bits of a wider one)
        width = min(r["width"], 32)
        mask = (1 << width) - 1
        for i, v in enumerate(f[2].split(",")):
            mchecks.append((len(xs), len(ys), r["base"] + i, int(v, 16) & mask, width))
        continue
    before.append(len(ys))
    xw = [int(v, 16) for v in f[0].split(",")]
    assert len(xw) == ni
    xs.append(sum(v << (W * i) for i, v in enumerate(xw)))
    if f[1] != "-":
        for y in f[1].split(";"):
            yw = [int(v, 16) for v in y.split(",")]
            ys.append(sum(v << (W * i) for i, v in enumerate(yw)))
    marks.append(1 if restart_next else 0)
    restart_next = False
n = len(xs)                    # elements
ny = len(ys)
nin = ni + ns                  # kernel data inputs
no = (1 + nl * nyw if nl else nyw) + ns   # kernel data outputs: [the count, the places,] y, the state
init_param = "".join(f"{w:0{W // 4}x}" for w in reversed(init))   # {s_NS, .., s_1}

L = []
L.append("`timescale 1ns/1ps")
L.append("module tb;")
L.append("  reg clk = 0, rst = 1, restart = 0;")
L.append("  always #5 clk = ~clk;")
L.append(f"  reg s_valid = 0; wire s_ready; reg [{ni * W - 1}:0] s_data = 0;")
L.append(f"  wire m_valid; reg m_ready = 0; wire [{nyw * W - 1}:0] m_data;")
if sig.get("schedule") == "pipelined":
    # the kernel has its state inside and these streams for ports (pipeline_hw.py)
    ports = [f"    .clk(clk), .rst(rst), .restart(restart), .in_flight(), .state_out()",
             "    .s_valid(s_valid), .s_ready(s_ready), .s_data(s_data)",
             "    .m_valid(m_valid), .m_ready(m_ready), .m_data(m_data)"]
    ports += [f"    .arg{j}(32'h{p['default'] & 0xFFFFFFFF:08x})" for j, p in enumerate(sig.get("args", []))]
    if smem:
        L.append(f"  reg [{smem['aw']-1}:0] cpu_addr = 0; reg cpu_req = 0; wire [31:0] cpu_q; wire cpu_done;")
        ports.append("    .cpu_addr(cpu_addr), .cpu_req(cpu_req), .cpu_q(cpu_q), .cpu_done(cpu_done)")
    L.append(f"  {top} #(.INIT({ns * W}'h{init_param})) kernel (")
    L.append(",\n".join(ports))
    L.append("  );")
else:
    L.append(f"  wire [{nin * W - 1}:0] k_in_data;")
    L.append(f"  wire [{no * W - 1}:0] k_out_data;")
    L.append(f"  wire [{nin}:0] k_in_valid, k_in_ready;")
    L.append(f"  wire [{no}:0] k_out_valid, k_out_ready;")
    L.append(f"  hls_state_adapter #(.W({W}), .NS({ns}), .INIT({ns * W}'h{init_param}), .L({nl}), .NI({ni}), .NY({nyw}), .STATIC({int(sig.get('schedule') == 'static')})) adapter (")
    L.append("    .clk(clk), .rst(rst), .restart(restart),")
    L.append("    .s_valid(s_valid), .s_ready(s_ready), .s_data(s_data),")
    L.append("    .m_valid(m_valid), .m_ready(m_ready), .m_data(m_data),")
    L.append("    .k_in_data(k_in_data), .k_in_valid(k_in_valid), .k_in_ready(k_in_ready),")
    L.append("    .k_out_data(k_out_data), .k_out_valid(k_out_valid), .k_out_ready(k_out_ready));")
    ports = ["    .clock(clk), .reset(rst)"]
    for k in range(nin):
        ports.append(f"    .in{k}(k_in_data[{k * W} +: {W}]), .in{k}_valid(k_in_valid[{k}]), .in{k}_ready(k_in_ready[{k}])")
    for k in range(no):
        ports.append(f"    .out{k}(k_out_data[{k * W} +: {W}]), .out{k}_valid(k_out_valid[{k}]), .out{k}_ready(k_out_ready[{k}])")
    # the level arguments (tied to their defaults, always valid), then the memory space, then the start token
    args = sig.get("args", [])
    for j, p in enumerate(args):
        a = nin + j
        ports.append(f"    .in{a}(32'h{p['default'] & 0xFFFFFFFF:08x}), .in{a}_valid(1'b1), .in{a}_ready()")
    np_ = len(args)
    tok = nin + np_ + (1 if space else 0)
    ports.append(f"    .in{tok}_valid(k_in_valid[{nin}]), .in{tok}_ready(k_in_ready[{nin}])")
    if space:
        k, aw = space["arg"], space["aw"]
        sp = ["    .clk(clk), .rst(rst), .restart(restart)"]
        for j in range(space["nld"]):
            L.append(f"  wire [{aw-1}:0] ld{j}_addr; wire ld{j}_addr_valid, ld{j}_addr_ready, ld{j}_data_valid, ld{j}_data_ready; wire [31:0] ld{j}_data;")
            for s in ["addr", "addr_valid", "addr_ready", "data", "data_valid", "data_ready"]:
                ports.append(f"    .in{k}_ld{j}_{s}(ld{j}_{s})")
                sp.append(f"    .ld{j}_{s}(ld{j}_{s})")
        for j in range(space["nst"]):
            L.append(f"  wire [{aw+31}:0] st{j}; wire st{j}_valid, st{j}_ready, st{j}_done_valid, st{j}_done_ready;")
            for s in ["", "_valid", "_ready", "_done_valid", "_done_ready"]:
                ports.append(f"    .in{k}_st{j}{s}(st{j}{s})")
                sp.append(f"    .st{j}{s}(st{j}{s})")
        L.append(f"  reg [{aw-1}:0] cpu_addr = 0; reg cpu_req = 0; wire [31:0] cpu_q; wire cpu_done;")
        sp.append("    .cpu_addr(cpu_addr), .cpu_req(cpu_req), .cpu_q(cpu_q), .cpu_done(cpu_done)")
        L.append(f"  {space['module']} space (")
        L.append(",\n".join(sp))
        L.append("  );")
    if smem:
        L.append(f"  reg [{smem['aw']-1}:0] cpu_addr = 0; reg cpu_req = 0; wire [31:0] cpu_q; wire cpu_done;")
        ports.append("    .restart(restart), .cpu_addr(cpu_addr), .cpu_req(cpu_req), .cpu_q(cpu_q), .cpu_done(cpu_done)")
    ports.append(f"    .out{no}_valid(k_out_valid[{no}]), .out{no}_ready(k_out_ready[{no}])")
    L.append(f"  {top} kernel (")
    L.append(",\n".join(ports))
    L.append("  );")
L.append(f"  reg [{ni * W - 1}:0] xs [0:{n - 1}]; reg [{nyw * W - 1}:0] ys [0:{max(ny, 1) - 1}]; reg marks [0:{n - 1}];")
L.append(f"  reg [31:0] n_before [0:{n - 1}];")
L.append("  integer i, mi = 0, errors = 0, t0 = 0;")
if mchecks:
    nc = len(mchecks)
    L.append(f"  reg [31:0] check_addr [0:{nc - 1}], check_word [0:{nc - 1}], check_mask [0:{nc - 1}]; integer ci;")
L.append("  initial begin")
# (read from files: written here as assignments they take iverilog minutes with an element of thousands of bits)
def data(name, words):
    path = f"{os.path.splitext(os.path.abspath(out))[0]}.{name}.hex"
    with open(path, "w") as f:
        f.writelines(f"{w:x}\n" for w in words)
    L.append(f'    $readmemh("{path}", {name});')


data("xs", xs)
data("marks", marks)
data("n_before", before)
if ys:
    data("ys", ys)
if mchecks:
    data("check_addr", [c[2] for c in mchecks])
    data("check_word", [c[3] for c in mchecks])
    data("check_mask", [(1 << c[4]) - 1 for c in mchecks])
L.append("  end")
# receiver: random back-pressure, in-order compare
L.append(f"  always @(negedge clk) m_ready <= {'($random % 4) != 0' if stalls else '1'};")
L.append("  always @(posedge clk) if (!rst && m_valid && m_ready) begin")
L.append("    if (m_data !== ys[mi]) begin")
L.append("      errors = errors + 1;")
L.append("      if (errors <= 5) $display(\"MISMATCH output %0d: got %h expected %h\", mi, m_data, ys[mi]);")
L.append("    end")
L.append("    mi = mi + 1;")
L.append("  end")
# the memory as the state holds it: each word through the CPU port, once the outputs before are out
def mem_checks(at):
    here = [i for i, c in enumerate(mchecks) if c[0] == at]
    if not here:
        return []
    assert here == list(range(here[0], here[-1] + 1)) and len({mchecks[i][1] for i in here}) == 1
    return [f"        wait (mi == {mchecks[here[0]][1]}); repeat (20) @(negedge clk);",
            f"        for (ci = {here[0]}; ci <= {here[-1]}; ci = ci + 1) begin",
            "          cpu_addr = check_addr[ci]; cpu_req = 1; @(negedge clk) cpu_req = 0;",
            "          while (!cpu_done) @(negedge clk);",
            "          if ((cpu_q & check_mask[ci]) !== check_word[ci]) begin errors = errors + 1;",
            "            if (errors <= 5) $display(\"MISMATCH memory word %0d: got %h expected %h\", check_addr[ci], cpu_q, check_word[ci]); end",
            "        end"]
checks_at = sorted({c[0] for c in mchecks})
# sender: random gaps, restarts after draining
L.append("  initial begin")
L.append("    repeat (4) @(posedge clk); @(negedge clk) rst = 0; t0 = $time;")
L.append(f"    for (i = 0; i < {n}; i = i + 1) begin")
for at in checks_at:
    if at < n:
        L.append(f"      if (i == {at}) begin")
        L.extend(mem_checks(at))
        L.append("      end")
L.append("      if (marks[i]) begin")
L.append("        wait (mi == n_before[i]); @(negedge clk) restart = 1; @(negedge clk) restart = 0;")
L.append("      end")
if stalls:
    L.append("      while (($random % 3) == 0) @(negedge clk);")
L.append("      s_valid = 1; s_data = xs[i];")
L.append("      @(posedge clk); while (!s_ready) @(posedge clk);")
L.append("      @(negedge clk) s_valid = 0;")
L.append("    end")
L.append(f"    wait (mi == {ny});")
L.extend(l[4:] for l in mem_checks(n))
L.append(f"    $display(\"RESULT {top}: vectors={n} errors=%0d clocks/word=%0d\", errors, ($time - t0) / 10 / {n});")
L.append("    $finish;")
L.append("  end")
L.append(f"  initial begin #(64'd{n * 4000 + len(mchecks) * 400 + 10000 + sum(r['size'] for r in regions.values()) * 40}); $display(\"TIMEOUT {top}: %0d of {ny} outputs\", mi); $finish; end")
L.append("endmodule")
open(out, "w").write("\n".join(L) + "\n")
