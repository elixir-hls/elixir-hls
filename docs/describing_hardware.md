# Elixir that describes hardware

English | [日本語](describing_hardware.ja.md)

The special notation for pins, clocks and parts in Verilog. It is special, but it is an Elixir program too. It is used to make a part of your own,
such as a GPIO or a USB port.

Read [Elixir code and hardware](elixir_to_hardware.md) first. To use parts that are there already, you need not read this one.

Once you know the notation, look in [Often found in circuits](circuit_examples.md) for the example closest to what you want to make.

## 1. Cycle-accurate timing

An ordinary `definstance` says "compute when a value comes". It does not say when the value comes or when the result is ready.

But some pins that connect to a part have rules for when a signal changes. SPI, for example, sends one bit at a time over three wires, and the order in
which the wires change is fixed ([example](circuit_examples.md#waveform)).

With the notation of this document, an Elixir function says when each pin changes, and to what.

## 2. I/O pins

This circuit lights an LED while a button is pressed.

```elixir
defmodule Light do
  use EHLS, blocks: [{EHLS.GPIO, in: [button: "j5:0"], out: [led: "j5:1"]}]

  definstance light, on: :fpga do
    input(:button) |> output(:led)
  end
end
```

`blocks:` gives the pins their names. `"j5:0"` is pin 0 of the board's connector J5. How a pin is written depends on the board.

`input(:button)` is the button's signal and `output(:led)` the output to the LED. The `|>` between them wires the two pins together. The CPU does nothing.

This `|>` is a wire, not values sent one by one. `input(:button)` is always the signal as it is now. What can be read at any time like this is called a
**value** in this document (a level, in FPGA terms).

A `definstance` that uses pins says `on: :fpga`. One without arguments, as `light`, has no `@spec`
([the rule](syntax_and_rules.md#definstance-syntax)).

## 3. Clocks and registers

A **clock** is a signal that comes at a fixed interval. The circuits of an FPGA move with it. With a board clock of 50 MHz it comes 50 million times a second.

<a id="blink"></a>

This circuit blinks an LED while a button is pressed.

```elixir
@spec blink(u1, u24) :: {[u1], u24}
def blink(on, count) do
  led = if on == 1, do: count >>> 23, else: 0
  {[led], count + 1 &&& 0xFFFFFF}
end

definstance blinker, on: :fpga do
  input(:button) |> sync(:sys) |> transform(0, &blink/2) |> output(:led)
end
```

`blink` takes the button now and the state now, and gives `{[value for the LED], next state}`. It is the form of `transform` in the other document. What
differs is when it runs.

| Written | The function runs |
|---|---|
| `transform` on a stream | each time a value comes |
| `transform` on a pin's signal | at each clock |

A pin always has a value, so the function of a `transform` that runs at each clock always gives one value. It cannot give `[]`.

`count` grows by 1 at each clock. With its highest bit of 24 (`count >>> 23`) on the LED, it blinks about once every 0.3 seconds at 50 MHz.

A signal like this, with a value at each clock, is called a **clocked signal**. A state such as `count` is kept in registers (flip-flops). `:sys` is the name of the board's main clock.

<a id="sync"></a>

## 4. Synchronizers

A button is pressed at a moment that has nothing to do with the clock (an **asynchronous signal**). If the signal changes just as the clock comes, the circuit
may not settle on 0 or 1, and it misbehaves (**metastability**).

Pass a signal from outside through `sync(:sys)` before you use it. It then changes with the clock (a **synchronous signal**).

```elixir
input(:button) |> sync(:sys) |> transform(0, &blink/2) |> output(:led)
```

`sync(:sys)` takes the signal in at two clocks in a row and hands it on once it has settled. The signal comes about 2 clocks later for it. This is a
**synchronizer** of two flip-flops.

`sync` is for a signal of one bit. How to hand over several bits together is in [Clock domain crossing (CDC)](circuit_examples.md#domains).

A signal that only goes on to a pin, as in section 2, needs no `sync`.

A button needs one more thing: its signal shakes for a moment when it is pressed. How to pick out each press once is in
[Debouncing and edge detection](circuit_examples.md#edge).

<a id="clocked"></a>

## 5. Clocked circuits

`transform(initial state, &step/2, initial: initial output)` computes `step` once at each clock and puts the output and the next state into registers. The
initial output is 0 if it is not given.

The output goes into a register too, so a change of the input shows in the output at the next clock. To answer within the same clock, use a
[combinational output](circuit_examples.md#comb).

These options can come last, only when they are needed.

| Option | Meaning |
|---|---|
| `initial: 0` | the initial output |
| `output: :comb` | the output does not go into a register but comes within the same clock ([example](circuit_examples.md#comb)) |
| `reset: false` | the state stays through a reset |

<a id="pins"></a>

### Several pins and a register

Several pins can be one value. With a register, it is the value taken in at each clock.

```elixir
defmodule Buttons do
  use EHLS, blocks: [{EHLS.GPIO, in: [a: "j5:0", b: "j5:1"], out: [x: "j5:2", y: "j5:3"]}]

  definstance both, on: :fpga do
    input([:a, :b]) |> reg(:sys, initial: 0) |> output([:x, :y])
  end
end
```

`input([:a, :b])` is a `u2` with `:a` as its low bit. `output([:x, :y])` splits it over the pins in the same order.

| Written | What it does |
|---|---|
| `reg(:sys, initial: 0)` | a register that takes the value in at each clock |
| `sync(:sys)` | makes an asynchronous signal of one bit synchronous ([section 4](#sync)) |
| `ticks(100) \|> sample(signal)` | takes it in only 100 times a second and holds it in between |
| `groups: [bus: [:a, :b]]` | in the options of `EHLS.GPIO`, a name for several pins: `input(:bus)` |

Joined without a register, they are a combinational circuit. An ordinary function can stand in between.

### Resets and initial values

- During a reset the state is its initial value.
- A signal from `sync` or `sample` cannot be used after a reset until a value has been taken in. Until then the output of `transform` is `initial:`.
- To keep the state through a reset, add `reset: false`. The initial value is then used only when the power comes on.

The finer rules of resets, and how the compiler removes registers that are not needed, are in the documentation of the module `EHLS.Wiring`.

<a id="fpga-connections"></a>

## 6. Kinds of signals and the handshake

There are four kinds of signals in the FPGA. The functions that begin with `to_` change one kind into another.

| Kind | When there is a value | Can the receiver make it wait? | Changed to by |
|---|---|---|---|
| Value | always, as it is now | no | `to_value` |
| Clocked signal | at each clock | no | `to_clocked` |
| Event | only at a clock where something happened | no | `to_event` |
| Stream | when both the giver and the receiver are ready | yes | `to_stream` |

That both sides of a stream are ready is told by two signals, `valid` from the giver and `ready` from the receiver (a **valid/ready handshake**).

<a id="convert"></a>

### Signal conversion

| Conversion | Written |
|---|---|
| Stream → clocked signal | `to_clocked(:sys, type: :u8, initial: 0)` |
| Synchronous value → clocked signal | `to_clocked(:sys)` |
| Stream → level (holds the last value) | `to_value(type: :u8, initial: 0)` |
| Stream → event | `to_event(on: :accept, type: :u8)` |
| Synchronous signal → event (edge detection) | `to_event(on: :rising)`, `:falling`, `:change` |
| Event → clocked signal (`{valid, value}`) | `to_clocked(:sys, initial: 0)` |
| Event → level (holds the last value) | `to_value(initial: 0)` |
| Event → stream (through a FIFO) | `to_stream(buffer: 16, overflow: :drop)` |

An event that comes while the FIFO is full is lost.

<a id="stream-acceptance"></a>

### Detecting handshakes

`to_clocked` puts beside a stream's value a signal that is 1 only at the clock where the value was taken (`{valid, value}`). This keeps the last value on LEDs
until the next one comes:

```elixir
@spec step({u1, u2}, u2) :: {[u2], u2}
def step({valid, new}, held) do
  next = if valid == 1, do: new, else: held
  {[next], next}
end

definstance counter, on: :fpga do
  ticks(1000)                                            # every 1 ms: 0, 1, 2, 3, ...
  |> map(&low_bits/1)                                    # the low 2 bits of a u32
  |> to_clocked(:sys, type: :u2, initial: 0)
  |> transform(0, &step/2)
  |> output(:leds)
end
```

**Do not give values too fast to what cannot make them wait.** A value that comes before the one before it is done is lost. If a value takes 16 clocks, for
example, leave more than 16 clocks between the values.

<a id="package"></a>

## 7. Block packages

`i2s_out()` and `usb_bulk_in()` are parts made with the notation of this document, which can be used by name. Such a bundle is called a **block package**.

The example is a part that lights an LED with the value an application sends, usable as `lamp()`. A 1 turns it on, a 0 off.

```
application --( lamp )--> [ circuit ] --( led )--> pin j5:1
```

**1. Decide where it connects.** A place where the circuit connects to the outside is called an **endpoint**. They get names in the `endpoints` of the package (the module `Panel`).

```elixir
def endpoints(_options) do
  %{lamp: {:sink, :u1},              # takes values of one bit from the application
    led: {:pins, :out, "j5:1"}}      # gives them to a pin
end
```

Besides the application and pins, a circuit can connect to the CPU and to another circuit of the package.

**2. Write the circuit.** It uses those names with `input` and `output`.

```elixir
defmodule Panel.Circuits do
  use EHLS, blocks: [Panel]

  definstance light, on: :fpga do
    input(:lamp)              # comes once for each value that arrives
    |> to_value(initial: 0)   # holds the last value that arrived
    |> output(:led)
  end
end
```

`light` has no arguments, so it has no `@spec`. The types of `lamp` and `led` are in `endpoints`.

**3. Use it from an application.** With `blocks: [Panel]`, the `lamp` of `endpoints` becomes a part `lamp` for pipes. It takes a stream of the type in `{:sink, :u1}`, that is `stream(u1)`.

```elixir
defmodule MyApp do
  use EHLS, blocks: [Panel]

  @spec switch(stream(u1)) :: :ok
  definstance switch(xs), do: xs |> lamp()
end
```

```elixir
MyApp.switch(:start)
MyApp.switch([1])     # the LED goes on
```

The `xs` of the application is a **stream**: there is a value only when one is sent. At `input(:lamp)` in the circuit too, there is something only when a value arrives
(an **event**). The LED is to stay lit between values, so `to_value` holds the last one.

`initial: 0` is the **initial value**: the value while nothing has come yet. It is not a 0 sent once.

| When | LED |
|---|---|
| while nothing has come yet | off, as the initial value is 0 (on with `initial: 1`) |
| after the value of `switch([1])` came | on, until the next value comes |
| after the value of `switch([0])` came | off |

A whole package, all that `endpoints` can hold and the use from the CPU are in
[Making block packages](block_packages.md).

## Where to go next

- [Often found in circuits](circuit_examples.md): examples of ROM, RAM, crossing to another clock and more.
- [Making block packages](block_packages.md): making a part usable by name.
- The documentation of the modules `EHLS.Wiring` and `EHLS.Blocks`: rare options and the finer rules.
