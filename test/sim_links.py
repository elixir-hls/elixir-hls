"""The names of the kernels' instances in the Verilog, and which links between stages register ready (hls_litex._ready_links): never two without at one stage, the
branches between a fork and a join, a called instance and an agent's functions all with it."""
import os
import re
import sys
from types import SimpleNamespace

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "priv", "backend", "litex"))
import hls_litex  # noqa: E402

failed = False


def check(label, ok):
    global failed
    print(("ok   " if ok else "FAIL ") + label)
    failed |= not ok


def pipeline(stages, links, **kw):
    return {"stages": stages, "links": [{"from": a, "to": b, **({"port": pt} if pt else {})} for a, b, pt in links], **kw}


def meets(p, ready):
    """a stage with a link without ready both in and out"""
    for s in range(len(p["stages"])):
        ins = [k for k, r in ready.items() if k[2] == s and not r]
        outs = [k for k, r in ready.items() if k[0] == s and not r]
        if ins and outs:
            return True
    return False


k = {"kernel": "k"}
chain = pipeline([k] * 6, [(i, i + 1, 0) for i in range(5)])
r = hls_litex._ready_links(chain)
check("a chain: every other link without ready", [r[(i, 0, i + 1, 0)] for i in range(5)] == [True, False, True, False, True])
check("... never two without at one stage", not meets(chain, r))

# 0 fork -> 1 -> 2 -> 3 zip (port 0); 0 -> 4 -> 5 -> 6 -> 3 (port 1); 3 -> 7 -> 8 -> 9
fz = pipeline([{"block": "hw__fork"}, k, k, {"block": "hw__zip"}, k, k, k, k, k, k],
              [(0, 1, 0), (1, 2, 0), (2, 3, 0), (0, 4, 0), (4, 5, 0), (5, 6, 0), (6, 3, 1), (3, 7, 0), (7, 8, 0), (8, 9, 0)])
r = hls_litex._ready_links(fz)
branch = [(0, 0, 1, 0), (1, 0, 2, 0), (2, 0, 3, 0), (0, 0, 4, 0), (4, 0, 5, 0), (5, 0, 6, 0), (6, 0, 3, 1)]
check("a fork and its join: every link of both branches with ready", all(r[l] for l in branch))
# depths: the join 4 (after the longer branch), then 5, 6, 7
check("... after the join the rule again", [r[l] for l in [(3, 0, 7, 0), (7, 0, 8, 0), (8, 0, 9, 0)]] == [True, False, True])
check("... never two without at one stage", not meets(fz, r))

# what is read is held by the read's FIFO: after it the rule again, and wires from it through a join and a kernel of wires (6)
#   0 fork -> 1 read, 2 read -> 3 pairs -> 4 (wires) -> 5 -> 6
w = {"kernel": "w"}
rd = pipeline([{"block": "hw__fork"}, {"block": "hw__read"}, {"block": "hw__read"}, {"block": "hw__pairs"}, w, k, k],
              [(0, 1, 0), (0, 2, 0), (1, 3, 0), (2, 3, 1), (3, 4, 0), (4, 5, 0), (5, 6, 0)])
passing = {"w": {"wires": [[0, 32, False]]}, "k": {}}
r = hls_litex._ready_links(rd, passing)
check("a fork before two reads: both registers up to them", r[(0, 0, 1, 0)] is True and r[(0, 0, 2, 0)] is True)
check("... wires from the reads through the join and the kernel of wires", [r[l] for l in [(1, 0, 3, 0), (2, 0, 3, 1), (3, 0, 4, 0)]] == [None] * 3)
check("... a register behind them, the rule as if they were one stage", r[(4, 0, 5, 0)] is False and r[(5, 0, 6, 0)] is True)
# 0 read -> 1 fork -> 2, 3 (wires) -> 4 pairs -> 5 (wires) -> 6 -> 7: both branches wires, all of it one stage
ends = {"wires": [[0, 8, True], [2, 1, False], [3, 1, False]], "in_words": 4}
both = {"w": ends, "k": {}}
one = pipeline([{"block": "hw__read"}, {"block": "hw__fork"}, w, w, {"block": "hw__pairs"}, w, k, k],
               [(0, 1, 0), (1, 2, 0), (1, 3, 0), (2, 4, 0), (3, 4, 1), (4, 5, 0), (5, 6, 0), (6, 7, 0)])
check("a fork whose branches are wires to one join: no register in them", list(hls_litex._ready_links(one, both).values()) == [None] * 6 + [True, False])
other = {**both, "w": {**ends, "wires": [[0, 8, True], [2, 1, False], [None, 1]]}}
check("... but where a list may end earlier: both registers", all(hls_litex._ready_links(one, other)[l] for l in [(1, 0, 2, 0), (1, 0, 3, 0), (2, 0, 4, 0), (3, 0, 4, 1)]))
one["stages"][3] = k
check("... or one is a circuit", all(hls_litex._ready_links(one, both)[l] for l in [(1, 0, 2, 0), (1, 0, 3, 0), (2, 0, 4, 0), (3, 0, 4, 1)]))
branches = pipeline([{"block": "hw__fork"}, w, k, {"block": "hw__zip"}, w, k], [(0, 1, 0), (0, 2, 0), (1, 3, 0), (2, 3, 1), (3, 4, 0), (4, 5, 0)])
r = hls_litex._ready_links(branches, passing)
check("a kernel of wires between a fork and its join: a register all the same", all(r[l] for l in [(0, 0, 1, 0), (0, 0, 2, 0), (1, 0, 3, 0), (2, 0, 3, 1)]))
check("... wires after the join", r[(3, 0, 4, 0)] is None and r[(4, 0, 5, 0)] is not None)
asked = pipeline([k, {**w, "peek": 0}, {**w, "agent": "n"}, k], [(0, 1, 0), (1, 2, 0), (2, 3, 0)])
check("a kernel whose state is asked for or shared: a stage as others", None not in hls_litex._ready_links(asked, passing).values())

called = pipeline([k] * 4, [(i, i + 1, 0) for i in range(3)], wired={"in": ["x"], "out": True})
check("an instance called from another: the rule of any", list(hls_litex._ready_links(called).values()) == [True, False, True])
called["wired"]["branch"] = True
check("... in a branch of it: every link with ready", all(hls_litex._ready_links(called).values()))

ag = pipeline([k, {"kernel": "f", "agent": "n"}, {"kernel": "g", "agent": "n"}, k], [(0, 1, 0), (1, 2, 0), (2, 3, 0)])
check("an agent's functions in a row: every link at them with ready", all(hls_litex._ready_links(ag).values()))

# two of the kernel x beside one of a kernel x_1: Migen numbers the instances of a name, x, x_1, and the second is a module here
from migen import Module  # noqa: E402
from migen.fhdl import verilog  # noqa: E402

for schedule in ("static", "pipelined"):
    top = Module()
    for name in ("x", "x", "x_1"):
        kernel = {"kernel": name, "sv": f"{name}.sv", "schedule": schedule, "state": [[32, False]], "init": [0]}
        top.submodules += hls_litex.Kernel(SimpleNamespace(add_source=lambda *_: None), kernel)
    text = str(verilog.convert(top))
    placed = re.findall(r"^(x(?:_1)?)\s+(?:#\(.*?\)\s*)?(\w+)\s*\(", text, re.M | re.S)
    check(f"{schedule}: three instances, {placed}", sorted(m for m, _ in placed) == ["x", "x", "x_1"])
    check("... each with a name of its own, not another kernel's", len({n for _, n in placed}) == 3 and all(n == m or n not in ("x", "x_1") for m, n in placed))

sys.exit(1 if failed else 0)
