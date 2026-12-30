# Elixir code and hardware

English | [日本語](elixir_to_hardware.ja.md)

A function written in Elixir can become a circuit in an FPGA. An FPGA is a chip whose wiring can be changed, so that you can make the circuit you want.

This document goes through what is written in Elixir and what circuit it becomes. If you can write Elixir, you can read it. It takes no knowledge of FPGAs.

To run something yourself, see [Getting started](getting_started.md). To look up a rule while you write, there is
[Syntax and rules](syntax_and_rules.md).

| | Sections | After reading you can |
|---|---|---|
| **Basics** | 1 to 8 | run functions and computations on lists in the FPGA |
| **Further** | 9 to 14 | work with data that does not stop, such as buttons and sensors |

To make a computation faster, the basics are enough.

# Basics: functions and lists

## 1. A function becomes a circuit that computes

This function gives the amount for a price and a count.

```elixir
@spec price(u16, u8) :: u24
def price(yen, count) do
  yen * count
end

price(120, 3)        # 360
```

It is an ordinary Elixir function. `u16` and `u8` are types that say how many bits a value has. Section 2 explains them.

Made into a circuit, it looks like this:

```
yen   ──┐
        ├──[ multiply ]── amount
count ──┘
```

A CPU reads instructions one by one and computes. A circuit has no instructions. `yen` and `count` go in, pass through the multiplier, and the amount
comes out.

Defining the function makes no circuit yet: a function is a drawing. `definstance` builds the real circuit in the FPGA:

```elixir
@spec price_hw(u16, u8) :: u24
definstance price_hw(yen, count) do
  price(yen, count)
end

price_hw(120, 3)     # 360
```

It is called as an ordinary function and gives the same result. What differs is where it is computed: `price` by the CPU, `price_hw` by the circuit in the
FPGA.

There is one circuit of `price_hw`, and it is always there in the FPGA. A hundred calls use the same circuit a hundred times. A circuit made so is
called an **instance**. Another `definstance` makes another circuit of the same function.

Where there is no FPGA, `price_hw` is computed by the CPU, as Elixir. So `mix test` can check it without a board.

## 2. A type becomes a number of wires

An integer in Elixir can grow without limit. In a circuit a value travels on a fixed number of wires, so it has a largest size. The type in the `@spec`
sets that number.

| Type | Wires | Values |
|---|---|---|
| `u8` | 8 | 0 to 255 |
| `u16` | 16 | 0 to 65,535 |
| `s16` | 16 | -32,768 to 32,767 |

`u` is for integers from 0 up, `s` for integers that may be negative. The number is from 1 to 64.

Choose the type by the largest value it has to hold. `price` gives at most 65,535 × 255 = 16,711,425. That takes 24 wires, so its type is `u24`.

If a type is too narrow, `mix ehls.compile`, which makes the circuits, stops where it finds a value whose result would change. Make the type wider.

## 3. An `if` becomes a circuit that computes both and chooses

Above 1,000 yen, this function takes off 100.

```elixir
@spec discount(u24) :: u24
def discount(yen) do
  if yen > 1000, do: yen - 100, else: yen
end
```

A CPU checks the condition and then runs one side only. The circuit does the subtraction and the comparison at the same time, and chooses at the end
(with what FPGA developers call a multiplexer).

```
       ┌──[ above 1000? ]────────┐
yen ───┼──[ − 100 ]─────────[ choose ]── result
       └─────────────────────────┘
```

The circuits of both sides are always there. The same holds for `case` and for a function with several clauses.

A circuit cannot grow once it runs. So only what has a size known beforehand can become one.

| Becomes a circuit | Does not |
|---|---|
| integers computed and compared, `if`, `case`, tuples | division, decimals |
| a loop of a fixed count, such as `Enum.reduce(0..3, ...)` | a function that calls itself |
| calls of functions that become circuits | strings, maps, processes, messages |

If you write something that cannot, the compile stops and names the file and the line. All that can be written is listed in
[Function syntax](syntax_and_rules.md#in-a-function).

<a id="lists"></a>

## 4. The values of a list go through one circuit, one by one

This gives the discount of section 3 to many prices. As in Elixir, it is written with `Enum.map`.

```elixir
@spec discounts(list(u24)) :: list(u24)
def discounts(prices) do
  Enum.map(prices, &discount/1)
end

discounts([1200, 800, 2000])            # [1100, 800, 1900]
```

`list(u24)` is the type of a list of `u24` values.

The values of a list from the CPU go into the circuit one by one, from the front. There is one circuit for the discount, and every value goes through it.

```
2000, 800, 1200 ──[ discount ]── 1900, 800, 1100
```

A longer list does not make the circuit larger, so a list can be of any length.

It is placed in the FPGA like this:

```elixir
@spec discounts_hw(list(u24)) :: list(u24)
definstance discounts_hw(prices) do
  discounts(prices)
end

discounts_hw([1200, 800, 2000])         # [1100, 800, 1900]
```

As with the function, a list goes in and the resulting list comes out. The types are in a `@spec`, as the function's are.

<a id="remember"></a>

## 5. What is remembered goes in a register

`Enum.reduce` gives a total.

```elixir
@spec total(list(u24)) :: u32
def total(prices) do
  Enum.reduce(prices, 0, fn yen, sum -> sum + yen end)
end

@spec total_hw(list(u24)) :: u32
definstance total_hw(prices) do
  total(prices)
end

total([100, 200, 300])                  # 600
total_hw([100, 200, 300])               # 600
```

`sum` remembers the total so far. With each value that comes, what the function gives becomes the next `sum`.

| Value | `sum` now | Next `sum` |
|---|---|---|
| 100 | 0 | 100 |
| 200 | 100 | 300 |
| 300 | 300 | 600 |

In the circuit `sum` is in a **register**, a part that remembers one value.

```
           ┌───── sum now ─────┐
           ↓                   │
value ──[ add ]── next sum ──[ register ]── total
```

After the last value of the list is added, the total comes out. The next call starts from 0 again.

## 6. A pipe becomes an assembly line

This takes off the discounts and then adds up.

```elixir
@spec pay_hw(list(u24)) :: u32
definstance pay_hw(prices) do
  prices |> discounts() |> total()
end

pay_hw([1200, 800])                     # 1900
```

Each function joined by `|>` becomes a circuit of its own, placed side by side.

```
list ──[ discounts ]──[ total ]── total
```

It is an assembly line (pipelining, in FPGA terms). While `total` adds the first value, `discounts` computes the second. It does not wait until all the discounts are done.

| Turn | `discounts` computes | `total` adds |
|---|---|---|
| 1 | 1200 | |
| 2 | 800 | 1100 |
| 3 | | 800 |

More functions do not slow down the values. That is why an FPGA is fast on a lot of data.

`Enum.zip_with` uses two lists together. It takes one from each. This gives the total, with discounts, for prices and counts.

```elixir
@spec amounts(list(u16), list(u8)) :: list(u24)
def amounts(prices, counts) do
  Enum.zip_with(prices, counts, &price/2)
end

@spec bill_hw(list(u16), list(u8)) :: u32
definstance bill_hw(prices, counts) do
  prices |> amounts(counts) |> discounts() |> total()
end

bill_hw([120, 500], [3, 4])             # 2260
```

```
prices ──┐
         ├──[ amounts ]──[ discounts ]──[ total ]── total
counts ──┘
```

## 7. Large data goes in the memory an `Agent` holds

Registers hold the values and states of a calculation. Large data, such as a picture or a long recording, goes in the board's memory.

An Elixir `Agent` on the CPU's side manages the memory. A circuit is given the memory that `Agent` holds, and reads and writes it.

**Both the CPU and a circuit can read and write the memory, with the same functions, `EHLS.Memory.read` and `EHLS.Memory.write`.** In ordinary code the CPU runs them, and in a
`definstance` the circuit does.

This example adds the sales of two shops, day by day. To show both, the example has the CPU write the initial values and a circuit update the memory, on purpose.

```elixir
defmodule Sales do
  use EHLS

  @spec plus(u16, u16) :: u16
  def plus(x, y), do: x + y &&& 0xFFFF

  @spec sum(list(u16), list(u16)) :: list(u16)
  def sum(xs, ys), do: Enum.zip_with(xs, ys, &plus/2)

  @spec add(memory, stream({u32, u32}), stream({u32, u32}), stream({u32, u32})) :: :ok
  definstance add(mem, xs, ys, to) do
    sums = zip_with(EHLS.Memory.read(mem, xs), EHLS.Memory.read(mem, ys), &sum/2)
    EHLS.Memory.write(mem, to, sums)
  end
end
```

`EHLS.Memory.read` gives a function the list it reads from the memory. `EHLS.Memory.write` writes the list a function gives. A function that takes lists, such as `sum`, becomes a
circuit too ([Lists](syntax_and_rules.md#lists)).

```elixir
{:ok, _} = Agent.start_link(fn -> EHLS.Memory.new(:u16, 1_000_000) end, name: Data)

# set initial values in the memory (runs on the CPU)
Agent.update(Data, fn mem ->
  EHLS.Memory.write(mem, [{0, 3}, {100, 3}], [[10, 20, 30], [1, 2, 3]])
  mem
end)

# read from the memory, add, and write the result there (runs in the circuit)
Agent.update(Data, fn mem ->
  Sales.add(mem, [{0, 3}], [{100, 3}], [{200, 3}])
  mem
end)

# read the result from the memory (runs on the CPU)
Agent.get(Data, &EHLS.Memory.read(&1, [{200, 3}]))     # [[11, 22, 33]]
```

The first `EHLS.Memory.write` writes to two separate places in one go. Numbers 0 to 2 become 10, 20, 30, and numbers 100 to 102 become 1, 2, 3.

In a `definstance`, `EHLS.Memory.` can be left out: `read(mem, ...)` and `write(mem, ...)`.

`{100, 3}` is a place: three elements from number 100 on. Its type is `{u32, u32}`. `EHLS.Memory.new(:u16, 1_000_000)` makes a memory for 1,000,000 values of 16 bits.

Of the boards, only the KR260 lets circuits use the memory now. The rules are in [Memory](syntax_and_rules.md#board-memory).

## 8. Check in simulation, then run in the FPGA

These are the functions so far in one module.

```elixir
defmodule Shop do
  use EHLS

  @spec price(u16, u8) :: u24
  def price(yen, count), do: yen * count

  @spec discount(u24) :: u24
  def discount(yen) do
    if yen > 1000, do: yen - 100, else: yen
  end

  @spec amounts(list(u16), list(u8)) :: list(u24)
  def amounts(prices, counts), do: Enum.zip_with(prices, counts, &price/2)

  @spec discounts(list(u24)) :: list(u24)
  def discounts(prices), do: Enum.map(prices, &discount/1)

  @spec total(list(u24)) :: u32
  def total(prices), do: Enum.reduce(prices, 0, fn yen, sum -> sum + yen end)

  @spec bill_hw(list(u16), list(u8)) :: u32
  definstance bill_hw(prices, counts) do
    prices |> amounts(counts) |> discounts() |> total()
  end
end
```

It takes three steps to run it.

1. **Run it on the CPU, as Elixir.** Without a board, `bill_hw([120, 500], [3, 4])` can be called in `iex` or `mix test`.
2. **Check in simulation that the circuit gives what the functions give.** `mix ehls.sim lib/shop.ex` makes the circuits and compares them in simulation.
3. **Send it to the board.** Call `bill_hw` there in the same way, and now the circuit in the FPGA computes.

How to get the tools, and the commands for each board, are in [Getting started](getting_started.md).

These are the basics. More that can be written with lists is in [Lists](syntax_and_rules.md#lists).

# Further: data that does not stop

So far the CPU gave lists and took the results, computed to the end. The data of a button or a sensor has no end. Such values without an end are
called a **stream**.

Whether a `definstance` takes a list or a stream is decided by the type in its `@spec`.

| | List | Stream |
|---|---|---|
| The type of the argument | `list(u24)` | `stream(u24)` |
| Example | `total_hw(prices)` | `sales(prices)` |
| `[100, 200, 300]` is | one list | three values that come one after the other |
| The total | `600`, once at the end | `[100, 300, 600]`, one for each value |
| The next call | computes from the beginning | goes on from where it was |

`sales` is made in section 10.

<a id="streams"></a>

## 9. Buttons and speakers become the start and the end of a pipe

A pipe can start and end at parts connected to the FPGA.

```elixir
definstance radio do
  usb_bulk_in() |> map(&demod/1) |> i2s_out()
end
```

`map` gives the values that come to the function one by one, as `Stream.map` in Elixir does.

This computes on the data of a USB receiver and sends it to a speaker. The data does not pass through the CPU. All of the computation is
done in the circuits.

| Written | Part |
|---|---|
| `ticks(1000)` | gives a value 1,000 times a second |
| `changes(:button, :rising)` | gives a value each time the button is pressed |
| `usb_bulk_in()` | gives the data that comes from USB |
| `pin_out(:led)` | drives a pin, an LED's, say |
| `i2s_out()` | sends sound to a speaker |

The board and its packages decide which parts there are. New ones can be made in Elixir too:
see [Elixir that describes hardware](describing_hardware.md).

<a id="each-value"></a>

## 10. Without an end, there is an answer with each value

`Enum.reduce` gives one answer, at the end of the list. For data without an end that answer never comes. `transform` gives an answer each time a value comes.

This gives the sales so far each time something is sold.

```elixir
@spec running(u24, u24) :: {[u24], u24}
def running(yen, sum) do
  next = sum + yen &&& 0xFFFFFF
  {[next], next}                     # {[result], next state}
end

@spec sales(stream(u24)) :: stream(u24)
definstance sales(prices) do
  prices |> transform(0, &running/2)   # 0 is the initial state
end

sales([100, 200, 300])               # [100, 300, 600]
```

The function takes what the one for `reduce` takes. What is remembered, as `sum` in `reduce`, is called the **state**. The difference is that it gives a
result to send out as well as the next state.

| | The function gives | The answer comes |
|---|---|---|
| `Enum.reduce` | the next state | at the end of the list |
| `transform` | `{[result], next state}` | with each value |

`{[result], next state}` is what a function for `Stream.transform/3` gives. The values in the list go into the output stream.

Values given in a row, as in `sales([100, 200, 300])`, are computed as if they came one by one. So you can try it without the parts.

The state stays after the call. `sales([50])` called next gives `[650]`, not `[50]`. `sales(:start)` takes it back to the first state.

`&&& 0xFFFFFF` means that a total beyond 24 bits goes back to 0 and counts on. The total of data that does not stop passes its type sooner or later, so what
happens then is written down.

## 11. A value used in two places splits the wire

A stream with a name that is used twice becomes a wire that splits in two. The same values arrive at both ends.

```elixir
@spec watch(stream(u24)) :: stream(u24)
definstance watch(prices) do
  prices |> transform(0, &running/2) |> hold(:total)   # keeps the sales so far
  prices |> map(&discount/1)                           # gives the prices, discounted
end

watch([120, 1900])                   # [120, 1800]
watch(:value, :total)                # 2020
```

```
           ┌──[ running ]──[ hold ]
prices ────┤
           └──[ discount ]── result
```

`hold` is a part that keeps the last value that came. The CPU can read it at any time. The last line of a `definstance` is what the call gives.

Another instance can be called inside a `definstance`. That adds no circuit: it is a wire to the only one there is.

## 12. With a slow function, those before it wait

When an Elixir process is slow, values pile up in its mailbox. Between the functions of a circuit there is room for only a few values. When it is full, the
function before stops and waits (backpressure by a valid/ready handshake, in FPGA terms).

```
[ fast ]──( full )──[ slow ]
  waits
```

- **The slowest function sets the pace of all.** To go faster, improve that one.
- **Nothing is lost by waiting.** A list from the CPU is computed whole, in order.
- **Data from outside can be lost.** Some things, such as a radio receiver, go on sending data while they are kept waiting. That data gathers in a buffer,
  and what is more than the buffer holds is lost. How to write it then is in
  [Backpressure and overruns](syntax_and_rules.md#latest).

<a id="cpu"></a>

## 13. The Elixir on the CPU exchanges values, messages and lists with it

There are three ways, by what is sent.

| What is sent | Way | Example |
|---|---|---|
| only the latest is needed | a value | a volume, a setting |
| its arrival is to set something off | a message | a button was pressed |
| all of it is needed, in order | a list | sound, a sensor's record |

**A value:** an instance that takes single values, such as `volume`, keeps its value. `volume(:value)` inside another instance is a wire to that value.

```elixir
@spec scale(s16, u8) :: s25
def scale(x, k), do: x * k

@spec volume(u8) :: u8
definstance volume(k), initial: 1 do
  k
end

@spec speaker(stream(s16)) :: stream(s25)
definstance speaker(samples) do
  samples |> map(&scale(&1, volume(:value)))
end

speaker([1, 2])      # [1, 2]
volume(10)
speaker([1, 2])      # [10, 20]
```

**A message:** a value given to `EHLS.PubSub.broadcast(:pressed)` in a circuit arrives as `{:pressed, value}` at the processes that called
`EHLS.PubSub.subscribe(:pressed)`. Another circuit can receive it with the same `subscribe`. The idea is that of `Phoenix.PubSub`. Section 14 has an example.

**A list:** give lists and take the results, as in the sections before.

A circuit does not wait to be called: it is always running. With data that does not stop, that matters. This one gives 1,000 values a second even if nobody reads them.

```elixir
definstance logger, buffer: 1024 do
  ticks(1000) |> map(&measured/1)
end

logger(:out, 10, as: :list)     # takes 10, as a list
```

What you get is not the values after the call but **the oldest 10 of those that have gathered**. For values from now on, stop it with `logger(:stop)`, start it
with `logger(:start)`, and then read.

## 14. All of it as one application

This small application counts how many times a button is pressed. Each press switches an LED and tells the CPU the count.

```elixir
defmodule Counter do
  use EHLS, blocks: [{EHLS.GPIO, in: [button: "j5:0"], out: [led: "j5:1"]}]

  @spec count(u1, u16) :: {[u16], u16}
  def count(_pressed, n) do
    next = n + 1 &&& 0xFFFF
    {[next], next}
  end

  @spec odd(u16) :: u1
  def odd(n), do: n &&& 1

  definstance presses, on: :fpga do
    button = ticks(100) |> sample(input(:button) |> sync(:sys))
    n = changes(button, :rising) |> transform(0, &count/2)
    n |> map(&odd/1) |> pin_out(:led)
    n |> EHLS.PubSub.broadcast(:presses)
  end
end

defmodule Announcer do
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)

  @impl true
  def init(_) do
    EHLS.PubSub.subscribe(:presses)
    {:ok, nil}
  end

  @impl true
  def handle_info({:presses, n}, state) do
    IO.puts("pressed #{n} times")
    {:noreply, state}
  end
end
```

| Line | What it does | Section |
|---|---|---|
| `blocks: [...]` | chooses the pins of the button and the LED | 9 |
| `button = ...` | reads the button 100 times a second | 9 |
| `changes(...)`, `transform(...)` | adds 1 to the count at each press | 10 |
| `n` used twice | sends the same count to the LED and to the CPU | 11 |
| `EHLS.PubSub.broadcast(:presses)` | sends a message to the processes | 13 |

The line `button = ...` avoids the small shaking of the signal when a button is pressed. `sync` is explained in
[Elixir that describes hardware](describing_hardware.md#sync).

The circuit counts and lights the LED. The Elixir on the CPU gets the message and prints. If the CPU stands still, the button and the LED go on working.

## What to read next

- [Getting started](getting_started.md): getting the tools and running on a board.
- [Syntax and rules](syntax_and_rules.md): all that can be written, lists, memory, events, easy mistakes.
- [Running on the CPU and as NIFs](running_on_the_cpu.md): the same `definstance` on the CPU in place of the FPGA.
- [Elixir that describes hardware](describing_hardware.md): making a part of your own, such as a GPIO or a USB port.
- [Often found in circuits](circuit_examples.md): short examples of edge detection, waveforms, ROM, RAM, clock domains and more.
- [Making block packages](block_packages.md): making your own circuit a part that is used by name.
- [Glossary](glossary.md)
