# Often found in circuits

English | [日本語](circuit_examples.ja.md)

Short examples of what circuits in an FPGA often need. Begin with the one closest to what you want to make.

The notation for pins, clocks and kinds of signals is in [Elixir that describes hardware](describing_hardware.md). What else an example needs is explained with it.

| To make | Example |
|---|---|
| An LED that blinks | [Clocks and registers](describing_hardware.md#blink) |
| An LED with a brightness (PWM) | [PWM (brightness)](#pwm) |
| Holding the last value that came | [Detecting handshakes](describing_hardware.md#stream-acceptance) |
| Knowing that a button was pressed | [Debouncing and edge detection](#edge) |
| Answering an input at once | [Combinational outputs (Mealy)](#comb) |
| Moving pins in a fixed order | [Output waveforms (sequencers)](#waveform) |
| Looking up an answer by number | [Lookup tables (ROM)](#memories) |
| Holding large data such as a picture | [Block ROM](#block-rom) |
| Keeping data that comes in while the circuit runs | [RAM](#ram) |
| Using a value of a moment ago (delay line) | [RAM](#ram) |
| Passing data to and from the CPU in bulk | [Memory shared with the CPU](#shared-memory) |
| Connecting a part on another clock | [Clock domain crossing (CDC)](#domains) |
| Taking in data that comes with a clock | [External clocks and timing constraints](#cdc-board) |
| Using a part written in Verilog (a PLL, say) | [Verilog modules](#verilog) |

Rare options and the finer rules are in the documentation of the module `EHLS.Wiring`.

<a id="pwm"></a>

## PWM (brightness)

The LED goes on and off quickly, and the share of the time it is on is its brightness. This makes it brighter and brighter, again and again:

```elixir
defmodule Fade do
  use EHLS, blocks: [{EHLS.GPIO, out: [led: "j5:1"]}]

  @spec low8(u32) :: u8
  def low8(n), do: n &&& 0xFF

  @spec pwm(u8, u8) :: {[u1], u8}
  def pwm(level, count) do                # level is the brightness, count the counter
    led = if count < level, do: 1, else: 0
    {[led], count + 1 &&& 0xFF}
  end

  definstance fade, on: :fpga do
    ticks(100)                           # 100 times a second (every 10 ms): 0, 1, 2, 3, ...
    |> map(&low8/1)                      # only the low 8 bits: a brightness from 0 to 255, again and again
    |> to_value(type: :u8, initial: 0)   # keeps giving this brightness until the next one comes
    |> to_clocked(:sys)                  # gives it to pwm at each clock
    |> transform(0, &pwm/2)              # compares the brightness with a counter: 1 or 0
    |> output(:led)                      # to the pin of the LED
  end
end
```

Two things repeat here, each at its own speed.

| Repeats | One round | What it does |
|---|---|---|
| `count`: 0 to 255 | 256 clocks, about 5 microseconds at 50 MHz | one period of the PWM: the LED is on while `count` is below `level` |
| `level`: 0 to 255 | 10 ms x 256 = about 2.6 seconds | brighter and brighter, then from dark again |

With a `level` of 64, the LED is on for 64 of 256 clocks. It goes on and off so quickly that the eye sees it lit all the time, only dimmer.

<a id="edge"></a>

## Debouncing and edge detection

This tells a process on the CPU that a button was pressed. The signal shakes for a moment at a press (**bounce**), so it is read only 100 times a second.

```elixir
definstance presses, on: :fpga do
  # ticks(100) is a signal every 10 ms: the button is read at each one and held until the next
  button = ticks(100) |> sample(input(:button) |> sync(:sys))

  button
  |> to_event(on: :rising)
  |> to_stream(buffer: 16, overflow: :drop)
  |> EHLS.PubSub.broadcast(:pressed)
end
```

`to_event(on: :rising)` picks out that the signal went from 0 to 1 (**edge detection**). `to_stream` keeps these (a **FIFO**) and hands them on as a stream.

<a id="comb"></a>

## Combinational outputs (Mealy)

The output of `transform` normally changes at the next clock. To answer within the same clock, add `output: :comb`.

This stops the output at once when the stop button is pressed:

```elixir
@spec step({u1, u1}, u1) :: {[u1], u1}
def step({request, stop}, on) do
  drive = if stop == 1, do: 0, else: on
  {[drive], if(stop == 1, do: 0, else: request ||| on)}
end

definstance valve, on: :fpga do
  {input(:request) |> sync(:sys), input(:stop) |> sync(:sys)}
  |> transform(0, &step/2, output: :comb)
  |> output(:drive)
end
```

`{a, b}` gives two signals to one function together.

<a id="waveform"></a>

## Output waveforms (sequencers)

To change pins in a fixed order, keep the number of clocks left in the state and take one off at each clock. The number left decides what goes to the pins.

There are three steps:

1. Write down the waveform you want, clock by clock.
2. Choose the state: the number of clocks left and the data not sent yet.
3. Write a function that takes the state and gives the values for the pins and the next state.

The example sends a byte over SPI. First the waveform. SPI moves its three wires like this:

| Pin | What it does |
|---|---|
| `cs_n` | is 0 only while sending |
| `sck` | when it goes from 0 to 1, the other side reads one bit |
| `mosi` | the bit sent, from the highest one down |

These are the wires while `0xA6` (`10100110` in binary) is sent. One character is one clock.

```
cs_n  1000000000000000011
sck   0010101010101010100
mosi  0110011000011110000
```

Read `mosi` where `sck` goes from 0 to 1: it is `10100110`. A bit takes 2 clocks, so 8 bits take 16.

The state is the number of clocks left and the bits not sent yet. The function is this:

```elixir
defmodule SPI do
  use EHLS,
    blocks: [{EHLS.GPIO, out: [cs_n: "j5:1", sck: "j5:2", mosi: "j5:3"]}]

  # the argument is {has a value come, value}, the state {clocks left, bits to send}
  @spec step({u1, u8}, {u5, u8}) :: {[{u1, u1, u1}], {u5, u8}}
  def step({1, byte}, {0, _}), do: {[{1, 0, 0}], {16, byte}}   # a value came: start
  def step(_, {0, byte}), do: {[{1, 0, 0}], {0, byte}}         # idle

  def step(_, {left, byte}) do                               # sending
    sck = left &&& 1
    mosi = byte >>> 7
    next = if sck == 1, do: byte <<< 1 &&& 0xFF, else: byte
    {[{0, sck, mosi}], {left - 1, next}}
  end

  @spec low8(u32) :: u8
  def low8(n), do: n &&& 0xFF

  definstance sender, on: :fpga do
    ticks(1000)                              # every 1 ms: 0, 1, 2, 3, ...
    |> map(&low8/1)                          # the byte to send: 0 to 255, again and again
    |> to_clocked(:sys, type: :u8, initial: 0)
    |> transform({0, 0}, &step/2, initial: {1, 0, 0})
    |> output([:cs_n, :sck, :mosi])
  end
end
```

`sck` is 0 when the number left is even and 1 when it is odd. After a 1, the bits move up by one.

`step` is an ordinary Elixir function, so it can be run on the CPU and checked. The waves above, too, come from calling `step` in order with `Enum.map_reduce`.

`step` drops a value that comes while it is sending. `ticks(1000)` comes 1,000 times a second, far slower than the 16 clocks a byte takes, so it keeps up.

Other waveforms are written the same way. To send over a UART, for example, there is one pin, and the number of clocks for a bit is different.

To make it a package, add a sink as in [Making block packages](block_packages.md) and write this in place of the part from `ticks` to `to_clocked`. A byte is sent for each
value that arrives. A value that arrives during the sending is lost, so leave time between them.

```elixir
input(:spi_out) |> to_clocked(:sys, initial: 0)
```

<a id="memories"></a>

## Lookup tables (ROM)

A value prepared beforehand is taken by its number: instead of computing, all the answers are laid out. It is for what would take a large circuit
to compute, and for what no formula gives, such as letters and pictures.

The example is an LED that shows a digit with 7 bars (a seven-segment display). For each digit it is laid out which bars are lit.

```elixir
# the bars lit; none for 10 to 15
@digits [0x3F, 0x06, 0x5B, 0x4F, 0x66, 0x6D, 0x7D, 0x07, 0x7F, 0x6F, 0, 0, 0, 0, 0, 0]

@spec segments(u4) :: u7
def segments(n), do: Enum.at(@digits, n)

segments(1)                             # 0x06: the two on the right
```

The values are fixed when the circuit is made and do not change while it runs. A `u4` is 0 to 15, so there are 16 of them. With
fewer, Elixir gives `nil` for a number past the last one, and the circuit something else.

<a id="block-rom"></a>

## Block ROM

Large data such as a picture is written the same way. The compiler puts a small table into logic, and a large one into memory made for this inside the FPGA
(**block RAM**).

```elixir
@art_file Path.expand("../priv/panel_art.mem", __DIR__)
@external_resource @art_file
@art EHLS.Data.read!(@art_file, width: 32, depth: 600)

@spec draw(u1, u10) :: {[u32], u10}
# gives value number pos and goes on to the next number
def draw(_, pos), do: {[Enum.at(@art, pos)], if(pos == 599, do: 0, else: pos + 1)}

definstance panel, on: :fpga do
  input(:tick)
  |> sync(:sys)
  |> transform(0, &draw/2)     # 0 is the initial state
  |> output(:word)
end
```

`EHLS.Data.read!` reads a file of hexadecimal numbers when the module compiles. `Path.expand(..., __DIR__)` is the place of the file as seen from this
source file. With `"priv/panel_art.mem"` alone, a build for a board may not find it.

**Read a large table at the state as it is.** With a number computed on the spot, as in `Enum.at(@art, pos + 1)`, it cannot go into block RAM and becomes a large
logic circuit. Put a computed number into the state and read at the next clock.

<a id="ram"></a>

## RAM

Values are written while the circuit runs and read later by their number. The values of a ROM stay as they are; those of a RAM can be rewritten. It is for
keeping data that came in until it is used, for example.

A RAM is written as a tuple in the state.

| To | Write |
|---|---|
| hold 1,024 values | the type `tuple(u1, 1024)`, the initial value `Tuple.duplicate(0, 1024)` |
| read number `pos` | `elem(buf, pos)` |
| write number `pos` | `put_elem(buf, pos, x)`, its result in the next state |

The example is a **delay line**, a circuit that gives the value that came in a fixed number of clocks before. To add an echo to a sound, for example, the sound of
a moment ago is taken out and added to the present one.

This one gives the value that came in 1,024 clocks before. The last 1,024 values are kept in `buf`. `pos` is the place to write next: before it is written, it holds
the value of 1,024 clocks before.

```elixir
@spec delay(u1, {u10, tuple(u1, 1024)}) :: {[u1], {u10, tuple(u1, 1024)}}
def delay(x, {pos, buf}) do
  old = elem(buf, pos)                 # read what came in 1,024 clocks before
  buf2 = put_elem(buf, pos, x)         # write the present value to the same place
  {[old], {pos + 1 &&& 1023, buf2}}
end

definstance late, on: :fpga do
  input(:d)
  |> sync(:sys)
  |> transform({0, Tuple.duplicate(0, 1024)}, &delay/2, reset: false)
  |> output(:q)
end
```

The compiler puts a small tuple into registers and a large one into block RAM. The values that come out are the same.

**With a large tuple, add `reset: false`.** It keeps the state through a reset. A reset cannot clear a block RAM. Without it, all of the tuple becomes registers, so
that a reset can bring back the initial value, and the circuit grows large.

When a large tuple cannot go into block RAM, `mix ehls.compile` says why. The conditions, and how to choose the place by hand, are in the documentation of the module
`EHLS.Wiring`, under "Memories (RAM)".

<a id="shared-memory"></a>

## Memory shared with the CPU

This is how the CPU and a circuit hand each other many values in a memory. Each memory goes one way.

> **To be removed:** reading and writing a memory by name in a circuit, one value at a time, as in `read(:samples, pos)` and `write(:record, ...)`, goes away in a version
> after 0.4.0. Circuits too will then use a shared memory by way of an `Agent`. The new form is not decided yet.
> In 0.4.0 the form in this chapter works, but nothing arbitrates between the CPU's and the circuit's accesses.
>
> `read(mem, places)` and `write(mem, places, lists)`, for [ranges of a memory](syntax_and_rules.md#memory-ranges), stay.

### The CPU writes, the circuit reads

In the example, the circuit gives a waveform of 64 values, made by the CPU, to a D/A converter (a part that turns a value into a voltage) again and again. The CPU is
too slow to give a value at each clock. It writes them once, and from then on the circuit reads them.

```
CPU ──( writes 64 values to samples )──▶ [ memory ] ──▶ [ circuit ] ──( dac )──▶ D/A converter
CPU ──( writes 1 to go )──────────────────────────────▶ [ circuit ]
```

**1. Write the names in `endpoints`.**

```elixir
def endpoints(_options) do
  %{samples: {:memory, :w, :u8, 64},     # a memory the CPU writes: 64 of u8
    go: {:register, :w, 1},              # the waveform comes out while the CPU has 1 here
    dac: {:pins, :out, ["j5:0", "j5:1", "j5:2", "j5:3", "j5:4", "j5:5", "j5:6", "j5:7"]}}
end
```

**2. Read the memory in the circuit** with `read(name, number)`.

```elixir
@spec count(u1, u6) :: {[u6], u6}
def count(_, pos), do: {[pos], pos + 1 &&& 63}     # 0 to 63 again and again

@spec play({u1, u8}) :: u8
def play({go, x}), do: if(go == 1, do: x, else: 0)

definstance player, on: :fpga do
  go = input(:go) |> to_clocked(:sys)
  pos = go |> transform(0, &count/2)

  {go, read(:samples, pos)} |> play() |> output(:dac)
end
```

The value of `read` comes at the clock after the one where the number was given.

**3. Write the memory from the CPU.** It is used in an `Agent`, as the board's memory is ([Memory](syntax_and_rules.md#board-memory)). `Wave` is the module of this
package.

```elixir
Agent.start_link(fn -> EHLS.Memory.of(Wave, :samples) end, name: Samples)

wave = Enum.map(0..63, &(&1 * 4))                # 0, 4, 8, … 252

Wave.go(0)                                       # stop the circuit
Agent.update(Samples, fn mem ->
  EHLS.Memory.write(mem, [{0, 64}], [wave])      # 64 values from number 0
  mem
end)
Wave.go(1)                                       # the circuit begins to give the waveform
```

`Wave.go` is a function that writes the register `go`, written as `Panel.power` in [Making block packages](block_packages.md) is.

**Nothing arbitrates between the CPU's and the circuit's accesses to this memory.** If both use one place at the same time, the value read is undefined. So provide a way to
stop the circuit, and stop it before the CPU writes. The example sets `go` to 0 before writing, and to 1 when all is written.

The `Agent` puts only the CPU's reads and writes in order. The circuit of a package runs on, whatever the `Agent` does, so writing in the `Agent` does not stop it.

### The circuit writes, the CPU reads

In the example, the circuit records what a pin does for 64 clocks, and the CPU reads it later. What changes at each clock is too fast for the CPU to read directly.

```
CPU ◀──( reads 64 values from record )── [ memory ] ◀── [ circuit ] ◀──( probe )── pin
CPU ──( writes 1 to start )───────────────────────────▶ [ circuit ]
CPU ◀──( reads done )────────────────────────────────── [ circuit ]
```

**1. Write the names in `endpoints`.** A memory the circuit writes is `:r` (the CPU reads it).

```elixir
def endpoints(_options) do
  %{probe: {:pins, :in, "j5:0"},
    start: {:register, :w, 1},             # the recording begins when the CPU writes 1
    done: {:register, :r, 1},              # 1 when all 64 are written
    record: {:memory, :r, :u8, 64}}        # a memory the CPU reads
end
```

**2. Write the memory in the circuit** with `write(name, number, value, when: we)`. It writes only in the clocks where `we` is 1.

```elixir
# the output is {number to write, write or not, finished or not}; the state is how many are written
@spec count(u1, u7) :: {[{u6, u1, u1}], u7}
def count(0, _), do: {[{0, 0, 0}], 0}               # not begun
def count(_, 64), do: {[{0, 0, 1}], 64}             # 64 written; no more
def count(_, n), do: {[{n &&& 63, 1, 0}], n + 1}    # write number n

# one part of the output each
@spec at({u6, u1, u1}) :: u6
def at({at, _, _}), do: at
@spec we({u6, u1, u1}) :: u1
def we({_, we, _}), do: we
@spec done({u6, u1, u1}) :: u1
def done({_, _, done}), do: done

@spec byte(u1) :: u8
def byte(x), do: x

definstance recorder, on: :fpga do
  x = input(:probe) |> sync(:sys) |> to_clocked(:sys) |> byte()
  c = input(:start) |> to_clocked(:sys) |> transform(0, &count/2)

  write(:record, c |> at(), x, when: c |> we())
  c |> done() |> output(:done)
end
```

**3. Read the memory from the CPU.** `Recorder` is the module of this package.

```elixir
Agent.start_link(fn -> EHLS.Memory.of(Recorder, :record) end, name: Record)

Recorder.start(1)                                # begin the recording
Recorder.wait()                                  # wait until all 64 are written
[values] = Agent.get(Record, &EHLS.Memory.read(&1, [{0, 64}]))
Recorder.start(0)                                # back to the beginning, for the next recording
```

`start`, `done` and `wait` are functions in `Recorder` that use the registers.

```elixir
def start(value), do: :hw_kernels.runtime().reg_write(:hw_kernels.reg(:recorder, :start), value)
def done, do: :hw_kernels.runtime().reg_read(:hw_kernels.reg(:recorder, :done))
def wait, do: if(done() == 1, do: :ok, else: wait())
```

**Nothing arbitrates in this direction either.** If the CPU reads a place the circuit is writing, the value read is undefined. So provide in the circuit a way to tell the CPU that
all is written, and to write no more until the CPU has read it. In the example the circuit stops writing after 64 values and sets `done` to 1. The CPU reads once `done`
is 1, and sets `start` back to 0 when it has read. The circuit does not write until the next 1.

<a id="domains"></a>

## Clock domain crossing (CDC)

The signals of a part on another clock change with no regard to this clock, as [the signal of a button](describing_hardware.md#sync) does. Do not use them as they are: `cdc` hands them
over. The circuits that run on one clock are a **clock domain**.

What is handed over decides the `mode:`.

| Handed over | Written | Note |
|---|---|---|
| A signal of one bit | `cdc(:sys, mode: :bit)` | a change that is too short may not be seen |
| The latest of a value of several bits | `cdc(:sys, mode: :snapshot)` | values in between are skipped |
| Events, each one counting | `cdc(:sys, mode: :fifo, buffer: 4, overflow: :drop)` | lost if the FIFO is full |
| A value between clocks made by one PLL | `cdc(:fast, mode: :related)` | the clocks are declared with `related:` |

- Do not cross a value of several bits with one `:bit` each. The bits may arrive at different clocks and make a value that never was.
- `:snapshot` and `:fifo` need both clock domains with a reset, or both without. `:sys` has one, so give the other a `reset:` too
  ([External clocks and timing constraints](#cdc-board)).
- When either is reset, what was on its way is lost.

### Tuples and clock domains

`{a, b}` takes only signals of one clock domain. If they differ, bring them together with `cdc` first. A fixed value is written with its type, as in
`{a, 100 :: u8}`.

<a id="cdc-board"></a>

## External clocks and timing constraints

To use a clock that comes from outside, write its pin and its period. Without the period, the FPGA tools cannot check that the circuit keeps up with the clock.

In this example an A/D converter beside the FPGA sends 8 bits of data along with a clock of 10 MHz.

```elixir
def endpoints(_options) do
  %{adc_clk: {:clock, "j5:0", 100.0},                       # 10 MHz: a period of 100 ns
    adc_data: {:pins, :in, ["j5:1", "j5:2", "j5:3", "j5:4", "j5:5", "j5:6", "j5:7", "j6:0"],
               timing: [clock: :adc_clk, min: 5.0, max: 20.0]},
    samples: {:source, :u8, buffer: 64}}
end
```

`timing:` says how many ns after the clock the data arrives. The converter's data sheet has the values. In 0.4.0 `timing:` works on the Tang Primer 25K only; on the KR260 `mix ehls.compile` warns.

```elixir
definstance capture, on: :fpga do
  clock_domain(:adc, clock: :adc_clk)

  input(:adc_data, clock: :adc)
  |> to_clocked(:adc)
  |> output(:samples, when: 1 :: u1)     # handed over at each clock
end
```

`clock_domain` gives this clock the name `:adc`. The data is taken in on the clock of `:adc` and handed to the source `samples`. The FIFO in the source brings it
to the board's clock.

After the build, check in the timing report that the circuit keeps up.

| When | Write |
|---|---|
| The circuits on that clock need a reset | `clock_domain(:adc, clock: :adc_clk, reset: :adc_reset)`: in reset while it is 1 |
| The clock comes in by a pin of `EHLS.GPIO`, not of a package | It takes no period: write `create_clock` in the SDC of the board's project |

Connect the clock to a pin of the FPGA made for clocks. The board's schematic shows which.

<a id="verilog"></a>

## Verilog modules

What uses a part of the FPGA's maker directly, such as a PLL, is written in Verilog and put into a package.

```elixir
def endpoints(_options) do
  %{fast: {:clock, :module, 10.0}}       # a clock this module drives, with a period of 10 ns
end

def verilog(_options) do
  %{pll: %{module: "my_pll",
           sources: [Path.expand("../gateware/my_pll.v", __DIR__)],
           ports: %{clk_in: {:in, {:clock, :board, 50_000_000}}, clk_out: {:out, :fast}},
           sdc: ["create_clock -name fast -period 10.0 [get_pins {{instance}/pll/CLKOUT0}]"]}}
end
```

`ports:` joins the module's ports to endpoints. `{:clock, :board, 50_000_000}` is the board's clock of 50 MHz. `sdc:` is the timing constraint of the clock the
module drives, with `{instance}` standing for the name of the module where it is placed. In 0.4.0 it has no effect on the KR260, where
`mix ehls.compile` warns.
