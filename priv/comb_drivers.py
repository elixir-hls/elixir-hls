#!/usr/bin/env python3
"""The drivers of a combinational module's output bits, from firtool's final MLIR.

usage: comb_drivers.py <module>.comb.final.mlir <module>.comb.drivers.json [<module>.comb.sv]

With the RTL, the table carries its SHA-256 ("rtl_sha256"): LevelWiring uses a table only with that RTL.

For each output port (in port order) a list of its bits, least significant first, each one of
  [0] / [1]              a constant bit
  ["in", k, b]           bit b of the k-th input port, passed through unchanged
  ["v", "%name", b]      bit b of a value computed in the module (two equal entries are the same bit)
Concatenations, extractions, replications, wires with a single assignment and their reads are seen
through; every other operation is a value of its own. Two output bits with equal entries carry equal
values, which is what LevelWiring needs to share their registers (it never needs the converse).
"""
import hashlib
import json
import re
import sys

ASSIGN = re.compile(r"^\s*(%[\w.$-]+)\s*=\s*([\w.]+)\s*(.*)$")
SV_ASSIGN = re.compile(r"^\s*sv\.assign\s+(%[\w.$-]+)\s*,\s*(%[\w.$-]+)\s*:")
MODULE = re.compile(r"hw\.module\s+(?:private\s+)?@[\w$.]+\((.*)\)\s*(?:attributes.*)?\{\s*$")
OUTPUT = re.compile(r"^\s*hw\.output\s+(.*?)\s*:")
INT = re.compile(r"^i(\d+)$")


def int_width(t):
    m = INT.match(t.strip())
    return int(m.group(1)) if m else None


def operands(text):
    return re.findall(r"%[\w.$-]+", text)


def parse(lines):
    module = None
    for line in lines:
        m = MODULE.search(line)
        if m:
            if module is not None:
                raise ValueError("one hw.module per file")
            module = m.group(1)
    if module is None:
        raise ValueError("no hw.module")

    inputs, outputs = [], []
    for port in re.split(r",\s*(?=in |out )", module):
        port = port.strip()
        m = re.match(r"in\s+(%[\w.$-]+)\s*:\s*(\S+)", port)
        if m:
            inputs.append((m.group(1), int_width(m.group(2))))
            continue
        m = re.match(r"out\s+([\w$.]+)\s*:\s*(\S+)", port)
        if m:
            outputs.append((m.group(1), int_width(m.group(2))))
    return inputs, outputs


def drivers(text):
    lines = text.splitlines()
    inputs, outputs = parse(lines)
    defs, assigns, result = {}, {}, None
    for line in lines:
        m = SV_ASSIGN.match(line)
        if m:
            assigns.setdefault(m.group(1), []).append(m.group(2))
            continue
        m = OUTPUT.match(line)
        if m:
            result = operands(m.group(1))
            continue
        m = ASSIGN.match(line)
        if m:
            defs[m.group(1)] = (m.group(2), m.group(3))
    if result is None or len(result) != len(outputs):
        raise ValueError("hw.output does not match the module's outputs")

    args = {name: k for k, (name, _) in enumerate(inputs)}

    def bits(name, seen=()):
        """The bits of value `name`, least significant first, or None for a value of its own (its
        width is then unknown here, and each bit is named after the value)."""
        if name in args:
            k = args[name]
            return [["in", k, b] for b in range(inputs[k][1])]
        if name in seen or name not in defs:
            return None
        op, rest = defs[name]
        seen = seen + (name,)
        if op == "hw.constant":
            m = re.match(r"(-?\d+|true|false)\s*:\s*(i\d+)", rest)
            if not m:
                return None
            w = int_width(m.group(2))
            v = {"true": 1, "false": 0}.get(m.group(1))
            v = int(m.group(1)) if v is None else v
            return [[(v >> b) & 1] for b in range(w)]
        if op == "comb.concat":
            m = re.match(r"(.*?):\s*(.*)$", rest)
            names, widths = operands(m.group(1)), [int_width(t) for t in m.group(2).split(",")]
            if len(names) != len(widths) or None in widths:
                return None
            out = []
            for n, w in reversed(list(zip(names, widths))):   # the first operand is the most significant
                out += bits_of(n, w, seen)
            return out
        if op == "comb.extract":
            m = re.match(r"(%[\w.$-]+)\s+from\s+(\d+)\s*:\s*\((i\d+)\)\s*->\s*(i\d+)", rest)
            if not m:
                return None
            low, w = int(m.group(2)), int_width(m.group(4))
            return bits_of(m.group(1), int_width(m.group(3)), seen)[low:low + w]
        if op == "comb.replicate":
            m = re.match(r"(%[\w.$-]+)\s*:\s*\((i\d+)\)\s*->\s*(i\d+)", rest)
            if not m:
                return None
            w, total = int_width(m.group(2)), int_width(m.group(3))
            return bits_of(m.group(1), w, seen) * (total // w)
        if op in ("sv.read_inout", "hw.wire"):
            m = re.match(r"(?:sym\s+\S+\s+)?(%[\w.$-]+)", rest)
            return bits(m.group(1), seen) if m else None
        if op == "sv.wire":
            sources = assigns.get(name, [])
            return bits(sources[0], seen) if len(sources) == 1 else None
        return None

    def alias(name):
        """The value that `name` reads through wires (named after it when its bits are not seen through)."""
        start, seen = name, set()
        while name in defs:
            if name in seen:
                return start
            seen.add(name)
            op, rest = defs[name]
            m = re.match(r"(?:sym\s+\S+\s+)?(%[\w.$-]+)", rest)
            if op in ("sv.read_inout", "hw.wire") and m:
                name = m.group(1)
            elif op == "sv.wire" and len(assigns.get(name, [])) == 1:
                name = assigns[name][0]
            else:
                break
        return name

    def bits_of(name, width, seen):
        found = bits(name, seen)
        if found is None:
            return [["v", alias(name), b] for b in range(width)]
        if len(found) != width:
            raise ValueError(f"{name}: {len(found)} bits where {width} are used")
        return found

    return [bits_of(name, w, ()) for name, (_, w) in zip(result, outputs)]


def main():
    source, target, *rtl = sys.argv[1:]
    with open(source) as f:
        table = {"outputs": drivers(f.read())}
    if rtl:
        with open(rtl[0], "rb") as f:
            table["rtl_sha256"] = hashlib.sha256(f.read()).hexdigest()
    with open(target, "w") as f:
        json.dump(table, f)


if __name__ == "__main__":
    main()
