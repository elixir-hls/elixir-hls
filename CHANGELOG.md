# Changelog

## 0.4.0 (2026-12-30)

### Removed (breaking)

- `defhls`: a circuit's function is a `def` with a `@spec` (#196).
  `defhls count(x :: u8, n :: u16) :: {u8, u16} do` is

      @spec count(u8, u16) :: {u8, u16}
      def count(x, n) do

  A `defhls` cut its values to their types on the CPU, a `def` is Elixir's own and does not: where a function counted on that, the wrap is
  written, `n + 1 &&& 0xFFFF`, and the simulation names the places where it is missing. One `@spec` for all the clauses; a stream function has
  `import EHLS.Stream`; the state's first value is given where the function is placed, `transform(init, &f/2)`.
- Types in the head of a `definstance`, and arguments of no type (#416). They are in its `@spec`, as a `def`'s: values, lists, streams and memories.
  `definstance gain(v :: u8), do: v` and `definstance accel(xs), do: xs |> map(&f/1)` are

      @spec gain(u8) :: u8
      definstance gain(v), do: v

      @spec accel(stream(u8)) :: stream(u16)
      definstance accel(xs), do: xs |> map(&f/1)

  `:: :ok` where nothing goes to the CPU. An instance without arguments has no `@spec`. An error shows the `@spec` to write, and one that does not
  agree with the body stops the compile. The body of an instance of values is what a `def`'s may be, `do: x * 2 + 1`.
- A function of values or lists put into a stream without `map`: `xs |> f()` is `xs |> map(&f/1)`, `f(a, b)` of two streams `zip_with(a, b, &f/2)`, of
  three `zip_with([a, b, c], fn [x, y, z] -> f(x, y, z) end)`, and `{ys, n} = f(a, b)` ends in `|> unzip()`. Only a stream function, one with
  `stream(t)` in its `@spec`, is called with a stream (#416).
- The argument of a package's sink, `xs |> lamp(0)`: `xs |> lamp()`, and `input(:lamp)` in the package's circuits is an event in `:sys`, one for each
  value that arrives, equal ones in a row too, in place of the last value. The circuit says what it does with them, and has the initial value:
  `input(:lamp) |> to_value(initial: 0)` holds the last, as before, `to_clocked(:sys, initial: 0)` gives `{valid, value}`, `to_stream(...)` a stream
  (of up to 32 bits a field). A sink no longer resets a `clock_domain`: a level of the application's is a port, `{:port, :out, 1}`. The
  type is the one of `endpoints/1`, a tuple too, and `initial:` may be a tuple. In `blocks/0`, where a package still has it, the sink is `{:sink, 0}`.
- The options `memory:`, `rom:` and `name:` of `transform`, which named variables inside its function (#379, #423). A state is its function's own; what is
  outside sees outputs.
  - Where a tuple of the state or a table is kept is the compiler's: block RAM from 64 elements and 1024 bits on, where the function reads and writes it
    as a memory can, else registers and logic, and `mix ehls.compile` says why a large one is not in block RAM. By hand: `block_ram(...)` or
    `registers(...)` around that part of the initial value, `transform({0, block_ram(Tuple.duplicate(0, 32))}, &f/2)`, the value itself on the CPU, and
    `@ehls block_ram: :art` beside a table of a clocked step. In the FPGA wiring a tuple goes to block RAM only with `reset: false`, or in a
    domain without a reset: a reset does not clear it.
  - `f(:state, :level)` is gone, with the circuit for it: `xs |> transform(0, &f/2) |> hold(:level)` and `f(:value, :level)`, or an `EHLS.Agent` with a
    name. `EHLS.Agent.get/2` gives an agent's tuples in the shape they are written in, on the FPGA too.
    `hold` takes a tuple too, up to 255 values of up to 32 bits, read whole.
  - A memory a package shares with the CPU is no part of a state, `memory: [tx: :tx_buf]`: its circuits read it with `read(:tx_buf, at)`, the word a clock
    after its address, and write it with `write(:rx_buf, at, data, when: we)`.
  - The runtime's `mem_read/3` is no longer called.
- Types written as numbers, bits and negative when signed: `EHLS.Memory.new(:s16, n)`, `EHLS.Memory.load(bin, {:u8, :s16})`, `EHLS.pack(xs, :s16)` and
  `EHLS.unpack(bin, :s16)`, as in `endpoints/1`, and the type `EHLS.Memory.read/3` and `write/4` may be given. A number is an error that says the atom. What a
  runtime's own `pack/2` and `unpack/2` get is as before; `EHLS` has no equal of them in Elixir any more.
- The function of `transform` always gives a list, as `Stream.transform/3`'s: `{[y], next}`, `{[], next}` for none, `@spec f(t, st) :: {[o], st}`. It was
  also `{y, next}`; that is an error now, which says the new form. A function whose every end is `{[y], next}` is seen to give one for each element
  (in branches, through a name, from another such function) and its circuit is the one `{y, next}` had, with no `out:` asked for. A clocked `transform`
  is written the same way, and `{[], next}` in it is an error. A function of `EHLS.Agent.get_and_update/3` and `update/3` gives the value itself,
  `{y, next}`, as `Agent`'s; a list is an error.
- `defmem`, functions of the CPU that took a package's memories as tuples: `EHLS.Memory.read/2` and `write/3` in an `Agent` (`EHLS.Memory.of/2`).

### Added

- `then` in instances and in functions of circuits, as Elixir's: `bits |> demodulate() |> decode() |> then(&write(mem, to, &1))` is the circuit of
  `write(mem, to, bits |> demodulate() |> decode())`, and `then(fn {a, b} -> a + b end)` takes a value apart.
- A memory as an argument of an instance: `memory` in the `@spec` of `definstance add(mem, xs, ys, to)`, which reads `read(mem, xs)` and ends in `write(mem, to, sums)`, a list for
  each range `{at, count}`. In the FPGA the circuit reads and writes the board's memory by itself, an element what the `@spec` of the function next to it
  says, for runtimes that say so, `c:EHLS.Runtime.storage?/0` (#302, #316). `EHLS.Memory.new(type, count)` makes one in an Elixir `Agent`, whose
  functions use it, `Agent.update(Vectors, fn mem -> add(mem, xs, ys, to); mem end)`; in another process it raises. `EHLS.Memory.read/2` and `write/3` are
  the CPU's way to it. Several memories, several writes, a list given after them, and steps: `each(steps, fn step -> add(mem, ...) end)`, each reading what
  the ones before wrote, or `flat_map` where steps give something.
- `EHLS.Memory.load(data, type, bytes: n)`: data only read, a model's weights, which every process may give to an instance; in pieces too, from any
  enumerable, `File.stream!` for one, with `bytes:` (#342).
- A call of an instance that reads and writes the same place of a memory raises in Elixir, and so in `mix ehls.sim --calls`: the
  circuit reads and writes at the same time, and may give something else than Elixir would.
- An instance on the CPU with a source (`ticks`) that a failing stage stops prints why. It stopped without a word.
- A `def` with a `@spec` of EHLS's types, in a module placed as C (`use EHLS, on: :nif`) or called from one, is computed there as on the FPGA, in
  the types' widths, in its small typed C, as a `defhls` was (#247). `mix ehls.compile --target cpu` compares it with the Elixir function and
  names a value that leaves its type, which the C cuts and Elixir does not. A comparison's `true` or `false` as the result keeps the
  function C on terms. `EHLS.NIF.check_calls/3` gives `{kernel, vectors, errors, left}` (#392).
- `EHLS.TypeCheck.start()` in `test/test_helper.exs`: `mix test` fails where an argument or a result of such a function was outside its type, which
  Elixir goes on with and the C and the FPGA cut, and names the function, the arguments and the `@spec` (#392).
- `mix ehls.sim --calls calls.exs`: whole instances in simulation, linked as in the FPGA, with calls written in Elixir (`{module, name, arguments}`) and their
  memories in one that answers late. The results, and what is written, are compared with the same calls in Elixir, and where a circuit stands still
  it says at which links (#329).
- An instance whose circuit would wait for itself stops the compile wherever that comes from, not only at a `zip_with`: a list which goes on only once
  what is made of the whole of it, a place to read from, is there (#354). What goes on by itself is no longer refused: a branch that parts again and is joined
  first (#352), and a function that goes through its list twice beside a value of the same list (#319).
- `Enum.zip(a, b)` in a function of lists, alone or followed by `Enum.map` or `Enum.reduce` (#339).
- An instance's argument may be used several times, `zip_with(map(xs, &f/1), map(xs, &g/1), &add/2)`, as any other stream (#324).
- With a tuple `m` of the state in block RAM, `if(w == 1, do: put_elem(m, i, x), else: m)` as the next `m`, or as a statement: a write where the condition holds (#300).
- `definstance f(xs), on: :fpga, do: ...` on one line.
- `use EHLS.Blocks` in a block package, in place of `@behaviour EHLS.Blocks`: one written in elixir-hls says only its `endpoints/1`. `soc/0`, `gateware/0`
  (the module's name, `"my_pkg_lamp"` of `MyPkg.Lamp`), `peripherals/0` and `circuits/0` (`[MyPkg.Lamp.Circuits]`) have a default, and each may be written still.
  The sources and sinks of `endpoints/1`, which the package's options may change, need no `blocks/0` and `types/0`, with `@behaviour` too.
- Two packages on the same pin stop `mix ehls.compile`, which names the pin, the packages and their names for it: the pins of `endpoints/1`, of `EHLS.GPIO`
  and of a package's `pins:` options. Before, only the SoC build found it, and not between two packages written in Python.
- `EHLS.Stream.zip_with([a, b, c], fn [x, y, z] -> ... end)`, of any number of streams, and `EHLS.Stream.unzip/1`, in an instance too (#416).
- `memory` in the `@spec` of a `def`: it is `EHLS.Memory.t()` (#416).
- `use EHLS.Nx`: a calculation written with Nx, a `defn` in integers on whole vectors, with a `@spec` (`tensor(s16, {1024})`), as a circuit: a
  `definstance` of another module places it, `zip_with(xs, ys, &Calc.f/2)`. Its values are as wide as they can become, one that may overflow is a
  compile error, and one circuit takes vectors of any length. `Calc.Lists` has the same functions over lists, for where there is no Nx, which
  is an optional dependency.
- `EHLS.Nx`: a value and its vector as one argument, `{s16, tensor(s16, {n})}`, as in a result.
- `EHLS.Nx`: calculations on rows of a vector's elements, `Nx.reshape(x, {:auto, 2})` or `x[0..-2//2]`: two, four, eight or 16 elements a clock.
- `use EHLS.Nx, through: :mlir`, to try: the `defn` is read from MLIR (StableHLO by EXLA, brought to `linalg` by IREE's `iree-opt`) and not from Nx's
  expression, and may take a matrix by a vector, `Nx.dot(weights, x)`, with a calculation on the sums after it. `tune:` names a file that says how
  many rows and how many elements of a row a circuit takes in a clock; without one it is a row, 256 bits of it.
  `vectors: 4` there: four vectors at a time by the same weights, which are read once. A matrix may be in blocks with a scale for each
  (`tensor(s4, {rows, blocks, 32})`, as weights of 4 bits are kept), `Nx.argmax/2` gives the place of the largest element, and values may stand after the vector in
  a result, `{ys, row} = zip_with(weights, xs, &Layer.next/2) |> unzip()` in the `definstance` (#376).
  A result that goes round in Nx's type does so in the circuit too where the `@spec` has a wider one.
  `saved: "priv/nx"` keeps what EXLA and `iree-opt` made in files to be checked in: who compiles the application then needs neither.
- Fewer registers (LiteX): none in a fork whose two branches only pass values on to one `zip_with`; and `EHLS.Nx` hands a matrix' sums right to
  what is calculated from them.
- `EHLS.NxBoard`, to try: a `defn` called with tensors, calculated by a circuit on data in the board's memory, `config :nx, :default_defn_options,
  compiler: EHLS.NxBoard`. The instance, its reads and its writes are made: by an example of the arguments, `Nx.Defn.compile(&Calc.add/2,
  [Nx.template({1024}, :s16), ...], compiler: EHLS.NxBoard)`, or by the `@spec`s of a module with `use EHLS.Nx, through: :mlir, circuits: true`.
- `EHLS.NxMixed`, to try: a compiler for a model of floats as it is (Bumblebee's), whose matrices one circuit calculates, in 8 bits, and the CPU the
  rest, EXLA where it is. `on:` says where, `from:` from how many products on a matrix is on the FPGA. `Nx` 1.0 is taken as well.
- A circuit's function is a `def` with a `@spec` of EHLS's types (#196). The function stays Elixir's: its values are not cut to the types, and the simulation stops where one
  that leaves its type changes a result ("65536 is outside u16"). A function that is not placed and cannot be a circuit stays as written, and `mix ehls.compile` says why.
- A package's memory is read and written by the CPU as any other: `EHLS.Memory.of(package, name)`, made in an `Agent`, with `EHLS.Memory.read/2` and
  `write/3`, in place of `elem` and `put_elem` on it.
- The documents are written anew. `docs/elixir_to_hardware.md`, to be read first, shows what circuit Elixir code becomes (it replaces `docs/concepts.md`).
  `docs/syntax_and_rules.md` lists what can be written, `docs/running_on_the_cpu.md` is about the CPU and NIFs, and `docs/describing_hardware.md` about
  pins, clocks and a package's circuits, with short examples in `docs/circuit_examples.md`
  and the making of a package in `docs/block_packages.md`.
- The documentation and `mix ehls.new` write functions as `def` with a `@spec` (#196).
- Finite lists as elements of a stream: a `def` with `list(t)` or `list(t, n)` in its `@spec`, written with `Enum.map`,
  `Enum.reduce`, `Enum.zip_reduce` and `Enum.chunk_every`, and `concat()` in an instance. Two streams of different speeds meet in one
  function, a vector and a matrix's rows (`docs/syntax_and_rules.md`, "Lists") (#303).
  With `Enum.zip_with`, a value computed from a whole list before its elements are, and `[value | list]` (#309).
  An argument that is no list: a value for the whole list, `swiglu(gates, ups, exp)` (#309).
  A reduction into a list, `Enum.zip_reduce(parts, others, List.duplicate(0, size), ..)`: a weighted sum of rows (#309).
- A `transform` that writes a memory from the word it reads (a histogram) is a pipeline too: an element whose place is still to be
  written waits. So is one that reads and writes a memory on a device whose block RAM does not give the old word (#309).
- A list given to an instance may be a binary of its elements, and each goes to the FPGA as its length and its elements, without
  two bytes of marks beside each (#309).
- The device backend says of which kind the memory of a list that is read twice is (`list_memory`, `hls_litex.add_hls`): large ones in
  the UltraRAM of an UltraScale+ (#346).
- The large memories of a function with a state too: where a target's build defines `EHLS_ULTRARAM`, one in which an UltraRAM takes the place of three
  block RAMs or more says so to Vivado, which otherwise takes block RAMs until there are none left. Nothing counts them: the target knows its device.
- `abs/1`, `max/2` and `min/2` in a circuit (#309).
- One stream of lists into several branches that each give a value for a list, joined by `zip_with`: the compile refused it (#350).
  So it did where a third branch of the same stream went elsewhere (#376).
- `Enum.with_index(rest)` in `Enum.flat_map(fn [first | rest] -> Enum.map(rest, f) end)` over the parts of a list (#376).
- Values of several shapes, `{:add, u32, u32} | {:keep, u32} | :none`, in the `@spec` of a `def`: taken apart by clauses and `case`, made as
  results, as elements, states and steps (`docs/syntax_and_rules.md`, "Values of several shapes"). In the circuit the atom is a number and the shapes share the wires (#333).
- A pipe in a function that is a circuit: `x |> f() |> g(1)` (#333).
- A function of a circuit's name with another number of arguments, which nothing in the circuits calls, stays Elixir's and no longer stops the compile (#333).
- A name twice in a pattern, `{x, x}`, matches two equal values in a circuit too: it matched any (#333).
- `steps |> flat_map(fn {:add, x, y} -> add([x], [y]); ... end)` in an instance: an instance called for each element, chosen by its value, one after
  the other. The CPU calls once for many steps (`docs/syntax_and_rules.md`, "An instance chosen by a value") (#331).
- What circuits read and write of a memory goes through a port of its own where the SoC has one, `sdram.storage`, of 32, 64, 128 or 256
  bits: with one of 128 an element of 16 bytes comes every clock (#313, #337). It may be a list of ports of one width: the k-th `read` of an
  instance uses port k modulo how many there are, so two `read`s next to each other come at once; writes go by the first (#340).
  Instances chosen by `flat_map` share the circuits that read and write (#334).
- In a function of lists, the value beside a list may be taken apart by a pattern, `def times(xs, gains, {inv, _})` (#323), and a value for
  each list may be used on both sides of a function that takes whole lists (#326).
- `[x]`, a list of one value, from a function of lists (a reduction) or of values: to write one value with `write` (#320).
- `for i <- a..b//1, do: ..` in a function of values gives a list, `[value | for ..]` too: ranges, places, counts made from one value (#359).
- An instance called as the function it places, one list in and one result out: `@spec total_hw(list(u8)) :: u32`,
  `definstance total_hw(xs), do: total(xs)`, `total_hw([1, 2, 3])` gives `6`. The result may be a list, and values go beside lists. With
  `stream(list(u8))` it takes a list of lists, as before.
- An instance may give lists: `definstance heights(lists), do: lists |> map(&from_least/1)` gives a list for each list, `[[2, 0, 6], [10, 0]]` of
  `[[5, 3, 9], [20, 10]]`. With `concat()` at the end it gives their elements, as before. The call needs no `out:` where a list comes out for each
  of what goes in; `out: n` makes it faster where the lists' lengths depend on the values.
- `chunk_every(n)` in an instance or a stream function: a stream in parts of n, each a list, as `Stream.chunk_every(n, n, :discard)`, to `write` it: `write(mem, ranges,
  xs |> map(&f/1) |> chunk_every(960))`. The elements go on as they come, none are kept. What is
  over at the end of a call begins the next call's first part, in the FPGA and on the CPU, and a call to the FPGA knows how many come out without
  `out:`; so it does with `chunk_every(n, k, :discard)`, overlapping chunks too (#416).
- A stream function may take several streams and streams of lists, make lists (`chunk_every(n)`), join (`zip_with`), and name what it makes (#416).
- `Enum.chunk_every(list, n, n, :discard)` in a function of lists: without a last part shorter than n.
- `write` takes a list of ranges for a list, which goes on from one into the next (#359).
- An instance that gives a value for each list of its input knows how many come out: no `out:`.
- A state's values up to 64 bits (32 in an agent the CPU reads by its name), and memories whose elements are tuples:
  `tuple(tuple(s16, 16), 256)` in block RAM gives and takes 16 values in a clock (#296).
- `EHLS.Runtime.write_indices/2`: the index module `:hw_kernels` for any runtime backend, naming its module; it was
  the AtomVM backend's own (#264).
- `EHLS.GPIO`: `io_standard:` per pin, and `"io_standard"` in the target's part file; `"LVCMOS33"` by default (#268).
- The CPU ends on a memory behind AXI: `finished` waits for the write responses of the end's own words where the memory
  port has them (`written`), and an end has `base_high` where the port's addresses go beyond 32 bits (#272).
- A memory port that answers late says how many reads may be on their way (`reads`): the CPU ends' inputs then ask for as
  many words ahead, not 8 (#281). One that joins words into transactions says how many at most (`burst`): the ends then take
  turns for as many words, not for one (#283).
- `c:EHLS.Target.backends/0`: a board names its device, SoC and runtime backends, so an application needs no `soc:` and
  `runtime:` in its config. They hold where Mix compiles for a board (`MIX_TARGET`) and in the steps of a build
  (`EHLS.Backend.env/1`), not on the host (#285).
- `EHLS.Project.blocks/1`: the application's block packages in their order, for a target's steps (#285).

- A list function may put each part's first element to those after it: `list |> Enum.chunk_every(n) |> Enum.flat_map(fn [first | rest] -> Enum.map(rest, f) end)`,
  a scale before the weights it is for, say (#373).

### Changed

- An integer given for an argument of a placed function that the argument's type does not hold, `map(&scale(&1, 300))` with a `u8`, stops the
  compile. It was cut to the type (#196).
- `read` and `write` leave a word of the memory where it is where it holds whole elements: 164 LUTs instead of 894 to read elements of 2 bytes
  from words of 32 (#360).
- A pipeline's memories read and written at the same places under the same conditions are one with a wider word, the values of an element that is a
  tuple: fewer block RAMs (#360). One of 128 to 1,024 words is block RAM with Vivado too, a wide one in parts of 512 bits.
- A sum of products (`Enum.reduce`, `Enum.zip_reduce`, `a * b + c * d`) in a pipeline is added up in the DSPs that multiply on an AMD UltraScale
  device, `EHLS.Device.UltraScale` (`"ultrascale"`): no adders in LUTs for eight products in a row (#360). Two sums that multiply by the same values
  have two products in each DSP where the other factors are narrow, as weights of 4 bits (#372).
- An instance called from another has one register, not two, on every other link between its stages, as one that is not called; both only where it is
  called in a branch of a fork (#360).
- A kernel that only passes values on is wires, and so are the links from a read through joins and such kernels: one register behind them
  instead of one or two at each (#360).
- `mix ehls.sim` runs several simulations at a time, and a stage of many values an element is simulated several times as fast (#348).
- `mix ehls.compile` checks several functions at a time against their Elixir, half as many as there are processors (`EHLS_JOBS`) (#355).
- A kernel with a state takes an element every clock where its state allows it, with nothing written for it: a row of a
  matrix times a vector, four products a word, goes from four clocks a word to one. `<kernel>.static.log` says why one
  does not; `EHLS_SCHEDULE=sequential` keeps the state machine. Where the block RAM may not be read where it is written in the same
  clock, as on Gowin's devices, a memory is written in a later clock than it is read (`c:EHLS.Device.read_while_writing?/0`, which a
  device backend of your own defines to say it may) (#296, #309).
- `Enum.reduce(a..b, ...)` whose step is `sum + e` adds its terms as a balanced tree: fewer adders in a row, each as
  wide as its terms' values need. A range's bounds may be made of integer attributes, `0..(@lanes - 1)` (#294).
- `EHLS.Target`: `run/2`, `run_needs/0`, `flash/3` and `flash_images/1` are optional, for a target whose application
  another tool puts on the board (Nerves); `mix ehls.run` and `mix ehls.flash` say so (#266).
- **Renamed:** the packages for the Tang Primer 25K. The old ones stay on Hex as they are (#285):

  | before | now |
  |---|---|
  | `atomvm_tang25k_hls`, `target: :tang25k` | `ehls_tang25k_riscv`, `target: :tang25k_riscv` |
  | `atomvm_tang25k_usb_host` | `ehls_usb_host` |
  | `atomvm_tang25k_i2s` | `ehls_blocks` |
  | `atomvm_tang25k_rpi_display_35inch`, `EHLS.RPiDisplay35` | `ehls_blocks`, `EHLS.ILI9486` |
  | `atomvm_tang25k_rtlsdr` | `ehls_rtlsdr` |

  Replace either or both audio and display dependencies with a single `{:ehls_blocks, "~> 0.2.0"}`.
  Choose `EHLS.I2S`, `EHLS.ILI9486` or both in `use EHLS, blocks: ...`.

  `mix ehls.new` makes projects on them (`--target tang25k_riscv`, the default). `atomvm_tang25k`, AtomVM on the board without
  elixir-hls, keeps its name.
- **Breaking:** the AtomVM runtime is a package of its own, `ehls_atomvm` (`EHLS.Runtime.AtomVM`, the NIFs, their stubs and
  C, before in `priv/backend/atomvm`), in this repository. elixir-hls depends on no runtime; the board's package brings it,
  so an application changes nothing. `EHLS_RUNTIME=atomvm` is `EHLS_RUNTIME=EHLS.Runtime.AtomVM` (#285).
- The LiteX SoC backend sets no option of Gowin's toolchain any more, so that it works with Vivado:
  `gowin_litex.setup(soc)`, which a Gowin target calls already, sets `verilog_std` (#270).


### Fixed

- An instance with a named agent, `EHLS.Agent.start_link(0, name: MyApp.Count)`, in an application: `mix ehls.compile` stopped at "a module of that name is
  there already", its own of the compile before.
- On the KR260 `mix ehls.compile` warns of a package's `timing:` of a pin and `sdc:` of a Verilog module: they are not given to Vivado, which nothing said.
- `EHLS.Stream.transform/3` on the CPU: `{:halt, next}` ends the stream, as `Stream.transform/3`'s; `:halt` went on as an element.
- Processes that call one instance in the FPGA at the same time and get something back, `f(data)` or `f(a, b)`, wait for each other, each up to its
  `timeout:`. They could get each other's results without an error. `f(:in, ..)`, `f(:out, n)`, `:send`, `:request` and `wait: false` are as they were.
- A state that is one memory, `transform(block_ram(Tuple.duplicate(0, 4)), &f/2)`, read at a constant place (`elem(h, 3)`): `static_hw.py`
  stopped the build at it.
- A function of one `tuple(t, n)` can be called by another function, and used in the `Enum` functions of a list; it was taken for one of a
  chunk only (#318).
- A stream named as a function of the module, `past = map(places, &past/1)`, used several times: its fork had an output too many, which
  nothing took, and the circuit stood still at the second element (#328).
- Several instances of a kernel `x` beside a kernel named `x_1` or `x_2`: an instance of the one had the name of the other, and the synthesis mixed them up.
- A state read by its name with a value over 32 bits stops the compile where it is placed, not after every kernel was simulated (#377).
- A build that stops while the index module `hw_kernels.erl` is made leaves none, where it left half of one (#378).
- A function named `read` or `write` can be called in a circuit: the call was taken for a memory's (#306).
- `mix ehls.sim` of an instance whose state is a tuple of memories alone, `{counts}`, stopped with a `MatchError` (#297).
- Mix compiles a module with instances again when they would run elsewhere than it was compiled for: after `EHLS_SOC=litex mix ehls.sim`,
  `iex -S mix` runs them on the CPU (#308).
- A boolean compared with an integer in a circuit, `true ->` in a `case` of a `u1`, stops the compile: Elixir never takes them for equal, the
  circuit did (#121).
- `filter(&f/1)` with a `def` that gives a comparison, `x > 100`, kept nothing on the CPU and what it should in the circuit (#121).
- A stage or a function of another module that is not there says whether the module is missing, has no `use EHLS` or has no such function, and an
  error in a function brought in from another module names that module's file (#126).

## 0.3.0 (2026-12-21)

### Removed (breaking)

- Loop instances: `poll(...)`, `merge()`, `output(:r)` and `now_ms()` in a `definstance`, `EHLS.CpuLoop`, and their C
  (`hwnif:loop/5`, `hw_nif:loop/1`). A polling loop is a plain function; in a module placed `use EHLS, on: :nif` (or
  reached from one) it is C (#241).
- The build-wide slice: `mix ehls.compile --nif-slice-ms`, `config :elixir_hls, nif_slice_ms:`. A module placed as C
  declares its own (`use EHLS, on: :nif, slice_ms: n`); else 2 ms (#241).
- The runtime's `ehls_loop_io` / `ehls_loop_platform_io()` become `ehls_platform_clock` / `ehls_platform_clock()`, the
  cycle counter only (the slices' clock) (#241).

### Added

- Related clocks: a package's module clocks from one source, edges coinciding, an integer ratio of periods, declared
  `{:clock, :module, period, related: other}`, and between their domains `cdc(..., mode: :related)`, one register in
  the receiving domain, no synchronizer, as hand-written RTL crosses between clocks of one PLL (#237).
- `x <<< k` with `k` an unsigned value, not only a constant: bits appended at a counted position, a mask of `n` bits.
  Exact, as Elixir's: the result has `x`'s bits plus the largest amount `k`'s type allows, and over 64 bits the
  compile stops and says how far to narrow `k` (#257).
- `mix ehls.verilog --instance` writes an instance connected by its package's wires: the wires it reads or drives,
  and the module clocks of its `clock_domain`s, are its ports; a shared memory is a port only when the instance uses
  it (#258).

### Changed

- `mix ehls.new` (ehls_new 0.3.0) makes projects on atomvm_tang25k_hls `~> 0.3`.
- `mix ehls.compile --target cpu` writes every `defhls` (helpers too) as a callable in `cpu/calls/`: its MLIR with
  every argument a parameter and a description, or the reason it cannot be typed C (a list, a `u64`, a table that
  stays a table); `EHLS.NIF.call_source/3` makes its step function and `EHLS.NIF.check_calls/3` checks it against
  the Elixir function. For modules placed as C to call (#247).
- A `defhls` a module placed as C reaches runs as its typed C: the arguments' leaves out of the terms, the step
  function, the result built back; its Core is not lowered (about a twentieth of the code). The build checks each
  one used against its Elixir function, and the report counts them (`N functions as C (k typed)`) and says why a
  `defhls` stays term-level (#247).
- In a module placed as C, `:hw_kernels.reg(gateware, name)` is the register's number of the build: a constant for
  literal names (a name the build does not have stops the build at its line), a lookup in a table of the C for names
  in terms (`{no_register, Package, Name}` for one that is not). No call of `hw_kernels` and no cache in the
  application. The numbers come from the build's `hw/packages.json` (nothing changes without it); the C and
  `ehls_regs.h` carry the map's identifier, and the firmware build stops when they differ. The report counts them
  (`registers: n by number, m looked up in the C`) (#250).

## 0.2.1 (2026-12-19)

- `cdc(..., mode: :snapshot)` is a req/ack handshake on a held word instead of a 4-deep asynchronous FIFO:
  about a third of the registers, no read multiplexers; one word per round trip (#243).

## 0.2.0 (2026-12-13)

### Changed behaviour

- `>>>` by the value's width or more gives 0 (unsigned) or the sign (signed), as Elixir's, in the circuit and in the
  C (#70).
- A value wider than 64 bits stops the compile at its line, whatever makes it (#71).
- `mix ehls.run` without `--seconds` shows the console until Ctrl+C, not for 10 s (#84).

### FPGA wiring and clocks

- Circuits wired directly on the FPGA, without streams: typed levels in a `definstance` (#123), clocked value
  transforms on the system clock (#127), `to_value` (#129), level changes as FPGA events and events to values (#131),
  events buffered into streams with an explicit overflow (#132), clocked cycles selected into streams (#135), accepted
  stream elements as values, clocked pairs and events (#136, #137), tuples of values, `transform(..., output: :comb)`,
  registers with `reset: false` (#138, #149, #159). Concepts, section 3.
- Clock domains: `clock_domain(name, clock: c)` with or without a reset (#171), a domain's reset from a level of
  `:sys` (#179), `reset(:dev)` as a level (#184); `cdc` between domains, checked across clock ratios (#138, #173), its
  queues reset on both sides when either side resets (#180).
- An integer constant as a level, `7500 :: u16`, in every domain (#186).
- Tables in wiring circuits, and in block RAM with `rom:` (#151); `EHLS.Data.read!/2` reads a table from a file.
- A clocked step's state tuple in block RAM with `memory:` (#162).
- An FPGA-only SPI transmitter as an example (`examples/clocked_spi.ex`, #130).

### Block packages written in elixir-hls

- `circuits/0` and `endpoints/1`: a package's own circuits (#157), stream sinks and ports to the application's circuits
  (#168), a source that waits (#174), wires between its circuits (#175), its pins: buses with an enable, clock pins, I/O
  timing (#176), its SoC backend's blocks without `EHLS_SOC` (#190).
- Memories shared with the CPU (#163); `defmem` functions on the CPU take them as tuples (`EHLS.Memory`, #166); a
  CPU-written memory builds on Gowin GW5A (#195).
- Block options from the config: `config :elixir_hls, block_options: [...]` over `use EHLS` (#115).
- A package's Verilog modules beside its circuits (`verilog/1`), for what only a device's primitives do: their ports
  on the package's wires, on pads handed to them as they are (`{:pads, pins, opts}`: differential pairs, `drive:`,
  `vccio:`, `diff_termination: :off`), on a clock they drive (`{:clock, :module, period_ns}`) and on the board's
  clock; their SDC lines; `hls_litex.add_hls(..., device=)` for the device's pad constraints (#233, #234, #235).

### Kernels

- Fixed-latency kernels for functions of one block, fixed-schedule kernels with loops, branches and memories, pipelined
  loops (a new iteration every II clocks), the state once for them (#87, #89, #91, #93).
- Fewer link registers (#97), peek without a copy of the state (#95), multiplies by small constants as shifts and adds
  (#99), no LUT per state bit in `hls_state_adapter` (#134), flip-flops shared between bits that always hold the same
  value (#146), clocked transform state narrowed by value range and observed bits (#148), portable combinational RTL
  (#143).
- Output lists of any bounded length, `list(t, n)` (#101); `latest(n)`: whole frames between two rates (#108); levels
  into a function with a memory (#107); memory elements up to 64 bits (#117); integer module attributes in patterns
  (#120); tuple patterns of the input with a `tuple(t, n)` state (#172).
- `defhls` functions of another module: `&Mod.f/2` in a `definstance`, `Mod.f(...)` in a `defhls`, a named chain of
  another module as a stage (#118, #182).
- Tuples of three or more at an instance's CPU ends, a named state holding a fixed-schedule kernel's memory (#112).
- Gowin: 32/36-bit SDP block RAMs kept whole (`GW_SDP36`, #128).

### On the CPU

- Loop instances: an instance with `poll(...)` runs in its caller, reading and writing the packages' registers
  (`EHLS.CpuLoop`, #206), as C with `on: :nif`, one NIF call per slice of rounds (#207).
- A module of ordinary Elixir as C: `use EHLS, on: :nif` on a `GenServer` and what it calls (`EHLS.NIF.Module`, #209),
  what it reaches C by default (#216), on the board (#218); `direct: true`: a placed server called from placed callers'
  C without a message (#222).
- The slice: `mix ehls.compile --nif-slice-ms N` for the build (#224), `use EHLS, on: :nif, slice_ms: n` for a module
  (#226).

### Mix tasks

- `mix ehls.verilog --instance NAME`: one placed instance as a self-contained Verilog module (#229);
  `mix ehls.verilog --soc`: the whole design as the board's SoC without its CPU, for a testbench (#230).
- `mix ehls.clean` (#83); `--start` for `mix ehls.build` / `run` / `flash` (#81).

## 0.1.0 (2026-11-20)

The first release.
