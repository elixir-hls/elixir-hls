#!/usr/bin/env python3
"""A fixed-schedule kernel straight from its function (`<kernel>.opt.mlir`), without hlstool's handshakes.

usage: static_hw.py <kernel>.opt.mlir <kernel>.sig <out.sv> [budget]     (budget in ns, default 12)
Exit 0: <out.sv> written and the .sig marked "schedule": "static" (its memories inside the kernel: no
"space"); exit 3: the function is not one this generator makes (it stays dynamic), the reason on stderr.

The function's blocks become a state machine. In each block the operations go into clocks as soon as
their operands are there, chained within a clock while the device's delay estimate (the model
pipeline_buffers.py uses, DELAY_MODEL) stays within the budget; the block's last clock takes its branch.
A block's arguments (loop-carried values) are registers written on the branch into it. Within a block a
value read in a later clock than its own is its wire again (what it is made of does not change during
the block) unless its delay does not fit there or a memory word it is made of has been read over: then
it gets a register. A value used in another block gets a register, unless it is made of the inputs
alone (they stay as they are until the element is done). A loop of a header (its compare) and a body
of one block without stores is pipelined: a new iteration every II clocks (see `pipe_plan`).

The memory argument's regions (the .sig's space) are memories inside the kernel, one each, the region
of an access found from the constant bits of its address: one access per clock (a load's word the clock
after), in program order. A ROM is a table; a RAM (block RAM) keeps what gen_space.py's does: zero-filled
on `restart` (the kernel waits), the CPU's read of a word (`cpu_addr` / `cpu_req`, then `cpu_q` and
`cpu_done` set the clock after the read; an address in no RAM: done at once with 0), taken in a clock
where the kernel waits for its next element. A kernel with a RAM has these ports itself ("static_mem" in
the .sig).

The module has the handshake kernel's name and ports, so that the adapters, the LiteX backend and the
testbenches take it as they take one: in<k> (+_valid/_ready) per argument but the memory, then the start
token; out<k> per result, then the done token. It starts when every input is valid, keeps them untaken
(their data stays) while it runs, offers every output in the last clock of a returning block, each until
taken, and takes all its inputs in the clock the last output goes. One element at a time.

A kernel with a state, of one block that takes more than a clock, becomes a pipeline taking an element every clock
instead where its state allows it (pipeline_hw.py): "schedule": "pipelined", its state inside and streams for ports.
EHLS_SCHEDULE=sequential keeps the state machine, to compare; <kernel>.static.log says which it is and why.
"""
import glob
import json
import math
import os
import re
import sys

import pipeline_hw

NOT_MINE = 3


def no(reason):
    print(f"static_hw: dynamic: {reason}", file=sys.stderr)
    sys.exit(NOT_MINE)


def width(t):
    t = t.strip()
    if t == "index":
        return None
    if t == "i1":
        return 1
    m = re.fullmatch(r"i(\d+)", t)
    if not m:
        no(f"type {t}")
    return int(m.group(1))


def read_ports(region):
    """Loads per clock: two from a RAM (block RAM has two ports; stores, the zero-fill and the CPU's read
    use the first) or a small table (in logic), one from a large table (a second would be a second
    block RAM)."""
    return 2 if region["kind"] == "ram" or region["size"] <= 64 else 1


def bits(n):
    return max(1, (n - 1).bit_length())


# the delay model: as pipeline_buffers.py (EHLS.Device.default_model/0, DELAY_MODEL overrides)
M = {"shift": [1.5, 0.1], "logic": 0.6, "select": 0.8, "add": [1.2, 0.05], "mul": [7.0, 0.1],
     "div_per_bit": 4.0, "other": 1.0, "rom": 3.0}
M.update(json.loads(os.environ.get("DELAY_MODEL") or "{}"))
FREE = {"arith.extsi", "arith.extui", "arith.trunci", "arith.index_cast", "arith.constant"}
BIN = {"arith.addi": "+", "arith.subi": "-", "arith.muli": "*", "arith.andi": "&", "arith.ori": "|",
       "arith.xori": "^"}
CMP = {"eq": ("==", False), "ne": ("!=", False), "slt": ("<", True), "sle": ("<=", True),
       "sgt": (">", True), "sge": (">=", True), "ult": ("<", False), "ule": ("<=", False),
       "ugt": (">", False), "uge": (">=", False)}
MINMAX = {"arith.maxsi": (">", True), "arith.minsi": ("<", True), "arith.maxui": (">", False),
          "arith.minui": ("<", False)}
SHIFT = ("arith.shli", "arith.shrui", "arith.shrsi")
V = r"%[\w-]+"


def csd(c, w):
    """The signed digits of constant c (w bits, two's complement): [(shift, +1 / -1)], fewest
    non-zero digits (non-adjacent form)."""
    v = c - (1 << w) if c >> (w - 1) & 1 else c
    out, k = [], 0
    while v:
        if v & 1:
            d = 2 - (v & 3)          # +1 or -1
            out.append((k, d))
            v -= d
        v >>= 1
        k += 1
    return out


CSD_MAX = 3     # a constant multiply with at most this many non-zero digits: shifts and adds


def const_mul(operands, consts, w):
    """(the other operand, its digits) when one operand of a multiply is a constant with few digits"""
    for i, v in enumerate(operands):
        if v in consts:
            digits = csd(consts[v], w)
            if len(digits) <= CSD_MAX:
                # a positive digit first, when there is one: no subtract from zero
                return operands[1 - i], sorted(digits, key=lambda kd: kd[1] < 0)
    return None


def delay(op, w, operands, consts):
    if op in FREE:
        return 0.0
    if op in SHIFT:
        return 0.0 if operands[1] in consts else M["shift"][0] + M["shift"][1] * w
    if op in ("arith.andi", "arith.ori", "arith.xori"):
        return M["logic"]
    if op == "arith.select":
        return M["select"]
    if op == "arith.cmpi" or op in MINMAX or op in ("arith.addi", "arith.subi"):
        return M["add"][0] + M["add"][1] * w
    if op == "arith.muli":
        # by a constant with few signed digits: shifts (wires) and adds; a power of two: wires
        cm = const_mul(operands, consts, w)
        if cm is not None:
            # an adder between digits, and one more (0 - x) when every digit is negative
            digits = cm[1]
            adds = len(digits) - (1 if digits and digits[0][1] > 0 else 0)
            return adds * (M["add"][0] + M["add"][1] * w)
        return M["mul"][0] + M["mul"][1] * w
    if op in ("ehls.pack", "ehls.high"):    # two factors in one, and the upper of the two sums made with them (sums.py)
        return M["add"][0] + M["add"][1] * w
    if op == "ehls.chain":               # products added up by the DSPs they are in (sums.py)
        return M["products"][1] + M["products"][2] * len(operands)
    return M["other"]


def branch_target(text):
    """'^bb2(%a, %b : i4, i32)' or '^bb2' -> (block name, [values])"""
    m = re.fullmatch(r"\^(\w+)(?:\((.*)\))?", text.strip())
    if not m:
        no(f"branch {text}")
    vals = re.findall(V, m.group(2).split(" : ")[0]) if m.group(2) else []
    return m.group(1), vals


def parse(text):
    head = re.search(r"func\.func @\w+\((.*?)\)\s*(?:->\s*(\(.*?\)|[\w<>]+))?\s*\{", text, re.S)
    if not head:
        no("no function")
    params = re.findall(r"(%\w+):\s*([\w<>x]+)", head.group(1))
    rtypes = [t.strip() for t in (head.group(2) or "").strip("()").split(",") if t.strip()]
    blocks = [dict(name="bb0", args=[], ops=[], term=None)]
    for line in text[head.end():].splitlines():
        s = line.split("//")[0].strip()
        if not s or s == "}" or s.startswith("module"):
            continue
        b = blocks[-1]
        m = re.match(r"\^(\w+)(?:\((.*)\))?:$", s)
        if m:
            args = [(n, width(t)) for n, t in re.findall(r"(%[\w-]+): (\w+)", m.group(2) or "")]
            blocks.append(dict(name=m.group(1), args=args, ops=[], term=None))
            continue
        if b["term"] is not None:
            no(f"after a terminator: {s[:60]}")
        if s.startswith("return"):
            b["term"] = ("return", re.findall(V, s.split(" : ")[0]))
            continue
        if s.startswith("cf.br "):
            b["term"] = ("br", branch_target(s[len("cf.br "):]))
            continue
        if s.startswith("cf.cond_br "):
            m = re.fullmatch(rf"cf\.cond_br ({V}), (\^\w+(?:\([^)]*\))?), (\^\w+(?:\([^)]*\))?)", s)
            if not m:
                no(f"cond_br {s[:60]}")
            b["term"] = ("cond_br", m.group(1), branch_target(m.group(2)), branch_target(m.group(3)))
            continue
        if s.startswith("memref.store "):
            m = re.fullmatch(rf"memref\.store ({V}), ({V})\[({V})\] : memref<\d+x(i\d+)>", s)
            if not m:
                no(f"store {s[:60]}")
            b["ops"].append(dict(res=None, op="memref.store", args=[m.group(3), m.group(1)], w=width(m.group(4)),
                                 attr=m.group(2)))
            continue
        m = re.match(rf"({V}) = ([\w.]+) (.*)$", s)
        if not m:
            no(f"line {s[:60]}")
        res, op, rest = m.groups()
        rest = rest.strip()
        if op == "arith.constant":
            # `true` / `false` are written without their type (i1)
            mm = re.fullmatch(r"(-?\d+) : (\w+)|(true|false)(?: : i1)?", rest)
            if not mm:
                no(f"constant {rest}")
            if mm.group(3):
                v, cw = (1 if mm.group(3) == "true" else 0), 1
            else:
                v, cw = int(mm.group(1)), width(mm.group(2))
            b["ops"].append(dict(res=res, op=op, args=[], w=cw, attr=v))
        elif op == "memref.load":
            mm = re.fullmatch(rf"({V})\[({V})\] : memref<\d+x(i\d+)>", rest)
            if not mm:
                no(f"load {rest}")
            b["ops"].append(dict(res=res, op=op, args=[mm.group(2)], w=width(mm.group(3)), attr=mm.group(1)))
        elif op in ("arith.trunci", "arith.extsi", "arith.extui", "arith.index_cast"):
            mm = re.fullmatch(rf"({V}) : (\w+) to (\w+)", rest)
            if not mm:
                no(f"cast {rest}")
            b["ops"].append(dict(res=res, op=op, args=[mm.group(1)], w=width(mm.group(3)), attr=None))
        elif op == "arith.cmpi":
            mm = re.fullmatch(rf"(\w+), ({V}), ({V}) : (\w+)", rest)
            if not mm or mm.group(1) not in CMP:
                no(f"cmpi {rest}")
            b["ops"].append(dict(res=res, op=op, args=[mm.group(2), mm.group(3)], w=1, attr=mm.group(1)))
        elif op == "arith.select":
            mm = re.fullmatch(rf"({V}), ({V}), ({V}) : (\w+)", rest)
            if not mm:
                no(f"select {rest}")
            b["ops"].append(dict(res=res, op=op, args=list(mm.group(1, 2, 3)), w=width(mm.group(4)), attr=None))
        elif op in BIN or op in MINMAX or op in SHIFT:
            mm = re.fullmatch(rf"({V}), ({V}) : (\w+)", rest)
            if not mm:
                no(f"{op} {rest}")
            b["ops"].append(dict(res=res, op=op, args=[mm.group(1), mm.group(2)], w=width(mm.group(3)), attr=None))
        else:
            no(f"operation {op}")
    for b in blocks:
        if b["term"] is None:
            no(f"block {b['name']} without a terminator")
    return params, rtypes, blocks


def shared(sig_path, kernel):
    """whether an instance places the kernel on an agent's state (its .pipeline, beside the .sig)"""
    for f in glob.glob(os.path.join(os.path.dirname(os.path.abspath(sig_path)), "*.pipeline")):
        if any(s.get("agent") and s.get("kernel") == kernel for s in json.load(open(f)).get("stages", [])):
            return True
    return False


def main():
    mlir_path, sig_path, out_path = sys.argv[1:4]
    budget = float(sys.argv[4]) if len(sys.argv) > 4 else 12.0
    if os.environ.get("EHLS_SCHEDULE") == "dynamic":
        no("EHLS_SCHEDULE=dynamic")
    sig = json.load(open(sig_path))
    top = sig["kernel"]
    ns = len(sig["state"])
    params, rtypes, blocks = parse(open(mlir_path).read())
    bix = {b["name"]: i for i, b in enumerate(blocks)}

    # the memory argument and its regions
    space = sig.get("space")
    mem_arg, aw, regions, mem_w = None, 0, [], 32
    inputs = []
    for name, t in params:
        if t.startswith("memref"):
            if mem_arg is not None:
                no("more than one memory argument")
            if not ns:
                no("a memory in a kernel without state")     # its testbench (gen_tb.py) wants memory ports
            if not space or not space.get("regions"):
                no("a memory without regions")
            mem_arg, aw = name, bits(int(re.search(r"memref<(\d+)x", t).group(1)))
            # the memory space's words: 32 bits, or a memory's elements' when wider (EHLS.MLIR)
            mem_w = int(re.search(r"memref<\d+xi(\d+)>", t).group(1))
            for r in space["regions"]:
                rw = bits(r["size"])
                if r["base"] % (1 << rw):
                    no(f"region {r['name']} not at a multiple of its size")
                regions.append(dict(r, rw=rw, dw=r.get("width", 32)))
        else:
            inputs.append((name, width(t)))
    rams = [i for i, r in enumerate(regions) if r["kind"] == "ram"]

    # widths; the values made of the inputs and constants alone ("stable": the same during the element)
    wid = {n: w for n, w in inputs}
    for b in blocks:
        for n, w in b["args"]:
            wid[n] = w
    where = {}               # value -> block index of its definition (inputs: -1)
    for n, _ in inputs:
        where[n] = -1
    for i, b in enumerate(blocks):
        for n, _ in b["args"]:
            where[n] = i
        for o in b["ops"]:
            if o["w"] is None:
                # an index: as wide as what it is cast from; a constant one, an address (a cast mlir-opt folded, sign-extended)
                o["w"] = wid[o["args"][0]] if o["args"] else aw
            if o["res"]:
                wid[o["res"]] = o["w"]
                where[o["res"]] = i
    consts = {o["res"]: o["attr"] & ((1 << o["w"]) - 1) for b in blocks for o in b["ops"] if o["op"] == "arith.constant"}
    stable = set(consts) | {n for n, _ in inputs}
    for b in blocks:
        for o in b["ops"]:
            if o["res"] and o["op"] != "memref.load" and all(a in stable for a in o["args"]):
                stable.add(o["res"])

    # the region of each access: the address's constant high bits (known bits through casts, or, and)
    known = {}               # value -> (mask of known bits, their values)

    def kb(v):
        if v in known:
            return known[v]
        return (0, 0)
    for b in blocks:
        for o in b["ops"]:
            op, a, w = o["op"], o["args"], o["w"]
            full = (1 << w) - 1
            if op == "arith.constant":
                known[o["res"]] = (full, o["attr"] & full)
            elif op == "arith.extui":
                iw = wid[a[0]]
                m, v = kb(a[0])
                known[o["res"]] = ((m | (full ^ ((1 << iw) - 1))) & full, v)
            elif op in ("arith.trunci", "arith.index_cast"):
                m, v = kb(a[0])
                known[o["res"]] = (m & full, v & full)
            elif op == "arith.ori":
                (m1, v1), (m2, v2) = kb(a[0]), kb(a[1])
                ones = (m1 & v1) | (m2 & v2)
                zeros = (m1 & ~v1) & (m2 & ~v2)
                known[o["res"]] = ((ones | zeros) & full, ones & full)
            elif op == "arith.andi":
                (m1, v1), (m2, v2) = kb(a[0]), kb(a[1])
                zeros = (m1 & ~v1) | (m2 & ~v2)
                ones = (m1 & v1) & (m2 & v2)
                known[o["res"]] = ((ones | zeros) & full, ones & full)

    def region_of(addr):
        aw_v = wid[addr]
        if aw_v < aw:
            m, v = kb(addr)
            if not (m >> (aw_v - 1)) & 1 or (v >> (aw_v - 1)) & 1:
                no("an address narrower than the memory, its top bit not known 0")
        m, v = kb(addr)
        m |= ~((1 << aw_v) - 1) if aw_v < aw else 0
        for i, r in enumerate(regions):
            hi = ((1 << aw) - 1) ^ ((1 << r["rw"]) - 1)
            if (m & hi) == hi and (v & hi) == (r["base"] & hi):
                return i
        no(f"an address whose region is not known ({addr})")

    # schedule, block by block
    at = {n: (0, 0.0) for n, _ in inputs}          # value -> (clock in its block, arrival ns)
    regd = set()            # values with a register (read from it outside their clock)
    for i, b in enumerate(blocks):
        for n, _ in b["args"]:
            at[n] = (0, 0.0)
        busy = {}           # region -> {clock: loads in it, or "s" for a store}
        last_access = {}    # region -> clock of the last access in program order
        last_store = {}     # region -> clock of the last store
        for o in b["ops"]:
            r = o["res"]
            if o["op"] == "arith.constant":
                at[r] = (0, 0.0)
                continue

            def arrival(a, c):
                if where.get(a, -1) != i:      # an input, or another block's: its register, or a stable wire
                    return 0.0 if (a not in stable or a in regd) else at[a][1]
                ca, ta = at[a]
                return 0.0 if (a in regd and ca < c) else ta

            def first_clock(a):
                return at[a][0] if where.get(a, -1) == i else 0

            def late(a, c):
                """an operand that a register would make arrive at 0 here"""
                if a in regd or a in consts or at[a][1] == 0:
                    return False
                if where.get(a, -1) == i:
                    return at[a][0] < c
                return a in stable and where.get(a, -1) != -1
            c = max([first_clock(a) for a in o["args"]] + [0])
            if o["op"] in ("memref.load", "memref.store"):
                ri = region_of(o["args"][0])
                o["region"] = ri
                store = o["op"] == "memref.store"
                cap = read_ports(regions[ri])
                lds = busy.setdefault(ri, {})          # clock -> loads in it ("s": a store)
                # program order: a store after every access before it, a load after the stores before it
                c = max(c, last_access.get(ri, -1) + 1 if store else last_store.get(ri, -1) + 1)
                while True:
                    t = max([arrival(a, c) for a in o["args"]] + [0.0])
                    if t <= budget or t == 0:
                        if (store and c not in lds) or (not store and lds.get(c, 0) != "s" and lds.get(c, 0) < cap):
                            break
                        c += 1
                        continue
                    early = [a for a in o["args"] if late(a, c)]
                    if early:
                        regd.update(early)
                    else:
                        c += 1
                if store:
                    lds[c] = "s"
                    last_store[ri] = c
                    o["port"] = 0
                else:
                    o["port"] = lds.get(c, 0)
                    lds[c] = lds.get(c, 0) + 1
                last_access[ri] = max(last_access.get(ri, -1), c)
                o["clock"] = c
                if r:
                    at[r] = (c + 1, M["rom"])
                continue
            d = delay(o["op"], o["w"], o["args"], consts)
            while True:
                t = max(arrival(a, c) for a in o["args"])
                if t + d <= budget or t == 0:
                    break
                early = [a for a in o["args"] if late(a, c)]
                if early:
                    regd.update(early)
                else:
                    c += 1
            o["clock"] = c
            at[r] = (c, t + d)
        # the terminator in the block's last clock: its operands there
        term = b["term"]
        tvals = term[1] if term[0] == "return" else (term[1][1] if term[0] == "br" else [term[1]] + term[2][1] + term[3][1])
        last = 0
        for o in b["ops"]:
            if o["op"] != "arith.constant":
                last = max(last, o["clock"])
                if o["res"] and o["op"] == "memref.load":
                    last = max(last, o["clock"])
        for v in tvals:
            if where.get(v, -1) == i and v not in consts:
                last = max(last, at[v][0])
        b["last"] = last

    # a block's reads after their value's clock: through a register where a memory word it is made
    # of has been read over in between (the word stays until the region's next read)
    for i, b in enumerate(blocks):
        reads = []
        for o in b["ops"]:
            if o["op"] != "arith.constant":
                reads += [(o["clock"], a) for a in o["args"]]
        term = b["term"]
        tvals = term[1] if term[0] == "return" else (term[1][1] if term[0] == "br" else [term[1]] + term[2][1] + term[3][1])
        reads += [(b["last"], v) for v in tvals]
        by_res = {o["res"]: o for o in b["ops"] if o["res"]}
        loads = {}           # (region, port) -> clocks of its reads
        for o in b["ops"]:
            if o["op"] == "memref.load":
                loads.setdefault((o["region"], o["port"]), []).append(o["clock"])
        changed = True
        while changed:
            changed = False
            words = {}

            def words_of(v):
                if v not in words:
                    o = by_res.get(v)
                    if o is None or o["op"] == "arith.constant":
                        words[v] = set()
                    elif o["op"] == "memref.load":
                        words[v] = {((o["region"], o["port"]), o["clock"])}
                    else:
                        words[v] = set().union(*[words_of(a) for a in o["args"]
                                                 if not (a in regd and at[a][0] < o["clock"])])
                return words[v]
            for c, v in reads:
                if where.get(v, -1) != i or (v in regd and at[v][0] < c):
                    continue
                for ri, lc in words_of(v):
                    nxt = [k for k in loads[ri] if k > lc]
                    if nxt and c > min(nxt):
                        regd.add(v)
                        changed = True
                        break
                if changed:
                    break
    # values used in another block than their own: a register (unless stable; block arguments are registers)
    for i, b in enumerate(blocks):
        uses = [a for o in b["ops"] for a in o["args"]]
        term = b["term"]
        uses += term[1] if term[0] == "return" else (term[1][1] if term[0] == "br" else [term[1]] + term[2][1] + term[3][1])
        for v in uses:
            if where.get(v, -1) not in (i, -1) and v not in stable and not any(v == n for n, _ in blocks[where[v]]["args"]):
                regd.add(v)

    ends = [(i, b) for i, b in enumerate(blocks) if b["term"][0] == "return"]
    if not ends:
        no("no return")
    nin, nout = len(inputs), len(rtypes)
    for _, b in ends:
        if len(b["term"][1]) != nout:
            no("a return of another arity")
    succ = {i: [] if b["term"][0] == "return" else
            [bix[t] for t in ([b["term"][1][0]] if b["term"][0] == "br" else [b["term"][2][0], b["term"][3][0]])]
            for i, b in enumerate(blocks)}

    def reaches(i, j):
        seen, todo = set(), list(succ[i])
        while todo:
            k = todo.pop()
            if k == j:
                return True
            if k not in seen:
                seen.add(k)
                todo += succ[k]
        return False
    loops = any(reaches(i, i) for i in range(len(blocks)))

    # A block of one clock without memory accesses that branches (a loop's header: the compare) is
    # also taken within the last clock of the block branching into it, when the delays of both fit in
    # one clock: its operations once more from that block's values, its branch at once (one clock less
    # per iteration). Its own state stays for the branches into it where they do not fit.
    def term_vals(b):
        t = b["term"]
        return t[1] if t[0] == "return" else (t[1][1] if t[0] == "br" else [t[1]] + t[2][1] + t[3][1])

    def is_arg(v):
        return where.get(v, -1) >= 0 and any(v == n for n, _ in blocks[where[v]]["args"])
    header = {}              # block -> its delay from its arguments to its branch
    for j, h in enumerate(blocks):
        if j == 0 or h["last"] != 0 or h["term"][0] == "return" or \
                any(o["op"] in ("memref.load", "memref.store") for o in h["ops"]):
            continue
        header[j] = max([at[v][1] for v in term_vals(h) if where.get(v, -1) == j and not is_arg(v)
                         and v not in consts] + [0.0])
    def pipe_plan(bi, hi, ii):
        """the pipeline of body bi (header hi) at initiation interval ii: a dict, "too short" (ii too
        small for what the loop carries), or None (not a loop this pipelines)"""
        b, h = blocks[bi], blocks[hi]
        hargs = [n for n, _ in h["args"]]
        off, arr = {a: 0 for a in hargs}, {a: 0.0 for a in hargs}
        clock, port, usage = {}, {}, {}

        def avail(v, c):
            if v in hargs:
                return 0.0
            if v in off:
                return arr[v] if off[v] == c else 0.0
            if v in consts or where.get(v, -1) == -1:
                return 0.0 if v not in stable or v in consts else at[v][1]
            return 0.0 if (v not in stable or v in regd) else at[v][1]
        for k, o in enumerate(b["ops"]):
            r = o["res"]
            if o["op"] == "arith.constant":
                off[r], arr[r] = 0, 0.0
                continue
            if o["op"] == "memref.store":
                return None
            c = max([off[a] for a in o["args"] if a in off and a not in hargs] + [0])
            if o["op"] == "memref.load":
                ri = region_of(o["args"][0])
                cap = read_ports(regions[ri])
                if all(usage.get((ri, q), 0) >= cap for q in range(ii)):
                    return "too short"        # more accesses of the region than its ports give in ii clocks
                while True:
                    t = max(avail(a, c) for a in o["args"])
                    if t <= budget or t == 0:
                        if usage.get((ri, c % ii), 0) < cap:
                            break
                        c += 1
                        continue
                    outside = [a for a in o["args"] if a not in off and a not in consts and where.get(a, -1) != -1
                               and avail(a, c) > 0]
                    if outside:
                        regd.update(outside)
                    else:
                        c += 1
                port[k] = usage.get((ri, c % ii), 0)
                usage[(ri, c % ii)] = port[k] + 1
                clock[k] = c
                o["region"] = ri
                off[r], arr[r] = c + 1, M["rom"]
                continue
            d = delay(o["op"], o["w"], o["args"], consts)
            while True:
                t = max(avail(a, c) for a in o["args"])
                if t + d <= budget or t == 0:
                    break
                outside = [a for a in o["args"] if a not in off and a not in consts and where.get(a, -1) != -1
                           and avail(a, c) > 0]
                if outside:
                    regd.update(outside)      # made of the inputs, from another block: its register there
                else:
                    c += 1
            clock[k] = c
            off[r], arr[r] = c, t + d
        nvals = b["term"][1][1]
        # wires (casts) of loop-carried values alone go down to the stage of their first use: the
        # value is then read where it is used (an accumulator's widening next to its add)
        sunk = set(hargs)
        for k, o in enumerate(b["ops"]):
            if k in clock and o["op"] in FREE and o["res"] and all(a in sunk or a in consts for a in o["args"]):
                sunk.add(o["res"])
        for k in reversed(range(len(b["ops"]))):
            o = b["ops"][k]
            if k not in clock or o["res"] not in sunk or o["res"] in hargs:
                continue
            users = [clock[j] for j, x in enumerate(b["ops"]) if j in clock and o["res"] in x["args"]]
            if o["res"] in nvals:
                users.append(off[o["res"]])
            if users and min(users) > clock[k]:
                clock[k] = min(users)
                off[o["res"]] = clock[k]
        uses = {a: [] for a in hargs}
        for k, o in enumerate(b["ops"]):
            for x in o["args"]:
                if x in uses and k in clock:
                    uses[x].append(clock[k])
        writes, dclk = [], {}
        for a, n in zip(hargs, nvals):
            if n == a:
                continue
            da = off[n] if (n in off and n not in hargs) else 0
            if n in uses:
                uses[n].append(0)
            dclk[a] = da
            writes.append((a, n, da))
        snap = {}
        for a in hargs:
            cand = uses[a] + ([dclk[a]] if a in dclk else [])
            snap[a] = min(cand) if cand else 0
        # the compare on the next values it reads: in the stage where the last of them is there
        sub = dict(zip(hargs, nvals))
        hdef = {o["res"]: o for o in h["ops"] if o["res"]}
        reads, todo = set(), [h["term"][1]]
        while todo:
            v = todo.pop()
            if v in hargs:
                reads.add(v)
            elif v in hdef:
                todo += hdef[v]["args"]
        dc = max([dclk.get(a, 0) for a in reads] + [0])
        tc = max([avail(sub[a], dc) if sub[a] != a else 0.0 for a in reads] + [0.0]) + header[hi]
        if tc > budget:
            dc += 1
        depth = 1 + max(list(clock.values()) + [off[o["res"]] for o in b["ops"] if o["op"] == "memref.load"]
                        + list(dclk.values()) + [dc, 0])
        if dc > ii - 1 or any(dclk[a] - snap[a] > ii - 1 for a in dclk):
            return "too short"
        return dict(II=ii, L=depth, header=hi, off=off, clock=clock, port=port, writes=writes, snap=snap,
                    dc=dc, sub=sub, hargs=hargs)

    fused = {}               # (block, target name, index of the target in the terminator) -> edge number
    for i, b in enumerate(blocks):
        t = b["term"]
        edges = [] if t[0] == "return" else ([(t[1], 0)] if t[0] == "br" else [(t[2], 0), (t[3], 1)])
        for (tgt, vals), k in edges:
            j = bix[tgt]
            if j not in header or j == i:
                continue
            c = b["last"]
            used = list(vals) + [a for o in blocks[j]["ops"] for a in o["args"] if where.get(a, -1) == i]

            def tp(v):
                if where.get(v, -1) == i and not is_arg(v):
                    return 0.0 if (v in regd and at[v][0] < c) or v in consts else at[v][1]
                return at[v][1] if (v in stable and v not in regd and v not in consts) else 0.0
            if max([tp(v) for v in used] + [0.0]) + header[j] <= budget:
                fused[(i, k)] = len(fused)

    # Pipelined loops: a header (in `header`, its compare the only use of its operations) branching to a
    # body of one block without stores (its only way in) or to the exit, the body branching back. The
    # body's operations are scheduled once as the stages of a pipeline, a new iteration every II clocks:
    # a value read k stages after its own through k registers (delay), a loop-carried value read from
    # its register no later than the stage writing its next value (so II > that distance), the compare
    # on the next values done before the next iteration starts, the memory accesses of one region in a
    # clock (modulo II) within its read ports. The smallest such II below the body's depth is taken.
    pipes = {}               # body block -> plan
    for bi, b in enumerate(blocks):
        t = b["term"]
        if t[0] != "br" or b["args"]:
            continue
        hi = bix[t[1][0]]
        h = blocks[hi]
        if hi not in header or h["term"][0] != "cond_br" or h["term"][2][0] != b["name"] or h["term"][2][1] \
                or h["term"][3][0] == b["name"] or bi == hi:
            continue
        preds = [i for i, x in enumerate(blocks) if bi in succ[i]]
        if preds != [hi] or any(o["op"] == "memref.store" for o in b["ops"]):
            continue
        h_res = {o["res"] for o in h["ops"] if o["res"]}
        if any(a in h_res for x in blocks for o in x["ops"] for a in o["args"] if x is not h) or \
                any(v in h_res for x in blocks if x is not h for v in term_vals(x)):
            continue
        plan = None
        lo = 1
        for ii in range(lo, 64):
            plan = pipe_plan(bi, hi, ii)
            if plan is None or plan == "store":
                plan = None
                break
            if plan != "too short":
                break
            plan = None
        if plan and plan["II"] < b["last"] + 1:
            pipes[bi] = plan
            b["last"] = 0
            fused.pop((bi, 0), None)

    # the states: (block, clock), block 0's clock 0 first (it waits there for the inputs); a pipelined
    # loop's body one state
    state = {}
    for i, b in enumerate(blocks):
        for c in range(b["last"] + 1):
            state[(i, c)] = len(state)
    nst = len(state)
    sw = bits(nst + 1)

    names = {n: f"in{k}" for k, (n, _) in enumerate(inputs)}

    def vname(v):
        if v not in names:
            names[v] = f"v{len(names)}"
        return names[v]
    for b in blocks:
        for n, _ in b["args"]:
            vname(n)
        for o in b["ops"]:
            if o["res"]:
                vname(o["res"])

    def S(i, c):
        return f"{sw}'d{state[(i, c)]}"

    def ref(v, i, c):
        """v as read in block i, clock c."""
        if v in consts or where.get(v, -1) == -1:
            return names[v]
        if any(v == n for n, _ in blocks[where[v]]["args"]):
            return names[v]                    # a block argument: its register
        if v in stable and v not in regd:
            return names[v]
        if where[v] != i:
            return names[v] + "_r"
        if v in regd and at[v][0] < c:
            return names[v] + "_r"
        return names[v]

    def pref(bi, v, c):
        """v as read in stage c of pipelined body bi: its wire in its own stage, a delay register later"""
        plan = pipes[bi]
        if v in plan["hargs"]:
            k = c - plan["snap"][v]
            return names[v] if k <= 0 else f"{names[v]}_d{k}"
        if v in consts or where.get(v, -1) != bi:
            return ref(v, bi, 0)
        k = c - plan["off"][v]
        return names[v] if k <= 0 else f"{names[v]}_d{k}"

    def expr(o, R):
        """the Verilog of operation o, R(value) the Verilog of each operand"""
        op, a, ow = o["op"], o["args"], o["w"]
        iw = wid[a[0]]
        x = [R(v) for v in a]
        sx = [f"$signed({v})" for v in x]
        if op == "arith.trunci":
            return f"{x[0]}[{ow - 1}:0]"
        if op in ("arith.extui", "arith.index_cast"):
            return f"{{{{{ow - iw}{{1'b0}}}}, {x[0]}}}" if ow > iw else (f"{x[0]}[{ow - 1}:0]" if ow < iw else x[0])
        if op == "arith.extsi":
            return f"{{{{{ow - iw}{{{x[0]}[{iw - 1}]}}}}, {x[0]}}}" if ow > iw else x[0]
        if op == "arith.muli":
            cm = const_mul(a, consts, ow)
            if cm is not None:
                v, digits = cm
                xv = R(v)
                if not digits:
                    return f"{ow}'d0"
                terms = [(f"({xv} << {k})" if k else f"{xv}", d) for k, d in digits]
                e = terms[0][0] if terms[0][1] > 0 else f"{ow}'d0 - {terms[0][0]}"
                for t, d in terms[1:]:
                    e += f" {'+' if d > 0 else '-'} {t}"
                return e
        if op == "ehls.pack":
            return f"{{{x[0]}, {o['k']}'d0}} + {x[1]}"
        if op == "ehls.high":
            # (the lower sum, where it is negative, took 1 from it)
            return f"{x[0]}[{o['k']} +: {ow}] + {x[0]}[{o['k'] - 1}]"
        if op in BIN:
            return f"{x[0]} {BIN[op]} {x[1]}"
        if op == "arith.shli":
            return f"{x[0]} << {x[1]}"
        if op == "arith.shrui":
            return f"{x[0]} >> {x[1]}"
        if op == "arith.shrsi":
            return f"{sx[0]} >>> {x[1]}"
        if op == "arith.cmpi":
            sym, signed = CMP[o["attr"]]
            return f"{sx[0]} {sym} {sx[1]}" if signed else f"{x[0]} {sym} {x[1]}"
        if op in MINMAX:
            sym, signed = MINMAX[op]
            cmp_ = f"{sx[0]} {sym} {sx[1]}" if signed else f"{x[0]} {sym} {x[1]}"
            return f"({cmp_}) ? {x[0]} : {x[1]}"
        if op == "arith.select":
            return f"{x[0]} ? {x[1]} : {x[2]}"
        no(f"operation {op}")

    L = []
    w = L.append
    w(f"// Generated by elixir-hls priv/static_hw.py: kernel {top}, a state machine of {nst} clocks "
      f"({len(blocks)} blocks{', loops' if loops else ''})")
    ports = []
    for k, (name, iw) in enumerate(inputs):
        ports += [f"  input  [{iw - 1}:0] in{k}", f"  input  in{k}_valid", f"  output in{k}_ready"]
    ports += [f"  input  in{nin}_valid", f"  output in{nin}_ready"]
    for k, t in enumerate(rtypes):
        ports += [f"  output [{width(t) - 1}:0] out{k}", f"  output out{k}_valid", f"  input  out{k}_ready"]
    ports += [f"  output out{nout}_valid", f"  input  out{nout}_ready", "  input  clock", "  input  reset"]
    if rams:
        ports += ["  input  restart", f"  input  [{aw - 1}:0] cpu_addr", "  input  cpu_req",
                  "  output reg [31:0] cpu_q", "  output reg cpu_done"]
    w(f"module {top}(\n" + ",\n".join(ports) + "\n);")
    w(f"  reg [{sw - 1}:0] st;                      // the state: (block, clock)")
    w(f"  wire all_in = {' && '.join([f'in{k}_valid' for k in range(nin + 1)])};")
    for ri in rams:
        w(f"  reg r{ri}_clr; reg [{regions[ri]['rw'] - 1}:0] r{ri}_cp;")
    for bi, b in enumerate(blocks):
        for o in b["ops"]:
            if o["res"] and o["res"] in regd and o["res"] not in consts and bi not in pipes:
                w(f"  reg [{o['w'] - 1}:0] {names[o['res']]}_r;")
            if o["op"] == "memref.load":
                w(f"  wire [{o['w'] - 1}:0] {names[o['res']]};")
    # a pipelined body: the registers delaying its values to their later stages, the iterations in flight
    delays = {}              # body -> {value: stages}
    for bi, plan in pipes.items():
        b = blocks[bi]
        need = {}

        def note(v, c):
            if v in plan["hargs"]:
                k = c - plan["snap"][v]
            elif v in consts or where.get(v, -1) != bi:
                return
            else:
                k = c - plan["off"][v]
            if k > 0:
                need[v] = max(need.get(v, 0), k)
        for k, o in enumerate(b["ops"]):
            if k in plan["clock"]:
                for a in o["args"]:
                    note(a, plan["clock"][k])
        for a, n, da in plan["writes"]:
            note(n, da)
        for a in plan["hargs"]:
            if plan["sub"][a] != a:
                note(plan["sub"][a], plan["dc"])
        delays[bi] = need
        for v, k in need.items():
            for j in range(1, k + 1):
                w(f"  reg [{wid[v] - 1}:0] {names[v]}_d{j};")
        if plan["L"] > 1:
            w(f"  reg [{plan['L'] - 1}:1] p{bi}_v;                 // the iterations in stages 1 .. {plan['L'] - 1}")
        w(f"  reg p{bi}_live;                          // a next iteration may start")
        if plan["II"] > 1:
            w(f"  reg [{bits(plan['II'])}:0] p{bi}_wait;")
    clr = " || ".join(f"r{ri}_clr" for ri in rams) or "1'b0"
    w(f"  wire clearing = {clr};")
    w("  wire cpu_turn;                          // the CPU reads a memory word: the kernel waits")
    w(f"  wire alive = !clearing && !cpu_turn && (st != {sw}'d0 || all_in);")
    w(f"  reg [{nout}:0] out_done;")
    for b in blocks:
        for n, nw in b["args"]:
            w(f"  reg [{nw - 1}:0] {names[n]};")

    # the operations
    loads_of = {}            # region -> [(state, address expr, result name, width)]
    stores_of = {}           # region -> [(state, address expr, data expr)]
    pipe_loads = {}          # region -> [(body, stage, address expr, port)]
    for i, b in enumerate(blocks):
        for k, o in enumerate(b["ops"]):
            r, op, a, ow = o["res"], o["op"], o["args"], o["w"]
            if op == "arith.constant":
                w(f"  wire [{ow - 1}:0] {names[r]} = {ow}'d{o['attr'] & ((1 << ow) - 1)};")
                continue
            if i in pipes:
                plan = pipes[i]
                c = plan["clock"][k]
                if op == "memref.load":
                    ri = o["region"]
                    pipe_loads.setdefault(ri, []).append((i, c, f"{pref(i, a[0], c)}[{regions[ri]['rw'] - 1}:0]",
                                                          plan["port"][k]))
                    loads_of.setdefault(ri, []).append((None, None, names[r], ow, plan["port"][k]))
                    continue
                w(f"  wire [{ow - 1}:0] {names[r]} = {expr(o, lambda v, i=i, c=c: pref(i, v, c))};")
                continue
            c = o["clock"]
            if op == "memref.store":
                ri = o["region"]
                rg = regions[ri]
                stores_of.setdefault(ri, []).append((S(i, c), f"{ref(a[0], i, c)}[{rg['rw'] - 1}:0]",
                                                     f"{ref(a[1], i, c)}[{min(rg['dw'], wid[a[1]]) - 1}:0]"))
                continue
            n = names[r]
            if op == "memref.load":
                ri = o["region"]
                loads_of.setdefault(ri, []).append((S(i, c), f"{ref(a[0], i, c)}[{regions[ri]['rw'] - 1}:0]", n, ow,
                                                    o["port"]))
                continue
            w(f"  wire [{ow - 1}:0] {n} = {expr(o, lambda v: ref(v, i, c))};")
    # a header's operations once more for each branch taken through it, from the values of the block branching
    fsub = {}                # edge number -> function giving a value's Verilog on that branch
    for (i, k), e in fused.items():
        b = blocks[i]
        t = b["term"]
        tgt, vals = (t[1] if t[0] == "br" else (t[2] if k == 0 else t[3]))
        j, c = bix[tgt], b["last"]
        sub = {n: ref(v, i, c) for (n, _), v in zip(blocks[j]["args"], vals)}

        def R(v, sub=sub, i=i, j=j, c=c, e=e):
            if v in sub:
                return sub[v]
            if where.get(v, -1) == j and v not in consts:
                return f"{names[v]}_f{e}"
            if where.get(v, -1) == i:
                return ref(v, i, c)
            return ref(v, j, 0)
        fsub[e] = R
        for o in blocks[j]["ops"]:
            if o["op"] == "arith.constant":
                continue
            w(f"  wire [{o['w'] - 1}:0] {names[o['res']]}_f{e} = {expr(o, R)};")
    pcond = {}               # body -> the Verilog of the compare deciding the next iteration
    for bi, plan in pipes.items():
        h = blocks[plan["header"]]
        dc = plan["dc"]

        def R(v, bi=bi, plan=plan, h=h, dc=dc):
            if v in plan["sub"]:
                n = plan["sub"][v]
                return names[v] if n == v else pref(bi, n, dc)
            if where.get(v, -1) == plan["header"] and v not in consts:
                return f"{names[v]}_p{bi}"
            return ref(v, plan["header"], 0)
        for o in h["ops"]:
            if o["op"] != "arith.constant":
                w(f"  wire [{o['w'] - 1}:0] {names[o['res']]}_p{bi} = {expr(o, R)};")
        pcond[bi] = R(h["term"][1])
        L_ = plan["L"]
        st_on = f"st == {S(bi, 0)}"
        w(f"  wire p{bi}_issue = alive && {st_on} && p{bi}_live{f' && p{bi}_wait == 0' if plan['II'] > 1 else ''};")
        for v, k in delays[bi].items():
            src = names[v]
            w(f"  always @(posedge clock) if (alive) begin {src}_d1 <= {src};"
              + "".join(f" {src}_d{j} <= {src}_d{j - 1};" for j in range(2, k + 1)) + " end")
        if L_ > 1:
            shifted = f"{{p{bi}_v[{L_ - 2}:1], p{bi}_issue}}" if L_ > 2 else f"p{bi}_issue"
            w(f"  always @(posedge clock) if (reset) p{bi}_v <= {L_ - 1}'d0; else if (alive) p{bi}_v <= {shifted};")

    def stage_on(bi, c):
        return f"p{bi}_issue" if c == 0 else f"p{bi}_v[{c}]"
    # registers: a value taken at the end of its clock, read later through them
    for i, b in enumerate(blocks):
        for o in b["ops"]:
            r = o["res"]
            if not r or r not in regd or r in consts:
                continue
            if i in pipes:
                continue             # a pipelined body's values go through its delay registers
            c = at[r][0]
            if c > b["last"]:
                no(f"a value after its block's last clock ({r})")
            if i in header:
                continue             # written in the state machine (also on a branch through the header)
            w(f"  always @(posedge clock) if (alive && st == {S(i, c)}) {names[r]}_r <= {names[r]};")

    # the memories: one access per clock from the kernel (its state's), the CPU's read, the zero-fill
    w("  reg cpu_pend;")
    for ri, rg in enumerate(regions):
        rw, dw, size = rg["rw"], rg["dw"], rg["size"]
        lds, sts = loads_of.get(ri, []), stores_of.get(ri, [])
        qw = mem_w
        w(f"  // region {ri}: {rg['kind']} {rg['name']}, {size} words at {rg['base']}")
        two = any(port == 1 for *_, port in lds)
        w(f"  reg [{rw - 1}:0] r{ri}_a; reg r{ri}_re; reg r{ri}_we; reg [{dw - 1}:0] r{ri}_wd; reg [{qw - 1}:0] r{ri}_q;")
        if two:
            w(f"  reg [{rw - 1}:0] r{ri}_a1; reg r{ri}_re1; reg [{qw - 1}:0] r{ri}_q1;     // the second read port")
        cpu_here = f"cpu_turn && cpu_addr[{aw - 1}:{rw}] == {aw - rw}'d{rg['base'] >> rw}" if rw < aw else "cpu_turn"
        w("  always @(*) begin")
        w(f"    r{ri}_a = {rw}'d0; r{ri}_re = 1'b0; r{ri}_we = 1'b0; r{ri}_wd = {dw}'d0;")
        if two:
            w(f"    r{ri}_a1 = {rw}'d0; r{ri}_re1 = 1'b0;")
        if rg["kind"] == "ram":
            w(f"    if (r{ri}_clr) begin r{ri}_a = r{ri}_cp; r{ri}_we = 1'b1; end")
            w(f"    else if ({cpu_here}) begin r{ri}_a = cpu_addr[{rw - 1}:0]; r{ri}_re = 1'b1; end")
            w("    else if (alive)")
        else:
            w("    if (alive)")
        w("      case (st)")
        by_state = {}
        for s, addr, _, _, port in [x for x in lds if x[0] is not None]:
            by_state.setdefault(s, []).append(f"r{ri}_a{'1' if port else ''} = {addr}; r{ri}_re{'1' if port else ''} = 1'b1;")
        for s, addr, data in sts:
            by_state.setdefault(s, []).append(f"r{ri}_a = {addr}; r{ri}_we = 1'b1; r{ri}_wd = {data};")
        for bi, c, addr, port in pipe_loads.get(ri, []):
            by_state.setdefault(S(bi, 0), []).append(
                f"if ({stage_on(bi, c)}) begin r{ri}_a{'1' if port else ''} = {addr}; r{ri}_re{'1' if port else ''} = 1'b1; end")
        for s, acts in by_state.items():
            w(f"        {s}: begin {' '.join(acts)} end")
        w("        default: ;")
        w("      endcase")
        w("  end")
        if rg["kind"] == "ram":
            # One block RAM per read port, each written on the first port's address. Gowin's place and
            # route takes no dual-port block RAM read and written on one port and read on the other (it is
            # read-before-write there), synthesis merges two copies written alike into one, and keeping
            # them (syn_preserve) makes them registers: the second copy holds the words inverted, inverted
            # back after its read register (the zero-fill's 0 reads as 0 from both).
            pad = f"{{{qw - dw}'d0, r{ri}_mem[r{ri}_a]}}" if dw < qw else f"r{ri}_mem[r{ri}_a]"
            for line in pipeline_hw.ultra(dw, 1 << rw):
                w(line)
            w(f"  (* syn_ramstyle = \"block_ram\" *) reg [{dw - 1}:0] r{ri}_mem [0:{(1 << rw) - 1}];")
            if two:
                for line in pipeline_hw.ultra(dw, 1 << rw):
                    w(line)
                w(f"  (* syn_ramstyle = \"block_ram\" *) reg [{dw - 1}:0] r{ri}_mem1 [0:{(1 << rw) - 1}];   // inverted")
                w(f"  reg [{dw - 1}:0] r{ri}_n1;")
            w("`ifdef __ICARUS__")
            w(f"  integer r{ri}_i; initial for (r{ri}_i = 0; r{ri}_i < {1 << rw}; r{ri}_i = r{ri}_i + 1) begin")
            w(f"    r{ri}_mem[r{ri}_i] = 0;")
            if two:
                w(f"    r{ri}_mem1[r{ri}_i] = {{{dw}{{1'b1}}}};")
            w("  end")
            w("`endif")
            w("  always @(posedge clock) begin")
            w(f"    if (r{ri}_re) r{ri}_q <= {pad};")
            w(f"    if (r{ri}_we) r{ri}_mem[r{ri}_a] <= r{ri}_wd;")
            w("  end")
            if two:
                w(f"  wire [{dw - 1}:0] r{ri}_wdn = ~r{ri}_wd;")
                w("  always @(posedge clock) begin")
                w(f"    if (r{ri}_re1) r{ri}_n1 <= r{ri}_mem1[r{ri}_a1];")
                w(f"    if (r{ri}_we) r{ri}_mem1[r{ri}_a] <= r{ri}_wdn;")
                w("  end")
                w(f"  always @(*) r{ri}_q1 = {{{qw - dw}'d0, ~r{ri}_n1}};" if dw < qw else f"  always @(*) r{ri}_q1 = ~r{ri}_n1;")
            w("  always @(posedge clock) begin")
            w(f"    if (r{ri}_clr) begin r{ri}_cp <= r{ri}_cp + 1'b1; if (r{ri}_cp == {rw}'d{(1 << rw) - 1}) r{ri}_clr <= 1'b0; end")
            w(f"    if (reset) begin r{ri}_clr <= 1'b0; r{ri}_cp <= {rw}'d0; end")
            w(f"    else if (restart) begin r{ri}_clr <= 1'b1; r{ri}_cp <= {rw}'d0; end")
            w("  end")
        else:
            for port in ([0, 1] if two else [0]):
                sfx = "1" if port else ""
                w("  always @(posedge clock)")
                w(f"    if (r{ri}_re{sfx}) case (r{ri}_a{sfx})")
                for k, v in enumerate(rg["values"]):
                    w(f"      {rw}'d{k}: r{ri}_q{sfx} <= 32'h{v & 0xFFFFFFFF:08x};")
                w(f"      default: r{ri}_q{sfx} <= 32'h0;")
                w("    endcase")
        for _, _, n, ow, port in lds:
            w(f"  assign {n} = r{ri}_q{'1' if port else ''}[{ow - 1}:0];")
    # the CPU's read: in a clock where the kernel waits for its next element (block 0, clock 0)
    if rams:
        inside = " || ".join(f"cpu_addr[{aw - 1}:{regions[ri]['rw']}] == {aw - regions[ri]['rw']}'d{regions[ri]['base'] >> regions[ri]['rw']}"
                             if regions[ri]["rw"] < aw else "1'b1" for ri in rams)
        w(f"  wire cpu_ram = {inside};")
        w(f"  assign cpu_turn = cpu_pend && cpu_ram && !clearing && st == {sw}'d0;")
        w("  reg cpu_got; reg [31:0] cpu_from;")
        # a memory filling the whole space (no table beside it) is the only one: its word, no select
        whole = [ri for ri in rams if regions[ri]["rw"] >= aw]
        sel = f"r{whole[0]}_q" if whole else " : ".join(
            f"(cpu_addr[{aw - 1}:{regions[ri]['rw']}] == {aw - regions[ri]['rw']}'d{regions[ri]['base'] >> regions[ri]['rw']}) ? r{ri}_q"
            for ri in rams) + " : 32'h0"
        w("  always @(posedge clock) begin")
        w("    cpu_got <= cpu_turn && !reset;")
        w("    if (reset) begin cpu_pend <= 1'b0; cpu_done <= 1'b0; end")
        w("    else if (cpu_req) begin cpu_pend <= 1'b1; cpu_done <= 1'b0; end")
        w("    else if (cpu_turn) cpu_pend <= 1'b0;")
        w("    else if (cpu_pend && !cpu_ram) begin cpu_pend <= 1'b0; cpu_q <= 32'h0; cpu_done <= 1'b1; end")
        w(f"    else if (cpu_got) begin cpu_q <= {sel}; cpu_done <= 1'b1; end")
        w("  end")
    else:
        w("  assign cpu_turn = 1'b0;")

    # control: the next state, the block arguments written on a branch, the outputs in a returning block's last clock
    end_states = [S(i, b["last"]) for i, b in ends]
    w(f"  wire at_end = alive && ({' || '.join(f'st == {s}' for s in end_states)});")
    w(f"  wire [{nout}:0] out_fire = {{{', '.join(f'out{k}_valid && out{k}_ready' for k in reversed(range(nout + 1)))}}};")
    w(f"  wire finish = at_end && (out_done | out_fire) == {{{nout + 1}{{1'b1}}}};")
    for k in range(nout):
        e = None
        for i, b in reversed(ends):
            v = ref(b["term"][1][k], i, b["last"])
            e = v if e is None else f"st == {S(i, b['last'])} ? {v} : {e}"
        w(f"  assign out{k} = {e};")
    for k in range(nout + 1):
        w(f"  assign out{k}_valid = at_end && !out_done[{k}];")
    for k in range(nin + 1):
        w(f"  assign in{k}_ready = finish;")

    def goto(tgt, vals, R, ind, edge=None):
        """the branch to tgt with vals (R: their Verilog); through the header tgt at once when edge is fused"""
        j = bix[tgt]
        out = []
        for (n, nw), v in zip(blocks[j]["args"], vals):
            out.append(f"{ind}{names[n]} <= {R(v)};")
        if edge is None:
            out.append(f"{ind}st <= {S(j, 0)};")
            if j in pipes:
                out.append(f"{ind}p{j}_live <= 1'b1;")
                if pipes[j]["II"] > 1:
                    out.append(f"{ind}p{j}_wait <= 0;")
            return out
        F = fsub[edge]
        h = blocks[j]
        for o in h["ops"]:
            if o["res"] in regd and o["res"] not in consts:
                out.append(f"{ind}{names[o['res']]}_r <= {F(o['res'])};")
        t = h["term"]
        if t[0] == "br":
            out += goto(t[1][0], t[1][1], F, ind)
        else:
            out.append(f"{ind}if ({F(t[1])}) begin")
            out += goto(t[2][0], t[2][1], F, ind + "  ")
            out.append(f"{ind}end else begin")
            out += goto(t[3][0], t[3][1], F, ind + "  ")
            out.append(f"{ind}end")
        return out
    w("  always @(posedge clock)")
    w("    if (reset) begin")
    w(f"      st <= {sw}'d0; out_done <= {nout + 1}'d0;")
    w("    end else if (finish) begin")
    w(f"      st <= {sw}'d0; out_done <= {nout + 1}'d0;")
    w("    end else if (alive) begin")
    w("      if (at_end) out_done <= out_done | out_fire;")
    w("      case (st)")
    for i, b in enumerate(blocks):
        for c in range(b["last"] + 1):
            s = S(i, c)
            if c < b["last"]:
                w(f"        {s}: st <= {S(i, c + 1)};")
                continue
            term = b["term"]
            if term[0] == "return":
                continue
            if i in pipes:
                # the pipelined loop: the carried values written in their stages, the compare deciding the
                # next iteration, the exit once it says stop and the last iteration is through
                plan = pipes[i]
                h = blocks[plan["header"]]
                w(f"        {s}: begin")
                for a, n, da in plan["writes"]:
                    w(f"          if ({stage_on(i, da)}) {names[a]} <= {pref(i, n, da)};")
                w(f"          if ({stage_on(i, plan['dc'])} && !({pcond[i]})) p{i}_live <= 1'b0;")
                if plan["II"] > 1:
                    w(f"          if (p{i}_issue) p{i}_wait <= {plan['II'] - 1}; else if (p{i}_wait != 0) p{i}_wait <= p{i}_wait - 1;")
                busy = f" && p{i}_v == 0" if plan["L"] > 1 else ""
                w(f"          if (!p{i}_live{busy}) begin")
                ht = h["term"]
                L.extend(goto(ht[3][0], ht[3][1], lambda v, hh=plan["header"]: ref(v, hh, 0), "            ",
                              fused.get((plan["header"], 1)) if False else None))
                w("          end")
                w("        end")
                continue
            R = (lambda v, i=i, c=c: ref(v, i, c))
            w(f"        {s}: begin")
            if i in header:
                for o in b["ops"]:
                    if o["res"] in regd and o["res"] not in consts:
                        w(f"          {names[o['res']]}_r <= {names[o['res']]};")
            if term[0] == "br":
                L.extend(goto(term[1][0], term[1][1], R, "          ", fused.get((i, 0))))
            else:
                w(f"          if ({ref(term[1], i, c)}) begin")
                L.extend(goto(term[2][0], term[2][1], R, "            ", fused.get((i, 0))))
                w("          end else begin")
                L.extend(goto(term[3][0], term[3][1], R, "            ", fused.get((i, 1))))
                w("          end")
            w("        end")
    w("        default: ;")
    w("      endcase")
    w("    end")
    w("endmodule")
    # the same function as a pipeline taking an element every clock, where it can be one
    stages, why = None, "one clock already"
    if os.environ.get("EHLS_SCHEDULE") == "sequential":
        why = "EHLS_SCHEDULE=sequential"
    elif shared(sig_path, top):
        why = "an agent's: its state is outside"
    elif loops or nst > 1:
        try:
            text, stages = pipeline_hw.make(sys.modules[__name__], sig, inputs, blocks, wid, consts, regions, aw,
                                            region_of, expr, budget, os.environ.get("RAM_READ_WHILE_WRITING") != "0")
            L = [text.rstrip("\n")]
        except pipeline_hw.No as e:
            why = str(e)
    open(out_path, "w").write("\n".join(L) + "\n")
    if os.environ.get("STATIC_HW_DEBUG"):
        for i, b in enumerate(blocks):
            for o in b["ops"]:
                if o["op"] != "arith.constant":
                    print(f"  {b['name']} c{o.get('clock')} {o['op']:16s} {o['res'] or ''} {o['args']} "
                          f"-> {at.get(o['res'], ('', ''))}{' reg' if o['res'] in regd else ''}", file=sys.stderr)
    # the clocks of each block (into <kernel>.static.log): a loop body's are its clocks per iteration
    print(f"static_hw: {top}: " + ", ".join(f"{b['name']} {b['last'] + 1}" for b in blocks)
          + "".join(f"; {blocks[bi]['name']} pipelined: II {pl['II']}, {pl['L']} stages" for bi, pl in pipes.items())
          + (f"; through in the same clock: {len(fused)} branches" if fused else "")
          + (f"; loops: {', '.join(blocks[i]['name'] for i in range(len(blocks)) if reaches(i, i))}" if loops else ""),
          file=sys.stderr)
    print(f"static_hw: {top}: " + (f"a pipeline of {stages} stages" if stages else f"an element at a time: {why}"), file=sys.stderr)
    sig["schedule"] = "pipelined" if stages else "static"
    if stages:
        sig["latency"] = stages - 1
    elif loops:
        sig["loops"] = True
    else:
        sig["latency"] = nst - 1
    if rams:
        # the CPU's read and the zero-fill: ports of the kernel; the regions for the testbench's reads
        sig["static_mem"] = {"aw": aw, "regions": [{k: r[k] for k in ("name", "size", "width", "base", "kind")
                                                    if k in r} for r in space["regions"]]}
    sig.pop("space", None)
    json.dump(sig, open(sig_path, "w"))


if __name__ == "__main__":
    main()
