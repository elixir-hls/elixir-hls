# Elixir HLS — design

English | [日本語](design.ja.md)

How an Elixir function becomes a circuit, inside. It assumes Elixir and the basics of
digital circuits (clocks, registers, combinational logic); what can be written is in the
reference (`EHLS`, `EHLS.Pipeline`).

## The whole flow

![From Elixir to a circuit: elixirc writes each function's MLIR and .sig besides its CPU function; mix ehls.compile runs mlir-opt, sink_constants.py, hlstool --dynamic-hw, pipeline_buffers.py (with the device backend's delay model), hlstool --verilog and prefix_modules.py to the kernel's SystemVerilog, gen_space.py writes its address space; every kernel is simulated against its CPU function; definstance and use EHLS give the description gen_manifest.py collects for the SoC and runtime backends](images/compile_flow.svg)

Four steps; calling from the CPU comes last:

1. While Elixir compiles, each function with a `@spec` of EHLS's types is written as MLIR.
2. `mix ehls.compile` turns the MLIR into circuits (SystemVerilog) with CIRCT.
3. Every circuit is simulated against its Elixir function.
4. The instances become a description for the SoC and runtime backends.

## 1. From an Elixir function to MLIR

`use EHLS` notes each `def` and its `@spec` (lib/ehls/definition.ex), and the circuits are made when the module ends (lib/ehls/compiler.ex).

- **The CPU function:** Elixir's own, compiled as written. It computes with plain integers; a value that leaves its type and changes a result shows
  where the simulation compares the two.
- **Processed at the end of the module:** `def` and `definstance` are only noted, and `@before_compile` does the work, to bring a
  function's clauses together and make callees before their callers.
- **`case`, `cond`, several clauses:** for the circuit they become nested `if`s on the AST (`lib/ehls/syntax.ex`). The CPU function stays as written.
- **Expanding calls:** a call of another such function is replaced by its body on the AST, before the translation to MLIR (`lib/ehls/inline.ex`).
  Arguments and result go through `signed` / `unsigned`, variables get names per call. Constants stay constants, so shifts and table reads by
  them are still wiring after the expansion.
- **The circuit's source:** with `EHLS_OUT_DIR` set at compile time, the body translated to
  MLIR in `<kernel>.mlir` (`EHLS.MLIR`), and its types, state, levels and memories as JSON in
  `<kernel>.sig`, which the later steps and the target read to know the kernel's inputs and
  outputs.

MLIR, a project of LLVM, is a framework for building compilers' intermediate
representations, with "dialects" (sets of operations) for different purposes. Elixir HLS uses
only standard ones: `func`, `arith`, `cf` and `memref`. Arithmetic and bit operations are
`arith`; an `if` without a loop inside computes both sides and selects (`arith.select`),
loops and the `if`s around them are branches of `cf`; memories and tables are `memref`.

Widths follow from the operations: `+` widens by one bit, `*` to the sum of both widths, so
that nothing overflows on the way; the function's result is then cut to its declared type,
as the CPU function does.

## 2. From MLIR to a circuit (CIRCT)

CIRCT, built on MLIR, is a compiler infrastructure for circuits. A kernel becomes one of two
kinds of circuit, chosen per kernel:

* **Fixed schedule (static scheduling)**, the default: which operation runs in which clock is
  decided at compile time, and the circuit is the operations with registers between its clocks
  and a state machine over the function's blocks (its loops and branches), as one would write it
  by hand. Elixir HLS writes this Verilog itself (`static_hw.py`).
* **Dynamic scheduling** for a function it cannot place (an operation it does not know, a memory
  access whose region is not known at compile time), with CIRCT's `hlstool --dynamic-hw`: every value
  carries valid and ready signals and moves when its receiver is ready, so a function with
  loops and branches becomes a working circuit without deciding beforehand what is computed in
  which clock, at the cost of the handshake logic.

Both have the same ports (each input and output with its own valid / ready), so the rest of
the flow takes either. A pipeline (below) has its state inside, and streams for ports.

`mix ehls.compile` (priv/hls_compile.sh) takes each kernel through:

1. **`mlir-opt --canonicalize --cse`:** MLIR's standard clean-up: constant folding, repeated
   computations removed.
2. **`sink_constants.py`:** the clean-up moves all constants to the function's start; in a
   dynamically scheduled circuit a constant used after a loop is then carried through the
   loop like a variable, on every iteration. The constants go back next to their uses.

The function then goes to **`static_hw.py`**. Its blocks become the states of a state machine:
in each block, each operation goes into the first clock where its operands are there, chained
with the ones before it in that clock while the estimated delay (the device backend's model and
budget, as below) fits, and the block's last clock takes its branch. A block's arguments (the
values a loop carries) are registers written on the branch. Within a block a value read in a
later clock is its own wire again (what it is made of stays as it is during the block); it gets a
register only where its delay does not fit there, where a memory word it is made of has been read
over, or where another block uses it. A loop's header (its compare) is taken in the last clock of
the block branching into it when both fit in one clock, so an iteration costs only its body's
clocks.

A loop of a header and a body of one block without stores is pipelined, as a hand-written FIR is: a
new iteration starts every II clocks while the earlier ones go on, the body's operations scheduled
once as stages, a value read k stages after its own through k registers, a valid bit per stage for
the iterations in flight. II is the smallest that the loop allows: a value it carries is read from
its register no later than the stage that writes its next one (an accumulator added in the stage
that reads it allows II = 1), the compare deciding the next iteration is done before it starts, and
the accesses of one memory in a clock (modulo II) fit its read ports. The loop goes on to its exit
once the compare says stop and the last iteration is through. Where II would not be below the body's
clocks, the loop stays a block of the state machine.

A memory whose elements are tuples is a memory for each value of an element, all read and written at one index.

A kernel with a state takes an element, computes and gives its next state, and only then takes the next element. Where
the state allows it, **`pipeline_hw.py`** makes it a pipeline instead, which takes an element every clock while it works on
the ones before: nothing is written for it, and the results are the same. Each value of the state is read and its next
value made in the same clock, so an element finds what the one before it left. The generator first reads every value of
the state in stage 0; where the next one comes out in a later stage, it moves the read there and schedules again, until
all agree. In a product of a matrix the sum so far is read only where the new products are added to it; the position is
read, and counted up, in the first stage. A memory is read and written in one stage in the same way, and
`if c, do: {y, put_elem(m, i, v)}, else: {y, m}` is a write where `c` holds. That asks of the block RAM the old word where it is
written in the same clock; a device whose RAM does not give it (Gowin's: `c:EHLS.Device.read_while_writing?/0`) writes in a later stage than it
reads, and so does every device where the word written is made of the word read (a histogram, a sum in each place). An
element that reads a place still to be written by one before it then waits, and those behind it, until that one has written:
an element a clock as long as the same place does not come again within these stages, and the same results if it does.

A sum of products is a tree of adders, and on a device whose DSPs add what they multiply to what the DSP before them gives (AMD's;
`c:EHLS.Device.delay_model/0`, `"products"`) `priv/sums.py` takes it apart first: products that fit a DSP in rows of eight, each row added
up in one clock without a LUT, then the rows. The state's value goes through no more adders than as the sum is written, so that its next
one is there in time. It works on the MLIR's additions, so it does not matter how the Elixir writes the sum. Two sums that multiply by the same values, as two rows of a
matrix by one vector, share their DSPs where the other factors are narrow: `(b * 2^k + a) * x` is both products, and a row of
them both sums, the one in the lowest `k` bits and the other above. A row is only as long as the lower sum surely stays in its `k`
bits: seven products of 4 bits by 16. It is not
done where the kernel would be no pipeline with it, or elements for the same place of a memory would wait longer for each other;
`<kernel>.static.log` says so.

It stays an element at a time when what a value of the state goes through does not fit in a clock, and with a loop left in the function, a list of more than one element, or an agent's
state, which is outside the kernel. When the output waits, the whole pipeline waits. The CPU's read of the state lets the
elements in it out first. `<kernel>.static.log` says how many stages there are, or why it is no pipeline;
`EHLS_SCHEDULE=sequential` keeps the state machine, to compare.

The kernel's tables and memories are inside it, one per region of its address space (the region
of an access from the constant bits of its address): two reads per clock from a memory (block RAM
has two ports) or a small table, one from a large table, a store alone in its clock, in program
order. A memory is zero-filled at a start, and the CPU reads its words (a named state's) through
the kernel, between two elements. The kernel starts when every input is valid, offers its outputs
in the last clock of a returning block, and takes its inputs with the last output taken.
`EHLS_SCHEDULE=dynamic` makes every kernel dynamic, to compare; `<kernel>.static.log` has each
block's clocks, or why the function stays dynamic. A dynamic kernel goes on:

3. **`hlstool --dynamic-hw`:** to a handshake circuit (still as MLIR).
4. **`pipeline_buffers.py`:** where a handshake circuit has no register (buffer), a value
   passes the combinational logic within one clock; a long path misses the clock. CIRCT
   buffers either almost nothing or every channel: with the first a de-emphasis filter
   became 28 levels of logic and missed 50 MHz, the second costs a great many registers. So
   the delay of each operation is estimated, and buffers go only where a path exceeds the
   budget; the estimates and the budget come from the device backend (`EHLS.Device`,
   `DELAY_MODEL` / `PIPE_BUDGET`). The loop buffers are made one slot deep as well, for fewer
   clocks per iteration.
5. **`hlstool --verilog`:** written out as SystemVerilog.
6. **`prefix_modules.py`:** CIRCT names its helper modules after their operations, the same in
   every kernel, so they collide when one SoC holds several kernels; they get the kernel's
   name as a prefix.

A dynamic kernel's tables and memories become one address space module (`<kernel>_space.v`,
gen_space.py), because `hlstool` of CIRCT 1.160 handles one memory (memref) per kernel. Its
reads come out one clock later, so that the FPGA tools can use block RAM.

## 3. The simulation check

Every kernel is simulated with iverilog and compared with its CPU function (gen_tb.py,
gen_stream_tb.py), on edge values (0, the largest values, around the sign) and random
inputs; a kernel with state gets one stream from its initial state, restarted once halfway.
A single difference stops the build. The inputs and the testbenches in detail: the documentation of
`mix ehls.compile` (`mix help ehls.compile`).

The CPU function is the specification, so a circuit that passes has been shown to do what
the specification says.

## 4. Instances and the description for the target

`definstance` (lib/ehls/compiler.ex, lib/ehls/pipeline.ex) maps each stage to a function of the module or to
a block (`EHLS.Blocks`). `chunk_every(n, k, :discard) |> map(&f/1)` becomes one kernel, with
a ring buffer of the last n items and a counter: the first chunk once n have come, then one every k.

- **An instance of values** (arguments that are all values, `u8` and the like, lib/ehls/level.ex) is one kernel of its body, behind
  hls_level_adapter.v: the CPU writes the arguments' words, a start write takes them all in one clock, and the
  result is held with the count of the start it is for.
- **An instance of streams** is built as a graph from its body: every join made explicit
  (`zip_with(a, b, &f/2)`, lib/ehls/join.ex), each pipe between joins made stages, the joins and the forks (a stream
  named and used twice) linked between them. A function placed with levels (`map(&f(&1, k_hw(:value)))`)
  becomes a generated kernel of one argument, its levels wired. A join is the compiler's block `hw__zip` (then a
  generated kernel of the pair), a fork `hw__fork`; another instance called in it is a `call` stage.
- **Instances chosen by a value**, `flat_map(steps, fn ... end)` (lib/ehls/calls.ex), are read before anything else in the body is. The clauses
  become one generated kernel, `<instance>__calls`: `{which, values...}`, the instances' arguments sharing the outputs of equal type, each
  value in the type its instance takes. The block `hw__choose` offers them to the instance `which` and counts what it gives. How many
  that is for one step, the compiler takes from the instance's graph (`gives`), and refuses one where it depends on more. An
  instance's inputs, output and `gives` are kept in its module (`__ehls_instances__`), so instances are compiled after those they call.
- **Values of several shapes**, `{:add, u32, u32} | {:keep, u32} | :none` in a `@spec` (lib/ehls/tagged.ex), are plain tuples before the rest of
  the compiler sees them: `{the shape's number, places...}`. The shapes share the places: of the values of one sign and packed size the
  k-th of each shape is on the k-th place, as wide as the widest there; a place a shape does not use is 0. Patterns and results are
  rewritten where the type is known, from the `@spec`s: a function `f` with such a type becomes `f__t`. A shape's number is its type's own, so
  a value goes to a place of another type through a `case` that gives each shape its number there, and one whose type is not known goes to none:
  the compile stops. Between stages and instances only the same type passes (`EHLS.Pipeline.widens?`; between modules gen_manifest.py, by `shapes`). On the CPU `f` stays as Elixir
  compiled it, and `f__t` is `f` between two conversions, a `case` with a clause for each shape, so the simulation compares the circuit with
  the function as written. The same conversions stand at an instance's ends on the CPU. Where the clauses have a pattern for every
  value, the last one takes what is left, as a circuit has no "no clause matches". Two such types of a module, or one and a plain
  tuple, never look the same: the number of one has a bit more. The checks' random inputs are values of a shape (`legal/3`).
- **A function with its state** is placed where it is written with `transform(init, &f/2)`: a kernel made there,
  `f__s…`, its second argument the state, in registers behind hls_state_adapter.v, loaded with `init` at the start.
  A tuple in the state is registers too, `elem` / `put_elem` with a variable index selects. A large tuple `hist`
  that the function uses as a memory can be is chosen for block RAM (lib/ehls/placement.ex; the marks `block_ram(...)` and `registers(...)` at the
  initial value come first) and becomes a memory argument of a kernel `f__m_hist` (lib/ehls/tuple_state.ex):
  `elem` its reads, `put_elem`'s writes done at the end of the step, after every read of it, and the rest of the state
  the kernel's state. The memory is a region of the kernel's memory space (priv/gen_space.py), zero-filled at the start.
  Nothing outside the function sees the state: what the CPU reads is an output kept by `hold`, or the state of an `EHLS.Agent` with a name.
- **A function of lists** (`list(t)` in the `@spec`, lib/ehls/finite_list.ex) is rewritten as a function of an element and a state,
  `f__list`, before anything else sees it, and placed with `transform`: the paths above are all it needs. On a link a list is its
  elements, each `{x, some, last}`; an empty list is one element with `some` 0. The list kept is a memory of the state
  (`f__list__m_hw__kept`), and the block `hw__turns` takes the two lists in turns, the kept one first, and gives
  `{which, a, b, some, last}`. Two lists in step come from `hw__pairs` as `{a, b, some, last}`, to the end of the shorter one. Before
  a function that gives nothing for each part's first element, `hw__whole` takes a last part of one element away, so that every list but an empty one ends with an element. A
  list gone through twice comes from `hw__again`, first as it arrives and then from the block's memory, as `{which, x, some, last}`: the
  first time the function reduces it, the second time it computes the elements; the device backend may say of which kind that memory
  is (`list_memory`). A value for a whole list stands beside each of its elements,
  `{v, element}`, put there by `hw__beside`, which takes the next one with the list's end. A
  reduction into a list has its accumulator in the function's memory, as many places as the type of `size` can say. The block `hw__rows`
  puts each part's element of the other list beside the part's own, then asks for the places one after the other, for `Enum.map`'s
  function and the output; the reductions of either list are done by then. `concat()` is no block: the function made leaves out the marks. `f__list` is a `def`, not cut to its types, so a
  value that leaves its type is found by the kernel's check, whose random elements follow each other as lists do (`lists` in the
  `.sig`). From the CPU all the lists of a call go in one transfer, each its length and its elements, packed: the end's
  `ListsIn` makes the marks, so the CPU may give a list as a binary it has not looked into.
- **A list made from a value** (`for i <- a..b//1, do: ..`) is two functions and a block between them: `f__list_times` gives the values and how many
  elements there are, `hw__times` (`Times`) gives the values and a number for each, with the marks, and `f__list` computes the element from them.
- **A memory as an argument** (an argument of the type `memory`, lib/ehls/memory_args.ex) is, for the circuit, a name: `<module>.<instance>.<argument>`. The instance made is one without it,
  whose reads and writes go by the name, and what comes out of it says that all is written; the function of the module puts the memory given under
  the name (lib/ehls/memory_place.ex), calls the circuit and gives `:ok` once all is written. Instances called as steps have the caller's memory: their names
  are one place.
- **What it reads** is the block `hw__read`, in hls_litex_blocks.py `ReadLists` on a
  `ReadEngine`. The engine makes a range into words' addresses and fetches them; the lists' side cuts the words into elements at any byte.
  Instances chosen by a step's value (`flat_map(steps, fn ... end)`) are at work one at a time, so they share engines (`StorageGroup`): as many
  as the one with the most readers needs. All of them are one instance's until its lists are read to their ends, then another's that has a range
  (an instance takes every list to its end: of two in step the rest of the longer one is taken and dropped).
  Any other instance has its own. The engines share a port of the SoC's for them (`sdram.storage`), of 32, 64, 128 or 256 bits: with one of 128 an
  element of 16 bytes comes every clock. It may be a list of ports of one width: the k-th `read` of an instance then uses port k modulo how many
  there are, so that two `read`s next to each other come at once; all writes go by the first. A SoC without one has them on the read port the CPU ends share. The data lies in pages of 2 MiB that may
  be apart in the memory; the runtime writes their numbers into the name's table and then how many bytes there are (`StorageName`;
  `storage_give`, with the numbers of `:hw_kernels.storage(name)`, which has the elements of each block that uses that name too), at once where the memory is the one before. The runtime makes the memory (`storage_make`), and the CPU's reads and writes
  are `storage_get` and `storage_set`. Circuits read only through the table and below that
  size. To give the name another memory the runtime holds it, waits until nothing reads it, writes both and lets it go on. An instance stopped waits
  for the words on their way before its links are cleared.
- **What it writes** is the block `hw__write`, `WriteLists` on a `WriteEngine`, shared likewise, with the
  same table and registers, the name's. It packs a list's elements into the port's words, with the bytes to write marked, so that what lies beside a range stays. It takes
  one list after the other and gives the count once each of its words is in the memory: the port says so (`written`, the response on
  an AXI port), or has it once taken. With a list of ranges it takes the next one when the one before is full and its words are in the memory, and
  gives one count after the last.
- **Wiring in the FPGA** (`on: :fpga` with `input` / `output`, lib/ehls/wiring.ex) is written to `.wiring` (JSON), from
  which the SoC backend (hls_wiring.py) builds registers and wiring. Its functions are clockless combinational circuits
  (`<circuit>.comb.mlir`, priv/compile_comb.sh). The state registers of a clocked `transform` may be narrower than the
  declared types (lib/ehls/range.ex). The step function is evaluated on ranges of values (intervals), with exact integers as
  its CPU function, until the ranges contain the initial state and the step maps them into themselves; a branch's condition
  narrows the variables it compares, and a field that keeps growing jumps to a constant it is compared with, or to its
  type's end, taken only once the ranges are closed. Traced back from the outputs and the next state, it also finds how
  many low bits of each field are read (a comparison, a condition or a shift by a value reads all of them). A register is
  as wide as the smaller of the two. The combinational circuit is unchanged: it reads a narrow register zero-extended,
  and the register takes the low bits of the next state.
- **A block package written in elixir-hls** (`EHLS.Blocks` `circuits/0`, `endpoints/1`) has its gateware in
  `definstance ..., on: :fpga` of its own modules. Their ends are endpoints of the package: `level_ports` (in its
  `.packages` entry) made from `endpoints/1`, a register in `:sys` and its `written:` pulse inputs, a register the CPU
  reads an output; `output(:source)` makes a tap named `<gateware>.<source>` (hls_wiring.py), as `to_stream` does.
  The entry lists the circuit modules; priv/hls_compile.sh finds their source files from the compiled modules and compiles them a second time with
  `EHLS_OUT_DIR` set (a package compiled as a dependency writes nothing), so their `.wiring` is in the application's
  description. A circuit module writes the package's entry too (`own`); gen_manifest takes an application module's entry
  over it, and stops when two modules saw different endpoints (other options) or two circuits drive one source.
- **An agent** (`EHLS.Agent`) is one register (hls_litex.py `Agent`) its functions' adapters share (`SHARED`): each
  takes the state in and gives its next value, one function at a time, in turn among those that have an element.

The instance's structure goes into `.pipeline` (JSON): its stages; the links between them, each with its kind, type,
and the input of the stage it goes into (`port`) and the output it comes from (`from_port`, a fork's); its inputs
from the CPU, each with the stage it goes into; its output (`output_from`); for an instance of values, `level`. The
peripherals of `use EHLS, peripherals: [...]` go into `.peripherals`.

priv/gen_manifest.py then collects them, with every kernel's `.sig`, into kernels.json,
pipelines.json, packages.json and peripherals.json. There the description is put together across modules: the
kernels' levels wired to instances of levels or pins, an instance called in another wired to it (`wired`: its
input and output no CPU ends), each checked (in the build, the types, called once, no loops). It numbers the
instances of levels, the state words (a `hold` stage's word among them), the CPU ends and the packages' registers. The SoC backend builds the SoC from this description; the runtime backend
generates what the CPU side needs to call the circuits by the same numbers (AtomVM: the Erlang
module `hw_kernels` with the indices).

## 5. The CPU ends

An instance's argument, and a stream left at its end, are its CPU ends. What the design turns on is that **a transfer goes on
after its NIF has returned**: meanwhile a garbage collection can move the calling process's heap, and other processes must keep
running.

- **Circuit (`CPUIn`, `CPUOut` in hls_litex_blocks.py):** one LiteDRAM DMA engine per end. The engines share one crossbar port to
  read and one to write (`SharedPort`), taking turns per command, so the crossbar does not grow with the ends. An engine only
  asks for what it can finish (a reader has reserved room for the data, a writer already holds it), so an end standing still,
  a slow source or an output nobody reads, holds up no other; a FIFO of whose each command was routes the data. A signal
  `finished` says it is over: for an input when the last word has left the DMA, for an output when the last word has gone
  towards the SDRAM. `done` (all read requests issued) is too early for an input, as disabling the DMA flushes its FIFO. `buffer:` is
  a block RAM FIFO before the output's DMA.
- **A memory behind AXI (the processor's, on an SoC FPGA):** a word handed over is not yet in memory; its write response says
  when. The memory port then has `written`, a clock per response, and `SharedPort` counts the words on their way per end, so
  that `finished` waits for the end's own: with one count for all, an end that streams on would hold up the others. Where the
  port's addresses go beyond 32 bits, each end has a register `base_high` beside `base`. Its data comes tens of clocks after the
  address: the port's `reads` says how many words may be asked for ahead, and with fewer than the clocks of the latency an
  input waits (SDRAM, a few clocks away, has no `reads`: 8 an end). A bridge that joins words into bus transactions has
  `burst`, the most words in one: `SharedPort` then gives an end as many turns in a row, as words of two ends in turn do not join.
- **Interrupt and message (src/hwstream_nif.c):** `finished` rising is an event per end, on one interrupt. The interrupt only hands
  over to the system work queue, which sends the message (as the event queue does). The work reads `finished` again, so that a late
  interrupt of a cancelled transfer is not taken for the next one.
- **Memory:** an output goes into a refc binary the driver holds, handed over in the message. An input stays in place if it is a refc
  binary, aligned and in SDRAM, with one more reference; anything else (small, a literal in flash, misaligned) is copied first. The
  CPU's D-cache is write-through, so only an invalidate is needed after an output's transfer.
- **The next transfer:** while one is in flight an end takes one more (`end_send`, `end_request`), which the interrupt's work
  starts as soon as the first is done, so a stream goes on without waiting for the program; beyond that the answer is busy.
- **One element without DMA (`f(:send, :x, v)`):** its packed words go into the input end's small FIFO (`end_push`), in front of
  the DMA, from the NIF itself; no message follows.
- **Events:** the publishers' events go into one queue in the FPGA, in order, with their times. Its interrupt drains it into a
  ring in the NIF, and the work queue sends each event to its topic's subscribers (up to 4 per topic): every one, or with
  `active:` the next n, the ones after kept (16 at most) until asked again.
- **Calls that wait (lib/ehls.ex):** `f(bin)` and the like are Elixir code asking for the same transfers and waiting in a `receive`, so only
  the calling process waits. On a timeout they cancel and drop what may be on its way.

When stopping, a kernel finishes the element it has begun, its outputs dropped: otherwise that element would come out after the start, from
the old state. Once the kernels have let go, the links and the buffer are emptied.

## 6. On the CPU

An instance placed on the CPU (`on: :cpu`, or no FPGA) is not a circuit:

- **An instance on the CPU (lib/ehls/cpu_instance.ex):** a process, registered under the instance's key, that holds each
  function's state between calls and runs the functions over the list it is given. A `ticks` source runs on a timer.
- **As machine code (`cpu: :nif`):** the functions run as C instead of Elixir. lib/ehls/nif.ex writes each kernel's C
  from its MLIR (`mix ehls.compile --target cpu`, checked against the function on the host); the runtime backend
  builds them into the NIFs `hwnif` (src/ehls_nif.c), and `EHLS.NIFRun` cuts a long input into chunks so that the
  VM's other processes keep running between calls.
- **`on: :beam` / `on: :nif`:** an instance on the CPU as Elixir or as C, whatever `cpu:` says; `:nif` runs as Elixir
  where no runtime has the NIFs (`mix test`).
- **One function of an instance on the CPU (`map(&f/1, on: :cpu)`, lib/ehls/cpu_stage.ex):** the instance is cut there:
  the part before becomes `<name>__pre`, a circuit ending in a CPU end, the part after `<name>__post`, a circuit
  starting at one, and `EHLS.CpuDriver` (a process) takes the stream from the one, through the function's NIF, to the
  other. Its levels are read by the driver before each batch.
- **A module placed as C (`use EHLS, on: :nif`, lib/ehls/nif/module.ex):** a `GenServer` of ordinary Elixir, kept as
  written, whose callbacks run as C in its own process. lib/ehls/nif/module/wrap.ex renames them `__ehls_beam_<name>` and makes
  each callback a wrapper calling `hwnif:server/3`; `--target cpu` takes the module's Core Erlang from its .beam
  (lib/ehls/nif/module/lower.ex) and writes C on terms (lib/ehls/nif/module/c.ex, runtime src/ehls_nif_module.h) into the NIFs' table.
  A function with a `@spec` of EHLS's types is not lowered from its Core: the compile writes its MLIR, the one of its circuit with every
  argument a parameter, into `cpu/calls/`, and its C computes in the types' widths, as the FPGA does. What
  it reaches is C by default: its own functions, those of the build's modules it calls (loaded on the way, from the
  build's .beams and elixir-hls' own, unless `on: :beam`), the runtime's BIFs / NIFs. Elixir's and OTP's modules (AtomVM's
  own on the board) and what must run in the BEAM are call-outs: the C stops with its frames on the process's stack, the call runs as Elixir, and `hwnif:server_resume/2`
  goes on with its value, as after a slice. `<module>.callouts` lists every place the C leaves. A run gives its place
  back after the slice of the module it entered at: `use EHLS, on: :nif, slice_ms: n`, else 2 ms. A server declared `direct: true` and registered by its module's name is called from a placed
  caller's C without a message: `GenServer.call/3` there runs its `handle_call/3` in the caller's process, on the
  state the runtime holds for it, under the caller's slice; the build refuses a `handle_call/3` that needs the server's
  own process (`:noreply`, `self()`, ...), and its report lists each direct call. Details: `EHLS.NIF.Module`.
- **EHLS.Server (lib/ehls/server.ex):** a GenServer owning an instance: it starts and stops it with the application,
  calls it for its callers in turn, and hands the events of its topics on to any number of processes.

## Backends

What depends on the hardware is in three kinds of backends: device, SoC and runtime.

| kind | backend | module | files (priv/backend/) | what it does |
|---|---|---|---|---|
| device | `generic` | `EHLS.Device.Generic` | — | delay estimates and budget for pipeline_buffers.py |
| device | `ultrascale` | `EHLS.Device.UltraScale` | — | as `generic`; sums of products in DSPs (priv/sums.py) |
| device | `gowin_gw5a` | `EHLS.Device.GowinGW5A` | gowin/ | delay estimates and budget; check_timing.py (Gowin's timing report), gowin_litex.py (LiteX toolchain settings for Gowin, the constraint for a pin's pull) |
| SoC | `litex` | `EHLS.SoC.LiteX` | litex/ | hls_litex.py: instances with registered links (a FIFO before a time-multiplexed kernel; wires from a read through joins and kernels that only pass values on, `priv/wires_only.py`, to the register behind them), instances of levels, levels wired into kernels and state through CSRs (`hwstream_*`), the block packages' Python modules, or ehls_package.py for a package written in elixir-hls (its registers CSRs, its sources FIFOs of the circuits' taps); built-in hardware functions in hls_litex_blocks.py (`EHLS.SoC.LiteX.Blocks`); `EHLS.GPIO`'s circuit in ehls_gpio.py |
| runtime | — | `EHLS.Runtime.AtomVM` | package `ehls_atomvm` (its directory in this repository) | the `:hwstream` NIFs (priv/src/hwstream_nif.c) and their stubs, the CSR headers (gen_csr_header.py), Elixir as C (priv/src/ehls_nif*); needs `litex` |
| runtime | — | `EHLS.Runtime.Nerves` | package `ehls_nerves` | the same calls through Linux, on the BEAM; needs `litex` |

elixir-hls has no runtime of its own: a board's package depends on one and names it. `hw_kernels.erl`
(priv/gen_hw_kernels.py) is the same for each. `ehls_atomvm` is in this repository because the C that `EHLS.NIF` writes and
the header it is built with change together.

`EHLS.Backend` picks one of each kind per build: the board's (its package's `EHLS.Target` names them), unless the
environment (`EHLS_DEVICE` / `EHLS_SOC` / `EHLS_RUNTIME`) or the config says otherwise. On the host (`mix test`) there are
none. It checks that they combine; `use EHLS` also checks that every block
package is for the SoC backend in use. Without a runtime backend (the default) a function /
`definstance` generate only the CPU functions.
