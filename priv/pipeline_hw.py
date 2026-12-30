"""A stateful kernel of one block as a pipeline that takes an element every clock (static_hw.py calls `make`).

Several elements are in it at once, and the results are those of one after the other: each value of the state is read
and its next value made in the same clock, so an element sees what the one before it left. The operations get their
clocks (stages) as in static_hw.py, as soon as their operands are there within the budget; a value of the state is
read in stage 0 at first, and where its next value comes out in a later stage it is read there instead, until all
agree. Where they never do (what the state's value goes through does not fit in a clock) there is no such pipeline.

A memory's read and its write are in the same stage too: the write is there for the next element's read. A store of
`c ? v : the word read there` writes v where c. So the RAM is read and written in one clock, at one address too, where
the read gives the old word: not on every device (`read_while_writing`). Where it does not, and where the word written is made
of the word read, the write is in a later stage than the read, and an element that reads the address of one between the two
waits, with those behind it, until that one has written (`held`).

The module has its state inside, and streams for ports, those of hls_state_adapter.v: s_* in, m_* out, `restart` (the
state from INIT, the elements in it dropped, the memories filled with zeros), `state_out`. `arg<k>`: the level arguments,
an element's as they were when it came in. `in_flight`: elements are in it. When the output waits, all of it waits. With
a memory also the CPU's read of a word (`cpu_addr`, `cpu_req`, `cpu_q`, `cpu_done`): no element is taken until those in it
are out and the word is read.
"""

import collections
import sys

import sums

STAGES_MAX = 64
CASTS = ("arith.extsi", "arith.extui", "arith.index_cast")


class No(Exception):
    """no pipeline of this kernel: the reason"""


def ultra(bits, depth):
    """For a device with UltraRAM (its toolchain defines EHLS_ULTRARAM): a memory in which one of them, 4096 x 72 bits, takes the place of
    three block RAMs of 36 Kbit or more. Left alone, Vivado takes block RAMs until there are none left."""
    if bits * depth < 3 * 36 * 1024 * -(-bits // 72) * -(-depth // 4096):
        return []
    return ["`ifdef EHLS_ULTRARAM", '  (* ram_style = "ultra" *)', "`endif"]


def schedule(hw, ops, given, st, used, consts, loads, stores, where, nxt, store_uses, apart, budget):
    """((the stage each value of the state is read and written in, value -> (stage, arrival in ns), access -> its stage), None), or
    (None, the memories whose accesses are not in one stage)"""
    defs = {o["res"]: o for o in ops if o["res"]}
    read_at = {n: 0 for n, _ in st}
    access = {}                                  # region written -> the stage it is read in
    for _ in range(4 * STAGES_MAX * (len(st) + len(set(where.values())) + 1)):
        at = {n: (0, 0.0) for n, _ in given}
        at.update({n: (c, 0.0) for n, c in read_at.items()})
        stage = {}
        for o in ops:
            r = o["res"]
            if r is None or r not in used:
                continue
            if r in consts:
                at[r] = (0, 0.0)
                continue
            real = [a for a in o["args"] if a not in consts]
            c = max([at[a][0] for a in real] + [0])
            t = max([at[a][1] for a in real if at[a][0] == c] + [0.0])
            if o["op"] == "memref.load":
                # (apart: the address is compared with those before it, which takes the clock)
                if t > (0 if where[id(o)] in apart else budget):
                    c += 1
                c = max(c, access.get(where[id(o)], 0))
                stage[id(o)], at[r] = c, (c + 1, hw.M["rom"])
                continue
            d = hw.delay(o["op"], o["w"], o["args"], consts)
            # (products added up in DSPs come from the registers in them)
            if t > 0 and (t + d > budget or o["op"] == "ehls.chain"):
                c, t = c + 1, 0.0
            stage[id(o)], at[r] = c, (c, t + d)
        again = False
        for n, v in nxt.items():
            if v != n and v not in consts and at[v][0] > read_at[n]:
                read_at[n], again = at[v][0], True
        for o in stores:
            ri = where[id(o)]
            here = [stage[id(x)] for x in loads if where[id(x)] == ri]
            c = max([at[v][0] for v in store_uses(o) if v not in consts] + here + [0])
            if ri in apart and here:
                # all read in one stage; the address written comes from a register in the next one, where it is compared
                a = o["args"][0]
                read = max(here + [0 if a in consts else at[a][0] - (at[a][1] == 0)])
                stage[id(o)] = max(c, read + 1)
            else:
                read = stage[id(o)] = c
            if any(x < read for x in here):
                access[ri], again = read, True
        if not again:
            # the products of a chain are made in the clock before it, whatever their factors wait for: a DSP has one register
            # between its product and its sum
            for o in ops:
                if o["op"] == "ehls.chain" and id(o) in stage:
                    for a in o["args"]:
                        m = defs[a] if defs[a]["op"] == "arith.muli" else defs[defs[a]["args"][0]]
                        if stage[id(m)] < stage[id(o)] - 1:
                            c = stage[id(m)] = stage[id(o)] - 1
                            at[m["res"]] = c, hw.delay(m["op"], m["w"], m["args"], consts)
                            at[a] = at[m["res"]]
                            stage[id(defs[a])] = c
            return (read_at, at, stage), None
        if max(list(read_at.values()) + list(access.values())) > STAGES_MAX:
            break
    return None, {ri for ri, c in access.items() if c > STAGES_MAX // 2}


def make(hw, *args):
    """(the Verilog, its stages): `pipeline`, its sums of products in the device's multipliers; without that where there is no
    pipeline with it, or elements for the same place of a memory would wait longer for each other"""
    if not hw.M.get("products"):
        return pipeline(hw, *args)[:2]
    plain = least = none = None
    # (two sums in the same multipliers wait for each other's factors: where that is too long, each in its own)
    for shared in (True, False):
        try:
            *made, waits = pipeline(hw, *args, products=hw.M["products"], shared=shared)
        except No as why:
            told = f"there is no pipeline: {why}"
            continue
        if not waits:
            return made
        if not plain and not none:
            try:
                *plain, least = pipeline(hw, *args)
            except No as why:
                none = why
        if none:
            return made
        longer = [ri for ri, n in waits.items() if n > least.get(ri, 0)]
        if not longer:
            return made
        told = f"an element for the same place of a memory waits {waits[longer[0]]} clocks, not {least.get(longer[0], 0)}"
    if not plain:
        plain = pipeline(hw, *args)[:2]
    print(f"static_hw: {args[0]['kernel']}: sums of products in logic, in the multipliers {told}", file=sys.stderr)
    return plain


def pipeline(hw, sig, inputs, blocks, wid, consts, regions, aw, region_of, expr, budget, read_while_writing=True, products=None, shared=True):
    """(the Verilog, its stages, region -> the clocks from its read to its write, where there are some); hw: static_hw, whose
    delay model and helpers these are; read_while_writing: a block RAM of the device gives the old word where it is written in the same clock (EHLS.Device)"""
    ns, ni, na = len(sig["state"]), sig.get("in_words", 1), len(sig.get("args", []))
    nl, ny, W = sig.get("list", 0), sig.get("out_words", 1), sig.get("lane", 32)
    if not ns:
        raise No("no state")
    if nl > 1:
        raise No("a list of more than one element")
    if len(blocks) != 1:
        raise No("branches or loops")
    if len(inputs) != ni + ns + na:
        raise No("other inputs than the element, the state and the levels")
    ops, ret = blocks[0]["ops"], blocks[0]["term"][1]
    xs, st, args = inputs[:ni], inputs[ni:ni + ns], inputs[ni + ns:]
    if products:
        most, base, each = products
        uses = collections.Counter(v for o in ops for v in o["args"])
        uses.update(ret)
        loops = [([n], [v]) for (n, _), v in zip(st, ret[len(ret) - ns:]) if v != n]
        for ri in {region_of(o["args"][0]) for o in ops if o["op"] == "memref.store"}:
            here = [o for o in ops if o["op"] in ("memref.load", "memref.store") and region_of(o["args"][0]) == ri]
            loops.append(([o["res"] for o in here if o["res"]], [v for o in here if not o["res"] for v in o["args"]]))
        ops = sums.chains(ops, uses, wid, consts, min(most, int((budget - base) / each)), loops, shared)
    defs = {o["res"]: o for o in ops if o["res"]}
    is_load, is_store = (lambda o: o["op"] == "memref.load"), (lambda o: o["op"] == "memref.store")

    # the memories' accesses
    loads, stores = [o for o in ops if is_load(o)], [o for o in ops if is_store(o)]
    where = {id(o): region_of(o["args"][0]) for o in loads + stores}
    written = set()
    for o in ops:
        if is_store(o):
            if where[id(o)] in written:
                raise No("a memory written twice")
            written.add(where[id(o)])
        elif is_load(o) and where[id(o)] in written:
            raise No("a memory read after its write")

    def address(v, rw):
        """the value an address is made of: casts and the region's bits (those above its rw) taken off"""
        while v in defs:
            o = defs[v]
            if o["op"] in CASTS and o["op"] != "arith.extsi":
                v = o["args"][0]
            elif o["op"] == "arith.ori" and o["args"][1] in consts and o["args"][0] not in consts \
                    and not consts[o["args"][1]] & ((1 << rw) - 1):
                v = o["args"][0]
            else:
                break
        return v
    enable, data = {}, {}
    for o in stores:
        dw, rw = regions[where[id(o)]]["dw"], regions[where[id(o)]]["rw"]

        def bare(x):
            """what the word's bits of x are made of: widened to the memory's port, or cut to them"""
            while x in defs and defs[x]["op"] in ("arith.extsi", "arith.extui", "arith.trunci") and x not in consts \
                    and min(wid[x], wid[defs[x]["args"][0]]) >= dw:
                x = defs[x]["args"][0]
            return x

        def kept(x):
            """the word there as it was"""
            x = bare(x)
            return x in defs and is_load(defs[x]) and where[id(defs[x])] == where[id(o)] \
                and address(defs[x]["args"][0], rw) == address(o["args"][0], rw)
        v, en = bare(o["args"][1]), []
        while v in defs and defs[v]["op"] == "arith.select":
            c, a, e = defs[v]["args"]
            if kept(e):
                en, v = en + [(c, True)], bare(a)
            elif kept(a):
                en, v = en + [(c, False)], bare(e)
            else:
                break
        if kept(v):
            en = None                 # the word itself: nothing is written
        enable[id(o)], data[id(o)] = en, v
    stores = [o for o in stores if enable[id(o)] is not None]

    def store_uses(o):
        return [o["args"][0], data[id(o)]] + [c for c, _ in enable[id(o)]]

    # what is used
    used, todo = set(), list(ret) + [v for o in stores for v in store_uses(o)]
    while todo:
        v = todo.pop()
        if v not in used:
            used.add(v)
            todo += defs[v]["args"] if v in defs else []
    loads = [o for o in loads if o["res"] in used]
    both = {where[id(o)] for o in loads} & {where[id(o)] for o in stores}
    # the regions written in a later stage than read
    apart = set() if read_while_writing else set(both)
    port = {}
    for ri, rg in enumerate(regions):
        here = [o for o in loads if where[id(o)] == ri]
        if len(here) > hw.read_ports(rg):
            raise No(f"{len(here)} reads of {rg['name']} for an element")
        port.update({id(o): k for k, o in enumerate(here)})

    # the stages: value -> (stage, arrival in ns)
    nxt = dict(zip([n for n, _ in st], ret[len(ret) - ns:]))
    outs = ret[:len(ret) - ns]
    while True:
        plan, late = schedule(hw, ops, xs + args, st, used, consts, loads, stores, where, nxt, store_uses, apart, budget)
        if plan:
            break
        late = (late & both) - apart
        if not late:
            raise No("a next state made of the state does not fit in a clock")
        apart |= late
    read_at, at, stage = plan
    last = max([at[v][0] for v in used if v not in consts] + list(stage.values()) + [0])
    rams = [ri for ri, r in enumerate(regions) if r["kind"] == "ram"]
    if rams:
        last = max(last, 1)            # (the CPU's read holds back the next element, not an output offered)

    # memories read at the same places and written at the same place under the same conditions, each in the same stage, are one with
    # wider words (the values of an element that is a tuple): `first_of[ri]` its first region, whose address and enables it has
    first_of, seen = {}, {}
    for ri in rams:
        rw = regions[ri]["rw"]
        o = next((o for o in stores if where[id(o)] == ri), None)
        key = (rw, ri in apart, tuple((address(x["args"][0], rw), stage[id(x)]) for x in loads if where[id(x)] == ri),
               o and (address(o["args"][0], rw), stage[id(o)], tuple(enable[id(o)])))
        first_of[ri] = seen.setdefault(key, ri)
    parts = {ri: [rj for rj in rams if first_of[rj] == ri] for ri in rams}

    # ---- the Verilog
    names = {v: f"v{k}" for k, v in enumerate([n for n, _ in inputs] + list(defs))}
    decl, body, regs, made = [], [], {}, set()
    w = body.append
    # region written later than read -> (the stage of its reads, that of its write)
    waits = {}
    for o in stores:
        here = [stage[id(x)] for x in loads if where[id(x)] == where[id(o)]]
        if where[id(o)] in apart and here and first_of[where[id(o)]] == where[id(o)]:
            waits[where[id(o)]] = here[0], stage[id(o)]

    def moves(c):
        """what is in stage c goes on: nothing ahead of it waits"""
        held = [f"!held{ri}" for ri, (rd, _) in waits.items() if c <= rd]
        return " && ".join(["adv"] + held)

    def ref(v, c):
        """v as read in stage c"""
        n = names[v]
        if v in consts:
            return n
        k = c - at[v][0]
        assert k >= 0, (v, c, at[v])
        if k == 0:
            return n
        o = defs.get(v)
        if o and o["op"] in CASTS:
            # a wider or renamed value: what it is made of waits, not all its bits
            if (v, c) not in made:
                made.add((v, c))
                decl.append(f"  wire [{wid[v] - 1}:0] {n}_s{c};")
                w(f"  assign {n}_s{c} = {expr(o, lambda a: ref(a, c))};")
            return f"{n}_s{c}"
        regs[v] = max(regs.get(v, 0), k)
        return f"{n}_d{k}"
    # (else a small product may be made of LUTs, and the DSP only adds it)
    chained = {a if defs[a]["op"] == "arith.muli" else defs[a]["args"][0] for o in ops if o["op"] == "ehls.chain" for a in o["args"]}
    for o in ops:
        r = o["res"]
        if r is None or r not in used:
            continue
        mark = '(* use_dsp = "yes" *) ' if r in chained else ""
        decl.append(f"  {mark}wire [{o['w'] - 1}:0] {names[r]};")
        if r in consts:
            w(f"  assign {names[r]} = {o['w']}'d{consts[r]};")
        elif is_load(o):
            w(f"  assign {names[r]} = r{where[id(o)]}_q{port[id(o)]}[{o['w'] - 1}:0];")
        elif o["op"] == "ehls.chain":
            # one sum after the other, as the DSPs are wired; `use_dsp`: Vivado's name
            for k, v in enumerate(o["args"]):
                so_far = f"{names[r]}_c{k - 1} + " if k else ""
                w(f"  (* use_dsp = \"yes\" *) wire signed [{o['w'] - 1}:0] {names[r]}_c{k} = {so_far}$signed({ref(v, stage[id(o)])}[{min(wid[v], o['w']) - 1}:0]);")
            w(f"  assign {names[r]} = {names[r]}_c{len(o['args']) - 1};")
        elif r in chained:
            # its factors as wide as they are, signed: widened first, Vivado may take two DSPs for it
            def factor(a):
                d = defs.get(a)
                if d is None or d["op"] not in sums.WIDEN:
                    return f"$signed({ref(a, stage[id(o)])})"
                x = ref(d["args"][0], stage[id(o)])
                return f"$signed({x})" if d["op"] == "arith.extsi" else f"$signed({{1'b0, {x}}})"
            w(f"  assign {names[r]} = {' * '.join(map(factor, o['args']))};")
        else:
            w(f"  assign {names[r]} = {expr(o, lambda a, c=stage[id(o)]: ref(a, c))};")

    for i, (n, iw) in enumerate(st):
        first = f"INIT[{W * i} +: {iw}]"
        if nxt[n] == n:
            decl.append(f"  wire [{iw - 1}:0] {names[n]} = {first};")
            continue
        decl.append(f"  reg [{iw - 1}:0] {names[n]};")
        c = read_at[n]
        w("  always @(posedge clk)")
        w(f"    if (rst || restart) {names[n]} <= {first};")
        w(f"    else if ({moves(c)} && on[{c}]) {names[n]} <= {ref(nxt[n], c)};")

    # the memories: written on one port, read on another; two reads: two copies (the second inverted, or synthesis
    # makes one of them: static_hw.py)
    mw = max([32] + [r["dw"] for r in regions])
    for ri, rg in enumerate(regions):
        rw, dw = rg["rw"], rg["dw"]
        here = [o for o in loads if where[id(o)] == ri]
        ports = max(len(here), 1 if ri in rams else 0)
        w(f"  // region {ri}: {rg['kind']} {rg['name']}, {rg['size']} words at {rg['base']}")
        inside = f"cpu_addr[{aw - 1}:{rw}] == {aw - rw}'d{rg['base'] >> rw}" if rw < aw else "1'b1"
        for p in range(ports):
            decl.append(f"  reg [{mw - 1}:0] r{ri}_q{p};")
            if first_of.get(ri, ri) != ri:
                continue
            decl.append(f"  wire [{rw - 1}:0] r{ri}_a{p}; wire r{ri}_re{p};")
            a = f"{ref(here[p]['args'][0], stage[id(here[p])])}[{rw - 1}:0]" if p < len(here) else f"{rw}'d0"
            cpu = p == 0 and ri in rams
            w(f"  assign r{ri}_a{p} = {f'cpu_turn ? cpu_addr[{rw - 1}:0] : ' if cpu else ''}{a};")
            on = f"{moves(stage[id(here[p])])} && on[{stage[id(here[p])]}]" if p < len(here) else "1'b0"
            # (all of a wide word for the CPU, which takes its part)
            of_cpu = inside if len(parts.get(ri, [ri])) == 1 else "1'b1"
            w(f"  assign r{ri}_re{p} = {f'cpu_turn ? {of_cpu} : ' if cpu else ''}{on};")
        if ri not in rams:
            for p in range(ports):
                w("  always @(posedge clk)")
                w(f"    if (r{ri}_re{p}) case (r{ri}_a{p})")
                for k, v in enumerate(rg["values"]):
                    w(f"      {rw}'d{k}: r{ri}_q{p} <= {mw}'h{v & 0xFFFFFFFF:x};")
                w(f"      default: r{ri}_q{p} <= {mw}'h0;")
                w("    endcase")
            continue
        o = next((o for o in stores if where[id(o)] == ri), None)
        r1 = first_of[ri]
        decl.append(f"  wire [{dw - 1}:0] r{ri}_wd;")
        if o:
            c = stage[id(o)]
            word = f"{ref(data[id(o)], c)}[{min(dw, wid[data[id(o)]]) - 1}:0]"
            w(f"  assign r{ri}_wd = r{r1}_clr ? {dw}'d0 : {word};")
        else:
            w(f"  assign r{ri}_wd = {dw}'d0;")
        for p in range(ports):
            inv = "~" if p else ""
            decl.append(f"  wire [{dw - 1}:0] r{ri}_o{p};")
            word = f"{inv}r{ri}_o{p}"
            w(f"  always @(*) r{ri}_q{p} = {f'{{{mw - dw}' + chr(39) + f'd0, {word}}}' if dw < mw else word};")
        if r1 != ri:
            continue
        decl.append(f"  reg r{ri}_clr; reg [{rw - 1}:0] r{ri}_cp;")
        decl.append(f"  wire r{ri}_we; wire [{rw - 1}:0] r{ri}_wa;")
        if o:
            on = " && ".join([moves(c), f"on[{c}]"] + [("" if yes else "!") + ref(v, c) for v, yes in enable[id(o)]])
            w(f"  assign r{ri}_we = r{ri}_clr || ({on});")
            w(f"  assign r{ri}_wa = r{ri}_clr ? r{ri}_cp : {ref(o['args'][0], c)}[{rw - 1}:0];")
        else:
            w(f"  assign r{ri}_we = r{ri}_clr; assign r{ri}_wa = r{ri}_cp;")
        all_w = sum(regions[rj]["dw"] for rj in parts[ri])
        for p in range(ports):
            inv = "~" if p else ""
            # (syn_ramstyle: Gowin's name; ram_style: Vivado's. Of up to 64 words, what a LUT holds, and of those an UltraRAM may be for, it
            # knows better)
            style = 'syn_ramstyle = "block_ram"' + (', ram_style = "block"' if 6 < rw < 11 else "")
            decl.append(f"  reg [{all_w - 1}:0] r{ri}_all{p};")
            w(f"  assign {{{', '.join(f'r{rj}_o{p}' for rj in reversed(parts[ri]))}}} = r{ri}_all{p};")
            w(f"  wire [{all_w - 1}:0] r{ri}_in{p} = {inv}{{{', '.join(f'r{rj}_wd' for rj in reversed(parts[ri]))}}};")
            # a wide one in parts of 512 bits, all of them in one `always`: as one memory, or with an `always` each, Vivado (2024.2)
            # has made the 2,048 bits of a matrix' vectors of LUTs, whatever ram_style said
            reads, writes = [], []
            for piece, low in enumerate(range(0, all_w, 512)):
                piece_w = min(512, all_w - low)
                mem = f"r{ri}_mem{p}" + (f"_{piece}" if all_w > 512 else "")
                decl.extend(ultra(piece_w, 1 << rw))
                decl.append(f"  (* {style} *) reg [{piece_w - 1}:0] {mem} [0:{(1 << rw) - 1}];")
                w("`ifdef __ICARUS__")
                w(f"  integer {mem}_n; initial for ({mem}_n = 0; {mem}_n < {1 << rw}; {mem}_n = {mem}_n + 1) {mem}[{mem}_n] = {inv}{piece_w}'d0;")
                w("`endif")
                reads.append(f"    if (r{ri}_re{p}) r{ri}_all{p}[{low} +: {piece_w}] <= {mem}[r{ri}_a{p}];")
                writes.append(f"    if (r{ri}_we) {mem}[r{ri}_wa] <= r{ri}_in{p}[{low} +: {piece_w}];")
            w("  always @(posedge clk) begin")
            for line in reads + writes:
                w(line)
            w("  end")
        w("  always @(posedge clk) begin")
        w(f"    if (r{ri}_clr) begin r{ri}_cp <= r{ri}_cp + 1'b1; if (r{ri}_cp == {rw}'d{(1 << rw) - 1}) r{ri}_clr <= 1'b0; end")
        w(f"    if (rst) begin r{ri}_clr <= 1'b0; r{ri}_cp <= {rw}'d0; end")
        w(f"    else if (restart) begin r{ri}_clr <= 1'b1; r{ri}_cp <= {rw}'d0; end")
        w("  end")

    for ri, (rd, wr) in waits.items():
        rw = regions[ri]["rw"]
        o = next(o for o in stores if where[id(o)] == ri)
        same = [f"on[{k}] && {ref(o['args'][0], k)}[{rw - 1}:0] == {ref(x['args'][0], rd)}[{rw - 1}:0]"
                for k in range(rd + 1, wr + 1) for x in loads if where[id(x)] == ri]
        decl.append(f"  wire held{ri};              // region {ri}: a word to be read is still to be written")
        w(f"  assign held{ri} = on[{rd}] && ({' || '.join(f'({x})' for x in same)});")

    out = [ref(v, last) for v in outs]
    # (the registers last: every value read later than it is made is known by now; one waiting is one of those before)
    for v, k in regs.items():
        n = names[v]
        decl += [f"  reg [{wid[v] - 1}:0] {n}_d{j};" for j in range(1, k + 1)]
        for on in dict.fromkeys(moves(at[v][0] + j) for j in range(1, k + 1)):
            w(f"  always @(posedge clk) if ({on}) begin "
              + " ".join(f"{n}_d{j} <= {n}{f'_d{j - 1}' if j > 1 else ''};" for j in range(1, k + 1) if moves(at[v][0] + j) == on) + " end")

    head = [f"// Generated by elixir-hls priv/pipeline_hw.py: kernel {sig['kernel']}, a pipeline of {last + 1} stages, an element a clock"]
    ports = ["input  wire clk", "input  wire rst", "input  wire restart", "output wire in_flight",
             "input  wire s_valid", "output wire s_ready", f"input  wire [{ni * W - 1}:0] s_data",
             "output wire m_valid", "input  wire m_ready", f"output wire [{ny * W - 1}:0] m_data",
             f"output wire [{ns * W - 1}:0] state_out"]
    ports += [f"input  wire [{iw - 1}:0] arg{k}" for k, (_, iw) in enumerate(args)]
    if rams:
        ports += [f"input  wire [{aw - 1}:0] cpu_addr", "input  wire cpu_req", "output reg  [31:0] cpu_q", "output reg  cpu_done"]
    head += [f"module {sig['kernel']} #(parameter [{ns * W - 1}:0] INIT = 0) (", "  " + ",\n  ".join(ports), ");"]
    head += [f"  wire [{last}:0] on;                    // an element in each stage",
             "  wire go, adv, clearing, cpu_wait, cpu_turn;"]
    head += [f"  wire [{iw - 1}:0] {names[n]} = s_data[{W * k} +: {iw}];" for k, (n, iw) in enumerate(xs)]
    head += [f"  wire [{iw - 1}:0] {names[n]} = arg{k};" for k, (n, iw) in enumerate(args)]
    if last and waits:
        # an element that waits leaves the stage after it empty
        move = [f"if ({moves(c)}) v[{c}] <= on[{c - 1}]" + "".join(f" && !held{ri}" for ri, (rd, _) in waits.items() if rd == c - 1) + ";" for c in range(1, last + 1)]
        head += [f"  reg [{last}:1] v;", "  assign on = {v, s_valid && go};",
                 "  always @(posedge clk) if (rst || restart) v <= 0; else begin " + " ".join(move) + " end", "  assign in_flight = |v;"]
    elif last:
        head += [f"  reg [{last}:1] v;", "  assign on = {v, s_valid && go};",
                 "  always @(posedge clk) if (rst || restart) v <= 0; "
                 f"else if (adv) v <= on[{last - 1}:0];", "  assign in_flight = |v;"]
    else:
        head += ["  assign on = s_valid && go;", "  assign in_flight = 1'b0;"]
    given = f" && {out[0]}[0]" if nl else ""
    w(f"  assign clearing = {' || '.join(f'r{ri}_clr' for ri in rams if first_of[ri] == ri) or chr(49) + chr(39) + 'b0'};")
    w("  assign go = !rst && !restart && !clearing && !cpu_wait;")
    w(f"  assign m_valid = on[{last}]{given};")
    w("  assign adv = !m_valid || m_ready;")
    w(f"  assign s_ready = go && {moves(0)};")
    w(f"  assign m_data = {{{', '.join(reversed([f'{x}' for x in out[1 if nl else 0:]]))}}};")
    w(f"  assign state_out = {{{', '.join(reversed([names[n] for n, _ in st]))}}};")
    if rams:
        here = [f"cpu_addr[{aw - 1}:{regions[ri]['rw']}] == {aw - regions[ri]['rw']}'d{regions[ri]['base'] >> regions[ri]['rw']}"
                if regions[ri]["rw"] < aw else "1'b1" for ri in rams]
        decl += ["  reg cpu_pend, cpu_got;"]
        w(f"  wire cpu_ram = {' || '.join(here)};")
        w("  assign cpu_wait = cpu_pend && cpu_ram;")
        w("  assign cpu_turn = cpu_wait && !clearing && !in_flight;")
        sel = " : ".join(f"({h}) ? r{ri}_q0[31:0]" for h, ri in zip(here, rams)) + " : 32'h0"
        w("  always @(posedge clk) begin")
        w("    cpu_got <= cpu_turn && !rst;")
        w("    if (rst) begin cpu_pend <= 1'b0; cpu_done <= 1'b0; end")
        w("    else if (cpu_req) begin cpu_pend <= 1'b1; cpu_done <= 1'b0; end")
        w("    else if (cpu_turn) cpu_pend <= 1'b0;")
        w("    else if (cpu_pend && !cpu_ram) begin cpu_pend <= 1'b0; cpu_q <= 32'h0; cpu_done <= 1'b1; end")
        w(f"    else if (cpu_got) begin cpu_q <= {sel}; cpu_done <= 1'b1; end")
        w("  end")
    else:
        w("  assign cpu_wait = 1'b0; assign cpu_turn = 1'b0;")
    return "\n".join(head + decl + body + ["endmodule"]) + "\n", last + 1, {ri: waits[r1][1] - waits[r1][0] for ri, r1 in first_of.items() if r1 in waits}
