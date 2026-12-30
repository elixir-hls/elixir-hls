"""What a kernel is where it only passes values on: for each of its results the argument it is, or a number.

`mlir`: a kernel's .opt.mlir, nothing in it but widths and constants, else None. A result is [argument, bits, signed], the
argument's lowest bits widened as a number of that kind, or [None, value]."""
import re

WIDTH = re.compile(r"(%[^ ,]+) = arith\.(trunci|extsi|extui) (%[^ ,]+) : i(\d+) to i(\d+)")
NUMBER = re.compile(r"(%[^ ,]+) = arith\.constant (true|false|-?\d+)(?: : i(\d+))?")


def wires_only(mlir):
    values, results = {}, None
    for line in map(str.strip, mlir.splitlines()):
        if line in ("", "}", "module {"):
            continue
        if line.startswith("func.func"):
            values = {f"%arg{n}": (int(n), int(w), False, int(w)) for n, w in re.findall(r"%arg(\d+): i(\d+)", line)}
        elif m := NUMBER.fullmatch(line):
            values[m[1]] = (None, {"true": 1, "false": 0}.get(m[2]) if m[3] is None else int(m[2]) & (1 << int(m[3])) - 1)
        elif m := WIDTH.fullmatch(line):
            value, to = values[m[3]], int(m[5])
            if value[0] is None:
                number, sign = value[1], 1 << int(m[4]) - 1
                if m[2] == "extsi" and number & sign:
                    number -= 2 * sign
                values[m[1]] = (None, number & (1 << to) - 1)
                continue
            # the argument's lowest `bits`, widened to `width` as `signed` says
            arg, bits, signed, width = value
            if m[2] == "trunci":
                bits = min(bits, to)
            elif bits == width:
                signed = m[2] == "extsi"
            elif signed and m[2] == "extui":
                return None                 # widened in two ways
            values[m[1]] = (arg, bits, signed, to)
        elif line.startswith("return ") and results is None:
            names = line[len("return "):].split(" : ")[0].split(", ")
            results = [list(values[n][:3]) if values[n][0] is not None else [None, values[n][1]] for n in names]
        else:
            return None
    return results
