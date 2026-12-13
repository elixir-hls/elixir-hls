"""A package's memory the CPU writes (ehls_package._Memories, #193): the CPU reads it through a port that does not
write and does not read while the CPU writes, and writes it through a port of its own that never reads. One port that writes and reads, on a memory whose other port is on
the circuit's clock, is read-before-write in LiteX's Verilog, no mode of a dual-port block of the Gowin GW5A
(PA2122). A memory the CPU only reads has one port, a read port. Then the CPU's writes and reads through the
Wishbone window, in simulation."""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "priv", "backend", "litex"))

from migen import run_simulation

from ehls_package import _Memories


def ports(mode):
    m = _Memories([{"name": "buf", "mode": mode, "offset": 0, "depth": 64, "width": 8}])
    return m, m.memories["buf"].ports


m, ps = ports("w")
writing = [p for p in ps if p.we is not None]
reading = [p for p in ps if p.we is None]
assert len(writing) == 1 and len(reading) == 1, [(p.we is not None) for p in ps]
# the write port never reads (a read enable held at 0), and the read port does not read while the CPU writes (a
# read enable): the tools take them as one port in normal mode
assert writing[0].re is not None, "the write port reads"
assert reading[0].re is not None, "the read port reads while the CPU writes"

m, ps = ports("r")
assert len(ps) == 1 and ps[0].we is None, [(p.we is not None) for p in ps]

# the CPU writes words and reads them back
mem = _Memories([{"name": "buf", "mode": "w", "offset": 0, "depth": 64, "width": 8}])
seen = []


def access(adr, we, data=0):
    b = mem.bus
    yield b.adr.eq(adr)
    yield b.we.eq(we)
    yield b.dat_w.eq(data)
    yield b.sel.eq(0xF)
    yield b.cyc.eq(1)
    yield b.stb.eq(1)
    yield
    while not (yield b.ack):
        yield
    value = yield b.dat_r
    yield b.cyc.eq(0)
    yield b.stb.eq(0)
    yield
    return value


def cpu():
    for i in range(16):
        yield from access(i, 1, 0x11111111 * (i + 1) & 0xFFFFFFFF)
    # back to back: a write then a read of the same word, and of another
    yield from access(3, 1, 0xCAFEF00D)
    seen.append((yield from access(3, 0)))
    for i in range(16):
        seen.append((yield from access(i, 0)))


run_simulation(mem, cpu())
expected = [0xCAFEF00D] + [0xCAFEF00D if i == 3 else 0x11111111 * (i + 1) & 0xFFFFFFFF for i in range(16)]
assert seen == expected, [hex(x) for x in seen]
print("sim_package_memory_mode: passed")
