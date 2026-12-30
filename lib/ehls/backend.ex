defmodule EHLS.Backend do
  @moduledoc ~S"""
  The hardware abstraction layer: the backends a build uses, one of each kind.

    * device (`EHLS.Device`): the FPGA family; acts inside the compile (buffers, delay model).
    * SoC (`EHLS.SoC`): how the circuits are built into a system on chip (control bus, DMA,
      the built-in hardware functions); `nil` for circuits only.
    * runtime (`EHLS.Runtime`): what the generated functions call on the CPU; `nil` for the
      CPU only (no hardware clauses are generated).

  The board's package has them (`c:EHLS.Target.backends/0`), so an application names none: they are used where Mix
  compiles it for a board (`MIX_TARGET=kr260 mix firmware`) and in the steps of `mix ehls.build`. On the host
  (`mix test`, no `MIX_TARGET`) there are none, and the functions run as Elixir. Before the board's come the environment
  (`EHLS_DEVICE`, `EHLS_SOC`, `EHLS_RUNTIME`: a backend's short name, `none`, or a module name) and the application's config:

      config :elixir_hls, device: EHLS.Device.GowinGW5A, soc: EHLS.SoC.LiteX,
        runtime: EHLS.Runtime.AtomVM

  A dependency that has instances of its own and does not depend on the board gets the runtime from the config only: Mix
  compiles it as a project of its own.

  Without any of these: the generic device, no SoC, no runtime. Each backend says what it combines with
  (`c:EHLS.Runtime.socs/0`, a block package's `c:EHLS.Blocks.soc/0`); `check!/0` stops a
  combination that does not fit.

  ## The backends

  What depends on the hardware is in three kinds of backends; a build uses one of each.

  | kind | acts | backends |
  |---|---|---|
  | device (`EHLS.Device`) | inside the compile: where buffers go in a circuit, from the FPGA's estimated delays and a budget | `generic` (default), `gowin_gw5a` (plus the timing check `check_timing.py` and LiteX toolchain settings) |
  | SoC (`EHLS.SoC`) | builds the circuits into a SoC: control bus, DMA, blocks | none (default), `litex` (`hls_litex.add_hls(soc, hw_dir, package_dirs)`) |
  | runtime (`EHLS.Runtime`) | what the generated functions call on the CPU to use the hardware | none (default: CPU only, no clauses that call the hardware); packages of their own: `EHLS.Runtime.AtomVM` (ehls_atomvm: `:hwstream` NIFs, needs `litex`), `EHLS.Runtime.Nerves` (ehls_nerves) |

  They are chosen at compile time, as above; a
  combination that does not fit (AtomVM without LiteX, say) stops the compile. The device and SoC
  backends' Python files are in `priv/backend/<name>`.

  ## Files a target gets

  For those writing a target. `mix ehls.compile --out DIR [--with FILE]... FILE...` writes to
  `DIR/hw`:

  | file | contents |
  |---|---|
  | `<kernel>.sv` | a fixed-schedule module (priv/static_hw.py: a state machine over the function's blocks, its tables and memories inside; with a memory also the ports `restart`, `cpu_addr` / `cpu_req` / `cpu_q` / `cpu_done` of a memory space) or a CIRCT `--dynamic-hw` module, the same ports: inputs `in0..` (the argument's values, the state's, the level arguments, the memory space of a dynamic one, a start token), outputs `out0..` (the result's values, the next state's, a done token), each with valid / ready |
  | `<kernel>_space.v` | a dynamic kernel's tables and memories (one address space module) |
  | `<kernel>.sig` | JSON: types, state and its initial value, the arguments after the first (`args`, each with its `kind`), the bound of an output list (`list`, n for list(t, n), none when one element goes out for each in), memories; `schedule: "static"` for a fixed-schedule kernel, with its `latency` (clocks) when it has no loop, `loops`; `"pipelined"` for one taking an element every clock (priv/pipeline_hw.py): a module with its state inside (parameter `INIT`) and streams for ports, `s_*` in, `m_*` out, `arg0..` the level arguments, `restart`, `in_flight`, `state_out`, with a memory the `cpu_*` ports; `static_mem` (the address width and regions of its memories) |
  | `kernels.json`, `pipelines.json`, `peripherals.json`, `packages.json` | the kernels, the instances (each stage a kernel or a block with its package's gateware), the peripherals, the packages (their options, registers with their numbers, and tables) |

  and what the runtime backend generates, if there is one (AtomVM: `DIR/gen/hw_kernels.erl`,
  the instance / CPU end / state / level indices, a package's registers by `reg/2` and its table by
  `data/2`, the runtime's module by `runtime/0`).

  A kernel module is awkward to put on a stream as it is, so `priv/verilog/` has adapters
  around it: `hls_stream_adapter.v` (a kernel without state, one element in, one out) and
  `hls_state_adapter.v` (state in registers, tuples, a list as the output). Both connect through valid / ready /
  data streams (an element moves in a clock where valid and ready are both 1), with one clock and a
  synchronous reset.

  With a runtime backend the generated functions call its module (`EHLS.runtime/0`; AtomVM:
  `:hwstream`): `pipe_enable(instance, on)` (a start once the stop has finished; `:timeout` instead of `:ok` when that did not come in time, started all the same),
  `level_start(level, pipeline, words)` (an instance of levels: its arguments' words, then the start; the count of that start or `:stopped`), `peek(stage, words)` (one state; error `:timeout` when a held stage's keeps changing), `end_send/5`, `end_request/5`, `end_cancel/1` (a transfer on a CPU end,
  ending in a message), `end_push(end, pipeline, words)` (one element without DMA: `:ok`, `:full` or `:stopped`), and a block package's
  registers `reg_read(reg)`, `reg_write(reg, value)` (`registers/0` of `EHLS.Blocks`).
  """

  @known %{
    device: %{"generic" => EHLS.Device.Generic, "gowin_gw5a" => EHLS.Device.GowinGW5A, "ultrascale" => EHLS.Device.UltraScale},
    soc: %{"litex" => EHLS.SoC.LiteX},
    # elixir-hls has none: they are packages of their own, named by their module
    runtime: %{}
  }

  @env %{device: "EHLS_DEVICE", soc: "EHLS_SOC", runtime: "EHLS_RUNTIME"}

  @doc "The device backend (a module implementing `EHLS.Device`)."
  def device, do: get(:device) || EHLS.Device.Generic

  @doc "The SoC backend (`EHLS.SoC`), or nil."
  def soc, do: get(:soc)

  @doc "The runtime backend (`EHLS.Runtime`), or nil."
  def runtime, do: get(:runtime)

  @doc "The three backends; raises when they do not combine."
  def check! do
    {d, s, r} = {device(), soc(), runtime()}

    # the CPU target (EHLS_TARGET=cpu, mix ehls.compile --target cpu) makes no circuit, so no SoC. A runtime is a package that
    # depends on this one: while this one is compiled with EHLS_RUNTIME set (a board's first build), it is not there yet
    if r && Code.ensure_loaded?(r) && r.socs() != [] && System.get_env("EHLS_TARGET") != "cpu" && (s == nil or s.name() not in r.socs()),
      do:
        raise(
          ArgumentError,
          "HLS: the runtime #{inspect(r)} needs a SoC backend of #{inspect(r.socs())}, not #{inspect(s)}"
        )

    {d, s, r}
  end

  @doc false
  # a known backend by its short name (an atom, as `EHLS.Blocks.soc/0` gives it), else nil
  def known(kind, name), do: Map.get(@known[kind], to_string(name))

  @doc false
  # every known backend of a kind
  def all(kind), do: Map.values(@known[kind])

  @doc false
  # does the build say it has none (EHLS_SOC=none, ...)?
  def none?(kind), do: System.get_env(@env[kind]) == "none"

  @doc false
  # a backend by short name, "none", or module name; from the environment, else the config, else the board's
  def get(kind), do: get(kind, &EHLS.Target.mix_backends/0)

  defp get(kind, board) do
    case System.get_env(@env[kind]) do
      v when v in [nil, ""] ->
        case Application.fetch_env(:elixir_hls, kind) do
          {:ok, m} -> m
          :error -> board.()[kind]
        end

      "none" -> nil
      v -> resolve(kind, v)
    end
  end

  defp resolve(kind, v) do
    m =
      Map.get_lazy(@known[kind], v, fn ->
        if v =~ ~r/^[A-Z]/ or String.starts_with?(v, "Elixir."),
          do: Module.concat([String.replace_prefix(v, "Elixir.", "")]),
          else:
            raise(
              ArgumentError,
              "#{@env[kind]}=#{v}: one of #{Enum.join(Map.keys(@known[kind]) ++ ["none"], ", ")} or a module"
            )
      end)

    Code.ensure_loaded(m)
    m
  end

  @doc """
  The backends of a build for a board as environment variables, for a target's step that runs `mix ehls.compile`: those the
  environment or the application's config names, else the target's (`c:EHLS.Target.backends/0`).
  """
  def env(target) do
    for {kind, var} <- Enum.sort(@env),
        do: {var, with(m when m != nil <- get(kind, fn -> EHLS.Target.backends(target) end), do: inspect(m)) || "none"}
  end

  @doc false
  # the backends in use, for the elixirc that mix ehls.compile runs: it reads neither the config nor Mix's target
  def chosen_env, do: for({kind, var} <- @env, m = get(kind), do: {var, inspect(m)})

  @doc "The directory of a backend's files (Python, C, Erlang) in elixir-hls' `priv/backend`."
  def priv(name), do: Path.join([to_string(:code.priv_dir(:elixir_hls)), "backend", name])
end

defmodule EHLS.Device do
  @moduledoc """
  A device backend: the FPGA family. It acts inside the compile: the buffers cut a kernel's
  combinational paths where its estimated delay exceeds the budget (priv/pipeline_buffers.py).
  """

  @doc "The short name (`EHLS_DEVICE`)."
  @callback name() :: String.t()

  @doc "Delay budget in ns per register stage (`PIPE_BUDGET` overrides it)."
  @callback budget() :: number()

  @doc """
  The delay model, ns: `"shift"` / `"add"` / `"mul"` (`[base, per bit]`; shifts by a constant
  are wires), `"logic"`, `"select"`, `"div_per_bit"`, `"other"` (one number each). `"products"`, where the DSPs add up
  their products over wires of their own: the most of them in one clock, and that sum's delay (`[most, base, per product]`);
  without it adders in logic do.
  """
  @callback delay_model() :: map()

  @doc """
  Whether a block RAM of the device, written on one port and read on the other in the same clock at the same address,
  gives the old word. Without it (the default) a kernel that reads and writes a memory writes it in a later clock than it reads it, and an element whose place
  is still to be written waits.
  """
  @callback read_while_writing?() :: boolean()

  @doc """
  Whether a build for the device takes the lines of SDC a package gives: those of its pins' `timing:` and its Verilog modules'
  `sdc:` (`EHLS.Blocks`). Without it (the default) it does; where it says `false`, `mix ehls.compile` warns of each.
  """
  @callback takes_sdc?() :: boolean()
  @optional_callbacks read_while_writing?: 0, takes_sdc?: 0

  @doc false
  def takes_sdc?(device), do: not (Code.ensure_loaded?(device) and function_exported?(device, :takes_sdc?, 0)) or device.takes_sdc?()

  @doc false
  def read_while_writing?(device), do: Code.ensure_loaded?(device) and function_exported?(device, :read_while_writing?, 0) and device.read_while_writing?()

  @doc false
  # the rough model used so far: carry chains grow with the width, multipliers are slow
  def default_model do
    %{
      "shift" => [1.5, 0.1],
      "logic" => 0.6,
      "select" => 0.8,
      "add" => [1.2, 0.05],
      "mul" => [7.0, 0.1],
      "div_per_bit" => 4.0,
      "other" => 1.0
    }
  end
end

defmodule EHLS.SoC do
  @moduledoc """
  A SoC backend: builds the circuits (`<out>/hw`: kernels.json, pipelines.json,
  packages.json, peripherals.json) into a system on chip with its control bus and DMA, and
  provides the blocks every SoC of its kind has. Its build code lives in
  `priv/backend/<name>` (`EHLS.Backend.priv/1`).
  """

  @doc "The short name (`EHLS_SOC`); block packages name it in `c:EHLS.Blocks.soc/0`."
  @callback name() :: atom()

  @doc "The block packages every module gets (`EHLS.Blocks`), e.g. a `ticks` source."
  @callback blocks() :: [module()]
end

defmodule EHLS.Runtime do
  @moduledoc """
  A runtime backend: what the generated functions call on the CPU to use the hardware.

  The generated code calls `module()`: `pipe_enable(pipeline, on)`, `level_start(level, pipeline, words)`,
  `peek(stage, words)`, an instance's CPU ends `end_send/5`, `end_request/5`, `end_cancel/1`, `end_push/3`,
  `pack(list, layout)` and `unpack(binary, layout)` (as `EHLS.pack/2` and `EHLS.unpack/2`, `layout` a value's bits, negative when signed, or a tuple of those), and block
  packages `reg_read(reg)`, `reg_write(reg, value)` (`c:EHLS.Blocks.registers/0`),
  `memory_read(mem, offset, count)`, `memory_write(mem, offset, binary)` (their memories,
  `c:EHLS.Blocks.endpoints/1`), with indices from the generated module `:hw_kernels` that
  `generate/1` writes (`runtime/0` there names `module()`, `reg/2`, `memory/2` and `data/2` serve
  the packages). The behaviour assumes no
  particular VM: a call may block, be served by a process or go through Linux.
  """

  @doc "The short name (`EHLS_RUNTIME`)."
  @callback name() :: atom()

  @doc "The module the generated functions call."
  @callback module() :: module()

  @doc "The SoC backends it works with (their names); `[]`: any."
  @callback socs() :: [atom()]

  @doc "Writes what the application needs at run time (e.g. `<out>/gen/hw_kernels.erl`) from `<out>/hw`."
  @callback generate(out :: Path.t()) :: :ok

  @doc "For `--target cpu`: writes the NIF kernels' table and index (e.g. `<out>/gen/ehls_nif_kernels.c`) from `<out>/cpu`."
  @callback generate_nif(out :: Path.t()) :: :ok

  @doc """
  Whether circuits reach memories by themselves (`EHLS.Memory`). `module()` then has `storage_make(bytes)`, a memory, all 0: `{:ok, place}` or
  `{:error, reason}`; `storage_get(place, at, bytes)` and `storage_set(place, at, binary)`, the CPU's way to its bytes; `storage_give(names, place)`, the
  memory for circuits to use, `names` the numbers they have it by (`:hw_kernels.storage/1`): `:ok`, at once where they have it already, or
  `{:error, :busy}` while they use another; and `storage_load(names, "")`, which takes from them the one they have. Without it an instance with a memory
  stops the compile.
  """
  @callback storage?() :: boolean()

  @optional_callbacks generate_nif: 1, storage?: 0

  @doc """
  Writes the build's index module, `<out>/gen/hw_kernels.erl`, from `<out>/hw`: the numbers of the instances, CPU
  ends, states, levels, topics, registers and memories the generated functions use, whatever the runtime, and
  `runtime/0`, which names `module` (`c:module/0`). For a backend's `c:generate/1`.
  """
  @spec write_indices(Path.t(), module()) :: :ok
  def write_indices(out, module) do
    script = Path.join(:code.priv_dir(:elixir_hls), "gen_hw_kernels.py")
    File.mkdir_p!(Path.join(out, "gen"))
    args = [script, Path.join(out, "hw"), Path.join([out, "gen", "hw_kernels.erl"]), Atom.to_string(module)]

    case System.cmd("python3", args, stderr_to_stdout: true) do
      {_, 0} -> :ok
      {msg, _} -> raise "gen_hw_kernels.py: #{msg}"
    end
  end
end
