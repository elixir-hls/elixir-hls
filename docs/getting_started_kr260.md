# Getting started: AMD Kria KR260

This guide covers the KR260 specific setup and board steps. For the Sipeed Tang Primer 25K, use [Getting started: Tang Primer 25K](getting_started.md). The shared Elixir functions, circuit checks and stream example are in sections 3 to 5 and 7 of that guide; this guide fills in the KR260 project setup and deployment.

## 1. What you need

- A KR260, a microSD card and a network cable. The board's boot firmware must be 1.08 or later. See [nerves_system_kr260 boot firmware](https://github.com/elixir-hls/nerves_system_kr260#boot-firmware) to check or update it.
- Vivado 2024.2 and `dtc` (`sudo apt install device-tree-compiler` on Ubuntu / Debian).
- Erlang/OTP 29 and Elixir, plus the tools listed in the [Nerves installation guide](https://hexdocs.pm/nerves/installation.html). Follow that guide for your development OS and install all packages it lists. In particular, the Ubuntu/Debian instructions include `libmnl-dev`, required when compiling Nerves dependencies such as `nerves_uevent` on the host.
- The shared Elixir HLS development tools: Python 3, Icarus Verilog and CIRCT 1.160.0 (`hlstool` and `mlir-opt`). See [Getting started: Tang Primer 25K, section 1](getting_started.md#1-what-you-need) for the install commands. The board-specific FPGA tool here is Vivado.

## 2. Create a Nerves project

Create a Nerves application, then add the KR260 system and Elixir HLS:

```sh
mix archive.install hex nerves_bootstrap
mix nerves.new first_kernel
cd first_kernel
```

Change `mix.exs` (`...` stands for the existing entries):

```elixir
  @all_targets [:kr260, ...]          # add :kr260

  def project do
    [
      ...
      erlc_paths: ["build/gen"],      # generated hw_kernels.erl from mix ehls.build
      ...
    ]
  end

  defp deps do
    [
      ...
      # remove other nerves_system_... entries
      {:nerves_system_kr260, "~> 0.2.0", runtime: false, targets: :kr260},
      {:ehls_kr260, github: "elixir-hls/ehls_kr260"}
    ]
  end
```

Leaving other `nerves_system_...` entries may make `mix deps.get` fail because they require a different `nerves_system_br` version.

In `config/config.exs`, after `import Config`, set the target:

```elixir
config :elixir_hls, target: :kr260
```

In `lib/first_kernel/application.ex`, add the FPGA loader to `target_children` in the `else` branch:

```elixir
    defp target_children() do
      [
        {EHLS.Nerves.FPGA, otp_app: :first_kernel}
      ]
    end
```

Add `/build/` and `/priv/ehls/` to `.gitignore`, then fetch dependencies. The KR260 target gets its FPGA SoC support and toolchain through its dependencies; the Tang Primer's LiteX base setup is not part of the KR260 application setup.

```sh
mix deps.get
```

The getting started example source is `lib/first_kernel.ex`; use the shared guide's [section 3](getting_started.md#3-functions) to write `FirstKernel`, then follow sections 4 and 5 to place and check the circuit.

## 3. Build and run on the KR260

In a terminal for the Nerves target:

```sh
export MIX_TARGET=kr260
mix deps.get
mix ehls.doctor             # once: check required tools on this machine
mix ehls.build              # circuit checks and Vivado FPGA files
mix firmware                # Nerves firmware with the circuit and application
mix burn                    # write firmware to microSD
```

The first `mix ehls.build` can take a few minutes. A warning that `:hw_kernels.pipeline/1` is undefined before the task creates it is expected.

Do not use `iex -S mix` or `mix test` in the terminal where `MIX_TARGET=kr260` is set. Run the CPU-side checks in a separate terminal without that variable.

Insert the card, connect the KR260 to the network and power it on. Connect to the board's IEx:

```sh
ssh nerves.local
```

Then call the placed instance:

```elixir
iex> FirstKernel.larger_plus_one_hw(0x0002_0005)
16
iex> FirstKernel.larger_plus_one_hw(:value)
16
```

If `nerves.local` cannot be reached, try the board's other network port; the default `mix nerves.new` configuration uses `eth0`.

For later updates, leave the card in the board and send the firmware over the network:

```sh
mix ehls.build && mix firmware && mix upload nerves.local
```

When adding the [stream example](getting_started.md#7-many-values-a-stream), follow its shared code, then use IEx on the KR260 as shown in that section.

## Next

- [EHLS KR260 board support](https://github.com/elixir-hls/ehls_kr260): pins, USB and board requirements.
- [Getting started: Tang Primer 25K](getting_started.md): shared Elixir code, simulation and stream example.
- [Elixir code and hardware](elixir_to_hardware.md): how Elixir expressions become circuits.
