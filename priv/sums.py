"""Sums of products for a device whose multipliers add up themselves (pipeline_hw.py calls `chains`).

A tree of `arith.addi`, through widenings, whose inner sums are used once, is one sum of terms. Its terms that are products
the device's multipliers take go in chains (`ehls.chain`): each product in a DSP, which adds it to what the DSP before it
gives over the wire between the two, all of them in one clock. What the chains give and the other terms are added as a
balanced tree, each sum as wide as its values need. An inner sum that may leave its width before it is widened is a term.

What the sum itself will change, the state it is added to, is in no chain, and goes through no more adders than as the sum
is written: its next value is to be there for the next element. Of the tree as written, what has such a term stays, and all
the others, added first, come in at one place where one of them was.

Two sums that multiply by the same values, a * x in the one and b * x in the other, share their multipliers where the factors are
narrow (`pairs`): (b * 2^k + a) * x is both products, and a chain of such ones both sums, the one in the lowest k bits and the other
above them. A chain is only as long as its first sum surely stays within the k bits.
"""

WIDEN = ("arith.extsi", "arith.extui")
TAKES = (27, 18)            # bits, signed, of a DSP's two factors: such products, up to 16 added, stay within its 48
SMALL = 48                  # bits of one factor times those of the other: below this a product is a few LUTs, no DSP


def bits(lo, hi):
    """The width of the integers from lo to hi: signed where some are negative."""
    return max((-lo - 1).bit_length(), hi.bit_length()) + 1 if lo < 0 else max(1, hi.bit_length())


def feedback(ops, loops):
    """(value -> the loops it is made of, value -> the loops it goes into, now or elements later through others), as bits.
    `loops`: [(values that are read, values
    that decide what is read there for the next element)], a value of the state or a memory each."""
    made_of, goes_into = {}, {}
    for k, (reads, nexts) in enumerate(loops):
        for v in reads:
            made_of[v] = made_of.get(v, 0) | 1 << k
        for v in nexts:
            goes_into[v] = goes_into.get(v, 0) | 1 << k
    for o in ops:
        if o["res"]:
            for a in o["args"]:
                made_of[o["res"]] = made_of.get(o["res"], 0) | made_of.get(a, 0)
    for o in reversed(ops):
        if o["res"]:
            for a in o["args"]:
                goes_into[a] = goes_into.get(a, 0) | goes_into.get(o["res"], 0)
    # a loop goes into others by what is read of it: s into t, and t into s an element later
    reach = [1 << k for k in range(len(loops))]
    for k, (reads, _) in enumerate(loops):
        for v in reads:
            reach[k] |= goes_into.get(v, 0)
    for via in range(len(loops)):
        for k in range(len(loops)):
            if reach[k] >> via & 1:
                reach[k] |= reach[via]
    for v, mask in goes_into.items():
        goes_into[v] = 0
        for k, further in enumerate(reach):
            if mask >> k & 1:
                goes_into[v] |= further
    return made_of, goes_into


def chains(ops, uses, wid, consts, longest, loops=(), shared=True):
    """`ops` with the sums of two products or more made so; `uses`: value -> how many times it is used, outside of ops too.
    `wid` gets the widths of the new values. `longest`: the most DSPs in a chain. `loops`: as `feedback` takes them. `shared`: whether two sums may have
    their products in the same DSPs."""
    if longest < 2:
        return ops
    defs = {o["res"]: o for o in ops if o["res"]}
    made_of, goes_into = feedback(ops, loops)

    def is_sum(v):
        return v in defs and defs[v]["op"] == "arith.addi" and v not in consts

    def widened(v):
        """(what v is widened from, whether signed, None: as it is)"""
        if v in defs and defs[v]["op"] in WIDEN and v not in consts:
            return defs[v]["args"][0], defs[v]["op"] == "arith.extsi"
        return v, None

    def span(v, signed):
        w = wid[v]
        return (0, (1 << w) - 1) if signed is False else (-(1 << w - 1), (1 << w - 1) - 1)

    def product(v, signed):
        """(least, most) of a product that one DSP makes, with nothing over its width, used here only; else None"""
        if v not in defs or defs[v]["op"] != "arith.muli" or uses[v] != 1 or any(a in consts for a in defs[v]["args"]):
            return None
        factors = [widened(a) for a in defs[v]["args"]]
        unsigned = all(s is False for _, s in factors)
        a, b = [wid[x] for x, _ in factors]
        if a + b > wid[v] or a * b < SMALL or signed is False and not unsigned:
            return None
        # (one more bit: an unsigned one as signed)
        if any(w > most for w, most in zip(sorted((wid[x] + (s is False) for x, s in factors), reverse=True), TAKES)):
            return None
        (l0, m0), (l1, m1) = [span(x, s) for x, s in factors]
        corners = [l0 * l1, l0 * m1, m0 * l1, m0 * m1]
        if signed and max(corners) >> wid[v] - 1:
            return None                 # an unsigned one, read as signed
        return min(corners), max(corners)

    # each sum's operands, whether a part of it or a term, and what it can be (in the order of the ops: a sum after its parts)
    split, ranges, part_of = {}, {}, set()
    for o in ops:
        v = o["res"]
        if not v or not is_sum(v):
            continue
        split[v] = []
        for a in o["args"]:
            x, signed = widened(a)
            if is_sum(x) and uses[x] == 1 and uses[a] == 1:
                least, most = span(x, signed)
                if signed is None or least <= ranges[x][0] and ranges[x][1] <= most:
                    split[v].append((x, True))
                    part_of.add(x)
                    continue
            p = product(x, signed) if uses[a] == 1 else None
            # (an unsigned product, as wide as the sum it is in, is widened as one)
            split[v].append(((x, False if p and p[0] >= 0 else signed, *(p or span(x, signed)), p is not None), False))
        both = [ranges[x] if part else x[2:4] for x, part in split[v]]
        ranges[v] = sum(r[0] for r in both), sum(r[1] for r in both)

    def parts(v):
        """the sums that v is made of, itself last: each after its own parts"""
        out, todo = [], [v]
        while todo:
            x = todo.pop()
            out.append(x)
            todo += [y for y, part in split[x] if part]
        return out[::-1]

    # each sum that is no part of another: its parts, its terms, those the state comes back by, and the products for chains
    found = {}
    for r in split:
        if r not in part_of:
            within = parts(r)
            terms = [x for v in within for x, part in split[v] if not part]
            back = {t[0] for t in terms if made_of.get(t[0], 0) & goes_into.get(r, 0)}
            found[r] = within, terms, back, [t for t in terms if t[4] and t[0] not in back]

    def factors(t):
        return [widened(a) for a in defs[t[0]]["args"]]

    paired = pairs(ops, {r: [(t, factors(t)) for t in f[3]] for r, f in found.items()}, span, longest, made_of, goes_into) if shared else {}
    in_pairs = {id(p[k]) for groups in paired.values() for g in groups for p in g[2] for k in (0, 1)}

    made, out = [0], []

    def new(op, args, w, res=None, **more):
        if res is None:
            made[0] += 1
            res = f"%sum{made[0]}"
        out.append({"res": res, "op": op, "args": args, "w": w, **more})
        wid[res] = w
        return res

    def at(t, w):
        """the term t in w bits"""
        v, signed = t[:2]
        if wid[v] == w:
            return v
        return new("arith.trunci" if wid[v] > w else "arith.extui" if signed is False else "arith.extsi", [v], w)

    def add(x, y, most):
        lo, hi = x[2] + y[2], x[3] + y[3]
        w = min(bits(lo, hi), most)
        return new("arith.addi", [at(x, w), at(y, w)], w), lo < 0, lo, hi

    halves = {}                 # sum -> what the chains it shares give of it, as terms

    def share(groups):
        for (a, b), k, both in groups:
            muls, sums = [], [[0, 0], [0, 0]]
            for p, q, x, low, high in both:
                (l0, m0), (l1, m1), (lx, mx) = [span(*f) for f in (low, high, x)]
                least, most = l1 * 2 ** k + l0, m1 * 2 ** k + m0
                w, wx = bits(min(least, -1), most), bits(min(lx, -1), mx)
                packed = new("ehls.pack", [at(high, w - k), at(low, w)], w, k=k)
                muls.append(new("arith.muli", [at((packed, True), w + wx), at(x, w + wx)], w + wx))
                for sum_, t in zip(sums, (p, q)):
                    sum_[0], sum_[1] = sum_[0] + t[2], sum_[1] + t[3]
            (l0, m0), (l1, m1) = sums
            w = bits(min(l1, -1), m1)
            chain = new("ehls.chain", muls, k + w)
            halves.setdefault(a, []).append((new("arith.trunci", [chain], k), True, l0, m0))
            halves.setdefault(b, []).append((new("ehls.high", [chain], w, k=k), True, l1, m1))

    there, index = set(), {o["res"]: i for i, o in enumerate(ops) if o["res"]}

    def ready(values):
        """the ops these values are made of, those not in `out` yet"""
        todo, need = [v for v in values if v in index], set()
        while todo:
            i = index[todo.pop()]
            if i not in there and i not in need:
                need.add(i)
                todo += [a for a in ops[i]["args"] if a in index]
        for i in sorted(need):
            emit(i)

    def emit(i):
        if i in there:
            return
        r = ops[i]["res"]
        if r in paired and r not in halves:
            # (its own and the other sum's: they may be made further down)
            ready([f[0] for g in paired[r] for p in g[2] for f in p[2:]])
            share(paired[r])
        there.add(i)
        make(ops[i])

    def make(o):
        r = o["res"]
        within, terms, back, products = found.get(r, ((), (), (), ()))
        products = [t for t in products if id(t) not in in_pairs]
        if len(products) < 2 and r not in halves:
            # (as it was, and its parts, which are in `out` already)
            out.append(o)
            return
        W = o["w"]
        nodes = [t for t in terms if not t[4] and t[0] not in back] + halves.get(r, [])
        for i in range(0, len(products), longest):
            chain = products[i:i + longest]
            lo, hi = sum(t[2] for t in chain), sum(t[3] for t in chain)
            if len(chain) == 1:
                nodes += chain
                continue
            # (a DSP's factors and sum are signed: an unsigned product with a 0 before it)
            args = [t[0] if t[2] < 0 else at((t[0], False), bits(-1, t[3])) for t in chain]
            nodes.append((new("ehls.chain", args, bits(min(lo, -1), hi)), True, lo, hi))
        while len(nodes) > 1:
            pairs = [nodes[i:i + 2] for i in range(0, len(nodes), 2)]
            nodes = [add(*p, W) if len(p) == 2 else p[0] for p in pairs]
        total = nodes[0]

        if back:
            # how many terms that come back each part has; where one with some and one with none meet, with the fewest: there
            count = {}
            for v in within:
                count[v] = sum(count[x] if part else x[0] in back for x, part in split[v])

            def has(x, part):
                return count[x] if part else int(x[0] in back)
            place = min((v for v in within if sorted(has(*x) > 0 for x in split[v]) == [False, True]), key=count.get)
            value = {}
            for v in within:
                here = [value[x] if part else x for x, part in split[v] if has(x, part)] + ([total] if v == place else [])
                if here:
                    value[v] = add(*here, W) if len(here) == 2 else here[0]
            total = value[r]
        new("arith.trunci" if wid[total[0]] >= W else "arith.extsi" if total[1] is not False else "arith.extui", [total[0]], W, r)

    for i in range(len(ops)):
        emit(i)
    return out


def pairs(ops, sums, span, longest, made_of, goes_into):
    """The chains that two sums share: sum -> [((the one, the other), k, [(its product, the other's, the factor both have, its other
    factor, the other's)])], the same list for both. `sums`: sum -> [(product, its two factors, each (value, whether signed))]"""
    first_store = next((i for i, o in enumerate(ops) if o["op"] == "memref.store"), len(ops))
    if any(o["op"] == "memref.load" for o in ops[first_store:]):
        return {}                   # (what the other sum needs is made earlier than written: no read may get before a write)
    depth = {}
    for o in ops:
        if o["res"]:
            depth[o["res"]] = 1 + max([depth.get(a, 0) for a in o["args"]] + [0])
    by = {}                         # factor -> the sums with a product of it
    for r, products in sums.items():
        for _, factors in products:
            for f in factors:
                by.setdefault(f, {})[r] = True

    def fits(both, k):
        least = most = 0
        for _, _, x, low, high in both:
            (l0, m0), (l1, m1), (lx, mx) = [span(*f) for f in (low, high, x)]
            l0, m0 = l1 * 2 ** k + l0, m1 * 2 ** k + m0
            if any(w > takes for w, takes in zip(sorted((bits(min(l0, -1), m0), bits(min(lx, -1), mx)), reverse=True), TAKES)):
                return False
        least, most = sum(p[1][2] for p in both), sum(p[1][3] for p in both)
        return k + bits(min(least, -1), most) <= 48

    def common(a, b):
        """the products of the two with a factor in common, each once"""
        free, both = {}, []
        for q, factors in sums[b]:
            for i, f in enumerate(factors):
                free.setdefault(f, []).append((q, factors[1 - i]))
        taken = set()
        for p, factors in sums[a]:
            for i, f in enumerate(factors):
                q = next((x for x in free.get(f, []) if id(x[0]) not in taken), None)
                if q:
                    taken.add(id(q[0]))
                    both.append((p, q[0], f, factors[1 - i], q[1]))
                    break
        return both

    def groups(a, b):
        # neither may be needed for the other's factors, nor for those of an element later
        loops = goes_into.get(a, 0) | goes_into.get(b, 0)
        top = min(depth[a], depth[b])
        both = [p for p in common(a, b) if all(depth.get(v, 0) < top and not made_of.get(v, 0) & loops for v, _ in p[2:])]
        def low(some):
            """the bits of the lower sum"""
            return bits(min(sum(t[0][2] for t in some), -1), sum(t[0][3] for t in some))

        both = [p for p in both if fits([p], low([p]))]
        out, now, k_now = [], [], 0
        for p in both:
            more = now + [p]
            k = low(more)
            if len(more) <= longest and fits(more, k):
                now, k_now = more, k
                continue
            if len(now) > 1:
                out.append(((a, b), k_now, now))
            now, k_now = [p], low([p])
        if len(now) > 1:
            out.append(((a, b), k_now, now))
        return out

    out = {}
    for a, products in sums.items():
        if a in out:
            continue
        shared = {}
        for _, factors in products:
            for f in factors:
                for b in by[f]:
                    if b != a and b not in out:
                        shared[b] = shared.get(b, 0) + 1
        # (the first of those with the most in common; one that comes to nothing, and the next)
        for b in sorted((b for b, n in shared.items() if n > 1), key=lambda b: -shared[b]):
            made = groups(a, b)
            if made:
                out[a] = out[b] = made
                break
    return out
