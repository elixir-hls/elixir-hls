# Running on the CPU and as NIFs

English | [日本語](running_on_the_cpu.ja.md)

What is written as a `definstance` becomes a circuit in the FPGA, and can run on the CPU too. There it runs in one of two ways:

| How it runs | Written | Where |
|---|---|---|
| As Elixir | `on: :beam` | anywhere, without a board too |
| As NIFs, turned into C | `on: :nif` | on boards that run AtomVM (Tang Primer 25K); not yet on the KR260 |

A NIF is a function in C that Elixir can call. EHLS makes the C from the Elixir code, so you write none yourself. Each
instance can choose, and is written as for the FPGA. Where there are no NIFs, as in
`mix test`, what says `on: :nif` runs as Elixir.

## With nothing said

An instance becomes a circuit where there is an FPGA, and runs on the CPU as Elixir where there is none. So the same application runs with a board and
without one.

- **With an FPGA** (a build for a board, or `mix ehls.compile` and `mix ehls.sim`, which make the circuits), an instance is a circuit.
- **Without one** (`mix test`, `iex -S mix`), an instance is a process. It starts at its first call and keeps the state. It is called
  as the circuit is, and gives the same results.

What uses parts connected to the FPGA, such as `usb_bulk_in()` and `i2s_out()`, does not run on the CPU. The source that does is `ticks`.

## An instance as NIFs

Write `on: :nif`:

```elixir
@spec totals(stream(u8)) :: stream(u16)
definstance totals(xs), on: :nif do
  xs |> transform(0, &total/2)
end
```

For the whole application it is said in `config`. An instance's own `on:` comes first.

| What is chosen | `config :elixir_hls, ...` | Environment variable |
|---|---|---|
| the FPGA or the CPU | `placement: :fpga` / `:cpu` | `EHLS_PLACEMENT` |
| on the CPU, NIFs or Elixir | `cpu: :nif` / `:beam` | `EHLS_CPU` |

### How much faster it is

The same instances with `on: :beam` and `on: :nif`, on the Tang Primer 25K's AtomVM. The times are for one element, and the Elixir is
machine code too (a list of 1,024 elements, the best of 5 runs).

| Work | Elixir | NIF |
|---|---|---|
| Three stages: an addition, a doubling, a running sum | 312 µs | 68 µs |
| An FIR filter of 16 terms (`chunk_every(16, 1, :discard) \|> map(&fir/1)`) | 22.6 ms | 71 µs |

For the FIR filter, the Elixir's time holds more than the arithmetic: a tuple of 16 made for each element, and the work of `Enum.reduce`.

AtomVM also has a JIT, which turns Elixir code into machine code, so what a NIF gains is limited. Still, code such as a simple computation repeated
many times is likely to gain from it.

### Together with the FPGA

The FPGA and NIFs can be used together. In the USB host of the Tang Primer 25K, for example, the control of the USB bus, which has to be exact to the
clock, is circuits in the FPGA, and the control of the USB packets is NIFs. In a system without an FPGA, all of the instances can be NIFs.

## A module as NIFs

An ordinary module, such as a `GenServer`, can become NIFs too. Write `use EHLS, on: :nif`:

```elixir
defmodule MyApp.Driver do
  use GenServer
  use EHLS, on: :nif

  @impl true
  def handle_call({:get, k}, _from, s), do: {:reply, Map.get(s, k), s}
end
```

The callbacks and the functions they call become C. The functions of Elixir's and OTP's own modules, a `receive` and the like do not, and run as Elixir.

- **How long other processes wait:** the C lets the other processes run every 2 ms. `use EHLS, on: :nif, slice_ms: 5` changes that. A call shorter
  than this time is not cut.
- **Faster calls between servers:** a server with `direct: true`, registered by its module's name, is called by the other modules that are NIFs directly,
  without a message.

The details: `EHLS.NIF.Module`.

## Values wider than their type

Given 255, this function has a different result by where it runs:

```elixir
@spec next(u8) :: u8
def next(n), do: n + 1
```

| Where it runs | `next(255)` |
|---|---|
| Elixir (`mix test`) | 256 |
| NIF, FPGA | 0 |

Where it is to go round, write `n + 1 &&& 0xFF`: 0 everywhere.

The results differ because a NIF computes a function with a type such as `u8` in its `@spec` in that width, as the FPGA does. Elixir's integers have no
width. A function of ordinary types, such as `integer`, gives the same as Elixir in a NIF too.

Values beyond the width are found in two ways:

- **`mix ehls.compile --target cpu`** compares the C with Elixir on arguments within the types, and shows an example where a value leaves its type on the way.
- **`EHLS.TypeCheck`** checks, in the tests, what the application's own code gives. It takes one line in `test/test_helper.exs`:

```elixir
ExUnit.start()
EHLS.TypeCheck.start()
```

`mix test` then fails where an argument or a result of a function that becomes a NIF was outside its type, and names the function, the arguments and the
`@spec`. The functions stay as they are. The details: `EHLS.TypeCheck`.

## A part of an FPGA instance on the CPU

A function too large for the FPGA can run on the CPU alone. Write `on: :cpu` in its `map` or `transform`. It becomes a NIF.

```elixir
definstance radio, overflow: :drop, buffer: 512 do
  usb_bulk_in() |> map(&demod/1) |> transform(0, &level/2, on: :cpu) |> i2s_out()
end

radio(:cpu_start, batch: 8192)             # starts the process that runs it on the CPU
```

The instance is cut there into two circuits, `radio__pre` and `radio__post`. A process in between takes the data in batches, puts it through the
function and gives it to the next circuit. `radio(:cpu_stats, pid)` tells whether the CPU keeps up; `pid` is what `radio(:cpu_start, ...)` gave.

It does not suit work that must keep a set pace. AtomVM runs one process at a time, so a batch can come tens of milliseconds late, and the circuits on
either side must hold the data of that time (`buffer:`).

The details: `EHLS.Pipeline`, "Stages on the CPU".
