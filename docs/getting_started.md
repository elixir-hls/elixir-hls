# Getting started

From a function written in Elixir to placing it in the FPGA and calling it from Elixir on the CPU: the call returns
what the FPGA's circuit computed. First one value at a time, then many values as a stream. Before the board, the same
circuits are checked in simulation on your computer.

[Elixir code and hardware](elixir_to_hardware.md) explains what is written in Elixir and what circuit it becomes. These steps are easier to follow if you
read it first.

This guide is for two boards:

| | Sipeed Tang Primer 25K | AMD Kria KR260 |
|---|---|---|
| What runs Elixir on the CPU | AtomVM | Nerves (the Erlang VM on Linux) |
| The tool that builds the FPGA | the Gowin IDE | Vivado |
| How it gets to the board | `mix ehls.run` | `mix firmware`, then `mix burn` or `mix upload` |

What differs is the preparation (sections 1 and 2) and running on the board (section 6). Writing functions and `definstance`s and checking them on
your computer are the same. Another board can be used once a backend is made for it (`EHLS.Backend`).

## 1. What you need

**To make the circuits and check them on your computer:**

- Elixir 1.18 or later, and python3.
- Icarus Verilog, the simulator: `sudo apt install iverilog` on Ubuntu / Debian, `brew install icarus-verilog` on macOS.
- Two programs of CIRCT 1.160.0, the LLVM project's compiler for circuits: `hlstool` and `mlir-opt`. The release is over
  1 GB; this takes only the two (Linux, x86-64):

```sh
mkdir -p ~/tools/circt-1.160.0/bin
curl -fsSL https://github.com/llvm/circt/releases/download/firtool-1.160.0/circt-full-static-linux-x64.tar.gz |
  tar -xz -C ~/tools/circt-1.160.0/bin --strip-components=2 --wildcards '*/bin/hlstool' '*/bin/mlir-opt'
export CIRCT_BIN=~/tools/circt-1.160.0/bin      # also in your shell profile
```

**To run on the Tang Primer 25K:**

- A Sipeed Tang Primer 25K with its Dock and the SDRAM module.
- The Gowin IDE, openFPGALoader, and a Zephyr workspace with its SDK.
- For the board's base, [atomvm-tang25k](https://github.com/elixir-hls/atomvm-tang25k) (its LiteX SoC and AtomVM):
  Erlang/OTP with rebar3, cmake, ninja and gperf. The base itself comes with the project and is set up by
  `mix ehls.setup` (section 2).

**To run on the KR260:**

- A KR260, a microSD card and a network cable. The board's boot firmware must be 1.08 or later (how to see and update it:
  [nerves_system_kr260](https://github.com/elixir-hls/nerves_system_kr260#boot-firmware)).
- Vivado 2024.2, and `dtc` (`sudo apt install device-tree-compiler` on Ubuntu / Debian).
- The tools of Nerves, as in [its installation guide](https://hexdocs.pm/nerves/installation.html), with Erlang/OTP 29.
  Install all the apt packages it lists (without `libmnl-dev`, `mix ehls.setup` in section 2 stops half way).

## 2. A project

### Tang Primer 25K

The generator of a new project, `mix ehls.new`, is installed once. It is an archive that needs nothing else:

```sh
mix archive.install hex ehls_new
```

Then:

```sh
mix ehls.new first_kernel         # for the Tang Primer 25K (--target tang25k_riscv, the default)
cd first_kernel
mix deps.get
mix ehls.setup                    # once for the machine: the board's base (LiteX, AtomVM; some tens of minutes)
```

`mix ehls.setup` keeps what it sets up in `~/.cache/ehls`, one per version of the base, so the projects of the
machine share it; a project of the same version later finds it set up.

The project's `mix.exs` has the Tang Primer 25K target as its dependency, and the target brings Elixir HLS along. The
project also has an example, `lib/first_kernel.ex` with its test (`mix test`), and a README with the steps to the
board.

### KR260

For the KR260, make an ordinary Nerves project and add the KR260 and Elixir HLS to it:

```sh
mix nerves.new first_kernel
cd first_kernel
```

Change `mix.exs` (`...` is what is there already):

```elixir
  @all_targets [:kr260, ...]          # :kr260 added

  def project do
    [
      ...
      erlc_paths: ["build/gen"],        # where mix ehls.build puts hw_kernels.erl
      ...
    ]
  end

  defp deps do
    [
      ...
      # the other boards' nerves_system_... lines: all removed
      {:nerves_system_kr260, "~> 0.2.0", runtime: false, targets: :kr260},
      {:ehls_kr260, github: "elixir-hls/ehls_kr260"}
    ]
  end
```

With the other boards' `nerves_system_...` lines left in, `mix deps.get` may fail, as they need another version of `nerves_system_br`.

In `config/config.exs`, after `import Config`, the board:

```elixir
config :elixir_hls, target: :kr260
```

In `lib/first_kernel/application.ex`, the process that loads the circuits into the FPGA at the start, in the `target_children` after `else`:

```elixir
    defp target_children() do
      [
        {EHLS.Nerves.FPGA, otp_app: :first_kernel}
      ]
    end
```

Last, add `/build/` and `/priv/ehls/` to `.gitignore`, and:

```sh
mix deps.get
mix ehls.setup                    # once for the machine: LiteX
```

From here on both boards are the same. This guide writes its own module in the project's `lib/`.

## 3. Functions

`lib/first_kernel.ex`:

```elixir
defmodule FirstKernel do
  use EHLS

  # the larger of the two 16-bit halves, times three
  @spec larger(u32) :: u18
  def larger(x) do
    a = x &&& 0xFFFF
    b = x >>> 16
    if a > b, do: a * 3, else: b * 3
  end

  @spec plus_one(u18) :: u19
  def plus_one(x) do
    x + 1
  end

  @spec larger_plus_one(u32) :: u19
  def larger_plus_one(x) do
    plus_one(larger(x))
  end
end
```

Each takes one value and gives one value; `larger_plus_one` calls the other two. The `@spec` says how wide the circuit's values are: `u32`
is an unsigned number of 32 bits, and 65,535 × 3 needs 18. A type that is too narrow is found in step 5.

They are ordinary Elixir functions. In `iex -S mix`:

```elixir
iex> FirstKernel.larger(0x0002_0005)
15
iex> FirstKernel.larger_plus_one(0x0002_0005)
16
```

## 4. Placing it in the FPGA

A function alone puts no circuit in the FPGA. `definstance` places a function in it,
as an actual circuit. Add to `FirstKernel`:

```elixir
  @spec larger_plus_one_hw(u32) :: u19
  definstance larger_plus_one_hw(x) do
    larger_plus_one(x)
  end
```

An instance whose argument is a single value (a `u32`, say) takes a value and gives a value. On the CPU, `larger_plus_one_hw(0x0002_0005)`
writes the argument to the circuit, the circuit computes, and the call returns what it computed. The result stays
held in the circuit until the next call, and `larger_plus_one_hw(:value)` reads it again.

What to compute is written in functions, and a `definstance` places that function: that is the usual way.

## 5. Checking before the board

This runs on the computer you develop on. No board is needed.

First call the instance placed, in `iex -S mix`, and look at the result. There is no FPGA, so the instance runs on the CPU, as
Elixir functions:

```elixir
iex> FirstKernel.larger_plus_one_hw(0x0002_0005)
16
iex> FirstKernel.larger_plus_one_hw(:value)
16
```

Then make the circuits and check in simulation that they give what the functions give:

```sh
mix ehls.compile lib/first_kernel.ex     # makes the circuits and checks each function
mix ehls.sim lib/first_kernel.ex         # calls what is placed and checks it
```

`mix ehls.compile` makes each function's circuit in SystemVerilog with CIRCT and runs it in iverilog against the
function. The test is made for you: the inputs are edge values and random ones, and what is expected is what the same
function gives when Elixir runs it (the details: `mix help ehls.compile`). `mix ehls.sim` checks what is placed, as the
CPU uses it: it calls the instance with random values, some calls before the last one is done, and checks each result
held. Among the lines it ends with:

```
RESULT first_kernel_larger_plus_one_hw__level: vectors=2011 errors=0 latency=1..1   FirstKernel.larger_plus_one_hw__level (u32 -> u19, 0 state words, static)
RESULT larger_plus_one_hw[0..0]: calls=2000 held=1585 errors=0
```

`errors=0`: the circuit gave what the function gives. A circuit that does not match stops the command there.

Code with `ticks` or `hold` needs the SoC named to be checked here (`mix help ehls.compile`, "Without a board").

An instance of several functions, joined, forked, with lists or data in the board's memory, is simulated as a whole with calls you write, in a
file of Elixir whose last value is `[{MyApp, :matrix, [xs, ranges, [out: 2]]}, ...]`: `mix ehls.sim --calls calls.exs lib/my_app.ex`. It finds before the
board what the parts one by one do not show, a circuit that stands still (`mix help ehls.sim`).

## 6. On the board

### Tang Primer 25K

The board's CPU runs AtomVM, and an application starts at `start/0`, as AtomVM's applications do. Add to `FirstKernel`:

```elixir
  def start do
    IO.inspect(larger_plus_one_hw(0x0002_0005))
    IO.inspect(larger_plus_one_hw(:value))
  end
```

In `config/config.exs`, make `FirstKernel` the module that starts on the board:

```elixir
config :elixir_hls, target: :tang25k_riscv, start: FirstKernel
```

`mix ehls.run` builds the circuits into the system on the FPGA (the SoC), writes it to the board and runs it:

```sh
mix ehls.doctor      # once: what this machine has, what is missing
mix ehls.run         # the circuits (checked, as mix ehls.compile), the SoC (Gowin, a few minutes), AtomVM for it,
                     # the application; then sent to the board and run, its console shown
```

The console shows what the board's circuit computed, the same as `larger_plus_one` gave on the CPU in section 3:

```
16
16
```

`mix ehls.run` builds only what changed since the last time: after a change of `start/0` alone it builds the
application again and not the SoC. Where the Gowin IDE is on this machine, if it is not found,
goes into `config/local.exs` (`mix ehls.doctor` says which). If the SoC misses the timing,
`deps/ehls_tang25k_riscv/scripts/sweep_soc.sh` looks for a placement that meets it. If a run fails right after a
power-on or a flash write, run it again.

```sh
mix ehls.console              # the board's console again, without a build (close it before the next mix ehls.run)
mix ehls.flash --standalone   # the SoC and the application into the flash: the board starts it at power-on
mix ehls.clean                # build/ removed: the next build makes all of it
```

### KR260

With `MIX_TARGET=kr260` Mix builds for the KR260:

```sh
export MIX_TARGET=kr260
mix deps.get
mix ehls.doctor             # once: what this machine has, what is missing
mix ehls.build              # the circuits (checked, as mix ehls.compile) and the file for the FPGA (Vivado)
mix firmware                # the Nerves firmware with the circuits and the application
mix burn                    # the firmware onto the microSD card
```

The first `mix ehls.build` took about 3 minutes on a CPU with 16 threads. The warning `:hw_kernels.pipeline/1 is undefined` before it is no
problem: `mix ehls.build` makes that module.

In a terminal with `MIX_TARGET` set, do not use `iex -S mix` or `mix test`: do the checks of sections 3 to 5 in another one.

Put the card into the KR260, connect it to the network and switch it on. Once it is up, `ssh nerves.local` gives the board's IEx. Call the instance there.
If it cannot be reached, try another of the board's network ports: what `mix nerves.new` sets up is the port `eth0` only.

```elixir
iex> FirstKernel.larger_plus_one_hw(0x0002_0005)
16
iex> FirstKernel.larger_plus_one_hw(:value)
16
```

This is what the board's circuit computed, the same as `larger_plus_one` gave on the CPU in section 3.

From the second time on, send it over the network, with the card left in the board:

```sh
mix ehls.build && mix firmware && mix upload nerves.local
```

`mix ehls.build` builds only what changed since the last time. Where the circuits are the same, Vivado does not run.

## 7. Many values: a stream

When values come one after another (sound samples, a sensor read at a steady rate), the circuit takes them as a
stream: each value goes through the function in turn, and the next one comes in while it is still computing. An
argument of the type `stream(t)` is a stream; `map(&f/1)` takes each value through `f`. Add to `FirstKernel`:

```elixir
  @spec scale(u19, u8) :: u27
  def scale(x, k) do
    x * k
  end

  # a value the CPU sets: k_hw(10) makes it 10
  @spec k_hw(u8) :: u8
  definstance k_hw(k), initial: 1 do
    k
  end

  # each value through larger_plus_one, then times what k_hw holds
  @spec many_hw(stream(u32)) :: stream(u27)
  definstance many_hw(words) do
    words |> map(&larger_plus_one/1) |> map(&scale(&1, k_hw(:value)))
  end
```

`many_hw` places the same `larger_plus_one`, and joins `scale` to it with the pipe (`|>`), as anywhere in Elixir.
`scale`'s `k` is wired to `k_hw`'s value: in a `definstance`, `k_hw(:value)` is the wire to it, as the same
expression reads it on the CPU. A list goes in and a list comes out.

On the **Tang Primer 25K**, make `start/0`:

```elixir
  def start do
    IO.inspect(larger_plus_one_hw(0x0002_0005))
    IO.inspect(larger_plus_one_hw(:value))
    IO.inspect(many_hw([0x0002_0005, 1, 0x0001_0000]))
    k_hw(10)
    IO.inspect(many_hw([0x0002_0005, 1, 0x0001_0000]))
  end
```

Run it again (`mix ehls.run`):

```
16
16
[16, 4, 4]
[160, 40, 40]
```

On the **KR260**, send it to the board again (section 6) and call it in IEx:

```elixir
iex> FirstKernel.larger_plus_one_hw(0x0002_0005)
16
iex> FirstKernel.many_hw([0x0002_0005, 1, 0x0001_0000])
[16, 4, 4]
iex> FirstKernel.k_hw(10)
10
iex> FirstKernel.many_hw([0x0002_0005, 1, 0x0001_0000])
[160, 40, 40]
```

Each element of the list went through the circuits one by one; after `k_hw(10)` the same stream comes out ten times
larger. A binary can be given instead of a list, and a binary comes back.

## Next

- [Elixir code and hardware](elixir_to_hardware.md): what is written in Elixir and what circuit it becomes. If you have not read it, read it first.
- [Syntax and rules](syntax_and_rules.md): all that can be written, lists, memory, events, easy mistakes.
- [Elixir that describes hardware](describing_hardware.md): making a part of your own, such as a GPIO or a USB port.
- [Often found in circuits](circuit_examples.md): short examples of edge detection, waveforms, ROM, RAM, clock domains and more.
- [Making block packages](block_packages.md): making your own circuit a part that is used by name.
- The reference, in the modules' documentation: `EHLS` (what a function can be written with: the types, the
  expressions, functions with state, memories, levels), `EHLS.Pipeline` (instances, calling them from the CPU),
  `EHLS.Stream` (the functions an instance joins), `EHLS.Agent`, `EHLS.PubSub` (events), `EHLS.Server`, `EHLS.GPIO`,
  `EHLS.Backend`, `EHLS.NIF.Module` (a `GenServer` as C on the CPU), and the Mix tasks.
- Circuits for another tool flow: `mix ehls.verilog --instance NAME` writes one placed instance as a self-contained
  Verilog module, `mix ehls.verilog --soc` the whole design as the SoC without its CPU, for a testbench.
- [ehls_tang25k_riscv](https://github.com/elixir-hls/ehls_tang25k_riscv): the board's scripts, timing, examples. A small example of pins:
  [`gpio_demo.ex`](https://github.com/elixir-hls/ehls_tang25k_riscv/blob/main/examples/lib/gpio_demo.ex), the board's LEDs and buttons.
- [ehls_kr260](https://github.com/elixir-hls/ehls_kr260): the KR260's pins and USB, and what it needs.
- [elixir-hls-fm-radio](https://github.com/elixir-hls/elixir-hls-fm-radio): a working example, an FM stereo receiver whose whole
  demodulator is written in Elixir and runs in the FPGA.
