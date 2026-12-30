# Making block packages

English | [日本語](block_packages.ja.md)

How to make a circuit of your own usable by name, as `i2s_out()` is.

The notation for pins and clocks, and a simple example, are in [Elixir that describes hardware](describing_hardware.md). To use packages that are there already,
you need not read this one.

## A whole package

A package is two modules. This one lights an LED with the value an application sends.

The first describes the package. Its `endpoints` says where it connects to the outside.

```elixir
defmodule Panel do
  use EHLS.Blocks

  def endpoints(_options) do
    %{lamp: {:sink, :u1}, led: {:pins, :out, "j5:1"}}
  end
end
```

The second has the circuit. It uses the names in `endpoints` with `input` and `output`.

```elixir
defmodule Panel.Circuits do
  use EHLS, blocks: [Panel]

  definstance light, on: :fpga do
    input(:lamp)              # comes once for each value that arrives
    |> to_value(initial: 0)   # holds the last value that arrived; 0 until the first
    |> output(:led)
  end
end
```

`light` has no arguments, so it has no `@spec`. The types of `lamp` and `led` are in `endpoints`.

An application names the package in `blocks:`. The `lamp` of `endpoints` is then a part for the end of a pipe, `lamp()`. It takes a stream of the type in
`{:sink, :u1}`, that is `stream(u1)`.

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
MyApp.switch([0])     # the LED goes off
```

<a id="items"></a>

## Items that can be left out

With `use EHLS.Blocks`, `endpoints` is all a module has to write. The other six have a default, and are written only to change it.

| Function | What it sets | If not written |
|---|---|---|
| `gateware` | the name of this package inside the FPGA, in lowercase | comes from the module's name: `"panel"` for `Panel`, `"my_pkg_lamp"` for `MyPkg.Lamp` |
| `circuits` | the modules with the circuits | the name with `.Circuits` after it: `[Panel.Circuits]` for `Panel` |
| `blocks` | the parts an application uses in its pipes | the sinks and sources of `endpoints` |
| `types` | `{type taken, type given}` of those parts | the types in `endpoints` |
| `soc` | the base (SoC) the package is used on | `:litex`. LiteX is the tool that makes what joins the CPU, the memory and the circuits |
| `peripherals` | not used by a package whose circuits are written in Elixir | `[]` |

<a id="endpoints"></a>

## Endpoints

`endpoints` lists the places where the circuits of a package connect to the outside. You write it when you make a package of your own. With a name in it, the
circuits can use that name to talk to the application, the CPU or a pin.

## Example: LEDs lit by the application and by the CPU

Add to the part above an LED that the CPU lights directly. The place the CPU writes to is called a **register**: a place for a value that both the
CPU and the circuit can see.

```
application --( lamp )---> [ circuit ] --( led )--------> pin j5:1
CPU         --( power )--> [ circuit ] --( power_led )--> pin j5:2
```

**1. Write the names in `endpoints`.**

```elixir
def endpoints(_options) do
  %{lamp: {:sink, :u1},                  # from the application
    led: {:pins, :out, "j5:1"},
    power: {:register, :w, 1},           # the CPU writes it
    power_led: {:pins, :out, "j5:2"}}
end
```

**2. Read and write those names in the circuit.**

```elixir
definstance light, on: :fpga do
  input(:lamp) |> to_value(initial: 0) |> output(:led)
  input(:power) |> output(:power_led)
end
```

**3. Use it from outside.**

```elixir
MyApp.switch([1])     # sends 1 to lamp: the LED on j5:1 goes on
Panel.power(1)        # writes 1 to power: the LED on j5:2 goes on
```

`Panel.power` is an ordinary function in the package's module `Panel`. It gives a name to the call that writes the register.

```elixir
def power(value), do: :hw_kernels.runtime().reg_write(:hw_kernels.reg(:panel, :power), value)
```

`:panel` is the [name of the package](#items), which comes from the module's name `Panel`. `:power` is the name in `endpoints`.

To use a package that is there already, you do not write `endpoints`. Nor do you need it only to name pins, as with [`EHLS.GPIO`](describing_hardware.md).

## The form of an endpoint

An endpoint has the form `name: {kind, direction, type or bits, options}`. What a kind does not need is left out.

| Part | Meaning | Example |
|---|---|---|
| Name | the name the circuits use; yours to choose | `power:` |
| Kind | what it connects to | `:register` (the CPU), `:pins` (pins) |
| Direction | for pins as the circuit sees it: `:in` is an input, `:out` an output. For registers and memories as the CPU sees it: `:w` writes, `:r` reads | `:w` |
| Type or bits | the size of the value | `:u8`, `1` |
| Options | finer settings | `buffer: 64` |

- Sinks and sources are parts the application uses by name, as `lamp()`.
- The argument of `endpoints` is the settings given with `blocks: [{Panel, settings}]`. Where they are not used, write `_options`.

## The kinds of endpoints

They are listed by what they connect to. The last column is how the circuits use them.

| Connects to | Written | What it is | In the circuits |
|---|---|---|---|
| Application | `{:sink, :u8}` | a **sink**: takes values at the end of a pipe | `input` |
| | `{:source, :u8, buffer: 64}` | a **source**: gives values at the start of a pipe. `buffer:` is how many it can keep | `output` |
| | `{:port, :in, 1}`, `{:port, :out, 1}` | a **port**: joins a signal directly to the application's circuits | `output`, `input` |
| CPU | `{:register, :w, 8}` | a register the CPU writes | `input` |
| | `{:register, :r, 8}` | a register the CPU reads | `output` |
| | `{:memory, :w, :u8, 512}` | a memory shared with the CPU. 512 is the number of values | `read` and `write` by name, a form that is to be removed ([example and note](circuit_examples.md#shared-memory)) |
| Pins | `{:pins, :in, "j5:0"}` | an input pin | `input` |
| | `{:pins, :out, "j5:1"}` | an output pin | `output` |
| | `{:bus, ["j5:2", "j5:3"], enable: :bus_oe}` | pins that are both inputs and outputs | `input` and `output` |
| | `{:clock, "j5:0", 100.0}` | the pin of a clock from outside. 100.0 is the period in nanoseconds | `clock_domain` ([example](circuit_examples.md#cdc-board)) |
| Inside the package | `{:wire, 8}` | a signal between the package's circuits | `output` in one, `input` in the others |

## Sinks and ports

A **sink** hands the values an application sends to the circuit. At the circuit's `input` there is one event for each value that arrives; equal values in a row come one by one
too. What is done with them is written in the circuit.

| Use | Written | Example |
|---|---|---|
| Hold the last value that arrived | `input(:lamp) \|> to_value(initial: 0)` | an LED, a volume |
| Know the clock where a value arrived (`{valid, value}`) | `input(:lamp) \|> to_clocked(:sys, initial: 0)` | sending over SPI |
| Use them as a stream | `input(:lamp) \|> to_stream(buffer: 16, overflow: :drop)` | computing with the values |

The value held by `to_value` stays when the instance stops. A reset of the board brings back the value of `initial:`.

**Do not send values faster than the circuit handles them.** A sink cannot make the sender wait. A value that arrives while the circuit is busy with the one before it is lost.
If the circuit takes 16 clocks to send a value on, for example, leave more than 16 clocks between the values.

A **port** joins a signal that can be read at any time to the application's circuits. Its `:in` and `:out` are seen from the application: with `:in`, the package writes and the
application reads. The value arrives one clock later. A signal of the application that resets the package's circuits is a port too (`{:port, :out, 1}`).

## Sources with backpressure

The values of a source reach the application through a FIFO. One that comes while it is full is lost. To make the circuit wait instead, add `ready:`.

```elixir
def endpoints(_options) do
  %{bytes: {:source, :u8, buffer: 1024, ready: :bytes_ready}}
end
```

The circuit can hand over a value only while `input(:bytes_ready)` is 1. While it is 0, the circuit waits and keeps giving the same value. That it gives one is
told by the `when:` of `output(:bytes, when: valid)`.

While the application is stopped, values are taken and dropped, so that the circuit does not stand still.

## Internal signals (wires)

A wire joins the circuits of a package that are written as several `definstance`s. One writes it with `output(:k)`, the others read it with `input(:k)` within the
same clock, as Verilog modules are joined by nets.

If an output comes back to its input in a loop, put a register in it. Without one the compile stops.

## Pins and I/O buffers

A pin can have a voltage standard and a timing.

```elixir
%{data: {:pins, :in, "j5:1", io_standard: "LVCMOS33", pull: :up},
  bus: {:bus, ["j5:2", "j5:3"], enable: :bus_oe}}
```

| Option | What can be written | Meaning |
|---|---|---|
| `io_standard:` | the FPGA maker's name of a standard, such as `"LVCMOS33"` | the voltage standard; `"LVCMOS33"` (3.3 V) if not given |
| `pull:` | `:up`, `:down`, `:none` | pull-up or pull-down of an input or a `:bus`; `:none` if not given |
| `timing:` | an input `[clock: name, min: ns, max: ns]`, an output `[clock: name, setup: ns, hold: ns]`, a `:bus` `[clock: name, min: ns, max: ns, setup: ns, hold: ns]` | when the signal changes against the clock ([example](circuit_examples.md#cdc-board)) |

**EHLS does not check the name given to `io_standard:`.** It goes to the FPGA's tool as it is. The names there are for each FPGA are in these documents. Which of them
a pin can use depends on the voltage of its bank too, so check the board's schematic.

| Board | Document |
|---|---|
| Tang Primer 25K (GW5A-25) | [GW5A series of FPGA Products Data Sheet (DS1103)](https://cdn.gowinsemi.com.cn/DS1103E.pdf), Table 2-5 (output) and Table 2-6 (input) |
| KR260 (Zynq UltraScale+) | [DS925, "PL I/O Levels"](https://docs.amd.com/r/en-US/ds925-zynq-ultrascale-plus/PL-I/O-Levels), with a table for the HD banks and one for the HP banks |

**The numbers of `timing:` come from the data sheet of the part that is connected.** `min:` and `max:` are the time from the clock until the data arrives, `setup:` and `hold:` the
times that part needs. The documentation of the module `EHLS.Wiring` has more. In 0.4.0 `timing:` works on the Tang Primer 25K only. On the KR260 it is not passed on to Vivado, and `mix ehls.compile` warns.

The pins of a `:bus` are outputs only while `output(:bus_oe)` is 1, and inputs while it is 0.

## The scope of the names

Each package has its own names in `endpoints`. The CPU refers to a register by the name of the package ([`gateware`](#items)) together with the name of the register. Even
if another package has a `power` too, `reg(:panel, :power)` and `reg(:fan, :power)` are different registers.

But with `blocks: [Panel, Fan]` in one module of the application, the names of both come into one place, and the compile stops if two are the same. Then use the
packages one by one, in modules of their own. The names of pins and of a `:wire` are not seen outside the package, so they may be the same.

| The same in two places | What happens |
|---|---|
| The name of a sink, source, register or port in two packages | the compile stops if one module uses both; in separate modules it works |
| The `gateware` of two packages | the compile stops; give each package a name of its own |
| One package twice in `blocks:` | the compile stops; there is one circuit for each package |
| The number of a pin (`"j5:1"`) in two packages | `mix ehls.compile` stops, and names the pin and the packages |

## In other documents

- Examples of [memory shared with the CPU](circuit_examples.md#shared-memory), [external clocks and timing constraints](circuit_examples.md#cdc-board) and [Verilog modules](circuit_examples.md#verilog).
- The documentation of the module `EHLS.Blocks`: every option and the finer rules.
