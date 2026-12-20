# How Elixir HLS works

English | [日本語](concepts.ja.md)

How what you write with Elixir HLS runs on the FPGA, for those who know Elixir, with or without FPGA experience. The
steps are in [Getting started](getting_started.md); the lists of what can be written are in the modules' documentation
on HexDocs (`EHLS.defhls/2`, `EHLS.Pipeline`, `EHLS.Stream`, `EHLS.Agent`, `EHLS.PubSub`, `EHLS.Server`).

## 1. `defhls` and `definstance`

Elixir HLS has two definitions. What to compute is written with `defhls` as functions, and `definstance` places a
function in the FPGA as an actual circuit.

```elixir
defhls larger(x :: u32) :: u32 do              # a function's definition; it runs on the CPU too
  a = x &&& 0xFFFF
  b = x >>> 16
  if a > b, do: a * 3, else: b * 3
end

defhls plus_one(x :: u32) :: u32 do
  x + 1
end

defhls larger_plus_one(x :: u32) :: u32 do
  plus_one(larger(x))                          # a defhls calls others
end

definstance larger_plus_one_hw(x :: u32) do    # placed in the FPGA as a circuit; the CPU calls it
  larger_plus_one(x)
end
```

| | `defhls` | `definstance` |
|---|---|---|
| Is | the definition of a function that can become a circuit and runs on the CPU too | a function placed in the FPGA as a circuit |
| Circuit | not made | made |
| Holds | what to compute | the part made an actual circuit (which function is placed in the FPGA) |
| Parts with I/O | cannot be used (they cannot run on the CPU) | can be used |
| Called from the CPU | runs on the CPU as an Elixir function | gives the circuit its input and takes its result |

Parts with I/O are `i2s_out()`, `usb_bulk_in()` and the like.

Where there is no FPGA (on a computer, in `mix test`), an instance runs on the CPU instead, with the same calls and the
same results (section 10).

If you know an HDL, think of a module's definition and its instance.

An instance looks like a function but is not created per call. It is one circuit that keeps running, so what it holds
goes on across calls. It behaves much like one GenServer called by its registered name, except that the number of them
is fixed at synthesis.

## 2. Values

An instance whose arguments have types takes values and gives a value. It is the simplest thing to place, and the
basis of the rest.

```elixir
larger_plus_one_hw(0x0002_0005)     # 16: writes the argument, the circuit computes, the call returns its result
larger_plus_one_hw(:value)          # 16: the result held now, read again
```

- **What happens:** the CPU writes the argument into the circuit's registers, the circuit computes once, and the result
  is held in a register until the next call. The caller waits for the result of its own write (tens of microseconds at
  most in the circuit; a few milliseconds for the whole call on AtomVM).
- **Only the latest counts:** a value is something of which only its latest matters (a volume, a setting). A call made
  while the circuit computes waits for it; if several come, only the latest is computed. `f(v, wait: false)` writes
  and returns at once.
- **Before the first call:** the result is `initial:` (0 when not given): `definstance gain_hw(v :: u9), initial: 96`.
- **Wired:** inside a `definstance`, the expression that reads a value on the CPU is the wire to it. A function placed
  in another instance can take it as an argument, read when it takes each value (section 5):

  ```elixir
  definstance k_hw(k :: u8), initial: 1 do       # a value the CPU sets, given back as it is
    k
  end

  definstance many_hw(words) do
    words |> map(&scale(&1, k_hw(:value)))       # scale's k is k_hw's value
  end
  ```

  An instance of another module is written `Other.k_hw(:value)`; a pin's level, `EHLS.GPIO.read(:switch0)`.

## 3. What can become hardware

A circuit has a fixed size and its values are bits of fixed widths, so only part of Elixir can become a circuit. What
cannot stops the compile, with the file and the line.

**In a `defhls`:**

| Kind | What can be written |
|---|---|
| Types | `u1`..`u64` (unsigned), `s1`..`s64` (signed) and tuples of them; the argument and the result up to 64 bits |
| Expressions | `+ - *`, `&&& \|\|\| ^^^` (or `bxor/2`), shifts (by a constant or an unsigned value; `x <<< k` keeps every bit, as in Elixir, so it is up to `x`'s bits plus the largest amount `k`'s type allows: narrow `k` when that passes 64), comparisons, `and or not`, tuples, `signed(x, n)` / `unsigned(x, n)` |
| Choices | `if`, `case`, `cond`, several clauses with patterns and guards (the last one matching everything); a pattern may name a module attribute holding an integer, a boolean or a tuple of them (read when the module ends, as everywhere in a `defhls`) |
| Calls | other `defhls` of the module, or of another module of `use EHLS` (expanded where called) |
| Loops | `for k <- a..b, reduce:` with a fixed range (one circuit used again) and `Enum.reduce(a..b, ...)` (unrolled) |
| Tables | `Enum.at(@t, i)` (a list of integers in a module attribute) |
| State | the second argument, `f(x :: t, s :: u16) :: {t, u16}`, returning `{output, next_state}`: the function `Stream.transform/3` takes |
| An output list | none or one output for an input, `{[y], s}` / `{[], s}`, typed `{[t], u16}`; up to n, `{list(t, n), u16}`: `[a, b]`, `[h \| t]`, `a ++ b`, branches of different lengths (n up to 64, the elements one a clock). As with `Stream.transform/3`, the function returns a list and the stream carries its elements: a function of `{list(u16, 2), s}` makes a `stream(u16)`, `[a, b]` two elements of it |
| Tuples in the state | `{pos, hist} :: {u8, tuple(s16, 256)}`: `elem(hist, i)`, the next state with `put_elem(hist, i, v)`; registers, or with `memory: [:hist]` where it is placed the FPGA's memory |
| Levels | plain arguments besides the stream, given where the function is placed: an instance of levels, `k_hw(:value)`, a pin, an integer |

**What cannot:** division (`div`, `rem`, `/`), floats, lists (except an output list), maps, strings, atoms, functions of other modules (except
`Enum.reduce` over a range, and the defhls functions of another module of `use EHLS`), a function calling itself,
processes and messages. A state, a level or a memory is up to 32 bits.

**Another module's functions:** a defhls function of another module of `use EHLS` is used as one of this module:
called in a defhls (`Other.f(x)`), placed in a definstance (`transform(0, &Other.step/2)`, `map(&Other.f/1)`), or a
stream function of it piped into (`x |> Other.chain(k)`). All of that module's defhls functions are brought in as
written, with the values of the module attributes they read; a name defined in both modules (a defhls or a plain
function here), a name two such modules define differently, or an attribute of another value here, is a compile error.
A defhls name with `__` is kept for the circuits EHLS makes of a function. The other module is found when this one is compiled (Elixir's compiler compiles it first; a module defined inside this one may be too), by the name it has where the call is written.

**In a `definstance`:**

| Written | Means |
|---|---|
| `f(x :: t, ...)` as the head | an instance of values: the body one of the arguments, a tuple of them, or a call of a `defhls` |
| `f(x)` or `x \|> f()` | places a `defhls` function as it is; a stream function brings its whole pipe |
| `map(&f/1)`, `map(&f(&1, k_hw(:value)))` | in a pipe, places a function; its other arguments levels or integers |
| `transform(initial, &f/2)` | in a pipe, places a function with its second argument as the state; with `name: n` the CPU reads it |
| `{:ok, n} = EHLS.Agent.start_link(initial)`, `x \|> EHLS.Agent.get_and_update(n, &f/2)`, `x \|> EHLS.Agent.update(n, &f/2)` | one state for several lines, as `Agent` (section 8) |
| `chunk_every(n, k, :discard) \|> map(&f/1)` | a function of n elements, a chunk every k, as `Stream.chunk_every` (an FIR filter, say); `f(w :: tuple(t, n))` reads `elem(w, i)` |
| `run()` | ends a pipe kept for its state or its events, as `Stream.run` |
| `zip_with(a, b, &f/2)`, or `f(a, b)` with both streams | two streams into one function, one element of each (section 5) |
| `y = ...`, then `y` used twice | a stream named, and a fork (section 5) |
| `x \|> other_hw()` | another instance called: wired to it (section 5) |
| built-in blocks | `ticks(rate)` (a value at a steady rate), `hold(name)` (the latest value as a level), `run()` (takes and drops); the SoC backend's, so on a computer try them with `EHLS_SOC=litex`; a block package's circuits have those of the backend the package is for (`soc/0`) without it |
| devices | the board's parts: `i2s_out()`, `usb_bulk_in()`, `changes(pin, edge)`, `sample(pin)`, `pin_out(pin)`, ... |

The output of a function in the pipe and the input of the next one must agree in type; a narrowing that would change a
value stops the compile. The options are `initial:` (an instance of values), `buffer:` (how much gathers before the CPU
reads) and `overflow:` (what happens when it is full).

The rules in detail: `EHLS.defhls/2` (what a `defhls` can hold) and `EHLS.Pipeline` (what a `definstance` can place,
calling it from the CPU).

### Wiring signal levels on the FPGA

A level has a current value and no `valid` or `ready`. In a hardware
`definstance`, `input(:name)` and `output(:name)` connect declared endpoints.
A pipe between levels forms a combinational path, including through a
compatible scalar `defhls` or a pure named level instance in the same module.

```elixir
use EHLS, blocks: [{EHLS.GPIO, in: [src: "j5:0"], out: [dst: "j5:1"]}]

definstance loopback do
  input(:src) |> output(:dst)
end
```

With single-bit pins, `input([:a, :b])` returns a `u2` with `:a` at bit 0.
`output([:x, :y])` splits the word in the same order. A list may also hold endpoints wider than a bit,
each taking as many bits as it has. GPIO also accepts
`groups: [bus: [:a, :b]]` so the same input can be written as `input(:bus)`.

Use `reg(:sys, initial: 0)` for a register that updates every system clock. It returns to `initial:` while
its domain is in reset; with `reset: false` it stays outside the reset and keeps capturing, `initial:` being
only its value at power-on. In a domain with a reset, `reset: false` takes a value (an input, say), not a clocked
signal, whose availability starts again after each reset; in a domain without one every register is so already. Registers at the pads are often written so: the first clock out of reset then
already sees what the external device did in the last clock of the reset.
A physical GPIO input can change at any time relative to the system clock.
`input(:src) |> sync(:sys)` passes a single-bit level through two flip-flops
in series, both clocked by `:sys`. This reduces the risk of metastability
propagating to downstream logic. The result is a clocked `u1` in `:sys`, ready to connect to a clocked operation. To cross a multi-bit word coherently, use a protocol that transfers it as a word.

```elixir
definstance button_events do
  synced = input(:src) |> sync(:sys)
  sampled = ticks(1_000) |> sample(synced)
  changes(sampled, :both) |> EHLS.PubSub.broadcast(:button)
end
```

`sample` captures the level at each tick on the system clock and holds it
between ticks. `changes` uses the first available sample as a baseline and
turns later transitions into stream elements. A physical input must be
synchronized before edge detection. While the stream stalls, the offered
word stays stable and later edges are coalesced into the latest pending
level. The existing stream stages `sample(:src)` and
`pin_out(:dst)` retain their behavior.

<a id="fpga-connections"></a>

### Four kinds of FPGA connections

| Connection | When the receiver uses the value | Can the receiver stall it? | Example |
|---|---|---|---|
| Value | The current level is always readable | No handshake | Wire a GPIO level to an LED |
| Clocked signal | A value on every clock edge | No handshake | SPI state machine |
| FPGA event | A payload on each cycle with an occurrence | No handshake | A synchronized button's rising edge |
| Stream | An element transfers on an edge with both `valid` and `ready` high | Yes, using `ready` | USB or audio data |

### Clocked signals

`to_clocked(:sys)` treats a value already synchronized to `:sys` as a clocked signal. The signal passes through without an added register. A clocked signal carries a value every cycle and has no valid/ready handshake.

```elixir
defhls delay_bit(bit :: u1, previous :: u1) :: {u1, u1} do
  {previous, bit}
end

definstance clocked_gpio, on: :fpga do
  input(:src)
  |> sync(:sys)
  |> transform(0, &delay_bit/2, initial: 1)
  |> output(:dst)
end
```

`transform(state_initial, &step/2, initial: output_initial)` computes `{output, next_state}` in combinational logic and registers both on every clock edge. The output reset defaults to zero. In the example, the synchronized bit takes two edges to reach the output: one to enter the state and one to enter the output register. In a chain, each transform reads the previous stage's output from before the edge. `output/1` wires that result directly. Scalar and tuple inputs, state and outputs are supported.

With `output: :comb`, only the state is registered: the output is computed from the current input and the current state in the same cycle, as the function returns it (a Mealy machine). Use it when an output must answer an input without a clock of delay, such as releasing a bus in the cycle its other side takes it. When the input is always available (input endpoints and what is built from them, no `sync(:sys)` or `sample` waiting for startup), a field of the state returned as it is comes out of the state register itself, with no logic in between, so it can still be placed in an I/O register; an input that becomes available later puts a multiplexer for `initial:` in front of the output. In reset the state returns to its initial value and the output follows from it. Until the input is available (after `sync(:sys)`, say) the output is `initial:`.

```elixir
defhls step({dir, req} :: {u1, u1}, owned :: u1) :: {u1, u1} do
  drive = if owned == 1 and dir == 0, do: 1, else: 0
  {drive, if(dir == 1, do: 0, else: req ||| owned)}
end

input_pair |> transform(0, &step/2, output: :comb) |> output(:drive)
```

After each system reset is released, downstream operations that use startup availability wait for two system clock edges before consuming the output of `sync(:sys)`. `sample` makes its output available after the first tick that captures an available input. On a clocked signal, `reg(:sys)` and `transform` hold their initial values until they can capture the input and make their outputs available on that edge. This startup condition stays satisfied until reset. A plain value register still captures on every edge, and `output/1` always drives the current value, including the initial value.

With `reset: false` (`transform(init, &step/2, reset: false)`) the state, and the output register of a registered output, stay outside the domain's reset: `init` is only their value at power-on, and in reset the step goes on as outside it, as long as its input is available. With inputs that are always available (input endpoints and what is built from them) that is through reset too, so what a reset clears is written in the step, with the reset signal as an input: a circuit that clears some of its registers in reset and keeps the others, such as a frame counter that survives the reset of the sender, is one step function. An input that waits for startup (`sync(:sys)`, `sample`) is not available in reset and again until it settles: the state holds meanwhile, and an `output: :comb` output is `initial:`. It combines with `output: :comb` and `rom:`.

```elixir
defhls step({rst, tick} :: {u1, u1}, {busy, count} :: {u1, u16}) :: {u16, {u1, u16}} do
  # rst clears busy only; count runs on through it
  {count, {if(rst == 1, do: 0, else: busy ||| tick), count + tick}}
end

{input(:rst, clock: :ulpi), input(:tick, clock: :ulpi)}
|> to_clocked(:ulpi)
|> transform({0, 0}, &step/2, output: :comb, reset: false)
|> output(:count)
```

The state registers are not necessarily as wide as the declared types. The compiler analyses the step function: starting from the initial state, it finds the range of values each state field can take for any input, and narrows the register to the bits that range needs. A counter that loads `@reload` and counts down to zero, for example, takes the width of `@reload` even when declared `u32`. A field of which only the low bits are read, such as an address whose outputs carry only its low bits, narrows to the bits read. A field used in a comparison, or whose range cannot be established, keeps its declared width. The step's circuit, the input and output types and the behaviour seen from outside stay the same.

A setting fixed per build, such as the system clock frequency, is a constant to this analysis when it is an integer module attribute. Built again with another setting, the widths are computed again.

```elixir
@sys_clk String.to_integer(System.get_env("SYS_CLK", "50000000"))
@poll_reload div(@sys_clk, 200) - 1
```

`<circuit>.state.log` in `EHLS_OUT_DIR` gives each field's width and why (its range of values, the low bits read). To compare, build with `EHLS_NARROW_STATE=0` for the declared widths.

The [clocked SPI example](https://github.com/elixir-hls/elixir-hls/blob/main/examples/clocked_spi.ex) uses a clocked transform to drive GPIO directly. It sends the fixed byte `0xA6` MSB first in SPI mode 0. CS idles high, SCK idles low, and each bit takes two system clocks. Hold `start` high to request one transfer and bring it low to re-arm.

A step often returns part of its next state as its output, as `{{next_cs, next_sclk}, {next_cs, next_sclk, count}}`. Then the output register and the state register would hold the same bits. When the circuit is built, a flip-flop is shared by register bits that always hold the same value. Those bits have the same clock and the same update condition. Their initial values are equal, and their next values are the same bit. CIRCT's result tells which bits of the step's result are the same. This applies to every register of the wiring: `transform`, `reg`, events and samples. It also applies across different stages. A bit whose initial value differs keeps its own flip-flop, and `sync` and `cdc` synchronizers are never shared. Sharing is on by default. Turn it off with `config :elixir_hls, merge_registers: false` or `EHLS_MERGE_REGISTERS=0`. The circuit behaves the same either way, only the number of flip-flops differs.

### Converting to a value

`clocked |> to_value()` changes the connection kind from a clocked signal to a value for downstream operations. The same signal passes through with its startup availability and no added register. A subsequent `reg(:sys)` uses the ordinary value-register behavior. Use `synced |> to_value(on: ticks(1_000), initial: 0)` to capture on a tick and hold between captures. That form returns a value whether its source is a value or a clocked signal.

On a `:sys` signal, `sync(:sys) |> to_value() |> to_clocked(:sys)` has the same signal, latency, and startup behavior as `sync(:sys)` alone.

An FPGA stream can end in `words |> to_value(type: :u8, initial: 0)`. Declare a scalar type up to 32 bits or a tuple of such fields. The upstream element type must be known so the compiler can check that the value fits. The result drives the initial value at reset and then holds the most recently accepted element. Transfer happens on valid/ready. Pipeline reset restores the initial value.

### Converting a level to an event

Use `to_event(on: :change)` on a synchronized value or clocked signal to emit its new value when it changes. For a `u1` input, `:rising` and `:falling` select one edge. The first available input establishes the baseline. An event can occur on consecutive cycles and has no handshake. `to_value(initial: 0)` holds the latest event payload and drives the initial value before the first event.

```elixir
input(:src)
|> sync(:sys)
|> to_event(on: :change)
|> to_value(initial: 0)
|> output(:dst)
```

### Buffering events into a stream

Use `event |> to_stream(buffer: 16, overflow: :drop)` to enqueue event payloads in a FIFO. The stream uses valid/ready and delivers queued payloads in order. When the FIFO cannot accept an incoming event, that event is dropped. The pipeline reset clears the FIFO together with the stream links. Bind the resulting stream to a variable before passing it to a stage such as `zip`. Event payloads may be scalars up to 32 bits or tuples of such fields.

Use `clocked |> to_stream(when: &selected/1, buffer: 16, overflow: :drop)` to select cycles from a clocked signal. The local `defhls` predicate takes the payload type and returns `u1`. Once the input is available, every cycle with a result of `1` offers its payload to the same FIFO. Consecutive matching cycles can offer identical values.

<a id="stream-acceptance"></a>

### Observing accepted stream elements

Use `words |> to_clocked(:sys, type: :u8, initial: 0)` to feed a clocked `transform` whose step accepts `{valid, payload} :: {u1, u8}`. The bridge registers both fields together. When no element is accepted, valid is zero and the payload holds its most recent value. On reset, valid is zero and the payload returns to the initial value.

Use `words |> to_event(on: :accept, type: :u8)` for an event on every acceptance. Consecutive transfers with identical payloads each produce an event. Both conversions accept statically typed streams with scalar fields of up to 32 bits.

The example drives a GPIO group with the low two bits of the tick count. After startup the transform runs on every clock edge. It updates its state only when `valid` is high, so the pins hold their levels between ticks.

```elixir
defmodule ClockedCounter do
  use EHLS, blocks: [{EHLS.GPIO,
    out: [led0: "j5:0", led1: "j5:1"],
    groups: [leds: [:led0, :led1]]}]

  defhls low_bits(word :: u32) :: u2, do: word

  defhls step({valid, word} :: {u1, u2}, held :: u2) :: {u2, u2} do
    next = if valid == 1, do: word, else: held
    {next, next}
  end

  definstance counter, on: :fpga do
    ticks(1_000)
    |> map(&low_bits/1)
    |> to_clocked(:sys, type: :u2, initial: 0)
    |> transform(0, &step/2, initial: 0)
    |> output(:leds)
  end
end
```

### Tables in a clocked step

A clocked `transform` or a combinational `defhls` connection can read a table with `Enum.at(@t, i)`. The index wraps to the table's address bits and an index past the last entry reads 0, on the CPU as in the circuit. By default the table becomes logic, with one select per entry. For a large table such as an image, add `rom: [:art]` where the step is placed to put `@art` in block RAM:

```elixir
@external_resource "priv/panel_art.mem"
@art EHLS.Data.read!("priv/panel_art.mem", width: 32, depth: 600)

defhls draw(_tick :: u1, {pos, x} :: {u10, u9}) :: {u32, {u10, u9}} do
  {Enum.at(@art, pos), {pos + 1, x}}
end

definstance panel, on: :fpga do
  input(:tick) |> sync(:sys) |> transform({0, 0}, &draw/2, rom: [:art]) |> output(:word)
end
```

`EHLS.Data.read!` reads a file of hex words when the module compiles. A missing file, a token that is not a hex word, a word wider than `width:` bits, and a word count that differs from `depth:` all stop the build. A relative path is resolved from the project's root, the same as for `@external_resource`.

In block RAM, the step reads the table at one field of the state: in `Enum.at(@art, pos)`, `pos` is part of the state as the step receives it. A block RAM read takes its address at a clock edge, and the address register holds what the state field holds. The step therefore sees the same words at the same clocks as with the table in logic, and no stage is added. An index computed in the step, such as `Enum.at(@art, pos + 1)`, is a compile error: keep that index in the state instead. A table in block RAM has one read port, so all of its reads must use the same field. The backend emits the table as a synchronous-read memory with initial contents, the same form as LiteX's own memories, and the synthesis tool maps it to block RAM. Check the placement in the synthesis report.

### Memories in a clocked step

A clocked step can keep a buffer in its state as a tuple, `tuple(u8, 64)`, read with `elem` and written with `put_elem`. On the CPU it is a plain Elixir tuple. In the circuit it becomes registers by default. Add `memory: [:buf]` where the step is placed to put that part of the state in block RAM instead:

```elixir
defhls step(w :: {u1, u6, u8}, {pos, buf} :: {u6, tuple(u8, 64)}) :: {u8, {u6, tuple(u8, 64)}} do
  {we, wa, d} = w
  word = elem(buf, pos)
  buf2 = if we == 1, do: put_elem(buf, wa, d), else: buf
  {word, {pos + 1, buf2}}
end

definstance fifo, on: :fpga do
  # writes: a clocked {we, addr, data}
  writes |> transform({0, Tuple.duplicate(0, 64)}, &step/2, memory: [:buf], reset: false) |> output(:word)
end
```

A step with a tuple in its state takes its arguments as plain variables and matches them in the body. Reads follow the rule for tables in block RAM: the index is a field of the state as the step receives it. A step writes at most one word per clock, so each path through the step makes at most one `put_elem` on the memory, and every read sees the memory as it came in, as with a register. Give a written version a new name (`buf2`) that nothing else in the step uses, The next state is a tuple of its parts with each memory in its own place, `{word, {pos + 1, buf2}}`, written in the step's last expression or in variables and branches that it gives; such a variable is used for nothing else. The number of entries is a power of two, and the words are integers of one type. The initial state gives the memory's content at power-on, as `Tuple.duplicate(v, n)`, a literal tuple or an attribute. A reset of the domain does not clear it. Pair `memory:` with `reset: false` when the other parts of the state must not return to their initial values in a reset while the memory keeps what it holds.

#### A memory shared with the CPU

A block package written in elixir-hls (`circuits/0`) can give the CPU a memory that one of its clocked steps also uses, for packet buffers and the like. The package declares it in `endpoints/1`, with the side the CPU takes: `:w`, the CPU writes and the step reads; `:r`, the step writes and the CPU reads.

```elixir
def endpoints(_options),
  do: %{tx_buf: {:memory, :w, :u8, 512},
        rx_buf: {:memory, :r, :u8, 512, at: 0x800},
        start: {:register, :w, 1},
        done: {:register, :r, 1}}
```

In the package's circuits, the memory is a part of one step's state, named with `part: endpoint` in `memory:`. The step reads `tx` with `elem` only and writes `rx` with `put_elem` only. The part has the endpoint's type and depth and starts as zeros, the memory's content at power-on:

```elixir
{input(:start) |> cdc(:ulpi, mode: :bit), ...}
|> transform({0, ..., Tuple.duplicate(0, 512), Tuple.duplicate(0, 512)}, &xact/2,
             memory: [tx: :tx_buf, rx: :rx_buf])
```

The step can run in any domain; the memory has one port there and another in `:sys` for the CPU. On the CPU, the step is the same Elixir function: the tuple it is given holds what the CPU wrote. The CPU sees a memory as 32-bit words, with the elements packed little-endian. The memories sit in the package's Wishbone window `<gateware>_mem`. Each is at its `at:` offset. Without one, it goes at the lowest free offset aligned to its size, in order of name. Over the bus, a CPU write to a `:w` memory writes the whole word if any byte select is set, and nothing if none is. A memory has a power-of-two number of elements, at least two and at least one 32-bit word. A step that reads a shared memory waits for the memory's port to start: until the clock's first edge, an `output: :comb` output is its `initial:` value, and the step's state changes at the second edge at the earliest (later in a reset or while its input is not available). A word belongs to one side at a time, handed over through the package's registers. For example, the CPU writes `tx_buf` before it sets `start`, and reads `rx_buf` once `done` is set. If both sides use the same word at once, the result is undefined. Each memory is a part of exactly one step. Two steps, or none, stop `mix ehls.compile`.

The CPU's code uses a memory as the step does, as a tuple. A `defmem` function takes it as an argument `:: memory`, reads it with `elem` and writes it with `put_elem`:

```elixir
defmem fill(tx :: memory, pkt) :: memory do
  Enum.reduce(Enum.with_index(pkt), tx, fn {b, i}, tx -> put_elem(tx, i, b) end)
end

defmem take(rx :: memory, n) :: {memory, any} do
  {rx, for(i <- 0..(n - 1)//1, do: elem(rx, i))}
end

fill(EHLS.Memory.of(USBHost, :tx_buf), [0x2D, 0x00, 0x10])
{_rx, data} = take(EHLS.Memory.of(USBHost, :rx_buf), 3)
```

`EHLS.Memory.of(package, name)` is a handle to the memory and reads nothing. Given the handle, each `elem` reads one element of the memory and each `put_elem` writes it. Given a tuple, the function is the plain Elixir one, so a test can pass a tuple. Both give the same result because the function follows the rule a step's memory follows: `put_elem` makes a new version of the memory, and the version it came from is not used again (`tx = put_elem(tx, i, v)`). A version can be read, bound, given to another `defmem` function or to `Enum.reduce` as its accumulator, or given back in the result. `Enum.reduce` takes the `fn` (or `&`) written in the call, and goes over a list, a range, a map or a `MapSet`. The result type marks the memory places with `memory`. A `fn` or a capture `&` given to an `Enum` function that calls it at once, and a `for`, may read the versions around them. A new version is bound to a variable, written again by `put_elem`, given back as the function's value or passed on as above; it is not made inside another expression. A memory's name names only its versions, and the body calls no macro but those of Kernel, Bitwise and Integer. A `defmem` is the only clause of its function. Anything else stops the compile.

A handle is also checked when it is used. A handle belongs to the process that made it, and it must be the newest version of its memory: a handle that was given to a `put_elem`, or one from before another `EHLS.Memory.of`, raises `ArgumentError`. Use a memory from one process, as a tuple is a value of one process: versions are kept per process, so the handles two processes make to one memory are not compared, and what one writes the other reads. An index outside the memory raises `ArgumentError` as on a tuple; the memory also refuses what a tuple takes: a value outside its element type, a `put_elem` on an `:r` memory, and one memory given as two arguments.

### A package's sink and ports

A block package written in elixir-hls can also take an application's stream, and share levels with the application's circuits without the CPU. Both are declared in `endpoints/1`, which may depend on the package's options.

```elixir
def blocks, do: %{leds_out: {:sink, 1}}
def types, do: %{leds_out: {:u64, nil}}

def endpoints(options) do
  %{leds_out: {:sink, :u64}, start: {:port, :in, 1}, lamp: {:port, :out, 1}}
end
```

The application's pipeline ends in the sink, `... |> leds_out(1)`. The sink takes every value and holds the last one. The package's circuits read it with `input(:leds_out)`, a value in `:sys`. Until the first value after the SoC's reset it is the stage's argument, here `1`, and it is kept while the pipeline is stopped. At most one pipeline ends in a sink, and nothing comes after it; a sink no pipeline uses reads 0. Its type is an integer of up to 64 bits, or a tuple of fields of up to 32 bits. A tuple's initial value is 0, and `input` reads it as one level of its fields packed, the first in the low bits.

A port is one level in `:sys`. Its direction is the application's. On `:in`, the package's circuits drive it with `output(:start)` and the application's circuits read it with `input(:start)`; on `:out` it is the other way round, as `input(:start) |> output(:lamp)` in the application. One side drives a port, and it is 0 if nothing does. The reading side sees the value one cycle later: the port is registered there, so two ports driven from each other across the package's edge make no combinational loop. A touch switch of a panel is an `:in` port, its LED an `:out` one.

### A package's source that waits

A package's source (`{:source, type, buffer: n}` in `endpoints/1`) gives the application's pipeline what its circuits output to it, through a FIFO `n` deep. A word that comes while the FIFO is full is dropped. With `ready:` the source waits instead, as a receive path that may not lose a byte needs:

```elixir
def endpoints(_), do: %{iq: {:source, :u8, buffer: 1024, ready: :iq_ready}}
```

The circuits read `input(:iq_ready)`, which is 1 while the source takes a word. A word goes in only in a cycle where the circuits offer it and `iq_ready` is 1, so they hold the word until then: valid / ready, the valid as `when:`. `when:` takes a predicate of the output, or a `u1` signal of the same clock, such as a valid beside the data:

```elixir
clock_domain(:ulpi, clock: :ulpi_clk)
offer = input(:iq_ready, clock: :ulpi) |> to_clocked(:ulpi) |> transform(initial, &engine/2, output: :comb)
offer |> data() |> output(:iq, when: offer |> valid())
```

The definstance that outputs to the source reads `ready`, in the domain of the output, and offers a clocked signal with `when:` (an event is gone the next cycle, it cannot wait). The output may be in another clock domain than `:sys`; the source's FIFO then crosses to `:sys`. While the pipeline that takes the source is stopped, or when no pipeline does, the source takes every word and drops it, so the circuits never stand still for a stopped application. One pipeline takes a source that waits. A stream to the CPU from it needs no `overflow: :drop`.

A FIFO that crosses clocks has no reset. After a stop of the pipeline it takes no words once the stop reaches the circuits' clock, and it is emptied; the stop is through (the next start waits for it) once it is empty, and the start after a reset of `:sys` begins only then too, so the stream gives only words offered after its start (a start after a stop that timed out does not empty the pipeline's links). The start reaches the circuits' clock a few of its cycles later; the words offered before that are dropped as while stopped. This needs the circuits' clock running. While the circuits' domain is in reset, `ready` is 0 and nothing goes in, so a step that keeps its state through the reset (`reset: false`) holds its word; the words already taken stay. (A source no pipeline takes keeps `ready` at 1: every word dropped, in a reset too.)

### Wires between a package's circuits

A package's circuits can be several definstances joined by wires, as Verilog modules are joined by nets: `{:wire, width}` in `endpoints/1`, 1 to 64 bits. One definstance drives a wire with `output(name)`, others read it with `input(name, clock: c)` (`input(name)` in `:sys`), in the same cycle: nothing is put between them. Only the package's own circuits see its wires.

```elixir
def endpoints(_), do: %{k: {:wire, 8}, ack: {:wire, 1}, seen: {:wire, 8}}

# (in the package's circuits)
defhls ask(ack :: u1, k :: u8) :: {u8, u8} do
  if ack == 1, do: {k, k + 1}, else: {k, k}
end

defhls answer(k :: u8, seen :: u8) :: {{u1, u8}, u8} do
  if k != seen, do: {{1, seen}, k}, else: {{0, seen}, k}
end

definstance asker, on: :fpga do
  input(:ack) |> to_clocked(:sys) |> transform(0, &ask/2, output: :comb) |> output(:k)
end

definstance answerer, on: :fpga do
  input(:k) |> to_clocked(:sys) |> transform(255, &answer/2) |> output([:ack, :seen])
end
```

Here `k` comes from the asker's state in the same cycle, and `ack` is 1 in the cycle after the answerer sees a new `k`: `k` goes 0, 0, 1, 1, 2, ... from the reset.

The driver gives a signal synchronous to its clock: a step's output, a synchronized pin, another wire (`to_clocked` takes the same). Its readers are on the same clock: in each definstance a domain whose `clock:` is the same pin (their resets may differ). A wire is no clock or reset of a domain. A wire read by a circuit is driven by one, and a wire nobody reads is allowed.

A loop through wires needs a register in it, judged by the steps' logic: a field of an `output: :comb` step's output follows its input in the same cycle only if the function computes it from the input. Above, `ask/2` returns `k` from its state in both branches, so the answerer may take `output: :comb` too. With `ask_now/2`, whose output is the new count (`if ack == 1, do: {k + 1, k + 1}, else: {k, k}`), and both with `output: :comb`, the build stops: `the wires ack -> k -> ack of ... make a loop in one cycle`. A function of several wires follows those its logic computes each field from, as a step does. The check goes by wires and fields, not bits: a field computed from some bits of a wider one follows all of it, and a wire follows every wire any of its bits comes from. Where that makes a loop the bits do not, split the wire into wires of their own.

### A package's pins

A package written in elixir-hls has its own pins, for a chip on the board that its circuits talk to directly: `endpoints/1` declares them, and its circuits read and drive them. Only the package's own circuits see them.

```elixir
def endpoints(_) do
  %{ulpi_clk: {:clock, "j4:7", 16.667},
    dir: {:pins, :in, "j4:5", timing: [clock: :ulpi_clk, min: 1.5, max: 5.5]},
    stp: {:pins, :out, "j4:0", timing: [clock: :ulpi_clk, setup: 5.5, hold: 0.5]},
    data: {:bus, ["j5:0", "j5:1", "j5:2", "j5:3", "j5:4", "j5:5", "j5:6", "j5:7"], enable: :data_oe,
           timing: [clock: :ulpi_clk, min: 1.5, max: 5.5, setup: 5.5, hold: 0.5]}}
end
```

* `{:pins, :in | :out, pins, opts}`: one pin or a list (a level of their bits, the first the lowest). The circuits read an input with `input(name, clock: c)` and drive an output with `output(name)`; an output no circuit drives is 0. Options: `io_standard:` (`"LVCMOS33"` by default), an input's `pull:` (`:up`, `:down`, `:none`) and `timing:`.
* `{:bus, pins, enable: e}` (and the options): pins both ways. `input(name, clock: c)` reads the pins; `output(name)` gives the data, and `output(e)`, an endpoint of one bit the bus declares, its enable: the pins are driven with the data while it is 1 and let go while it is 0 (it is an input while no circuit drives it). The two are ends of their own, so a step can let go of the bus in the cycle the other side asks for it (as a ULPI link does on `dir`).
* `{:clock, pin, period_ns}`: a clock from the pin, for `clock_domain(:ulpi, clock: :ulpi_clk)`. The SoC backend constrains its period and makes it asynchronous to the other clocks: the circuits cross from its domain with `cdc`. A clock pin is no level, and other pins are no clock.

`timing:` says when the chip's pins change, against a clock pin of the package, in ns: for an input the window after the clock's edge in which it arrives (`min:` / `max:`, the chip's clock-to-output and the board's skew), for an output the setup and hold time the chip needs (`setup:` / `hold:`). The SoC backend turns them into the I/O constraints of the build and puts those paths in the timing report (with elixir-hls' Gowin device backend, which writes them into the build's SDC and there checks that no other port takes a pad's ball and no clock the toolchain knows has a clock pin's name; SDC lines a board writes itself it does not read), so the report shows whether the pads meet the chip. A pin with `timing:` is read and driven in the domain of that clock, in the same cycle when the protocol needs it (a pin to a register or to another pin, the paths the timing report checks against the chip's). Taken straight into `cdc`, it is synchronized as an asynchronous input, and its `timing:` constrains nothing.

### A package's Verilog modules

Some parts of a chip only its primitives can do: a PLL, a serializer at 1 Gbps, a differential input buffer. A package
writes those in Verilog and places them beside its circuits with `verilog/1`, as a Verilog designer instantiates a
vendor primitive in a top module. The module's ports go to the package's endpoints: wires to and from its circuits,
pads it alone uses, a clock it drives, and the board's clock.

```elixir
def endpoints(_) do
  %{bclk: {:clock, :module, 16.667},
    dx: {:pads, [p: "j4:0", n: "j4:4"], io_standard: "LVCMOS33D", drive: 8, diff_termination: :off},
    rx: {:wire, 8},
    tx: {:wire, 8}}
end

def verilog(_) do
  %{phy: %{module: "my_phy", sources: [Path.expand("../gateware/my_phy.v", __DIR__)],
           ports: %{clk_ref: {:in, {:clock, :board, 50_000_000}}, clk_out: {:out, :bclk},
                    rx_data: {:out, :rx, clock: :bclk}, tx_data: {:in, :tx},
                    dx_p: {:inout, {:pads, :dx, :p}}, dx_n: {:inout, {:pads, :dx, :n}}},
           sdc: ["create_clock -name phy_clk -period 16.667 [get_pins {{instance}/u_div/CLKOUT}]"]}}
end
```

* `{:pads, pins, opts}`: pins handed to a module port as they are; the module has their I/O buffers. A keyword list
  of pins is one resource's subsignals, a differential pair. Besides `io_standard:` and `pull:`, `drive:` (mA),
  `vccio:` and `diff_termination: :off`, which the device backend turns into its own constraints (Gowin's
  `DIFF_RESISTOR=OFF` only on balls of banks that have the termination). The circuits do not read or drive them.
* `{:clock, :module, period_ns}`: a clock a module port drives (`{:out, :bclk}`), for `clock_domain(:b, clock:
  :bclk)`, asynchronous to the other clocks. Its constraint is the module's: its `sdc:` lines, `{instance}` standing
  for the module's instance in the Verilog (`<gateware>_<name>`).
* A wire the module drives names the clock it changes on (`{:out, :rx, clock: :bclk}`): the circuits read it in that
  domain, as a wire a circuit drives. A wire it reads is driven by a circuit. Its outputs are taken as registered.
* `{:in, {:clock, :board, hz}}` is the board's clock (the platform's default clock), checked to be `hz`; `mix
  ehls.verilog --soc` makes it a top port `board_clk`, with the modules' sources in `sources.txt`.

### Tuple wiring and clock domains

A clocked `transform` and a combinational `defhls` connection can carry nonempty tuples, including nested tuples. Initial state and output literals follow the declared shape. An explicit zero also clears every field. Grouped GPIO outputs pack the first field into the least-significant bits, then pack each remaining field in order. For stream conversions, each scalar field is at most 32 bits. Declare a tuple stream type with, for example, `type: {:u8, :s16}`.

Writing `{a, b}` (or `{a, b, c, ...}`, nested as needed) in a hardware `definstance` puts values of one clock domain side by side in a tuple, the first field in the least-significant bits. The tuple is clocked when every field is clocked in the same domain, and available when every field is. An integer that never changes is a level written with its type, as in a `defhls` head: `7500 :: u16`, `{0, 0} :: {u1, u7}`, `@cycle :: u16`. A constant (such an integer, a function of constants, a tuple of them) is in every domain: a field of a tuple of any domain's signals, changing neither the tuple's clock nor its availability; `to_clocked(:dev)` or `reg(:dev)` of one is in `:dev`; it drives a pin or a wire read on any clock, and serves as `when:`. It crosses nothing: `cdc` of a constant is an error. A value that does not fit its type is an error. Bound to a name, `cycle = 7500 :: u16` (Elixir reads it as `(cycle = 7500) :: u16`, the wiring as the constant bound); before a pipe, in parentheses: `(7500 :: u16) |> widen()`. A step of several inputs takes them this way, matched by a tuple pattern:

```elixir
{{input(:dir, clock: :ulpi), input(:nxt, clock: :ulpi), input(:data, clock: :ulpi)},
 {input(:tx_valid, clock: :ulpi), input(:tx_data, clock: :ulpi)}}
|> to_clocked(:ulpi)
|> transform(initial, &link/2, output: :comb)
|> output([:data_o, :data_oe, :tx_ack])
```

A tuple given to a list with endpoints wider than a bit is checked field by field: each top-level field (or each scalar) must be as wide as its endpoint. Over single-bit pins a tuple spreads by its packed bits, as over a group. No endpoint may be driven twice, also through a group in the list. Fields from different domains stop the compile; cross them with `cdc` first.

An event in the same domain can become a clocked pair with `event |> to_clocked(:sys, initial: 0)`. Its payload type comes from the event.

<a id="cdc-board"></a>

#### Wiring and constraining an external clock

```elixir
defmodule ExternalCapture do
  use EHLS, blocks: [{EHLS.GPIO,
    in: [aux_clk: "j5:0", aux_reset: "j5:1", d0: "j5:2", d1: "j5:3"],
    out: [q0: "j5:4", q1: "j5:5"],
    groups: [aux_data: [:d0, :d1], captured: [:q0, :q1]]}]

  definstance capture, on: :fpga do
    clock_domain(:aux, clock: :aux_clk, reset: :aux_reset)

    input(:aux_data, clock: :aux)
    |> to_clocked(:aux)
    |> cdc(:sys, mode: :snapshot)
    |> output(:captured)
  end
end
```

`clock_domain` declares a clock within the enclosing `definstance`: `clock:` is a single-bit input endpoint, and so is `reset:`, which is optional. The reset is active high. An input is taken as it comes and must be synchronous to its domain. A level of `:sys` (a register the CPU writes, a package's sink or port; not a `written:` event, a pulse) is synchronized for it, together with the SoC's reset, by the platform's reset synchronizer (LiteX's `AsyncResetSynchronizer`): released on the domain's own clock a few edges later (two on Gowin). Where the platform's lowering asserts it at once (Gowin's), the domain is in reset from the first edge of its clock even when that clock was stopped meanwhile (a device that stops its clock while the CPU holds it in reset); a platform without that lowering cannot build such a domain. A domain without a reset (`clock_domain(:aux, clock: :aux_clk)`) suits one that only has, say, a memory port or pad registers: its registers and the state of its `transform`s only have their power-on values, as with `reset: false` (and `reset: true` there is an error). `reset(:aux)` reads a domain's reset as a level of one bit in that domain, 1 while the domain is in reset, as the domain has it (synchronized with the SoC's reset, for a level of `:sys`): a step with `reset: false` that keeps some of its state through a reset can clear the rest itself, `{input(:tick, clock: :aux), reset(:aux)} |> to_clocked(:aux) |> transform(0, &step/2, reset: false)`. The state takes the level at its clock's edges, as any input, when the step's inputs are available in reset (an input waiting for its startup, a `cdc`'s for one, holds the step, its `output: :comb` output at its `initial:` value; otherwise that output follows the level at once): a reset that comes and goes while the clock is stopped clears nothing (a domain reset by a level of `:sys` is held in reset until its clock is back). A reset from a level of `:sys` is asserted at once, at any time against the domain's clock, and released on it: at the edge it arrives near, a step with `reset: false` may take its next state from either side of it, field by field, as the hand-written partial resets on such a synchronizer do. From the second edge in reset on, every field is cleared together. `reset(:sys)` is the SoC's reset; a domain without a reset has none to read. A snapshot or an event FIFO (`cdc` with `mode: :snapshot` or `:fifo`) needs both its domains with a reset or both without, as its two sides are reset together (below); `mode: :bit` crosses between any two. Using `input(..., clock: :aux)` declares that the input meets that domain's timing. For `:sys`, the port provider must already declare the input synchronous, or the wiring must use `sync(:sys)`. Set clock and I/O timing constraints for the wiring in the board project (a package's own pins carry them: see A package's pins).

The pin assignments are examples. Check the board schematic and place `aux_clk` on a suitable clock input. This SDC illustrates a 50 MHz clock and an input arrival window of 1–4 ns at the FPGA. Use the generated top-level port names and derive the delay bounds from the external device and board delays. In the post-route report, verify clock recognition and setup and hold timing at the external inputs. Apply the board toolchain's CDC constraints, including the requirements for Gray-coded FIFO signals.

```tcl
create_clock -name aux_external -period 20.000 [get_ports {ehls_gpio_aux_clk}]
set aux_inputs [get_ports {ehls_gpio_d0 ehls_gpio_d1 ehls_gpio_aux_reset}]
set_input_delay -clock aux_external -min 1.000 $aux_inputs
set_input_delay -clock aux_external -max 4.000 $aux_inputs
```

| What to cross | Operation | Transfer behavior |
|---|---|---|
| A stable bit | `cdc(:sys, mode: :bit)` | Two flip-flops synchronize the level. Short pulses can be missed. |
| A multi-bit snapshot | `cdc(:sys, mode: :snapshot)` | The bits stay together. One word per handshake round trip (about three clocks of each side), source cycles in between are skipped. |
| Ordered events | `cdc(:sys, mode: :fifo, buffer: 4, overflow: :drop)` | Queued events retain their order. A new event is dropped when the queue is full. |
| A value between related clocks | `cdc(:h, mode: :related)` | One register in the receiving domain, no synchronizer: the receiver holds, at each of its edges, what the source register held just before it. Only between domains of related clocks (below). |

Related clocks come from one source with their edges coinciding and an integer ratio of periods: a PLL's outputs, a
divider's. A package declares them where it declares its module's clocks, `fclk: {:clock, :module, 8.333}, hclk:
{:clock, :module, 16.667, related: :fclk}` (one names the other, which names none itself; several may name the same
one, and are then related to each other too), and
its module's `sdc:` times the two together (one group, with what only the module knows, such as the skew between its
dividers). Between their domains a register crosses as one register, as hand-written RTL does with clocks of one
PLL. The path into that register is timed as any path between the two clocks (through logic before it as within one
domain); keeping it within the faster clock's period (a value the slower side reads updated only in the faster cycle
before the slower edge, say) is the design's, as in RTL, and static timing checks it.

The event FIFO capacity must be a power of two and at least two entries. A snapshot takes no queue: the sending side holds a word until the receiver has taken it, a toggle synchronized each way (registers about twice the word's width, the only memory). With `:snapshot` or `:fifo` between two domains with a reset, the crossing is emptied whenever either domain is reset: each of its sides is reset at once (the platform's reset synchronizer, as for a domain reset by a level of `:sys`) and let go on its own clock a few edges after both domains are out of reset, once the other side has been reset on its clock too: while one clock is stopped, the other side waits in reset until it is back. So the two domains may reset apart. What was on its way is lost (a word the receiver took before the reset is still delivered, unless the receiver's domain is reset too; one offered while the crossing's write side is still in reset is dropped), the receiver takes only words written after the reset, and a receiver not reset itself keeps its last value (between two domains without a reset, the crossing is never reset). FPGA stream pipelines run on `:sys`. Cross events from other domains to `:sys` before using `to_stream`.

A command from the CPU to a circuit on another clock is one event: the register's value together with its
`written:` pulse (EHLS.Blocks `endpoints/1`) changes at each write (to `{1, cmd}`, then back to `{0, cmd}`), and
the event carries both, so the circuit takes the command whole. Its answer comes back the same way: the circuit
holds its last answer and puts a count in it, so that two equal answers are still two changes. The FIFOs drop
when full, so the CPU sends one command at a time and waits for its answer (the count moved on) before the next:
then neither FIFO holds more than two entries.

```elixir
{input(:xfer_go), input(:xfer_cmd)}           # written: pulse and the register, in :sys
|> to_clocked(:sys)
|> to_event(on: :change)                      # each write: {1, cmd}, then {0, cmd}
|> cdc(:ulpi, mode: :fifo, buffer: 4, overflow: :drop)
|> to_clocked(:ulpi, initial: 0)              # {occurs, {go, cmd}}: a command where occurs and go are 1
|> transform({0, 0}, &engine/2)            # {count, last answer}
|> to_event(on: :change)
|> cdc(:sys, mode: :fifo, buffer: 4, overflow: :drop)
|> to_value(initial: 0)
|> output(:xfer_stat)                         # a register the CPU reads
```

A word the circuit keeps (a counter, a status) crosses as a snapshot, a single status bit with `mode: :bit`.

## 4. Streams

When values come one after another (sound samples, a sensor read at a steady rate, data from USB), the circuit takes
them as a stream: each value goes through the function in turn, and the next one comes in while the one before is
still computing. An instance's argument without a type is a stream, and `map(&f/1)` takes each value through `f`:

```elixir
definstance many_hw(words) do
  words |> map(&larger_plus_one/1)
end

many_hw([0x0002_0005, 1, 0x0001_0000])     # [16, 4, 4]: a list in, a list out
```

A placed function takes a stream and gives a stream, so between functions joined with the pipe there is a stream as
well.

An element of a stream is one value, or a tuple of values. To carry several values together as one element (the left
and right of stereo, say), make them a tuple: its values move in the same clock, and the function taking it gets them
all in one call.

To keep a value from one input to the next, place a function of the element and a state, which returns
`{output, next_state}`, with `transform(initial, &f/2)` instead of `map`, as with `Stream.transform/3`; the state sits in
the circuit's registers. The function itself holds nothing: on the CPU it is a plain function.

`ticks(1000)`, a built-in block, gives a count 0, 1, 2, ... (a `u32`) 1,000 times a second; a stream can start from it
or from the board's devices instead of from the CPU:

```elixir
definstance counter do
  ticks(1000) |> map(&larger_plus_one/1)
end
```

A pipe of functions can have a name of its own: a `defhls` taking a stream (a stream function). On the CPU it takes a
list and gives a list, so an ordinary test checks what it computes without making a circuit:

```elixir
defhls larger_plus_ones(x :: stream(u32)) :: stream(u32) do
  x |> map(&larger/1) |> map(&plus_one/1)
end

test "larger_plus_ones" do
  assert larger_plus_ones([0x0002_0005, 1]) == [16, 4]
end
```

## 5. Joining, forking, instances in instances

**Two streams into one function:** `zip_with(a, b, &f/2)` takes one element of each, together, as Elixir's
`Enum.zip_with` does. `f(a, b)` with both arguments streams is the same, and so is `a |> f(b)`:

```elixir
defhls mix(a :: s16, b :: s16) :: s17 do
  a + b
end

definstance mixer(left, right) do
  zip_with(left, right, &mix/2) |> map(&half/1)
end

mixer([1, 2, 3], [10, 20, 30])             # two lists in, one out
```

A join can be anywhere in the body, and its streams can come from arguments, from sources, or from other joins.

**One stream used twice:** `y = ...` names a stream, and a name used twice is a fork: every element goes to each
branch. Only the last expression goes to the CPU; one before it ends in something taking the stream away (a sink):

```elixir
definstance tapped(x) do
  y = x |> map(&smooth/1)
  y |> map(&low16/1) |> hold(:last)        # one branch into a sink
  y |> map(&scale(&1, 3))                  # the other, the instance's output
end
```

**An instance called inside an instance:** an instance exists once, so calling it in another wires to it: the stream
before goes into its input and its output comes out there, and neither is a CPU end. An instance of another
module is written `Other.fir_hw()`:

```elixir
definstance player(samples) do
  samples |> map(&gain/1) |> fir_hw() |> map(&clip/1)
end
```

## 6. How a stream flows

At most one element moves per clock, over a link as wide as the element's type. Two signals hand an element over: "I
have one" (valid) from the sender and "I can take it" (ready) from the receiver, and an element moves only in a clock
with both.

The main difference from Erlang processes is that **room is bounded**. A mailbox grows when its reader is slow; between
functions in the pipe there are registers for a few elements. When they fill up, the function before drops its ready,
and the one before that stops too, all the way to the source. This is back-pressure.

Some things follow:

- **The slowest one sets the pace.** With a function taking 100 clocks per element, everything before it moves one
  element per 100 clocks.
- **A join waits for both, a fork for all branches.** A join moves on when each of its streams has an element; a fork
  moves on when every branch has taken the element, so a slow branch holds the others back.
- **Some sources can wait and some cannot.** `ticks` holds its next value until it is taken. `usb_bulk_in()` and
  `changes(...)` take what comes from outside and cannot wait: what comes while they stand still is lost.
- **Between a part that cannot wait and a slow one, `latest(n)`.** A frame is `n` elements. The block keeps the frame
  being written, the last complete one and the one being read: it never makes the part before it wait, and the part
  after it gets whole frames, the newest complete one each time it has finished the one before (a frame complete while
  another waits replaces it). An FFT behind `usb_bulk_in()` and a display drawing at its own pace are joined so:
  `... |> latest(480) |> map(&draw/1) |> lcd_ops()`. On the CPU every element passes; in the circuit which frames go
  out depends on time.

## 7. Talking to the CPU

Three kinds of things cross between the CPU and the FPGA. The test: **does overwriting hurt?**

| Kind | Examples | Written |
|---|---|---|
| value (level: only the latest matters) | volume, a kernel's state, a switch's position | `gain_hw(16)`, `gain_hw(:value)`, `radio(:state, :level)`, `EHLS.GPIO.read(:button0)` |
| PubSub message | a button pressed | `EHLS.PubSub.broadcast(:presses)` in an instance, messages of `EHLS.PubSub.subscribe(:presses)` (section 8) |
| stream (every value, in order) | sound, IQ | an instance's arguments without a type, and its result |

CPU-facing PubSub messages are published from an FPGA stream. To publish occurrences generated by FPGA-local `to_event`, buffer them with `to_stream` before ending the stream with `broadcast(topic)` (`EHLS.PubSub`). [Four kinds of FPGA connections](#fpga-connections)

Streams go through an instance's arguments without a type and its result. Each gets a DMA engine.

```elixir
out = many_hw([0x0002_0005, 1])           # gives, and takes the result
```

To give a stream from the CPU, give a list of its elements: a list of values when an element is one value, a list of
tuples when it is a tuple. A binary with the values packed left to right can be given instead. The result comes back in
the form given, or as `as: :list` or `as: :binary` says. A list is packed into a binary by the CPU before the DMA, and
unpacked after; a binary needs neither, so it is faster. An instance of two streams takes two lists, `mixer(l, r)`.

During a call only the calling process waits. It is a `receive`, so the other processes keep running. To go on without
waiting, call with messages (as with an `active: :once` socket). There are calls that only give or only take as well;
all of them are in `EHLS.Pipeline`.

One element at a time, as it comes (a key pressed, a reading taken), goes in without the DMA:

```elixir
many_hw(:send, :words, 0x0002_0005)       # :ok, or {:error, :full}: the input holds 8 elements
```

It joins the stream with what the DMA brings, each element whole. Read the results with `many_hw(:out, n)`: a call that
gives and takes counts only its own elements.

## 8. Events

An event is something rare of which each one matters. An instance publishes events under a topic (an atom), as
`Phoenix.PubSub` does: each value that goes into `EHLS.PubSub.broadcast(topic)` is one event. A process receives them with
`EHLS.PubSub.subscribe(topic)`, as messages `{topic, value}`:

```elixir
definstance presses do
  changes(:button0, :rising) |> transform(0, &count/2) |> EHLS.PubSub.broadcast(:presses)
end

EHLS.PubSub.subscribe(:presses)                   # in a GenServer's init/1, say

def handle_info({:presses, n}, st), do: ...
```

- **Unlike a stream,** the publisher does not know who receives and never waits. It has a small room of its own, and an
  event that does not fit is counted and dropped. Any number of processes can subscribe (up to 4 at once today), and
  each gets every event, from its subscription on.
- **In another instance,** `EHLS.PubSub.subscribe(topic)` is a source of the topic's events, so a circuit can act on them without the
  CPU: `EHLS.PubSub.subscribe(:presses) |> map(&dbl/1) |> EHLS.PubSub.broadcast(:doubled)`.
- **A value's changes as events:** `changes(k_hw(:value))` gives the new value each time an instance of values changes,
  and `filter(&f/1)` keeps those for which `f` gives non-zero, as `Enum.filter`:

  ```elixir
  definstance watcher do
    y = changes(k_hw(:value))
    y |> EHLS.PubSub.broadcast(:k)                     # every change
    y |> filter(&big?/1) |> EHLS.PubSub.broadcast(:big)  # only the large ones
  end
  ```

A topic's events are one value of up to 32 bits each. They go through one queue in the FPGA, in the order they came; one
interrupt hands them to the CPU, which sends the messages. Events are made in the FPGA: an instance on the CPU (section
10) does not publish them yet. `EHLS.PubSub.unsubscribe(topic)` ends a process's messages; `EHLS.PubSub.subscribe/2`
also takes `active: :once` (or n) and `timestamps: true`, as a socket.

**One state for several lines: an agent.** A function placed with `transform` has a state of its own. When several
kinds of elements update one state (a value set from one place and counted on from another, events of two topics into
one count), the state is an agent, written as Elixir's `Agent`:

```elixir
definstance panel do
  {:ok, n} = EHLS.Agent.start_link(0, name: MyApp.Count)
  changes(k_hw(:value)) |> EHLS.Agent.update(n, &set_n/2)                   # the state only
  ticks(200) |> EHLS.Agent.get_and_update(n, &inc_n/2) |> EHLS.PubSub.broadcast(:count)
end

EHLS.Agent.get(MyApp.Count, & &1)                  # the state, from the CPU (an agent with a name)
```

Its functions take the state in turn, one element at a time, each seeing what the one before left. Called as functions,
on the CPU, they are `Agent`'s, on a real agent.

**An instance as a GenServer.** `EHLS.Server` owns an instance in a supervision tree: it starts it with the application,
calls it for its callers in turn, and hands a topic's events on to any number of processes
(`{EHLS.Server, instance: {MyApp, :panel}, name: Panel, topics: [:count]}`, then `EHLS.Server.call(Panel, [:get, :n])`).

## 9. The circuit runs from reset

A circuit is always running, so data flows before the CPU reads.

```elixir
definstance logger, buffer: 1024 do
  ticks(1000) |> map(&larger_plus_one/1)
end
```

So `logger(:out, n)` gives **what has gathered, oldest first, not what comes after the call**. `buffer:` (in elements)
says how much gathers. When it is full, by default (`overflow: :wait`) the stream stands still and nothing is lost;
with `overflow: :drop` the stream goes on and new values are lost. A stream to the CPU from a source that cannot wait
needs `:drop` written out.

For fresh data, or to begin from the initial state, stop and start:

```elixir
logger(:stop)      # cancels transfers, drops what the links and the buffer hold
logger(:start)     # runs from the initial state
```

An instance of values stopped keeps its last result; `:start` takes it back to `initial:`. An application replaced
without resetting the FPGA finds the circuits still running, with their previous state and values; if that matters, the
application calls these two when it starts.

## 10. The FPGA or the CPU

`definstance` places a function where it runs best: in the FPGA when there is one, and on the CPU when there is none. So
the same application runs on a board and, for its tests, on a computer.

- **With an FPGA** (the board's scripts, or `mix ehls.compile` and `mix ehls.sim`, which make the circuits), an
  instance is a circuit.
- **Without one** (`mix test`, `iex -S mix` on a computer), an instance is a process that keeps what the circuit would
  keep, started at its first call. It takes the same calls (`f(list)`, `f(binary)`, `:start`, `:stop`, `:value`,
  `:state`, `:out`, `:request`) and gives the same results, as the `defhls` functions are the same.
- **Said explicitly,** with `on:` on the instance (`definstance radio(iq), on: :fpga do`), or for the whole application
  with `config :elixir_hls, placement: :cpu | :fpga` (or `EHLS_PLACEMENT`). What is said comes first.

One function of an instance in the FPGA can run on the CPU instead, as its C (`mix ehls.compile --target cpu` makes it
from the `defhls`):

```elixir
definstance radio, overflow: :drop, buffer: 512 do
  usb_bulk_in() |> map(&demod/1) |> transform(0, &level/2, on: :cpu) |> i2s_out()
end

radio(:cpu_start, batch: 8192)             # the process that takes the stream through the CPU
```

The instance is cut there into two circuits, `radio__pre` and `radio__post`, with a stream to the CPU and one back, and
a process in between takes each batch through the function. It suits a function too large for the FPGA, not one that
must keep a tight pace: AtomVM runs one process at a time, so a batch can come tens of milliseconds late, and the
circuits on either side must hold that much (`buffer:`, a sink that waits). `radio(:cpu_stats, pid)` tells whether the
CPU keeps up. The details: `EHLS.Pipeline`, "Placement".

On the CPU, code runs as Elixir or as C written from it: `config :elixir_hls, cpu: :nif | :beam` (or `EHLS_CPU`)
chooses for the whole application, `on: :nif` / `on: :beam` for one instance. Where no runtime has the NIFs (`mix
test`), `:nif` runs as Elixir.

A module of ordinary Elixir, not only a `defhls`, can run as C too. `use EHLS, on: :nif` on a `GenServer` makes its
callbacks, and what they call within the build, C written from the module's compiled code; what must stay in the BEAM
(Elixir's and OTP's own modules, a `receive`, ...) is called out as Elixir and the C goes on with its result. The
Elixir stays the definition, and `mix test` runs it as written.

```elixir
defmodule MyApp.Driver do
  use GenServer
  use EHLS, on: :nif, slice_ms: 5

  @impl true
  def handle_call({:get, k}, _from, s), do: {:reply, Map.get(s, k), s}
end
```

The C gives the VM back to its other processes after a slice: the module's `slice_ms:`, else 2 ms. A call shorter than its slice is never cut, so the slice is how long the
other processes may wait. A server declared `direct: true` is called from another placed module's C without a message.
The details: `EHLS.NIF.Module`.

## 11. Easy mistakes

- **A forgotten sink:** a pipe that ends in a stream is taken as a stream back to the CPU, as a function's last
  expression is its result. Nobody reads it, so it soon stops. `mix ehls.compile` lists the CPU ends, which shows it. To
  read only state, end with `run()`.
- **What `:ok` means:** a call that only gives returns `:ok` once the memory has been read. Sound still has to come out.
- **Calling in sequence:** a large input given by a call that only gives, then a call that only takes, stands still:
  nobody reads the output, so the input stops, and the call times out. Use a call that gives and takes, or messages.
- **`wait: false`, then `:value`:** `:value` may still be the previous result, as the circuit has not finished; a call
  that waits gives the result of its own write.
- **A value changing in the middle of a stream:** a function wired to a value reads it at each element, so a change
  takes effect from the next element; on the CPU the same stream function uses one value for the whole list. They agree
  while the value does not change.
