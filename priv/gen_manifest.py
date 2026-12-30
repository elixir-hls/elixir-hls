#!/usr/bin/env python3
"""Collect the kernels (*.sig), pipelines (*.pipeline), block packages (*.packages) and
peripherals (*.peripherals) written by definstance / use EHLS into build/hw/
kernels.json, pipelines.json, packages.json and peripherals.json: the description the SoC
backend builds from and the runtime backend numbers its calls by.

usage: gen_manifest.py <build/hw>

A kernel used in no pipeline makes no circuit. Every argument after the first a stage's kernel takes
(a level today) is wired where it is placed: a kernel in two stages has two wires. Every named state of a pipeline, every
hold stage and every instance of levels gets an index for reading its words as a whole (peek/2), a hold stage typed as the result
of the stage before it. Every CPU end (an instance's input and output not wired to another instance it
is called in) gets an index (a DMA engine).
"""
import glob
import json
import os
import sys

from wires_only import wires_only

hw = sys.argv[1]
wirings = [json.load(open(p)) for p in sorted(glob.glob(os.path.join(hw, "*.wiring")))]
pipelines = [json.load(open(p)) for p in sorted(glob.glob(os.path.join(hw, "*.pipeline")))]
in_pipes = {st["kernel"] for p in pipelines for st in p["stages"] if "kernel" in st}
kernels = []
for sig in sorted(glob.glob(os.path.join(hw, "*.sig"))):
    k = json.load(open(sig))
    k.update(sv=os.path.join(hw, k["kernel"] + ".sv"), pipeline=k["kernel"] in in_pipes)
    # nothing but wires, its results the element's (what follows them is the state it has not): no circuit of its own
    mlir = os.path.join(hw, k["kernel"] + ".opt.mlir")
    if k.get("pure") and not k.get("args") and os.path.exists(mlir) and (wires := wires_only(open(mlir).read())):
        k["wires"] = wires[:k.get("out_words", 1)]
    kernels.append(k)


def widens_t(a, b):
    """Every value of type a the same in type b; a tuple (a list) value by value."""
    if isinstance(a, list) or isinstance(b, list):
        return isinstance(a, list) and isinstance(b, list) and len(a) == len(b) and all(map(widens_t, a, b))
    (wa, sa), (wb, sb) = (int(a[1:]), a[0] == "s"), (int(b[1:]), b[0] == "s")
    return wb >= wa if sa == sb else (sb and wb > wa)


def flat(t):
    """The values of a type one after the other: a tuple (a list) has several."""
    return [v for e in t for v in flat(e)] if isinstance(t, list) else [t]


def shapes(s):
    """Where a type has atoms and how that is written (EHLS.Tagged.shapes/2), None where none has."""
    if isinstance(s, list):
        s = [shapes(x) for x in s]
        return s if any(s) else None
    return s


def shown(t, s):
    """A type as it is written, its shapes in place."""
    if s is None:
        return t if isinstance(t, str) else "{" + ", ".join(shown(x, None) for x in t) + "}"
    return s if isinstance(s, str) else "{" + ", ".join(map(shown, t, s)) + "}"


def goes(where, said, t, s, u, r):
    """Stops where a value of type t (its shapes s) would be another in type u (r): the numbers of the shapes are a type's own.
    `said`: the two types in a sentence."""
    def kept(t, u, s):
        # (the number of a type's shapes may have more bits in another module, for the same numbers)
        if isinstance(s, str):
            return True
        if s is None:
            return widens_t(t, u)
        return all(map(kept, t, u, s))

    if shapes(s) != shapes(r):
        sys.exit(f"{where}: {said.format(shown(t, s), shown(u, r))}")
    if not (kept(t, u, shapes(s)) if shapes(s) else widens_t(t, u)):
        sys.exit(f"{where}: {said.format(shown(t, s), shown(u, r))}: that would change the value")


# Instances called inside instances (EHLS: `x |> fir_hw()`): the caller's stream goes into the callee's
# input and the callee's output comes back, wired, so neither is a CPU end. The callee must be an
# instance of streams of this build, called once, taking a stream if given one and giving one if
# something takes it, the types keeping their values; calls make no loop.
full = {f"{p['module']}.{p['name']}": p for p in pipelines}
called_by = {}
calls = {}


def callee(where, me, name):
    """The instance `name`, called by `me`, the only one that does."""
    q = full.get(name)
    if not q:
        sys.exit(f"{where}: {name} is no instance of this build")
    if "level" in q:
        sys.exit(f"{where}: {name} is an instance of levels: read it as {name}(:value)")
    if name in called_by:
        sys.exit(f"{where}: {name} is called in {called_by[name]} too: an instance exists once")
    called_by[name] = me
    calls.setdefault(me, []).append(name)
    return q


for p in pipelines:
    me = f"{p['module']}.{p['name']}"
    for j, st in enumerate(p["stages"]):
        where = f"gen_manifest: {me}"
        # one of several for each step (EHLS.Calls): all their inputs and their outputs
        for c in st.get("calls", []):
            q = callee(where, me, c["call"])
            if [i["type"] for i in c["inputs"]] != [i["type"] for n in c["inputs"] for i in q["inputs"] if i["name"] == n["name"]] \
                    or c["output_type"] != q["output_type"]:
                sys.exit(f"{where}: {c['call']} has other types than when {me} was compiled")
            q["wired"] = {"in": [i["name"] for i in c["inputs"]], "out": True}
        if "call" not in st:
            continue
        q = callee(where, me, st["call"])
        wired = q.setdefault("wired", {})
        feeds = [l for l in p["links"] if l["to"] == j]
        if feeds:
            if len(q.get("inputs", [])) != 1:
                sys.exit(f"{where}: {st['call']} takes {len(q.get('inputs', []))} streams, and one goes in")
            inp = q["inputs"][0]
            t, s = feeds[0].get("type"), feeds[0].get("shapes")
            before = p["stages"][feeds[0]["from"]]
            if "call" in before and before["call"] in full:
                q0 = full[before["call"]]
                t, s = q0.get("output_type"), q0.get("output_shapes")
            if t:
                goes(where, "{} goes into " + st["call"] + ", which takes {}", t, s, inp["type"], inp.get("shapes"))
            wired["in"] = [inp["name"]]
            st["in_type"] = inp["type"]
        elif q.get("inputs"):
            sys.exit(f"{where}: {st['call']} takes a stream, and none goes in")
        if any(l["from"] == j for l in p["links"]):
            if not q.get("output"):
                sys.exit(f"{where}: {st['call']} gives no stream back (it ends in a sink)")
            if st.get("gives_to"):
                goes(where, st["call"] + " gives {}, taken as {}", q["output_type"], q.get("output_shapes"), st["gives_to"], st.get("gives_to_shapes"))
            wired["out"] = True
            st["out_type"] = q["output_type"]


def loop_from(n, path):
    if n in path:
        sys.exit(f"gen_manifest: instances calling each other in a loop: {' -> '.join(path + [n])}")
    for m in calls.get(n, []):
        loop_from(m, path + [n])


for n in calls:
    loop_from(n, [])



JOINS = ("hw__zip", "hw__pairs", "hw__beside", "hw__rows")      # (as in hls_litex.py)


def in_branches(p):
    """The stages between a fork and a join. (Not after a read, whose FIFO holds what comes.)"""
    kinds = [st.get("block") for st in p["stages"]]

    def reach(start, a, b, end):
        seen, todo = set(), list(start)
        while todo:
            i = todo.pop()
            for to in {l[b] for l in p["links"] if l[a] == i} - seen:
                seen.add(to)
                if end is None or kinds[to] != end:
                    todo.append(to)
        return seen
    return reach([i for i, k in enumerate(kinds) if k == "hw__fork"], "from", "to", "hw__read") \
        & reach([i for i, k in enumerate(kinds) if k in JOINS], "to", "from", None)


def in_branch(name):
    """`name` and what it calls: the branches of a fork have to hold as much as each other up to the join"""
    full[name]["wired"]["branch"] = True
    for m in calls.get(name, []):
        in_branch(m)


for p in pipelines:
    for j in in_branches(p):
        st = p["stages"][j]
        for c in st.get("calls", []) + ([st] if "call" in st else []):
            in_branch(c["call"])

# the CPU ends: every input and output not wired to another instance
ei = 0
for i, p in enumerate(pipelines):
    p["index"] = i
    p["ends"] = []
    wired = p.get("wired", {})
    for inp in p.get("inputs", []):
        if inp["name"] not in wired.get("in", []):
            p["ends"].append({"name": inp["name"], "dir": "in", "index": ei})
            ei += 1
    if p.get("output") and not wired.get("out"):
        p["ends"].append({"name": "out", "dir": "out", "index": ei})
        ei += 1
# what reads or writes data by its name: the name's number, and `place`, the name it is one with: a memory an instance gives to
# those it calls (EHLS.MemoryArgs) has a name in each of them, all one place
one = {}


def place(name):
    while one.get(name, name) != name:
        name = one[name]
    return name


for p in pipelines:
    for same in p.get("same", []):
        for other in same[1:]:
            one[place(other)] = place(same[0])
names = {}
for st in [st for p in pipelines for st in p["stages"] if st.get("block") in ("hw__read", "hw__write")]:
    st["place"] = place(st["args"][0])
    st["reader"] = names.setdefault(st["place"], len(names))
by_name = {k["kernel"]: k for k in kernels}
levels = {f"{p['module']}.{p['name']}": p for p in pipelines if "level" in p}


def widens(a, b):
    """Every value of type a ("u8", "s16") the same in type b (EHLS.Pipeline.widens?/2)."""
    (wa, sa), (wb, sb) = (int(a[1:]), a[0] == "s"), (int(b[1:]), b[0] == "s")
    return wb >= wa if sa == sb else (sb and wb > wa)


# the pins of EHLS.GPIO (its package's table: name -> [bit, direction])
gpio_pins = {}
for f in sorted(glob.glob(os.path.join(hw, "*.packages"))):
    for pkg in json.load(open(f)):
        if pkg["gateware"] == "ehls_gpio":
            gpio_pins.update(pkg.get("table") or {})


# a kernel's arguments after the first (levels today) are wired where it is placed (EHLS.Level.place): to an
# instance of levels, which must be in this build, give one value and keep it in the argument's type, its initial value the one
# the simulation uses; to a pin (EHLS.GPIO.read(:pin)), declared in this build; or to an integer
for p in pipelines:
    for st in p["stages"]:
        if "kernel" in st:
            wires = {w["arg"]: w for w in st.get("wires", [])}
            st["args"] = []
            for prm in by_name[st["kernel"]].get("args", []):
                w = wires.get(prm["name"])
                where = f"gen_manifest: {p['module']}.{p['name']}"
                if not w:
                    sys.exit(f"{where}: {by_name[st['kernel']]['function']}'s {prm['name']} is given no level")
                if "pin" in w:
                    if w["pin"] not in gpio_pins:
                        sys.exit(f"{where}: no pin {w['pin']} (EHLS.GPIO) in this build")
                    st["args"].append({**prm, "pin": w["pin"]})
                elif "const" in w:
                    st["args"].append({**prm, "const": w["const"], "default": w["const"]})
                else:
                    src = levels.get(w["from"])
                    if not src:
                        sys.exit(f"{where}: {w['from']} is no instance of levels of this build")
                    ret = src["level"]["ret"]
                    if isinstance(ret, list):
                        sys.exit(f"{where}: {w['from']} gives a tuple, wired to one value")
                    if not widens(ret, w["type"]):
                        sys.exit(f"{where}: {w['from']} gives {ret}, wired to {w['type']}, which would change the value")
                    initial = src["level"]["initial"][0]
                    if ret[0] == "s" and initial >= 1 << (int(ret[1:]) - 1):
                        initial -= 1 << int(ret[1:])
                    st["args"].append({**prm, "from": w["from"], "default": initial})
si = 0
for p in pipelines:
    holds = set()
    before_stage = {l["to"]: p["stages"][l["from"]] for l in p["links"]}  # none: from the CPU
    for i, st in enumerate(p["stages"]):
        k = by_name.get(st.get("kernel"))
        if st.get("state_name") and k and k["state"] and not k.get("pure"):
            wide = [t for t in k["state"] if int(t[1:]) > 32]
            if wide:
                sys.exit(f"gen_manifest: {p['name']}: the agent {st['state_name']} holds a value of {wide[0]}: "
                         "the CPU reads a state in 32-bit words, so an agent with a name holds values up to 32 bits")
            st.update(peek=si, state_words=len(k["state"]))
            si += 1
        if st.get("block") == "hold":
            name = st["args"][0]
            if name in holds:
                sys.exit(f"gen_manifest: {p['name']}: two hold({name}) stages")
            holds.add(name)
            before = by_name.get(before_stage.get(i, {}).get("kernel"))
            # after a block, what the link carries
            t = before["ret"] if before else next((l["type"] for l in p["links"] if l["to"] == i and l.get("type")), "u32")
            values = flat(t)
            if any(int(v[1:]) > 32 for v in values):
                after = f" after {before['function']}" if before else ""
                sys.exit(f"gen_manifest: {p['name']}: hold({name}){after} of {shown(t, None)}: the CPU reads values up to 32 bits")
            if len(values) > 255:
                sys.exit(f"gen_manifest: {p['name']}: hold({name}) of {len(values)} values: the CPU reads up to 255 of one element")
            st.update(peek=si, state_words=len(values), hold_type=t)
            if len(values) > 1:
                st["args"] = [name, len(values)]
            si += 1
# the instances of levels (EHLS.Level): a number each for the CPU's writes (level_start/3), and one
# for reading the count and the result as a whole (peek/2)
li = 0
for p in pipelines:
    if "level" in p:
        k = by_name[p["stages"][0]["kernel"]]
        p["level"].update(index=li, peek=si, peek_words=1 + k.get("lane", 32) // 32 * k.get("out_words", 1))
        li += 1
        si += 1
# the topics of events (EHLS.PubSub.broadcast(topic) stages): a number each, in name order; every publisher of a topic gives
# the same type, one value up to 32 bits (what EHLS.PubSub.subscribe delivers)
topics = {}
for p in pipelines:
    for j, st in enumerate(p["stages"]):
        if st.get("block") != "broadcast":
            continue
        where = f"gen_manifest: {p['module']}.{p['name']}"
        feeds = [l for l in p["links"] if l["to"] == j]
        t = feeds[0].get("type") if feeds else next((i["type"] for i in p.get("inputs", []) if i["to"] == j), None)
        if t is None:
            sys.exit(f"{where}: EHLS.PubSub.broadcast({st['args'][0]}): what goes in has no type known here")
        if isinstance(t, list) or int(t[1:]) > 32:
            sys.exit(f"{where}: EHLS.PubSub.broadcast({st['args'][0]}) of {t}: an event is one value up to 32 bits (an integer: of a tuple or an atom, one made from it by a function before)")
        old = topics.setdefault(st["args"][0], t)
        if old != t:
            sys.exit(f"{where}: EHLS.PubSub.broadcast({st['args'][0]}) of {t}, and of {old} elsewhere: one type per topic")
topic_ids = {name: i for i, name in enumerate(sorted(topics))}
for p in pipelines:
    for st in p["stages"]:
        if st.get("block") == "broadcast":
            st["topic_id"] = topic_ids[st["args"][0]]
        elif st.get("block") == "subscribe":
            # an instance receiving a topic: someone in this build publishes it, and what takes the events
            # keeps their values
            where = f"gen_manifest: {p['module']}.{p['name']}"
            name = st["args"][0]
            if name not in topics:
                sys.exit(f"{where}: EHLS.PubSub.subscribe({name}): nothing in this build publishes {name} (EHLS.PubSub.broadcast({name}))")
            if st.get("gives_to") and not widens_t(topics[name], st["gives_to"]):
                sys.exit(f"{where}: EHLS.PubSub.subscribe({name}) gives {topics[name]}, taken as {st['gives_to']}: that would change the value")
            st.update(topic_id=topic_ids[name], type=topics[name])
# changes(k_hw(:value)): wired to that instance of values, in this build, one value, its type what the block gives
for p in pipelines:
    for st in p["stages"]:
        if st.get("block") != "hw__changes":
            continue
        where = f"gen_manifest: {p['module']}.{p['name']}"
        src = levels.get(st["from"])
        if not src:
            sys.exit(f"{where}: changes({st['from']}(:value)): {st['from']} is no instance of values of this build")
        ret = src["level"]["ret"]
        if isinstance(ret, list) or int(ret[1:]) > 32:
            sys.exit(f"{where}: changes({st['from']}(:value)) of {ret}: one value up to 32 bits")
        if st.get("gives_to") and not widens_t(ret, st["gives_to"]):
            sys.exit(f"{where}: changes({st['from']}(:value)) gives {ret}, taken as {st['gives_to']}: that would change the value")
        st["type"] = ret
json.dump(kernels, open(os.path.join(hw, "kernels.json"), "w"), indent=2)
json.dump([{"name": n, "id": topic_ids[n], "type": topics[n]} for n in sorted(topics)],
          open(os.path.join(hw, "topics.json"), "w"), indent=2)
json.dump(pipelines, open(os.path.join(hw, "pipelines.json"), "w"), indent=2)
# the block packages and their options (use EHLS, blocks: [...]); one set of options each
packages = {}
# a package written in elixir-hls: its circuit modules saw the same endpoints as the application's modules
endpoints = {}
for f in sorted(glob.glob(os.path.join(hw, "*.packages"))):
    for p in json.load(open(f)):
        if "endpoints" in p:
            seen = endpoints.setdefault(p["gateware"], (p["endpoints"], f))
            if seen[0] != p["endpoints"]:
                sys.exit(f"gen_manifest: {p['gateware']}: its endpoints differ in {os.path.basename(seen[1])} and "
                         f"{os.path.basename(f)} (other options to the package; set them once, in config block_options)")
        # the entry of a circuit module of the package: only if no other module uses it
        own = any(c.get("own") for c in p.get("circuits", []))
        old = packages.get(p["gateware"])
        if old and old.get("module") != p.get("module"):
            sys.exit(f"gen_manifest: two packages are gateware {p['gateware']}: {old.get('module')} and {p.get('module')}")
        if own and old:
            continue
        if old and any(c.get("own") for c in old.get("circuits", [])):
            del packages[p["gateware"]]
            old = None
        if old and old["options"] and p["options"] and old["options"] != p["options"]:
            sys.exit(f"gen_manifest: {p['gateware']}: different options in two modules: "
                     f"{old['options']} / {p['options']}")
        if not old or p["options"]:
            packages[p["gateware"]] = p
# a pin is one package's: the pins of endpoints/1, else those in the options, pins: (name => "j5:1", or EHLS.GPIO's list). As they
# are written: a ball beside a connector's pin, or a default in a package's Python, only the SoC build knows
def pins_of(p):
    if "endpoints" in p:
        for e in p["endpoints"]:
            yield from ((pin, e["name"]) for pin in e.get("pins") or [])
            yield from ((pin, f"{e['name']}.{sub}") for sub, pin in e.get("subsignals") or [])
        return
    pins = p["options"].get("pins") if isinstance(p["options"], dict) else None
    if isinstance(pins, str) or (isinstance(pins, list) and pins and all(isinstance(e, str) for e in pins)):
        pins = {"pins": pins}
    named = pins.items() if isinstance(pins, dict) else \
        [(e["name"], e["pin"]) for e in pins if isinstance(e, dict) and "name" in e and "pin" in e] if isinstance(pins, list) else []
    for name, given in named:
        for one in given if isinstance(given, list) else [given]:
            # (several in one string, as LiteX's Pins takes them)
            yield from ((pin, name) for pin in (one.split() if isinstance(one, str) else []))


pin_users = {}
for p in packages.values():
    for pin, name in pins_of(p):
        # (LiteX's X: on no ball)
        if pin == "X":
            continue
        pin_users.setdefault(pin, {}).setdefault(p["module"], []).append(name)
shared = [f"  {pin}: " + " and ".join(f"{', '.join(names)} of {module}" for module, names in users.items())
          for pin, users in pin_users.items() if len(users) > 1]
if shared:
    sys.exit("gen_manifest: packages on the same pin:\n" + "\n".join(shared) +
             "\ngive one of them another pin (the package's options in use EHLS, blocks: [...], or config block_options)")
# what the pipelines' stages change in their packages' tables (pin_out: a pin no more the CPU's)
updated = set()
for pl in pipelines:
    for st in pl["stages"]:
        for k, v in st.get("table_update", {}).items():
            if (st["gateware"], k) in updated:
                sys.exit(f"gen_manifest: two stages claim {k} of {st['gateware']}")
            updated.add((st["gateware"], k))
            packages[st["gateware"]]["table"][k] = v
# a package's sink (EHLS.Blocks endpoints/1) takes the values of one stage
sinks = {}
for pl in pipelines:
    for st in pl["stages"]:
        ends = {e["name"]: e for e in endpoints.get(st.get("gateware"), ([], None))[0]}
        if st.get("block") in ends and ends[st["block"]]["kind"] == "sink":
            key = (st["gateware"], st["block"])
            if key in sinks:
                sys.exit(f"gen_manifest: two pipelines end in the sink {st['block']} of {st['gateware']} "
                         f"({sinks[key]} and {pl['name']}); it takes the values of one")
            sinks[key] = pl["name"]
# a package's source that waits (ready:) gives its words to one pipeline: its FIFO drives the circuits' ready
waiting = {}
for pl in pipelines:
    for st in pl["stages"]:
        ends = {e["name"]: e for e in endpoints.get(st.get("gateware"), ([], None))[0]}
        e = ends.get(st.get("block"))
        if e and e["kind"] == "source" and e.get("ready"):
            key = (st["gateware"], st["block"])
            if key in waiting:
                sys.exit(f"gen_manifest: two pipelines take the source {st['block']} of {st['gateware']} "
                         f"({waiting[key]} and {pl['name']}); it waits (ready:), for one")
            waiting[key] = pl["name"]
# a package's source (EHLS.Blocks endpoints/1) takes the events of one circuit
taps = set()
for wiring in wirings:
    for tap in wiring.get("taps", []):
        if tap["name"] in taps:
            sys.exit(f"gen_manifest: two circuits output to the source {tap['name']}")
        taps.add(tap["name"])
# Level outputs share the same ownership rules as a stream-driven pin.
for wiring in wirings:
    for output in wiring["outputs"]:
        for port in output["ports"]:
            provider, name = port["provider"], port["name"]
            if (provider, name) in updated:
                sys.exit(f"gen_manifest: two stages claim {name} of {provider}")
            updated.add((provider, name))
            package = packages[provider]
            package.setdefault("level_outputs", []).append(name)
            if provider == "ehls_gpio":
                package["table"][name][1] = "stage"
# a package's wire (EHLS.Blocks endpoints/1) joins its own circuits in the same cycle: one drives it, every one read
# is driven, all on one clock, and a loop through wires has a register in it
def clock_of(wiring, domain):
    if domain == "sys":
        return ("sys",)
    spec = wiring["domains"][domain]["clock"]
    return (spec["provider"], spec["name"])


wire_kinds = {(gw, e["name"]) for gw, (ends, _) in endpoints.items() for e in ends if e["kind"] == "wire"}
wire_drivers = {}    # (gateware, name) -> (wiring, clock, the wires it is from in the same cycle)
for wiring in wirings:
    for output in wiring["outputs"]:
        for i, port in enumerate(output["ports"]):
            key = (port["provider"], port["name"])
            if key in wire_kinds:
                through = [(p["provider"], p["name"]) for p in output["through"][i]]
                # (a constant: read on any clock)
                clock = None if output.get("constant") else clock_of(wiring, output.get("domain", "sys"))
                wire_drivers[key] = (wiring["name"], clock, through)
# a package's Verilog module (EHLS.Blocks verilog/1) drives wires too, on the clock it gives, through no other wire
# (its outputs taken as registered); a wire it reads is driven by a circuit
for gw, p in sorted(packages.items()):
    for m in p.get("verilog", []):
        for port in m["ports"]:
            if port["kind"] != "wire" or port["direction"] != "out":
                continue
            key = (gw, port["endpoint"])
            if key in wire_drivers or key in updated:
                sys.exit(f"gen_manifest: the wire {key[1]} of {gw} is driven by its Verilog module {m['name']} "
                         f"({port['port']}) and by {wire_drivers.get(key, ('a circuit',))[0]}")
            clock = ("sys",) if port["clock"] == "sys" else (gw, port["clock"])
            wire_drivers[key] = (f"the Verilog module {m['name']}", clock, [])
for gw, p in sorted(packages.items()):
    for m in p.get("verilog", []):
        for port in m["ports"]:
            if port["kind"] == "wire" and port["direction"] == "in" and (gw, port["endpoint"]) not in wire_drivers:
                sys.exit(f"gen_manifest: the Verilog module {m['name']} of {gw} reads the wire {port['endpoint']} "
                         f"({port['port']}), but no circuit drives it")
for wiring in wirings:
    for node in wiring["nodes"]:
        if node["op"] != "input":
            continue
        for port in node["ports"]:
            key = (port["provider"], port["name"])
            if key not in wire_kinds:
                continue
            if key not in wire_drivers:
                sys.exit(f"gen_manifest: {wiring['name']} reads the wire {key[1]} of {key[0]}, but no circuit drives it")
            driver, clock, _ = wire_drivers[key]
            reader = clock_of(wiring, node.get("domain", "sys"))
            if clock is not None and reader != clock:
                show = lambda c: "sys" if c == ("sys",) else c[1]
                sys.exit(f"gen_manifest: the wire {key[1]} of {key[0]} is driven on the clock {show(clock)} ({driver}), "
                         f"read on {show(reader)} ({wiring['name']}); a wire is read on its driver's clock "
                         f"(cross with cdc after reading it there)")
# (a wire from wires in the same cycle: a loop of those is a combinational loop; searched depth first, without recursion)
state = {}
for root in sorted(wire_drivers):
    if root in state:
        continue
    state[root] = "open"
    path = [root]
    stack = [iter(wire_drivers[root][2])]
    while stack:
        before = next(stack[-1], None)
        if before is None:
            state[path.pop()] = "done"
            stack.pop()
        elif state.get(before) == "open":
            # (in the order the values flow: each wire from the one before it)
            loop = (path[path.index(before):] + [before])[::-1]
            sys.exit(f"gen_manifest: the wires {' -> '.join(n for _, n in loop)} of {root[0]} make a loop in one cycle; "
                     f"put a register in it (a step's registered output, reg)")
        elif before not in state:
            state[before] = "open"
            path.append(before)
            stack.append(iter(wire_drivers.get(before, (None, None, []))[2]))
json.dump(wirings, open(os.path.join(hw, "wirings.json"), "w"), indent=2)
# a register's CSR is <gateware>_<name>: one register each
csr_names = {}
for p in packages.values():
    for r in p.get("registers", []):
        full = f"{p['gateware']}_{r['name']}"
        if full in csr_names:
            sys.exit(f"gen_manifest: the register {r['name']} of {p['gateware']} and {csr_names[full]} are both the CSR {full}")
        csr_names[full] = f"{r['name']} of {p['gateware']}"
# every register of the packages gets a number (the runtime's reg_read/1, reg_write/2)
ri = 0
for p in packages.values():
    for r in p.get("registers", []):
        r["index"] = ri
        ri += 1
# a package's memory (EHLS.Blocks endpoints/1) is read, or written, at exactly one place in its circuits: one port
bound = {}
for wiring in wirings:
    for node in wiring["nodes"]:
        if "memory" in node:
            memory = node["memory"]
            key = (memory["provider"], memory["name"])
            does = "read" if node["op"] == "memory_read" else "written"
            if key in bound:
                sys.exit(f"gen_manifest: the memory {memory['name']} of {memory['provider']} is {does} at two places "
                         f"({bound[key]}, {wiring['name']}); it has one port for the circuits")
            bound[key] = wiring["name"]
# every memory of the packages gets a number (the runtime's memory_read/3, memory_write/3); their window is
# <gateware>_mem, no other package's name
mi = 0
for p in packages.values():
    memories = []
    for e in p.get("endpoints", []):
        if e["kind"] != "memory":
            continue
        if (p["gateware"], e["name"]) not in bound:
            sys.exit(f"gen_manifest: the memory {e['name']} of {p['gateware']} is used by none of its circuits "
                     f"({'read(:' + e['name'] + ', at)' if e['mode'] == 'w' else 'write(:' + e['name'] + ', at, data)'})")
        memories.append({"name": e["name"], "mode": e["mode"], "offset": e["offset"], "width": e["width"],
                         "signed": e["signed"], "depth": e["depth"], "bytes": e["depth"] * e["width"] // 8, "index": mi})
        mi += 1
    if memories:
        p["memories"] = memories
        if f"{p['gateware']}_mem" in packages:
            sys.exit(f"gen_manifest: the memories of {p['gateware']} are its window {p['gateware']}_mem, "
                     f"another package's gateware name")
json.dump(list(packages.values()), open(os.path.join(hw, "packages.json"), "w"), indent=2)
# the SoC peripherals the modules asked for (use EHLS, peripherals: [...]), each once
peripherals = {}
for f in sorted(glob.glob(os.path.join(hw, "*.peripherals"))):
    for p in json.load(open(f)):
        peripherals[p["name"]] = p
json.dump(list(peripherals.values()), open(os.path.join(hw, "peripherals.json"), "w"), indent=2)

print(f"{len(kernels)} kernel(s), {len(pipelines)} pipeline(s), {len(peripherals)} peripheral(s) "
      f"-> {hw}/kernels.json, pipelines.json, peripherals.json, packages.json")
# an end costs a DMA engine the source does not show on its own: a forgotten sink shows here
for p in pipelines:
    if p["ends"]:
        out = p.get("output") or {}
        info = f", buffer {out['buffer']} elements" if out.get("buffer") else ""
        info += f", overflow: {out['overflow']}" if out else ""
        names = ", ".join(f"{e['name']} ({e['dir']})" for e in p["ends"])
        print(f"CPU ends of {p['module']}.{p['name']}: {names}{info}")
