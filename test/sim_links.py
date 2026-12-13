"""Which links between stages register ready (hls_litex._ready_links): never two without at one stage, the
branches between a fork and a join, a called instance and an agent's functions all with it."""
import os
import sys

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

called = pipeline([k] * 4, [(i, i + 1, 0) for i in range(3)], wired={"in": "x"})
check("an instance called from another: every link with ready", all(hls_litex._ready_links(called).values()))

ag = pipeline([k, {"kernel": "f", "agent": "n"}, {"kernel": "g", "agent": "n"}, k], [(0, 1, 0), (1, 2, 0), (2, 3, 0)])
check("an agent's functions in a row: every link at them with ready", all(hls_litex._ready_links(ag).values()))

sys.exit(1 if failed else 0)
