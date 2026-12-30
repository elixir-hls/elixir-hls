"""Sums of products in chains (priv/sums.py): random trees of sums, their values as those of the tree added as it is written."""
import collections
import os
import random
import sys
import types

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "priv"))
import pipeline_hw  # noqa: E402
import sums  # noqa: E402

R = random.Random(5)


def signed(v, w):
    v &= (1 << w) - 1
    return v - (1 << w) if v >> (w - 1) else v


def run(ops, env, wid):
    env = dict(env)
    for o in ops:
        a, op, widths = [env[x] for x in o["args"]], o["op"], [wid[x] for x in o["args"]]
        if op == "arith.addi":
            v = a[0] + a[1]
        elif op == "arith.muli":
            v = a[0] * a[1]
        elif op == "arith.extsi":
            v = signed(a[0], widths[0])
        elif op == "ehls.chain":
            v = sum(map(signed, a, widths))
        elif op == "ehls.pack":
            assert widths[1] == o["w"] == widths[0] + o["k"]
            v = (a[0] << o["k"]) + a[1]
        elif op == "ehls.high":
            assert o["k"] + o["w"] <= widths[0]
            v = (a[0] >> o["k"]) + (a[0] >> o["k"] - 1 & 1)
        else:
            v = a[0]
        env[o["res"]] = v & ((1 << o["w"]) - 1)
    return env


class Tree:
    def __init__(self, signed=0.7):
        self.signed = signed      # how often a value is widened as a signed one
        self.wid, self.ops, self.inputs, self.n = {}, [], [], 0

    def value(self, w):
        self.n += 1
        self.wid[f"%i{self.n}"] = w
        self.inputs.append(f"%i{self.n}")
        return self.inputs[-1]

    def op(self, op, args, w):
        self.n += 1
        v = f"%o{self.n}"
        self.wid[v] = w
        self.ops.append({"res": v, "op": op, "args": args, "w": w})
        return v

    def widen(self, v, w, signed):
        return v if self.wid[v] == w else self.op("arith.extsi" if signed else "arith.extui", [v], w)

    def term(self):
        if R.random() < 0.3:
            return self.value(R.choice([6, 24, 40]))
        a, b = R.choice([(8, 16), (4, 4), (18, 20), (27, 18), (16, 16)])
        w = max(a, b, a + b + R.choice([0, 0, 3, -2]))      # (-2: a product over its width)
        return self.op("arith.muli", [self.widen(self.value(n), w, R.random() < self.signed) for n in (a, b)], w)

    def sum(self, depth):
        if depth == 0:
            return self.term()
        x, y = self.sum(depth - 1), self.sum(depth - 1 if R.random() < 0.8 else 0)
        w = max(self.wid[x], self.wid[y]) + R.choice([0, 0, 1, 1, 2])      # (0: it may go over its width)
        return self.op("arith.addi", [self.widen(v, w, R.random() < self.signed) for v in (x, y)], w)




def adders(ops, start, end):
    """the most additions from the value start to the value end"""
    far, leads = {start: 0}, {end}
    for o in reversed(ops):
        if o["res"] in leads:
            leads.update(o["args"])
    for o in ops:
        here = [far[a] for a in o["args"] if a in far]
        if here:
            far[o["res"]] = max(here) + (o["op"] == "arith.addi")
            assert o["op"] != "ehls.chain" or o["res"] not in leads
    return far.get(end, 0)


made = products = 0
for case in range(3000):
    t = Tree(R.choice([0.7, 0.7, 0]))
    results = [t.sum(R.randint(1, 5))]
    if R.random() < 0.3:
        results.append(R.choice(t.ops)["res"])      # one in the middle is wanted too
    uses = collections.Counter(a for o in t.ops for a in o["args"])
    uses.update(results)
    wid, longest = dict(t.wid), R.choice([2, 4, 8])
    state = R.sample(t.inputs, R.randint(0, 2)) if len(t.inputs) > 2 else []
    new = sums.chains(list(t.ops), uses, wid, {}, longest, [([v], results[:1]) for v in state])
    lengths = [len(o["args"]) for o in new if o["op"] == "ehls.chain"]
    made, products = made + bool(lengths), products + sum(lengths)
    assert all(2 <= n <= longest for n in lengths), lengths
    assert all(o["w"] <= 48 for o in new if o["op"] == "ehls.chain")
    for v in state:
        assert adders(new, v, results[0]) <= adders(t.ops, v, results[0]), (case, t.ops, new)
    there = set(t.inputs)
    for o in new:
        assert there.issuperset(o["args"]), (case, o)
        there.add(o["res"])
    for _ in range(12):
        env = {v: R.choice([0, 1, (1 << w) - 1, 1 << w - 1, (1 << w - 1) - 1, R.getrandbits(w)]) for v, w in t.wid.items() if v in set(t.inputs)}
        a, b = run(t.ops, env, t.wid), run(new, env, wid)
        assert all(a[v] == b[v] for v in results), (case, t.ops, new, env)
# two sums and more that multiply by the same values: two products in a DSP where their factors are narrow
two = alone = 0
for case in range(1000):
    t = Tree(R.choice([0.7, 1, 0]))
    wx, few = R.choice([8, 12, 16, 18]), R.randint(2, 20)
    xs = [(t.value(wx), R.random() < t.signed) for _ in range(few)]
    results = []
    for row in range(R.randint(2, 5)):
        w, total, wide = R.choice([4, 4, 4, 5, 8]), None, R.choice([32, 32, 40, 24])
        for x, s in R.sample(xs, R.randint(2, few)):
            # (a factor may be made of a sum before)
            a = t.op("arith.trunci", [R.choice(results)], w) if results and R.random() < 0.02 else t.value(w)
            args = [t.widen(a, wx + w, R.random() < t.signed), t.widen(x, wx + w, s)]
            p = t.widen(t.op("arith.muli", R.sample(args, 2), wx + w), wide, R.random() < 0.9)
            total = p if total is None else t.op("arith.addi", [total, p], wide)
        if R.random() < 0.5:
            total = t.op("arith.addi", [total, t.value(wide)], wide)
        results.append(total)
    uses = collections.Counter(a for o in t.ops for a in o["args"])
    uses.update(results)
    wid, longest = dict(t.wid), R.choice([2, 4, 8])
    state = [(R.sample(t.inputs, R.randint(1, 2)), [R.choice(results)]) for _ in range(R.randint(0, 2))]
    new = sums.chains(list(t.ops), uses, wid, {}, longest, state)
    n = sum(o["op"] == "ehls.pack" for o in new)
    two, alone = two + 2 * n, alone + sum(o["op"] == "arith.muli" for o in t.ops) - 2 * n
    assert all(2 <= len(o["args"]) <= longest and o["w"] <= 48 for o in new if o["op"] == "ehls.chain")
    assert all(o["w"] <= 27 for o in new if o["op"] == "ehls.pack")
    for reads, nexts in state:
        for v in reads:
            assert adders(new, v, nexts[0]) <= adders(t.ops, v, nexts[0]), (case, t.ops, new)
    there = set(t.inputs)
    for o in new:
        assert there.issuperset(o["args"]) and o["res"] not in there, (case, o)
        there.add(o["res"])
    for _ in range(8):
        end = R.choice([None, 0, 1, 2])      # all of them the least, the most: a chain's sums at their ends
        env = {v: [1 << w - 1, (1 << w - 1) - 1, (1 << w) - 1][end] if end is not None and R.random() < 0.95 else R.getrandbits(w)
               for v, w in t.wid.items() if v in set(t.inputs)}
        a, b = run(t.ops, env, t.wid), run(new, env, wid)
        assert all(a[v] == b[v] for v in results), (case, t.ops, new, env)
assert two > 2000 and alone > 10000

# eight rows of 4 bits by 32 values of 16: as many DSPs as products of half of them, seven in a chain (eight of -8 * -32,768 are over the 22 bits there are)
t = Tree()
xs, results = [t.value(16) for _ in range(32)], []
for _ in range(8):
    row_products = [t.widen(t.op("arith.muli", [t.widen(t.value(4), 20, True), t.widen(x, 20, True)], 20), 32, True) for x in xs]
    total = row_products[0]
    for p in row_products[1:]:
        total = t.op("arith.addi", [total, p], 32)
    results.append(total)
uses = collections.Counter(a for o in t.ops for a in o["args"])
uses.update(results)
wid = dict(t.wid)
new = sums.chains(list(t.ops), uses, wid, {}, 8)
used, todo = set(), list(results)
made_by = {o["res"]: o for o in new}
while todo:
    v = todo.pop()
    if v in made_by and v not in used:
        used.add(v)
        todo += made_by[v]["args"]
assert sum(made_by[v]["op"] == "arith.muli" for v in used) == 4 * 32
assert sorted(len(made_by[v]["args"]) for v in used if made_by[v]["op"] == "ehls.chain") == [4] * 4 + [7] * 16
for low, x in [(8, 0x8000), (7, 0x8000), (8, 0x7FFF), (7, 0x7FFF), (0, 0), (15, 0xFFFF)]:
    env = {v: x if v in xs else low for v in t.inputs}
    a, b = run(t.ops, env, t.wid), run(new, env, wid)
    assert all(a[v] == b[v] for v in results)

# a product that two sums add, widened once: in no chain, as one DSP has one sum after it
t = Tree()
p, q, r = [t.op("arith.muli", [t.widen(t.value(8), 24, True), t.widen(t.value(16), 24, True)], 24) for _ in range(3)]
p, q, r = [t.widen(v, 40, True) for v in (p, q, r)]
results = [t.op("arith.addi", [t.op("arith.addi", [p, v], 40), t.value(40)], 40) for v in (q, r)]
uses = collections.Counter(a for o in t.ops for a in o["args"])
uses.update(results)
assert not [o for o in sums.chains(list(t.ops), uses, dict(t.wid), {}, 8) if o["op"] == "ehls.chain"]

# a sum of more terms than Python calls go deep, one after the other
t = Tree()
total = t.op("arith.muli", [t.widen(t.value(8), 40, True), t.widen(t.value(8), 40, True)], 40)
for _ in range(3000):
    total = t.op("arith.addi", [total, t.op("arith.muli", [t.widen(t.value(8), 40, True), t.widen(t.value(8), 40, True)], 40)], 40)
uses, wid = collections.Counter(a for o in t.ops for a in o["args"]), dict(t.wid)
uses.update([total])
new = sums.chains(list(t.ops), uses, wid, {}, 8)
env = {v: R.getrandbits(8) for v in t.inputs}
assert run(t.ops, env, t.wid)[total] == run(new, env, wid)[total]
assert sum(len(o["args"]) for o in new if o["op"] == "ehls.chain") == 3000      # (375 chains of eight, and one alone)
# which circuit is taken, the one with chains two sums share, with chains of their own, or the plain one, by the clocks a memory's elements wait
# (None: no pipeline)
for both, chained, plain, want in [({}, None, {}, "both"), ({}, None, None, "both"), (None, None, {}, "plain"), (None, None, None, None), ({0: 1}, None, None, "both"),
                                   ({0: 1}, None, {0: 1}, "both"), ({0: 2}, {0: 2}, {0: 1}, "plain"), ({0: 4, 1: 3}, {0: 4, 1: 2}, {0: 4, 1: 1}, "plain"), ({0: 1}, {0: 1}, {}, "plain"),
                                   ({0: 2}, {0: 1}, {0: 1}, "chained"), (None, {}, {}, "chained"), (None, {0: 1}, None, "chained"), ({0: 2}, None, {0: 1}, "plain")]:
    def pipeline(hw, sig, products=None, shared=True):
        name, waits = ("plain", plain) if not products else ("both", both) if shared else ("chained", chained)
        if waits is None:
            raise pipeline_hw.No("none")
        return name, 1, waits
    pipeline_hw.pipeline = pipeline
    try:
        took = pipeline_hw.make(types.SimpleNamespace(M={"products": [8, 1.0, 1.2]}), {"kernel": "k"})[0]
    except pipeline_hw.No:
        took = None
    assert took == want, (both, chained, plain, took)
print(f"ok   3000 trees, {made} with chains of {products} products, their values as before; {two} products two in a DSP, {alone} not")
sys.exit(made < 500)
