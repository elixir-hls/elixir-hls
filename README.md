# elixir-hls

English | [日本語](README.ja.md)

Elixir HLS is a development environment for writing the whole of a system with an FPGA in Elixir. Its aim is one language, Elixir, from the parts
that must be described for the FPGA, such as the connection to a USB PHY (the part that sends and receives the signals), to the application.

The aim is to develop these three in one Elixir program:

- **Circuits in the FPGA:** both those that handle pins' signals and clocks and those that compute on data are written in Elixir.
- **The CPU and the FPGA working together:** Elixir on the CPU calls a circuit as a function, and data and events pass between them. What
  joins the two is developed along with them.
- **Offloading to hardware:** of the work that runs on the CPU, only the parts to be made faster are given to the FPGA.

Why it is built this way: [vision](docs/vision.md). What works today is next.

## Status

Elixir HLS 0.4.0 is an early release: it makes circuits of integer functions, with lists, state, tables and fixed loops,
and what joins them with streams and events, and runs them in the FPGA or on the CPU. On the KR260 the CPU and the circuits both use the board's memory, held by an `Agent`.
Some integer calculations written in [Nx](docs/syntax_and_rules.md#nx) become circuits too (in development). In the FPGA, circuits can also
be wired directly, on clocks of their own, to pins; on the CPU, an instance or a whole `GenServer` module can run as C
generated from its Elixir; a placed instance, or the whole design without its CPU, can be written out as Verilog for
another tool flow. It runs on the Sipeed Tang Primer 25K with AtomVM and on the AMD Kria KR260 with Nerves. A working example is the FM radio
([elixir-hls-fm-radio](https://github.com/elixir-hls/elixir-hls-fm-radio)), whose whole demodulator runs in the FPGA. Not there
yet, among others: division, floats, recursion, and of Elixir's streams what needs the whole collection.
What changed between releases: [CHANGELOG](CHANGELOG.md).

## Example

```elixir
defmodule KernelDemo do
  use EHLS

  @spec stream_kernel(u32) :: s18
  def stream_kernel(x) do
    a = signed(x &&& 0xFFFF, 16)
    b = signed(x >>> 16, 16)
    if a > b, do: a * 3 + b, else: a + b * 2
  end

  # a value in, a value out: the CPU writes it, the circuit computes, the result is held
  @spec kernel_hw(u32) :: s18
  definstance kernel_hw(x) do
    stream_kernel(x)
  end

  # a stream: data without an end, given and computed a part at a time
  @spec accel(stream(u32)) :: stream(s18)
  definstance accel(words) do
    words |> map(&stream_kernel/1)
  end
end

KernelDemo.stream_kernel(0x0002_0001)       # 5, on the CPU
KernelDemo.kernel_hw(0x0002_0001)           # 5, computed in the FPGA
KernelDemo.accel([0x0002_0001])             # [5]: a list in, a list out
KernelDemo.accel(<<1, 0, 2, 0>>)            # or a binary in, a binary out
```

`stream_kernel` takes a 32-bit value, compares its low and high 16 bits as signed numbers and
computes its result depending on which is larger. Given an integer, it computes on the CPU,
as an Elixir function.

A `definstance` places one circuit in the FPGA. One that takes a value, as `kernel_hw`, is called like a function from the CPU. One can also
take a stream, values one after another, as `accel`. It runs from reset, and data can flow from devices through it without the CPU.

What needs no board, and the steps on a board: [Getting started](docs/getting_started.md).

A type such as `u32` (unsigned, 32 bits) is the circuit's bit width. A circuit spends wiring
and logic on every bit, so narrower widths make it smaller and faster. On the CPU the function
computes with Elixir's integers. A value that does not fit its type, and so changes a result, is
found in the simulation below.

```sh
mix ehls.compile --out build lib/kernel_demo.ex
```

`mix ehls.compile` turns each such function of the files into a SystemVerilog circuit and
then simulates every circuit against its function; it stops at a circuit that does not
match.

## High-level synthesis (HLS)

FPGA circuits are usually written in a language such as Verilog, down to which value goes into which register at which clock. High-level synthesis
makes such circuits from code in a software language. Elixir HLS makes the circuits that compute this way, from Elixir functions.

The function still runs on the CPU as it is. Each circuit is compared with its function in simulation, so the Elixir function is the
circuit's specification.

## Elixir and Elixir HLS

It is written as ordinary Elixir. Two things are added, mainly:

- **Integer types in the `@spec`.** `u8` is unsigned, 8 bits; `s16` is signed, 16 bits.
- **`definstance`.** It places a function as a circuit in the FPGA. It is called as any function is.

This example gives the total of a list of prices.

```elixir
defmodule Shop do
  use EHLS

  @spec total(list(u16)) :: u32
  def total(prices), do: Enum.reduce(prices, 0, fn yen, sum -> sum + yen end)

  @spec total_hw(list(u16)) :: u32
  definstance total_hw(prices), do: total(prices)
end

Shop.total([100, 200, 300])          # 600, computed on the CPU
Shop.total_hw([100, 200, 300])       # 600, computed in the FPGA
```

Without an FPGA `total_hw` runs on the CPU too, so `mix test` checks it as it is.

| Can become a circuit | Cannot in 0.4.0 |
|---|---|
| adding, subtracting and multiplying integers, bit operations, comparisons | division, floats |
| tuples, lists, tables of constants | strings, maps |
| `if`, `case`, `cond`, pattern matching, loops of a fixed count | recursion, exceptions |
| calculations on lists, such as `Enum.map` and `Enum.reduce` | `Enum.sort`, `Enum.filter` and others |
| work on streams, such as `map`, `filter` and `transform` | making processes |

What circuit each way of writing becomes is in [Elixir code and hardware](docs/elixir_to_hardware.md). All that can be written, with its rules, is in
[Syntax and rules](docs/syntax_and_rules.md).

## FPGA wiring

Connect pins, such as GPIO, and other circuits directly in the FPGA with `input` and `output`. A clocked `transform` updates state on each edge, and streams transfer elements using `valid/ready`. Convert between values, clocked signals, FPGA events, and streams with `to_value`, `to_clocked`, `to_event`, and `to_stream`. Use `cdc` to cross clock domains.

[Compare connections](docs/describing_hardware.md#fpga-connections) · [Stream-to-GPIO example](docs/describing_hardware.md#stream-acceptance) · [External clocks and timing constraints](docs/circuit_examples.md#cdc-board) · [SPI example](https://github.com/elixir-hls/elixir-hls/blob/main/examples/clocked_spi.ex)

## Requirements

- Elixir 1.18 or later
- The CIRCT 1.160.0 release binaries (`hlstool` and `mlir-opt`). CIRCT, a project of LLVM, is
  a compiler infrastructure for circuits. Their directory goes into `CIRCT_BIN` (e.g.
  `export CIRCT_BIN=$HOME/tools/circt-1.160.0/bin` in the shell profile).
- python3
- Icarus Verilog (iverilog, tested 12.0), for the circuit simulations: `sudo apt install iverilog`
  on Ubuntu / Debian, `brew install icarus-verilog` on macOS

## Documents

- [Elixir code and hardware](docs/elixir_to_hardware.md): read this first. What is written in Elixir and what circuit it becomes
- [Getting started](docs/getting_started.md): from a function to the circuit on the board
- The reference, in the modules' documentation on HexDocs: `EHLS` (what a function can hold, stream functions), `EHLS.Pipeline` (instances, levels, events and streams, calling from the CPU),
  `EHLS.Stream` (the functions an instance joins, as `Stream`'s), `EHLS.Memory` (the board's memory, which circuits read and write), `EHLS.Agent` (one state for several functions in a circuit), `EHLS.PubSub` (topics: events), `EHLS.GPIO` (pins), `EHLS.Server` (an instance as a GenServer), `EHLS.NIF.Module` (a module as C on the CPU),
  `EHLS.Blocks` (block packages: their circuits, pins and memories), `EHLS.Wiring` (circuits that run at each clock, and the wiring of pins), `EHLS.Nx` (calculations in Nx, in development), `EHLS.Backend` (choosing the backends, the files a
  target gets), the Mix tasks (`mix ehls.compile`, `mix ehls.verilog`, `mix ehls.build`, ...)
- [Syntax and rules](docs/syntax_and_rules.md): all that can be written, lists, memory, Nx, streams, events, easy mistakes
- [Running on the CPU and as NIFs](docs/running_on_the_cpu.md): choosing NIFs, how fast they are, what to watch for
- [Elixir that describes hardware](docs/describing_hardware.md): pins, clocks, kinds of signals
- [Often found in circuits](docs/circuit_examples.md): short examples of edge detection, waveforms, ROM, RAM, clock domains and more
- [Making block packages](docs/block_packages.md): making your own circuit a part that is used by name
- [Glossary](docs/glossary.md)
- This repository's tests: `mix test` (the MLIR and descriptions written, CPU semantics), `EHLS_TEST_CIRCT=1 mix test` (also every case through CIRCT and iverilog; minutes).
  Before a merge, `test/check.sh` runs all of the checks on your computer: these, `ehls_atomvm`'s and the simulations in Migen. GitHub runs none by itself
- [Vision](docs/vision.md): why, the layers, what is planned
- [Design](docs/design.md): how a function becomes a circuit, inside
- [CHANGELOG](CHANGELOG.md): what each release added

`mix docs` builds these documents and the modules' documentation (the modules above, the backends and the mix tasks) as
HTML in `doc/`, as on HexDocs.

## License

Apache-2.0 (see [LICENSE](LICENSE)).
