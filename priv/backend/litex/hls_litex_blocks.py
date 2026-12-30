"""
The LiteX backend's built-in blocks for definstance (EHLS.SoC.LiteX.Blocks on the Elixir
side): blocks that need no board I/O. Every block has `sink` and/or `source`: 32-bit LiteX
stream endpoints; `enable` is the pipeline's enable (a source produces nothing while it is
0). Board blocks and peripherals come from block packages (EHLS.Blocks).
"""
from functools import reduce
from math import gcd
from operator import and_, or_

from migen import C, Array, Case, Cat, Constant, If, Memory, Mux, Replicate, ResetInserter, Signal
from migen.genlib.roundrobin import SP_CE, RoundRobin
from litex.gen import LiteXModule
from litex.soc.interconnect import stream
from litex.soc.interconnect.csr import CSRStatus, CSRStorage
from litedram.common import LiteDRAMNativePort, cmd_description, wdata_description
from litedram.frontend.dma import LiteDRAMDMAReader, LiteDRAMDMAWriter


class Ticks(LiteXModule):
    """Source: one word (a running count) `rate` times per second (a phase accumulator, so
    the rate is exact on average). A word waits until it is taken; none are dropped."""
    def __init__(self, soc, enable, rate):
        self.source = stream.Endpoint([("data", 32)])
        inc = int(round(rate * 2**32 / soc.sys_clk_freq))
        acc = Signal(33)
        count = Signal(32)
        self.sync += [
            If(~enable,
                acc.eq(0), count.eq(0), self.source.valid.eq(0),
            ).Else(
                acc.eq(acc[:32] + inc),
                If(self.source.valid & self.source.ready,
                    self.source.valid.eq(0), count.eq(count + 1)),
                If(acc[32], self.source.valid.eq(1)),
            )
        ]
        self.comb += self.source.data.eq(count)


class Discard(LiteXModule):
    """Sink: takes the words and does nothing with them."""
    def __init__(self, soc, enable):
        self.sink = stream.Endpoint([("data", 32)])
        self.comb += self.sink.ready.eq(1)


class WordsToElements(LiteXModule):
    """From the CPU: 32-bit words to packed elements of n bytes, little-endian, which may lie across
    words. The last word of a transfer (`sink.last`) has `pad` bytes that are not data."""
    def __init__(self, n):
        self.sink = stream.Endpoint([("data", 32)])
        self.source = stream.Endpoint([("data", 8 * n)])
        self.pad = Signal(2)
        self.reset = Signal()
        have, held = Signal(max=n + 4), Signal(8 * (n + 3))
        pad = Signal(2)
        self.comb += [
            pad.eq(Mux(self.sink.last, self.pad, 0)),
            self.sink.ready.eq(have < n),
            self.source.valid.eq(have >= n),
            self.source.data.eq(held[:8 * n]),
        ]
        mask = Array(Constant(m, 32) for m in (0xFFFFFFFF, 0xFFFFFF, 0xFFFF, 0xFF))[pad]
        self.sync += [
            If(self.reset, have.eq(0), held.eq(0)
            ).Elif(self.sink.valid & self.sink.ready,
                held.eq(held | ((self.sink.data & mask) << Cat(Constant(0, 3), have))),
                have.eq(have + 4 - pad),
            ).Elif(self.source.valid & self.source.ready,
                held.eq(held >> (8 * n)),
                have.eq(have - n),
            ),
        ]


class ElementsToWords(LiteXModule):
    """To the CPU: packed elements of n bytes to 32-bit words, little-endian. A transfer (`start`,
    then `size` bytes) takes exactly its elements and no more, so the next one begins with the
    element after them; what its last word has left over is zeros."""
    def __init__(self, n):
        self.sink = stream.Endpoint([("data", 8 * n)])
        self.source = stream.Endpoint([("data", 32)])
        self.start = Signal()
        self.size = Signal(32)
        self.reset = Signal()
        have, held, left = Signal(max=n + 4), Signal(8 * (n + 3)), Signal(32)
        self.comb += [
            self.sink.ready.eq((have < 4) & (left != 0)),
            self.source.valid.eq((have >= 4) | ((left == 0) & (have != 0))),
            self.source.data.eq(held[:32]),
        ]
        self.sync += [
            If(self.reset, have.eq(0), held.eq(0), left.eq(0)
            ).Elif(self.start, have.eq(0), held.eq(0), left.eq(self.size)
            ).Elif(self.sink.valid & self.sink.ready,
                held.eq(held | (self.sink.data << Cat(Constant(0, 3), have))),
                have.eq(have + n),
                left.eq(left - n),
            ).Elif(self.source.valid & self.source.ready,
                held.eq(held >> 32),
                If(have >= 4, have.eq(have - 4)).Else(have.eq(0)),
            ),
        ]


def base_above_32_bits(end, port):
    """The base address's bits from 32 up, a CSR (base_high), where the port's addresses have them: the transfer then
    lies within 4 GB, as the DMA counts in the lower 32 bits."""
    bits = port.address_width - 30
    if bits > 0:
        end._base_high = CSRStorage(bits, name="base_high", description="The base address, bits 32 up.")
        end.comb += port.cmd.addr[30:].eq(end._base_high.storage)


def end_port(shared):
    """A CPU end's own port, for SharedPort to put on `shared`."""
    port = LiteDRAMNativePort(shared.mode, shared.address_width, shared.data_width)
    if hasattr(shared, "reads"):
        port.reads = shared.reads
    return port


class CPUIn(LiteDRAMDMAReader):
    """An instance's input: the elements of a binary, `n` bytes each, from memory (CSRs base, length,
    enable, ...). The DMA moves whole words and looks only at length's upper bits: the driver writes
    the size rounded up to words, with the bytes the last word does not use in length's low 2 bits.
    `finished` (also a CSR) rises when the last word has left: only then can the DMA be disabled,
    which flushes its FIFO. The words asked for and not yet taken are at most `port.reads`, or 8: a memory that answers
    after more clocks than that sets it (SharedPort), else each word waits for the one 8 before it."""
    def __init__(self, port, n=4):
        super().__init__(port, fifo_depth=getattr(port, "reads", 8), with_csr=True)
        base_above_32_bits(self, port)
        self.finished = CSRStatus(description="The last word has gone.")
        self.reset = Signal()     # what is on its way dropped
        on, on_d = self._enable.storage, Signal()
        words = self.source
        # disabled with words still to come
        self.cancelled = on_d & ~on & ~self.finished.status
        self.sync += [
            on_d.eq(on),
            If(~on, self.finished.status.eq(0),
            ).Elif(words.valid & words.ready & words.last, self.finished.status.eq(1)),
        ]
        if n != 4:
            self.submodules.elements = conv = WordsToElements(n)
            self.source = conv.source
            self.comb += [
                words.connect(conv.sink),
                conv.pad.eq(self._length.storage[:2]),
                # finished, the elements of the last word still go on; cancelled, a part of one must not stay
                conv.reset.eq(self.reset | self.cancelled),
            ]


class CPUOut(LiteDRAMDMAWriter):
    """An instance's output: elements of `n` bytes to memory when the CPU asks (CSRs base, length,
    enable, ...; length as in CPUIn). `finished` (also a CSR) rises when the last word has gone out
    to memory. Until the CPU asks, the stream waits, or with `drop` its elements are lost once there
    is no room; `buffer` (elements, in block RAM) is what gathers meanwhile."""
    def __init__(self, port, n=4, buffer=0, drop=False):
        super().__init__(port, fifo_depth=8, with_csr=True)
        base_above_32_bits(self, port)
        dma_sink, self.sink = self.sink, stream.Endpoint([("data", 8 * n)])
        self.finished = CSRStatus(description="The last word has gone to memory.")
        # with a shared port, also once its words are in the memory (SharedPort)
        port.writing = self.writing = Signal()
        self.comb += self.finished.status.eq(self._done.status & ~self.fifo.source.valid & ~self.writing)
        self.reset = Signal()     # what is gathered dropped
        if n != 4:
            on, on_d = self._enable.storage, Signal()
            length = self._length.storage
            self.sync += on_d.eq(on)
            self.submodules.words = conv = ElementsToWords(n)
            self.comb += [
                conv.source.connect(dma_sink),
                conv.start.eq(on & ~on_d),
                conv.size.eq(Cat(Constant(0, 2), length[2:]) - length[:2]),
                conv.reset.eq(self.reset | (on_d & ~on)),
            ]
            after = conv.sink
        else:
            after = dma_sink
        if buffer:
            self.submodules.buffer = gathered = ResetInserter()(stream.SyncFIFO([("data", 8 * n)], buffer, buffered=True))
            self.comb += [gathered.reset.eq(self.reset), gathered.source.connect(after)]
            into = gathered.sink
        else:
            into = after
        if not drop:
            self.comb += self.sink.connect(into)
        else:
            # a transfer in progress is not skipped over: the stream only loses elements between
            # transfers and when the buffer is full
            running = self._enable.storage & ~self._done.status
            self.comb += [
                into.valid.eq(self.sink.valid), into.data.eq(self.sink.data),
                self.sink.ready.eq(1 if buffer else (into.ready | ~running)),
            ]


class SharedPort(LiteXModule):
    """One LiteDRAM native port (`port`, mode "read" or "write") shared by the DMA engines on `ports`
    (native ports of the same widths), so that the crossbar has one port per direction however many
    CPU ends there are. The engines take turns per command, round-robin. A DMA engine only asks for
    what it can finish (a reader has reserved room for the data, a writer already holds it), so an end
    standing still, a slow source or an output nobody reads, never holds up the others. The data of
    the commands comes back, or is asked for, in their order: a FIFO of whose they were routes it.
    `ids`: the commands on their way at most. The commands and the data read are registered. A write
    port's `writing` (CPUOut's), if it has one, says that words of its are still on their way to the memory.
    A word is there once handed to `port`; where that is not so (AXI), `port` has `written`, high for a clock per word
    that is, in the commands' order, and `writes`, how many may be on their way: then each word is counted until then.
    A read port whose data comes late has `reads`, how many may be on their way, for all the engines and for each. A port
    that makes one transaction of words in a row has `burst`, how many at most: an engine then keeps its turn for as many
    commands, as long as it has one every clock."""
    def __init__(self, port, ports, ids=16):
        n = len(ports)
        if port.mode == "read":
            ids = getattr(port, "reads", ids)
        confirmed = hasattr(port, "written")
        if n == 1 and not confirmed:
            # nothing to share: the port itself, as without SharedPort
            self.comb += ports[0].cmd.connect(port.cmd)
            if port.mode == "read":
                self.comb += port.rdata.connect(ports[0].rdata)
            else:
                self.comb += ports[0].wdata.connect(port.wdata)
            return
        self.rr = rr = RoundRobin(n, SP_CE)
        self.cmd = cmd = stream.Buffer(cmd_description(port.address_width), pipe_valid=True, pipe_ready=True)
        self.owner = owner = stream.SyncFIFO([("id", len(rr.grant))], ids)
        room = owner.sink.ready
        if confirmed:
            # whose the words are that wait for `written`
            self.unwritten = unwritten = stream.SyncFIFO([("id", len(rr.grant))], port.writes)
            room = room & unwritten.sink.ready
        valid = Array(p.cmd.valid for p in ports)[rr.grant]
        taken = Signal()
        turn_over = taken
        if hasattr(port, "burst"):
            run = Signal(max=port.burst)
            turn_over = taken & (run == port.burst - 1)
            self.sync += If(rr.ce, run.eq(0)).Elif(taken, run.eq(run + 1))
        self.comb += [
            rr.request.eq(Cat(*[p.cmd.valid for p in ports])),
            cmd.sink.valid.eq(valid & room),
            cmd.sink.we.eq(Array(p.cmd.we for p in ports)[rr.grant]),
            cmd.sink.addr.eq(Array(p.cmd.addr for p in ports)[rr.grant]),
            cmd.sink.last.eq(Array(p.cmd.last for p in ports)[rr.grant]),
            taken.eq(cmd.sink.valid & cmd.sink.ready),
            owner.sink.valid.eq(taken),
            owner.sink.id.eq(rr.grant),
            # on to the next engine asking after a command (or `burst` of them), or when this one asks for nothing
            rr.ce.eq(turn_over | ~valid),
            cmd.source.connect(port.cmd),
        ]
        for i, p in enumerate(ports):
            self.comb += p.cmd.ready.eq((rr.grant == i) & cmd.sink.ready & room)
        if port.mode == "read":
            # a reader takes its data whenever it comes: it reserved the room before its command
            rvalid, rdata, rid = Signal(), Signal(port.data_width), Signal(len(rr.grant))
            self.sync += [rvalid.eq(port.rdata.valid), rdata.eq(port.rdata.data), rid.eq(owner.source.id)]
            self.comb += [port.rdata.ready.eq(1), owner.source.ready.eq(port.rdata.valid)]
            for i, p in enumerate(ports):
                self.comb += [p.rdata.valid.eq(rvalid & (rid == i)), p.rdata.data.eq(rdata)]
        else:
            # the crossbar asks for a command's data when it writes it: a writer holds it from its command on,
            # and the next word waits in a register (the mux is not on the path into the memory's clock)
            self.wdata = wdata = stream.PipeValid(wdata_description(port.data_width) + [("id", len(rr.grant))])
            head = owner.source.id
            self.comb += [
                wdata.sink.valid.eq(owner.source.valid & Array(p.wdata.valid for p in ports)[head]),
                wdata.sink.data.eq(Array(p.wdata.data for p in ports)[head]),
                wdata.sink.we.eq(Array(p.wdata.we for p in ports)[head]),
                wdata.sink.id.eq(head),
                owner.source.ready.eq(wdata.sink.valid & wdata.sink.ready),
                wdata.source.connect(port.wdata, omit={"id"}),
            ]
            gone, whose = Signal(), wdata.source.id
            if confirmed:
                whose = unwritten.source.id
                self.comb += [
                    unwritten.sink.valid.eq(taken), unwritten.sink.id.eq(rr.grant),
                    unwritten.source.ready.eq(port.written), gone.eq(port.written),
                ]
            else:
                self.comb += gone.eq(port.wdata.valid & port.wdata.ready)
            for i, p in enumerate(ports):
                self.comb += p.wdata.ready.eq(owner.source.valid & (head == i) & wdata.sink.ready)
                if hasattr(p, "writing"):
                    # commands taken whose word the memory has not had yet
                    left = Signal(max=(port.writes if confirmed else ids) + 3)
                    up, down = taken & (rr.grant == i), gone & (whose == i)
                    self.sync += If(up & ~down, left.eq(left + 1)).Elif(down & ~up, left.eq(left - 1))
                    self.comb += p.writing.eq(left != 0)


class StorageName(LiteXModule):
    """A memory by its name (elixir-hls EHLS.MemoryPlace), as the CPU places it: in pages of 2 MiB which may be anywhere. It writes each page's
    number (its address / 2 MiB, `page_bits` of them) into a table (page_index, then page), then how many bytes there are (size, 0 at first).
    What is beyond them is not reached, and `missed` says so until the next write of size. To change the data: hold (no further range is
    taken), once not busy the table and the size, then hold off."""
    PAGE_BYTES = 21            # 2 MiB, in bits of a byte's number

    def __init__(self, page_bits, pages=512):
        self.pages = pages
        self.page_index = CSRStorage((pages - 1).bit_length(), description="The page the next write of `page` is for.")
        self.page = CSRStorage(page_bits, description="Write: the page's address / 2 MiB.")
        self.size = CSRStorage(32, description="Bytes there are.")
        self.hold = CSRStorage(1, description="No further range is taken.")
        self.busy = CSRStatus(1, description="A range is being read or written.")
        self.missed = CSRStatus(1, description="An element beyond the data was asked for since size was written.")
        self.uses, self.misses = [], []            # of its engines and lists: a range under way; one that missed, for a clock

    def do_finalize(self):
        self.comb += self.busy.status.eq(reduce(or_, self.uses, 0))
        self.sync += If(self.size.re, self.missed.status.eq(0)).Elif(reduce(or_, self.misses, 0), self.missed.status.eq(1))

    @classmethod
    def page_bits(cls, port):
        """A page's number, on this port."""
        return port.address_width + (port.data_width // 8).bit_length() - 1 - cls.PAGE_BYTES


class _StorageEngine(LiteXModule):
    """What readers or writers of data by its name have in common: ranges {start, bytes}, in bytes, of the data `name` (a number among
    `names`), one after the other, into the numbers of `port`'s words and their addresses. A range takes three clocks: the bytes there from
    `start` on, those of the range (`there`), then its beginning (`begin`, once `room`), when it is taken. A word's page is looked up in a
    clock: `look`, then `address`. `active`: it has a range or words on their way."""
    def _ranges(self, port, names, width):
        self.word_bytes = word_bytes = port.data_width // 8
        self.word_bits = word_bits = (word_bytes - 1).bit_length()
        page_words = StorageName.PAGE_BYTES - word_bits                  # a page, in bits of a word's number
        page_bits, pages = StorageName.page_bits(port), names[0].pages
        index_bits, which = (pages - 1).bit_length(), max((len(names) - 1).bit_length(), 1)
        self.sink = sink = stream.Endpoint([("start", width), ("bytes", width), ("which", which)])
        self.stop, self.room, self.engaged, self.active = Signal(), Signal(), Signal(), Signal()

        # a copy of the names' tables, written as they are
        self.names = names
        table = Memory(page_bits, pages * len(names))
        wp, rp = table.get_port(write_capable=True), table.get_port(has_re=True)
        self.specials += table, wp, rp
        for i, n in enumerate(names):
            self.comb += If(n.page.re, wp.we.eq(1), wp.adr.eq(i * pages + n.page_index.storage), wp.dat_w.eq(n.page.storage))
        name = Signal(which)
        word, self.look, low = Signal(page_words + index_bits), Signal(), Signal(page_words)
        self.sync += If(self.look, low.eq(word[:page_words]))
        self.comb += [rp.adr.eq(Cat(word[page_words:], name) if len(names) > 1 else word[page_words:]), rp.re.eq(self.look)]
        self.address, self.word = Cat(low, rp.dat_r), word

        step, self.there, self.begin = Signal(2), Signal(32), Signal()
        more, size, held = Signal(width + 2), Signal(32), Signal()
        self.comb += [
            size.eq(Array(n.size.storage for n in names)[sink.which]), held.eq(Array(n.hold.storage for n in names)[sink.which]),
            # below 0: its highest bit
            more.eq(Mux(step == 0, size, self.there) - Mux(step == 0, sink.start, sink.bytes)),
            self.begin.eq((step == 2) & self.room & ~self.stop), sink.ready.eq(self.begin),
            self.active.eq((step != 0) | self.engaged),
        ]
        self.sync += [
            If((step == 0) & sink.valid & ~held, self.there.eq(Mux(more[-1], 0, more)), step.eq(1)),
            If(step == 1, If(~more[-1], self.there.eq(sink.bytes)), step.eq(2)),
            If(self.begin, word.eq(sink.start[word_bits:]), name.eq(sink.which)),
            If(self.begin | self.stop, step.eq(0)),
        ]
        for i, n in enumerate(names):
            n.uses.append((step != 0) & (sink.which == i) | self.engaged & (name == i))
            n.misses.append((step == 1) & more[-1] & (sink.which == i))


class ReadEngine(_StorageEngine):
    """The words of ranges of data, `source`, `last` with a range's last one. When it takes a range: `skip`, the bytes of its first word
    before it, `end`, those of its last word up to its end (0: all), `none`, that there is no word. `stop`: what is on its way is dropped;
    `engaged` until it has come."""
    def __init__(self, port, names, width):
        self._ranges(port, names, width)
        word_bits = self.word_bits
        self.dma = dma = LiteDRAMDMAReader(port, fifo_depth=getattr(port, "reads", 8), fifo_buffered=True)
        self.source = dma.source
        self.skip, self.end, self.none = Signal(word_bits), Signal(word_bits), Signal()
        words, last_byte = Signal(33 - word_bits), Signal(33)
        asked, final, go, begin = Signal(), Signal(), Signal(), Signal()
        self.comb += [
            self.skip.eq(self.sink.start[:word_bits]), last_byte.eq(self.there + self.skip), self.end.eq(last_byte[:word_bits]),
            self.none.eq(self.there == 0),
            go.eq((words != 0) & (~asked | dma.sink.ready)), self.look.eq(go),
            dma.sink.valid.eq(asked), dma.sink.last.eq(final), dma.sink.address.eq(self.address),
        ]
        self.sync += [
            If(go, asked.eq(1), final.eq(words == 1), words.eq(words - 1), self.word.eq(self.word + 1)
            ).Elif(dma.sink.ready, asked.eq(0)),
            If(self.begin, self.word.eq(self.sink.start[word_bits:]), words.eq(Mux(self.none, 0, last_byte[word_bits:] + (self.end != 0)))),
            If(self.stop, words.eq(0)),
        ]
        # the words asked for and not come yet
        coming = Signal(max=getattr(port, "reads", 8) + 3)
        up, down = dma.sink.valid & dma.sink.ready, dma.source.valid & dma.source.ready
        self.sync += If(up & ~down, coming.eq(coming + 1)).Elif(down & ~up, coming.eq(coming - 1))
        self.next = Signal()                       # it may begin another range
        self.comb += [self.next.eq(words == 0), self.engaged.eq((words != 0) | asked | (coming != 0))]


class WriteEngine(_StorageEngine):
    """The words of a range into the data: `put` {data, we} one after the other, `ready` when it takes one (`we` 0: none is written).
    `engaged` until they are in the memory. A range is taken once the one before is."""
    def __init__(self, port, names, width, depth=8):
        self._ranges(port, names, width)
        self.put = put = stream.Endpoint([("data", port.data_width), ("we", self.word_bytes)])
        port.writing = writing = Signal()          # its words on their way to the memory (SharedPort)
        # a word asked for is one the FIFO has room for: the memory never waits for its data (as LiteDRAMDMAWriter)
        self.fifo = fifo = stream.SyncFIFO([("data", port.data_width), ("we", self.word_bytes)], depth, buffered=True)
        asked, data, we = Signal(), Signal(port.data_width), Signal(self.word_bytes)
        go, gone = asked & fifo.sink.ready & port.cmd.ready, put.valid & put.ready
        self.next = Signal()
        self.comb += [
            port.cmd.valid.eq(asked & fifo.sink.ready), port.cmd.we.eq(1), port.cmd.last.eq(1), port.cmd.addr.eq(self.address),
            fifo.sink.valid.eq(asked & port.cmd.ready), fifo.sink.data.eq(data), fifo.sink.we.eq(we),
            port.wdata.valid.eq(fifo.source.valid), port.wdata.data.eq(fifo.source.data), port.wdata.we.eq(fifo.source.we),
            fifo.source.ready.eq(port.wdata.ready),
            put.ready.eq(~asked | go), self.look.eq(gone), self.next.eq(~self.engaged),
            # (a word is always in one of the three)
            self.engaged.eq(asked | (fifo.level != 0) | fifo.source.valid | writing),
        ]
        self.sync += If(gone, asked.eq(put.we != 0), data.eq(put.data), we.eq(put.we), self.word.eq(self.word + 1)).Elif(go, asked.eq(0))


class _StorageLists(LiteXModule):
    """An instance's side of a reader or a writer: `range` {start, bytes} for an engine (StorageGroup), from {at, count} (and some, last, in a list of
    them) in elements of `n` bytes; words of `word_bytes`."""
    def _lists(self, name, sizes, word_bytes, ranges):
        # (in a list: its registers are not found through here, but where they are, read<n>)
        self.names, self.n = [name], sum(sizes)
        self.word_bits = (word_bytes - 1).bit_length()
        # every element begins a multiple of `unit` bytes into a word, so nothing finer is moved
        self.unit = gcd(self.n, word_bytes)
        self.width = 32 + self.n.bit_length()
        self.range = r = stream.Endpoint([("start", self.width), ("bytes", self.width)])
        self.stop, self.engaged, self.idle, self.room = Signal(), Signal(), Signal(), Signal()
        # (of a list of ranges its one element may be none)
        count = ranges.data[32:64] if len(ranges.data) == 64 else Mux(ranges.data[64], ranges.data[32:64], 0)
        self.comb += [
            r.valid.eq(ranges.valid & ~self.stop), ranges.ready.eq(r.valid & r.ready),
            r.start.eq(ranges.data[:32] * self.n), r.bytes.eq(count * self.n),
        ]
        return count


class ReadLists(_StorageLists):
    """read(ranges, name) (elixir-hls EHLS.MemoryPlace): for each range {at, count} the elements from number `at` of the data
    under that name, as a list {x, some, last}, `last` with its last one; a range of none is one element with `some` 0. `sizes`: the bytes of
    an element's values in the memory, one after the other as the elements are; `lane` bits a value at the output. Elements beyond the
    data are 0. The words come from a ReadEngine (StorageGroup): `words`, and with a range skip, end, none."""
    def __init__(self, name, sizes, lane, word_bytes, elements=4):
        self.sink = stream.Endpoint([("data", 64)])
        count = self._lists(name, sizes, word_bytes, self.sink)
        n, unit, word_bits = self.n, self.unit, self.word_bits
        self.lane, self.out_lane = 32, lane
        self.source = stream.Endpoint([("data", lane * (len(sizes) + 2))])
        self.words = data = stream.Endpoint([("data", 8 * word_bytes)])
        self.skip, self.end, self.none = Signal(word_bits), Signal(word_bits), Signal()
        self.lists = lists = ResetInserter()(stream.SyncFIFO([("count", 32), ("skip", word_bits), ("end", word_bits), ("none", 1)], elements))
        given_list = lists.source
        self.comb += [
            lists.sink.valid.eq(self.range.valid & self.range.ready), self.room.eq(lists.sink.ready), lists.reset.eq(self.stop),
            lists.sink.count.eq(count), lists.sink.skip.eq(self.skip), lists.sink.end.eq(self.end), lists.sink.none.eq(self.none),
            self.idle.eq(~given_list.valid),
        ]
        # words into elements, each list as long as its range. `held`: its next bytes, `have` units of them; of a list's
        # first word those before the range are left out, of its last those after it. Where a word is a number of elements it stays as
        # it came, and `at` says which one is next: that is far less than moving all of it
        whole, more, unit_bits = n // unit, word_bytes // unit, (unit - 1).bit_length()      # an element, a word: units
        room = whole + more - 1
        held, have = Signal(8 * unit * room), Signal(max=room + 1)
        stays, at = whole == 1 and more > 1, Signal(max=max(more, 2))
        done, begun, ended = Signal(32), Signal(), Signal()      # elements of the list given; its first word was here, its last
        here = have >= whole                       # this one is in the memory
        out_last = (done + 1 == given_list.count) | (given_list.count == 0)
        given, taken = self.source.valid & self.source.ready, data.valid & data.ready
        rest, kept = Signal(max=room + 1), Signal(8 * unit * room)      # without the element given now
        skip, cut = Signal(max=max(more, 2)), Signal(max=more + 1)
        bits = Signal(8 * word_bytes)
        shift = lambda units: Cat(C(0, 3 + unit_bits), units)      # in bits
        self.comb += [
            self.source.valid.eq(given_list.valid & (here | given_list.none | ended) & ~self.stop),
            rest.eq(Mux(given & here, have - whole, have)), kept.eq(held if stays else Mux(given & here, held >> (8 * n), held)),
            data.ready.eq(given_list.valid & ~given_list.none & ~ended & (rest < whole)),
            given_list.ready.eq(given & out_last),
        ]
        # (what is less than a unit at the end of the data is no element's)
        self.comb += cut.eq(Mux(data.last & (given_list.end != 0), more - given_list.end[unit_bits:] if more > 1 else 1, 0))
        if more > 1:
            self.comb += [skip.eq(Mux(begun, 0, given_list.skip[unit_bits:])), bits.eq(data.data if stays else data.data >> shift(skip))]
        else:
            self.comb += bits.eq(data.data)
        at_bit, outs = 0, []
        next_one = Signal(8 * n)
        self.comb += next_one.eq(Array(held[8 * n * i:8 * n * (i + 1)] for i in range(more))[at] if stays else held[:8 * n])
        for size in sizes:
            outs.append(Cat(Mux(here, next_one[at_bit:at_bit + 8 * size], 0), Replicate(0, lane - 8 * size)))
            at_bit += 8 * size
        self.comb += self.source.data.eq(Cat(*outs, given_list.count != 0, Replicate(0, lane - 1), out_last, Replicate(0, lane - 1)))
        self.sync += [
            held.eq(kept), have.eq(rest),
            If(given & here, at.eq(at + 1)),
            If(taken, at.eq(skip), held.eq(bits if stays else kept | ((bits << shift(rest)) if whole > 1 else bits)), have.eq(rest + more - skip - cut),
               begun.eq(1), ended.eq(data.last)),
            If(given, done.eq(done + 1)),
            If((given & out_last) | self.stop, held.eq(0), have.eq(0), done.eq(0), begun.eq(0), ended.eq(0)),
        ]


class WriteLists(_StorageLists):
    """write(lists, ranges, name) (elixir-hls EHLS.MemoryPlace): the elements {x, some, last} of each list (`sinks[0]`, `lane` bits a value)
    to the places of its range {at, count} (`sinks[1]`), and once they are all in the memory how many they were (`source`). `sizes`: the bytes
    of an element's values. What a list has beyond its range, or the range beyond the data, is written nowhere; what the range has
    beyond the list stays as it was; the name's `missed` says all three. One list after the other: the next range is taken once the list
    before is in the memory. `several`: each list has a list of ranges, {at, count, some, last}, and goes on from one into the next; how many they
    were comes after the last one. The words go to a WriteEngine (StorageGroup): `put`, and with a range its bytes `there`. `stop`: what is not
    yet asked for is dropped; `engaged` until the rest is in the memory."""
    def __init__(self, name, sizes, lane, word_bytes, several=False):
        self.in_lanes, self.out_lane = [lane, 32], 32
        self.sinks = [stream.Endpoint([("data", lane * (len(sizes) + 2))]), stream.Endpoint([("data", 128 if several else 64)])]
        self.sink, ranges = self.sinks
        count = self._lists(name, sizes, word_bytes, ranges)
        n, unit, word_bits = self.n, self.unit, self.word_bits
        self.source = stream.Endpoint([("data", 32)])
        self.put = put = stream.Endpoint([("data", 8 * word_bytes), ("we", word_bytes)])
        self.there = Signal(32)

        # the list under way: `on` until its count is taken, `ended` once its last element is here
        on, ended = Signal(), Signal()
        # of several ranges: this one is the list's last; none was begun yet; the list had ended before this one; this one is full, not the last
        final, first, over_before, full = Signal(reset=1), Signal(reset=1), Signal(), Signal()
        left, wanted, done = Signal(32), Signal(32), Signal(32)          # bytes it may still write; elements of the range, of the list
        bits = [b for i, size in enumerate(sizes) for b in [self.sink.data[lane * i:lane * i + 8 * size]]]
        some, last = self.sink.data[lane * len(sizes)], self.sink.data[lane * (len(sizes) + 1)]

        # elements into words. `held`: the bytes from the next word on, `have` units of them, `valid` those that are the list's (not those
        # before the range's first). An element that is one unit goes to its place in the word by itself
        whole, more, unit_bits = n // unit, word_bytes // unit, (unit - 1).bit_length()      # an element, a word: units
        room = whole + more - 1
        held, valid, have = Signal(8 * unit * room), Signal(room), Signal(max=room + 1)
        rest, kept, kept_valid = Signal(max=room + 1), Signal(8 * unit * room), Signal(room)      # without the word that goes now
        gone, taken, used, over = Signal(), Signal(), Signal(), Signal()
        shift = lambda units: Cat(C(0, 3 + unit_bits), units)      # in bits
        begin, counted = self.range.valid & self.range.ready, self.source.valid & self.source.ready
        self.comb += [
            self.room.eq(~on), self.idle.eq(~on & first),
            put.valid.eq(((have >= more) | (ended & (have != 0))) & ~self.stop), gone.eq(put.valid & put.ready),
            put.data.eq(held), put.we.eq(Cat(*[Replicate(valid[i], unit) for i in range(more)])),
            rest.eq(Mux(gone, Mux(have >= more, have - more, 0), have)),
            kept.eq(held if whole == 1 else Mux(gone, held >> 8 * word_bytes, held)), kept_valid.eq(Mux(gone, valid >> more, valid)),
            self.sink.ready.eq(on & ~ended & ~full & (rest < more) & ~self.stop),
            taken.eq(self.sink.valid & self.sink.ready), over.eq(left < n),
            used.eq(taken & some & ~over),
            self.source.data.eq(done),
            self.source.valid.eq(on & ended & (have == 0) & ~self.engaged & ~self.stop & final),
        ]
        begun_ended, all_wanted, others = 0, count, []
        if several:
            # a range before the last is full: its words go, then the next range is taken
            here = Signal(32)                          # elements this range has room for yet
            self.comb += full.eq(~final & on & ~ended & (here == 0))
            onwards = on & ended & (have == 0) & ~self.engaged & ~self.stop & ~final
            all_wanted = Mux(first, count, wanted + count)
            begun_ended = Mux(first, 0, over_before)
            others = [
                If(taken & last, over_before.eq(1)), If(taken & some, here.eq(here - 1)), If(full, ended.eq(1)),
                If(onwards, on.eq(0), ended.eq(0)),
                If(begin, first.eq(0), final.eq(ranges.data[96]), here.eq(count)),
                If(counted | self.stop, first.eq(1), over_before.eq(0)),
            ]
        self.sync += [
            held.eq(kept), valid.eq(kept_valid), have.eq(rest),
            If(used,
                *([If(rest == i, held[8 * unit * i:8 * unit * (i + 1)].eq(Cat(*bits)), valid[i].eq(1)) for i in range(more)] if whole == 1 else
                  [held.eq(kept | (Cat(*bits) << shift(rest))), valid.eq(kept_valid | (C(2**whole - 1, whole) << rest))]),
                have.eq(rest + whole), done.eq(done + 1), left.eq(left - n)),
            If(taken & last, ended.eq(1)),
            *others,
            If(begin,
                on.eq(1), ended.eq(begun_ended), If(first, done.eq(0)), left.eq(self.there), wanted.eq(all_wanted),
                have.eq(self.range.start[unit_bits:word_bits] if more > 1 else 0), held.eq(0), valid.eq(0)),
            If(counted | self.stop, on.eq(0), ended.eq(0), have.eq(0), held.eq(0), valid.eq(0)),
        ]
        name.uses.append(on | ~first)
        # more of the list than places, or fewer
        name.misses.append((taken & some & over) | (counted & (done != wanted)))


class StorageGroup(LiteXModule):
    """The engines of instances of which one is at work at a time (`users`, of each its ReadLists and its WriteLists): as many as the one
    with the most needs, the k-th reader of each on engine k. All of them are one instance's, the `owner`, until its lists are read to their
    ends and written; then another's that has a range: so none waits for one that waits for it. (An instance takes every list to its end:
    Pairs drops what the longer of two has.) `port(mode, k)` gives engine k's."""
    def __init__(self, users, port):
        n = len(users)
        self.owner = owner = Signal(max=max(n, 2))
        self.idle = idle = Signal()
        kinds = [(0, "read", ReadEngine), (1, "write", WriteEngine)]
        engines = []
        for kind, mode, engine_of in kinds:
            for k in range(max(len(u[kind]) for u in users)):
                mine = [(j, u[kind][k]) for j, u in enumerate(users) if k < len(u[kind])]
                names = []
                for _, f in mine:
                    if not any(f.names[0] is x for x in names):
                        names.append(f.names[0])
                engine = engine_of(port(mode, k), names, max(f.width for _, f in mine))
                setattr(self, f"{mode}{k}", engine)
                engines.append(engine)
                cases = {}
                for j, f in mine:
                    r = f.range
                    cases[j] = [
                        engine.sink.valid.eq(r.valid), engine.sink.start.eq(r.start), engine.sink.bytes.eq(r.bytes),
                        engine.sink.which.eq(next(i for i, x in enumerate(names) if x is f.names[0])), r.ready.eq(engine.sink.ready),
                        engine.room.eq(f.room & engine.next), engine.stop.eq(f.stop), f.engaged.eq(engine.engaged),
                    ]
                    if kind == 0:
                        cases[j] += [f.words.valid.eq(engine.source.valid), engine.source.ready.eq(f.words.ready | f.stop)]
                        self.comb += [f.words.data.eq(engine.source.data), f.words.last.eq(engine.source.last),
                                      f.skip.eq(engine.skip), f.end.eq(engine.end), f.none.eq(engine.none)]
                    else:
                        cases[j] += [engine.put.valid.eq(f.put.valid), engine.put.data.eq(f.put.data), engine.put.we.eq(f.put.we),
                                     f.put.ready.eq(engine.put.ready)]
                        self.comb += f.there.eq(engine.there)
                self.comb += Case(owner, cases) if n > 1 else cases[0]
        if n > 1:
            wants = Array(reduce(or_, [f.range.valid for f in reads + writes], 0) for reads, writes in users)
            done = Array(reduce(and_, [f.idle for f in reads + writes], 1) for reads, writes in users)
            self.comb += idle.eq(~reduce(or_, [e.active for e in engines]) & done[owner] & ~wants[owner])
            self.sync += If(idle, *[If(wants[j], owner.eq(j)) for j in reversed(range(n))])


class StorageAlone(LiteXModule):
    """A reader (mode "read") or a writer ("write") of data of its own on `port`, by hand: `sink` / `sinks`, `source` as ReadLists' and
    WriteLists', the data's registers StorageName's."""
    def __init__(self, port, mode, sizes, lane, **options):
        self.name = name = StorageName(StorageName.page_bits(port))
        self.lists = lists = (ReadLists if mode == "read" else WriteLists)(name, sizes, lane, port.data_width // 8, **options)
        self.group = StorageGroup([([lists], []) if mode == "read" else ([], [lists])], lambda *_: port)
        self.sink, self.source, self.stop, self.engaged = lists.sink, lists.source, lists.stop, lists.engaged
        if mode == "write":
            self.sinks = lists.sinks
        for r in ("page_index", "page", "size", "hold", "busy", "missed"):
            object.__setattr__(self, r, getattr(name, r))


class Hold(LiteXModule):
    """Sink: the latest element as a level, for the CPU (hwstream_peek_*; numbered with the agents'
    states, gen_manifest.py): a tuple has a word per value, all of one element. Always ready; 0 from each start
    until the first element."""
    def __init__(self, soc, enable, name, words=1):
        self.sink = stream.Endpoint([("data", 32 * words)])
        self.state = Signal(32 * words)
        was_enabled = Signal()
        self.comb += self.sink.ready.eq(1)
        self.sync += [
            was_enabled.eq(enable),
            If(enable & ~was_enabled, self.state.eq(0),
            ).Elif(self.sink.valid, self.state.eq(self.sink.data)),
        ]


# definstance block name -> constructor(soc, enable, *args)
BLOCKS = {
    "ticks": Ticks,
    "hold": Hold,
    "run": Discard,
}

PERIPHERALS = {}
