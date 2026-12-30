defmodule EHLS.Blocks do
  @compile {:no_warn_undefined, :hw_kernels}
  @moduledoc """
  A package of blocks for `definstance` (sources, sinks, fixed stream functions in
  the FPGA) and of SoC peripherals, e.g. a board's I/O, for one SoC backend (`soc/0`). A
  module of the package implements this behaviour; an application names it in
  `use EHLS, blocks: [...]` (the SoC backend's built-in ones, `c:EHLS.SoC.blocks/0`, come
  along):

      defmodule MyApp do
        use EHLS, blocks: [EHLS.USBHost, {EHLS.I2S, pins: [dout: "j5:7"]}, EHLS.ILI9486],
          peripherals: [:lcd]

        definstance radio do
          usb_bulk_in() |> ... |> i2s_out()
        end
      end

  The FPGA side of a package (`gateware/0`) is what its SoC backend builds, in the form that
  backend documents (e.g. `EHLS.SoC.LiteX`); the application's options to the package
  (`use EHLS, blocks: [{Pkg, pins: [...]}]`) go to it. A package used with another SoC
  backend than its own stops the compile.

  Options that depend on how the board is wired (pins, which PHY) can come from the config
  instead, over those in the source, so that one application builds for several layouts:

      # config/config.exs (or a local.exs): the display on J4, I2S in one row of J5
      config :elixir_hls,
        block_options: [
          {EHLS.I2S, pins: [dout: "j5:3", bclk: "j5:2", lrclk: "j5:1"]},
          {EHLS.ILI9486, pins: [sclk: "j4:3", mosi: "j4:2"]}
        ]

  Each entry is merged over the options of that package in every module that uses it,
  nested keyword lists key by key in the source's order (`pins:` above changes only the pins it
  names; new keys come after). The config
  adds no packages (which packages a target builds is its own config, e.g. ehls_tang25k_riscv's
  `blocks:`): a module that does not use one leaves its entry out; an entry that is no
  `{package, options}` stops the compile.

  A module for several boards, whose blocks come from another package on each, leaves the packages to the
  config too: `use EHLS, blocks: :config` takes every entry of `block_options:` (`{package, []}` for one
  without options), and the module only says `usb_bulk_in()`:

      # config/kr260.exs; the Tang's has {EHLS.USBHost, []}
      config :elixir_hls, block_options: [{EHLS.KR260.USB, []}, {EHLS.I2S, pins: [...]}]

  Two packages on the same pin stop `mix ehls.compile`, as the pins are written: in `endpoints/1`, in `EHLS.GPIO`'s options, and in a
  `pins:` option of a package in its SoC backend's form (`pins: [dout: "j5:3"]`). A default pin in such a package's own source is not seen there.

  ## A package written in elixir-hls

  A package can have its circuits in Elixir instead of in its SoC backend's form. `endpoints/1` says what they reach
  outside them, the registers of the CPU and the package's source blocks, and the circuits are the
  `definstance ..., on: :fpga` of the module `<package>.Circuits`:

      defmodule MyPkg do
        use EHLS.Blocks

        def endpoints(_options),
          do: %{limit: {:register, :w, 8, written: :limit_written},
                shown: {:register, :r, 8},
                limits: {:source, :u8, buffer: 16}}
      end

      defmodule MyPkg.Circuits do
        use EHLS, blocks: [MyPkg]

        definstance limits, on: :fpga do
          input(:limit) |> output(:shown)
          input(:limit) |> to_event(on: :change) |> output(:limits)
        end
      end

  The rest has a default with `use EHLS.Blocks`, and is written only where it is to be another:

  | | Default |
  |---|---|
  | `c:soc/0` | `:litex` |
  | `c:gateware/0` | the module's name, `"my_pkg"` of `MyPkg`, `"my_pkg_lamp"` of `MyPkg.Lamp` |
  | `c:peripherals/0` | `[]` |
  | `c:circuits/0` | `[MyPkg.Circuits]`, with `endpoints/1` |
  | `c:blocks/0`, `c:types/0` | the sources and sinks of `endpoints/1`, as it gives them for the application's options |

  An application that uses the package (`use EHLS, blocks: [MyPkg]`) builds these circuits with
  its own: `mix ehls.compile` compiles their source files too, found by their modules. The CPU
  writes `limit` and reads `shown` by name (`c:registers/0`); a pipeline takes `limits()` as a
  source. In the circuits, a written register is a value in `:sys`, 0 from the reset, and
  `written:` names a `u1` that is 1 in the cycle after each write by the CPU; a source takes events
  of its type in `:sys` (a FIFO `buffer:` deep, a new event dropped while it is full, emptied while
  the instance that uses it is stopped). The SoC backend joins them (LiteX: ehls_package.py, the
  registers CSRs `<gateware>_<name>`); such a package has no Python module of its own.

  `mix ehls.compile` compiles a circuit module's whole source file (each package's
  `check_sources/2` reads it too), but only the modules of `circuits/0` give gateware: keep a
  circuit module in a file of its own, or with the package's other circuit modules.

  The circuits are compiled with their own `use EHLS` options to the package. Endpoints that depend
  on options (a width, which registers) must come out the same as in the application's modules,
  else the build stops: give such options in the config (`block_options`), which every module gets.
  """

  @typedoc """
  kind: :source (first stage, gives a stream), :block (stream in and out), :sink (last stage, takes
  a stream) or :level (last stage, takes a stream and keeps a level, e.g. `hold`)
  """
  @type block :: {:source | :block | :sink | :level, arity :: non_neg_integer()}

  @doc "The SoC backend the package is for (`c:EHLS.SoC.name/0`). `:litex` with `use EHLS.Blocks`."
  @callback soc() :: atom()

  @doc """
  The blocks: name => {kind, number of integer arguments}. The sources (`{:source, 0}`) and sinks (`{:sink, 0}`) of
  `c:endpoints/1` are blocks without being named here.
  """
  @callback blocks() :: %{atom() => block()}

  @doc """
  The package's sources that can wait: a word stays until it is taken. A stream to the CPU from any
  other source needs `overflow: :drop`. (A package written in elixir-hls gives its sources `ready:` in
  `endpoints/1` instead.)
  """
  @callback waits() :: [atom()]

  @doc """
  What the package's blocks take and give: name => `{in, out}`, each a type (`:u8`, `{:s16, :s16}`), `:any` (takes every type) or
  `nil` (nothing). A block not named here works on `:u32`; those of `c:endpoints/1` have their type there.
  """
  @callback types() :: %{atom() => {term(), term()}}

  @doc "The SoC peripherals an application can ask for with `use EHLS, peripherals: [...]`. `[]` with `use EHLS.Blocks`."
  @callback peripherals() :: [atom()]

  @doc """
  The package's gateware, as its SoC backend names it. With `use EHLS.Blocks` the module's name, `"my_pkg_lamp"` of
  `MyPkg.Lamp`. No two packages of a design have the same.
  """
  @callback gateware() :: String.t()

  @doc """
  The package's registers the CPU reads and writes: name => `:r` or `:w`. The runtime reaches
  them by number (`:hw_kernels.reg(gateware, name)`, the runtime's `reg_read/1`, `reg_write/2`),
  so that a simple block needs no code of its own in the VM. The SoC backend says what a name
  is in its circuit (LiteX: the CSR `<gateware>_<name>`).

  Write the access as it is, `runtime().reg_read(:hw_kernels.reg(gateware, name))`, without
  keeping the numbers yourself: in a module placed as C the build turns the name into its number
  (a constant for literal names, a table of the C for names in terms).
  """
  @callback registers() :: %{atom() => :r | :w}

  @doc """
  The application's options to the package checked and put in the form its gateware gets;
  raises on what cannot be built. Without it they go as they are.
  """
  @callback options(keyword()) :: term()

  @doc """
  From those options, what the package looks up on the CPU: key => value, a tuple of integers
  and atoms or one of them (`:hw_kernels.data(gateware, key)`; `:undefined` for another key).
  """
  @callback table(term()) :: map()

  @doc """
  Problems in the application's sources that the compile cannot see, e.g. calls that cannot
  work: `[{file, line, message}]`. `table` is the package's table as in packages.json. They stop
  `mix ehls.compile`.
  """
  @callback check_sources(files :: [Path.t()], table :: map()) :: [{Path.t(), integer(), String.t()}]

  @doc """
  Checks a stage using one of the package's blocks, `name` and its literal arguments, given the
  package's table; raises `ArgumentError` on what cannot be built.
  """
  @callback check_stage(name :: atom(), args :: list(), table :: map()) :: any()

  @doc """
  What a stage using one of the package's blocks changes in the package's table: key => value.
  They go into packages.json, so `:hw_kernels.data/2` and `check_sources/2` see them.
  """
  @callback stage_table(name :: atom(), args :: list(), table :: map()) :: map()

  @doc "Named value ports with a direction, width, and ordered provider ports."
  @callback level_ports(term()) :: map()

  @doc """
  The modules whose `definstance ..., on: :fpga` are the package's gateware, instead of a module of
  its SoC backend: the SoC backend joins them to the SoC through `c:endpoints/1`, and an application
  that uses the package builds them with its own circuits (`mix ehls.compile` compiles their sources
  too). `gateware/0` still names the package (its registers are `<gateware>_<name>`). With `use EHLS.Blocks` and
  `c:endpoints/1` it is the module `Circuits` under the package's.
  """
  @callback circuits() :: [module()]

  @doc """
  The ends of the package's circuits (with `c:circuits/0`), name => one of:

    * `{:register, :w, width}` or `{:register, :w, width, written: event}`: a register the CPU writes;
      in the circuits `input(name)`, a value in `:sys` (0 from reset); `input(event)` is `1` in the
      cycle the written value is new in (each write of the CPU, whatever it wrote), else `0`;
    * `{:register, :r, width}`: a register the CPU reads; in the circuits `output(name)`;
    * `{:source, type, buffer: depth}` or `{:source, type, buffer: depth, ready: level}`: the package's
      source block of that name, giving `type`: in the
      circuits `output(name)` of an event, or `output(name, when: &f/1)` of a clocked signal (as
      `to_stream`, `buffer:` from the endpoint), in `:sys` or in another clock domain (then its FIFO
      crosses to `:sys`); the application's pipeline takes it as `name()`. Without `ready:` a word that
      comes while the FIFO is full is dropped. With it the source waits: `input(level)` (`u1`, read in
      the domain of the output, by the definstance that outputs to the source) is 1 while the source
      takes a word, and a word goes in only in a cycle where it is offered and `level` is 1, so the
      circuits hold it until then (valid / ready; a clocked signal with `when:`, not an event). While
      the pipeline that takes it is stopped, or when none does, the source takes every word and drops
      it. One pipeline takes it, and its stream to the CPU needs no `overflow: :drop`. A FIFO crossing
      clocks has no reset: after a stop nothing goes in, and the stop is through (the next start waits
      for it; the start after a reset of `:sys` too) once it is drained, with the circuits' clock
      running; the start reaches the circuits' clock a few of its cycles later (what is offered before,
      dropped). While the circuits' domain is in reset, `level` is 0 and nothing goes in (if a pipeline
      takes the source);
    * `{:memory, :w | :r, type, depth}` or `{:memory, mode, type, depth, at: offset}`: a memory the CPU
      and the circuits share, `depth` elements of `type` (`:u8`, `:u16`, `:u32`, or
      signed), a power of two, at least two elements and one 32-bit word. `:w` the CPU writes and the circuits read:
      `read(name, at)` in a `definstance` is the element at `at`, a clock later. `:r` the circuits write and the CPU reads:
      `write(name, at, data, when: we)`, a line of its own, puts `data` at `at` in the clocks `we` is 1 (without `when:`, in each), and nothing
      while its clock domain is in reset. Each at one place, all its signals in one clock domain; the memory
      is a block RAM with a port on each side's clock. The CPU sees it in 32-bit words,
      the elements packed little-endian, at `offset` bytes in the package's memory window (by default
      the lowest offset free for it, aligned to its size, the memories without `at:` taken by name);
      the CPU reaches it by name, `EHLS.Memory.of(package, name)`, in an agent, and uses it with
      `EHLS.Memory.read/2` and `write/3`. Its content is 0 at power-on and kept through resets; a word is used
      by one side at a time, handed over by the package's registers;
    * `{:sink, type}`: the package's sink block of that name, taking
      `type` (an integer of up to 64 bits, or a tuple of fields of up to 32 bits). The
      application's pipeline ends in it, `xs |> name()`; at most one does. In the circuits `input(name)` is an event in
      `:sys`, one for each value that arrives, two equal ones in a row too. `to_value(initial: v)` holds the last as a value,
      `v` until the first after the SoC's reset, kept while the pipeline is stopped; `to_clocked(:sys, initial: v)` gives
      `{valid, value}`, `valid` 1 for one cycle a value; `to_stream(buffer: n, overflow: :drop)` a stream (of up to 32 bits a field). The sink takes a
      value a cycle and does not wait for the circuit: one that is busy with the last value keeps the next, or loses it;
    * `{:port, :in | :out, width}`: a level in `:sys` between the package's circuits and the
      application's, 1 to 64 bits, without the CPU. `:in` the circuits drive with `output(name)` and the
      application reads with `input(name)`; `:out` the other way round. One side drives it; it is 0 if
      nothing does. The reading side sees it a cycle later (registered: no loop through two ports);
    * `{:wire, width}`: a level between the package's own circuits, 1 to 64 bits: one definstance
      drives it with `output(name)` (a signal synchronous to its clock), others read it with
      `input(name, clock: c)` on the same clock (`input(name)` in `:sys`), in the same cycle,
      unregistered, as a wire between two modules; no clock or reset. A loop through wires needs a
      register in it (judged by the steps' logic: a field of an `output: :comb` step from its state
      breaks it; by wires and fields, not bits). Every wire read is driven; only the package's own
      circuits see its wires;
    * `{:pins, :in | :out, pins, opts}`, `{:bus, pins, opts}`, `{:clock, pin, period_ns}`: the package's
      pins (a pin or a list), for its own circuits: an input read with `input(name, clock: c)`, an output
      driven with `output(name)` (0 if nothing drives it), a bus read on its pins and driven with
      `output(name)` while its enable (`enable: name`, an endpoint of one bit) is 1, a clock pin for `clock_domain(..., clock: name)` (its period constrained, asynchronous to
      the other clocks). Options: `io_standard:` (`"LVCMOS33"`), an input's `pull:` (`:up`, `:down`,
      `:none`), `timing:` against a clock pin of the package, in ns: `[clock: c, min: , max: ]` (an
      input's arrival after the edge), `[clock: c, setup: , hold: ]` (what the chip an output drives
      needs), a bus both; such a pin is used in the domain of that clock, and the SoC backend constrains
      it and reports its paths. The endpoints may depend on the options (a part of a panel present or not);
    * `{:pads, pins, opts}`: pins handed as they are to a port of one of the package's Verilog modules
      (`c:verilog/1`), which has their I/O buffers (no register, no tristate from the backend): one pin or a
      list (`"j4:0"`), or the subsignals of one resource as a keyword list, a differential pair
      `[p: "j4:0", n: "j4:4"]`. Options: `io_standard:` (`"LVCMOS33"`; `"LVDS25"`, `"LVCMOS33D"`, ...), `pull:`
      (`:up`, `:down`, `:none`; no pull constraint unless given), `drive:` (mA), `vccio:` (the bank's, `"3.3"`), `diff_termination: :off` (the
      on-chip differential termination off where the pins' bank has one: the device backend knows which). The
      package's circuits do not read or drive them;
    * `{:clock, :module, period_ns}`: a clock that a port of one of the package's Verilog modules drives (a
      PLL's or a divider's output), for `clock_domain(..., clock: name)`; asynchronous to the other clocks. Its
      period is the module's to constrain (its `sdc:`), not the backend's. `{:clock, :module, period_ns, related:
      other}`: from the same source as another such clock, edges coinciding, an integer ratio of the periods (one
      PLL's outputs, a divider's); the circuits cross between their domains with `cdc(..., mode: :related)`, one
      register, and the module's `sdc:` times the two together. The clock named names none itself; several may
      name the same one, and are then related to each other too.

  The registers are the package's `registers/0` as well (the runtime's `reg_read` / `reg_write`).
  """
  @callback endpoints(term()) :: map()

  @doc """
  The package's Verilog modules for its options (with `c:circuits/0`): what only the device's primitives can do (PLLs,
  serializers, differential buffers), written in Verilog and placed beside the circuits. Name => a map:

    * `module:` the Verilog module's name; `sources:` its files and those it instantiates (absolute paths, e.g.
      `Path.expand("../gateware/rtl/x.v", __DIR__)`, `.v` / `.sv`); `parameters:` (optional) name => an integer or
      a string;
    * `ports:` the module's port => where it goes. The backend does not read the Verilog: each port says its
      direction.
        * `{:in, wire}`: a wire of the package (`{:wire, w}`) that a circuit drives; `{:in, integer}` a constant;
          `{:in, {:clock, :board, hz}}` the board's clock (the platform's default clock), whose frequency must be
          `hz`;
        * `{:out, wire, clock: c}`: the module drives the wire, synchronous to `c` (a clock of the package, or
          `:sys`), where the circuits read it; `{:out, clock}`: it drives a `{:clock, :module, period}` endpoint;
        * `{:in | :out | :inout, {:pads, name}}` or `{..., {:pads, name, subsignal}}`: a `{:pads, ...}` endpoint
          or one subsignal of it;
    * `sdc:` (optional) lines of SDC for the build (the module's clocks: `create_clock` on its primitives' pins,
      groups, uncertainty), `{instance}` standing for the module's instance in the Verilog (`<gateware>_<name>`).
      Like the Verilog, they are the device's.

  A module's outputs are taken as registered: a path in one cycle through it, from a wire it reads to one it drives,
  is the module's to avoid. Every `{:clock, :module, _}` endpoint is driven by one module port and every
  `{:pads, ...}` endpoint goes to a module.
  """
  @callback verilog(term()) :: map()

  @doc """
  The names of the word ports of the package's memories (`{:memory, ...}` in `c:endpoints/1`) when one of its circuits
  is written as a Verilog module by itself (`mix ehls.verilog --instance`): memory name => `%{adr: "...", dat_w: "...",
  we: "..."}` for a `:w` memory, `%{adr: "...", dat_r: "..."}` for an `:r` one, so that the module has the ports of
  another (a hand-written one it is compared with). A memory not named here has `<name>_adr`, `<name>_dat_w`,
  `<name>_we` or `<name>_dat_r`. A board build does not use them: there the CPU reaches the memories over the bus.
  """
  @callback memory_ports(term()) :: map()

  @optional_callbacks blocks: 0, waits: 0, types: 0, registers: 0, options: 1, table: 1, check_sources: 2, check_stage: 3, stage_table: 3, level_ports: 1,
                      circuits: 0, endpoints: 1, memory_ports: 1, verilog: 1

  @doc false
  defmacro __using__(_opts) do
    quote do
      @behaviour EHLS.Blocks
      @before_compile EHLS.Blocks
    end
  end

  @doc false
  # what a package leaves out, of what does not depend on its options (blocks/0 and types/0: used/2)
  defmacro __before_compile__(env) do
    unless Enum.any?([endpoints: 1, blocks: 0, peripherals: 0, circuits: 0, level_ports: 1, registers: 0], &Module.defines?(env.module, &1, :def)),
      do: raise(CompileError, file: env.file, line: env.line, description: "#{inspect(env.module)}: a block package has endpoints/1, def endpoints(options), or blocks/0")

    defaults = [soc: :litex, peripherals: [], gateware: gateware_of(env.module)]
    ends? = Module.defines?(env.module, {:endpoints, 1}, :def)
    defaults = if ends?, do: defaults ++ [circuits: [Module.concat(env.module, Circuits)]], else: defaults

    for {name, value} <- defaults, not Module.defines?(env.module, {name, 0}, :def) do
      quote do
        @impl EHLS.Blocks
        def unquote(name)(), do: unquote(value)
      end
    end
  end

  defp gateware_of(module), do: module |> Module.split() |> Enum.map_join("_", &(&1 |> Macro.underscore() |> String.replace("/", "_")))

  @doc false
  # a package as a module uses it, once describe/3 has checked it: {package, blocks, types}. The sources and sinks of its
  # endpoints for these options, and what it says itself
  def used(package, options \\ []) do
    said = fn f -> if Code.ensure_loaded?(package) and function_exported?(package, f, 0), do: apply(package, f, []), else: %{} end

    ends =
      if Code.ensure_loaded?(package) and function_exported?(package, :endpoints, 1),
        do: package.endpoints(if(function_exported?(package, :options, 1), do: package.options(options), else: options)),
        else: %{}

    {blocks, types} = of_ends(ends)
    {package, Map.merge(blocks, said.(:blocks)), Map.merge(types, said.(:types))}
  end

  # the blocks and types of the sources and sinks among endpoints
  defp of_ends(ends) do
    blocks = for {name, e} <- ends, kind = %{source: {:source, 0}, sink: {:sink, 0}}[elem(e, 0)], into: %{}, do: {name, kind}
    types = for {name, e} <- ends, Map.has_key?(blocks, name), into: %{}, do: {name, if(elem(e, 0) == :source, do: {nil, elem(e, 1)}, else: {elem(e, 1), nil})}
    {blocks, types}
  end

  # those of a module (used/2, or the packages alone) after the defaults
  defp all_used(packages) do
    packages = Enum.map(packages, &if(is_tuple(&1), do: &1, else: used(&1)))
    Enum.map(defaults(Enum.map(packages, fn {p, _, _} -> p end)), &used/1) ++ packages
  end

  defp package_of(packages, gateware), do: Enum.find_value(all_used(packages), fn {p, _, _} -> p.gateware() == gateware && p end)

  @doc false
  # every stage using a block of the packages checked by its package, if it does that
  def check_stages!(stages, packages, tables) do
    for %{block: block, args: args, gateware: gateware} = stage <- stages,
        p = package_of(packages, gateware),
        Code.ensure_loaded?(p) and function_exported?(p, :check_stage, 3) do
      EHLS.Error.at(stage[:line], fn ->
        p.check_stage(String.to_atom(block), args, Map.get(tables, gateware, %{}))
      end)
    end

    :ok
  end

  @doc false
  # the stages, those whose package says so with `table_update` for the description
  def stage_tables(stages, packages, tables) do
    for st <- stages do
      with %{block: block, args: args, gateware: gateware} <- st,
           p when p != nil <- package_of(packages, gateware),
           true <- Code.ensure_loaded?(p) and function_exported?(p, :stage_table, 3),
           update when update != %{} <- p.stage_table(String.to_atom(block), args, Map.get(tables, gateware, %{})) do
        Map.put(st, :table_update, update)
      else
        _ -> st
      end
    end
  end

  @doc false
  # [{package, options}] of a module with the application's block options merged over the options;
  # `:config` for the packages (`blocks: :config`): those of the config.
  # With the module's env (`use EHLS`): its config read as compile-time config (always, so that a change
  # recompiles the module), or EHLS_BLOCK_OPTIONS when set (an elixirc of mix ehls.compile, see options/0).
  def configured(packages, config_or_env \\ [])

  def configured(packages, %Macro.Env{} = env) do
    config = Application.compile_env(env, :elixir_hls, :block_options, [])
    configured(packages, from_env() || config)
  end

  def configured(:config, config) do
    check!(config)

    for {m, _} <- config, Code.ensure_compiled(m) != {:module, m},
        do: raise(ArgumentError, "blocks: :config: no package #{inspect(m)} (config :elixir_hls, block_options:) among the dependencies")

    config |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.map(&{&1, []}) |> configured(config)
  end

  def configured(packages, config) do
    check!(config)

    # only the entries of packages the module uses: those are loaded already (another one could be
    # compiling and wait on this module); the others are left out. An entry's [] changes nothing (an
    # empty list inside it empties that list).
    for {m, o} <- packages do
      Enum.reduce(config, {m, o}, fn
        {^m, []}, acc -> acc
        {^m, c}, {m, o} -> {m, merge_options(o, c)}
        _, acc -> acc
      end)
    end
  end

  defp check!(config) do
    unless is_list(config), do: raise(ArgumentError, "config :elixir_hls, block_options: a list of {package, options}, not #{inspect(config)}")

    for entry <- config do
      unless match?({m, o} when is_atom(m) and is_list(o), entry) do
        raise ArgumentError, "config :elixir_hls, block_options: takes {package, options} entries, not #{inspect(entry)}"
      end
    end

    config
  end

  @doc false
  # The application's block options as its compiles take them: EHLS_BLOCK_OPTIONS when set, else its
  # config. elixirc (mix ehls.compile's circuits and CPU code) reads no application config, and a target
  # may run mix ehls.compile in elixir-hls' own project: so EHLS.Build hands them to the commands of its
  # steps as EHLS_BLOCK_OPTIONS (options_env/0), and mix ehls.compile on to its elixirc.
  # (elixirc compiles from scratch every time, so a change of EHLS_BLOCK_OPTIONS leaves no stale module.)
  def options, do: check!(from_env() || Application.get_env(:elixir_hls, :block_options, []))

  @doc false
  # {"EHLS_BLOCK_OPTIONS", value} for a child command ("" when there are none: an inherited one is cleared)
  def options_env do
    case options() do
      [] -> {"EHLS_BLOCK_OPTIONS", ""}
      o -> {"EHLS_BLOCK_OPTIONS", o |> :erlang.term_to_binary() |> Base.encode64()}
    end
  end

  defp from_env do
    case System.get_env("EHLS_BLOCK_OPTIONS") do
      v when v in [nil, ""] ->
        nil

      v ->
        try do
          # made by the parent build (options_env/0), whose environment it is; not :safe: its atoms
          # (option names) may be new to this process
          v |> Base.decode64!() |> :erlang.binary_to_term()
        rescue
          _ -> raise ArgumentError, "EHLS_BLOCK_OPTIONS: not the block options as EHLS.Build hands them on"
        end
    end
  end

  # keeps the source's order (e.g. GPIO numbers its pins in it), new keys after; [] empties a list;
  # a key given twice in the config: the last one
  defp merge_options(o, c) do
    if Keyword.keyword?(o) and Keyword.keyword?(c) and c != [] do
      c = Enum.reverse(c) |> Enum.uniq_by(&elem(&1, 0)) |> Enum.reverse()
      kept = for {k, v} <- o, do: {k, if(Keyword.has_key?(c, k), do: merge_options(v, c[k]), else: v)}
      kept ++ for {k, v} <- c, not Keyword.has_key?(o, k), do: {k, v}
    else
      c
    end
  end

  @doc false
  # the package's entry in the description (<module>.packages): its options for the gateware,
  # its registers and table
  # caller: the module that uses it; in the entry of one of the package's circuit modules (EHLS.Blocks
  # circuits/0), own: true
  def describe(package, options, caller \\ nil) do
    # (compiled in the same run: waits for it)
    Code.ensure_compiled!(package)

    options =
      if function_exported?(package, :options, 1), do: package.options(options), else: options

    table = if function_exported?(package, :table, 1), do: package.table(options), else: %{}
    registers = if function_exported?(package, :registers, 0), do: package.registers(), else: %{}
    circuits? = function_exported?(package, :circuits, 0)
    endpoints = if circuits?, do: endpoints!(package, options), else: %{}

    reserved = ["ehls_gpio" | for(p <- every_default(), Code.ensure_loaded?(p), do: p.gateware())]

    if not circuits? and function_exported?(package, :endpoints, 1),
      do: raise(ArgumentError, "#{inspect(package)}: endpoints/1 are the ends of the package's own circuits; give circuits/0 too, or use EHLS.Blocks, whose default it is")

    if circuits? and not (is_binary(package.gateware()) and package.gateware() =~ ~r/\A[a-z][a-z0-9_]*\z/),
      do: raise(ArgumentError, "#{inspect(package)}: gateware #{inspect(package.gateware())} is a lowercase identifier (a-z, 0-9, _)")

    if circuits? and package.gateware() in reserved,
      do: raise(ArgumentError, "#{inspect(package)}: gateware #{inspect(package.gateware())} is a built-in package's; give it another name")

    # its ends are endpoints/1's: its SoC backend makes nothing else (no level_ports/1; its sources' FIFOs drop)
    if not circuits? and function_exported?(package, :verilog, 1),
      do: raise(ArgumentError, "#{inspect(package)}: verilog/1 is placed beside the package's own circuits; give circuits/0 too")

    if circuits? and function_exported?(package, :level_ports, 1),
      do: raise(ArgumentError, "#{inspect(package)}: a package written in elixir-hls has its ends in endpoints/1, not level_ports/1")

    if circuits? and package.peripherals() != [],
      do: raise(ArgumentError, "#{inspect(package)}: a package written in elixir-hls has no peripherals yet; peripherals/0 is []")

    if circuits? and function_exported?(package, :waits, 0) and package.waits() != [],
      do: raise(ArgumentError, "#{inspect(package)}: a source of a package written in elixir-hls waits with ready: in endpoints/1; waits/0 is []")

    if circuits? do
      for {name, _} <- registers, not match?({:register, _, _, _}, endpoints[name]),
          do: raise(ArgumentError, "#{inspect(package)}: register #{inspect(name)} of registers/0 is no register of endpoints/1")
    end

    registers =
      for {name, {:register, mode, _, _}} <- endpoints, reduce: registers do
        acc ->
          if Map.has_key?(acc, name) and acc[name] != mode,
            do: raise(ArgumentError, "#{inspect(package)}: register #{inspect(name)} is :#{acc[name]} in registers/0, :#{mode} in endpoints/1")

          Map.put(acc, name, mode)
      end

    description = %{
      module: inspect(package),
      gateware: package.gateware(),
      options: json_options(options),
      registers: for({name, mode} <- Enum.sort(registers), do: %{name: name, mode: mode}),
      table: Map.new(table, fn {k, v} -> {k, json_entry(v)} end)
    }

    description =
      if circuits? do
        Map.merge(description, %{
          circuits: circuit_modules(package, caller),
          endpoints: for({name, e} <- Enum.sort(endpoints), do: json_endpoint(name, e)),
          level_ports: endpoint_ports(endpoints),
          verilog: verilog!(package, options, endpoints)
        })
      else
        description
      end

    description =
      if function_exported?(package, :memory_ports, 1),
        do: Map.put(description, :memory_ports, memory_ports!(package, options, endpoints)),
        else: description

    if function_exported?(package, :level_ports, 1) do
      Map.put(description, :level_ports, package.level_ports(options))
    else
      description
    end
  end

  # memory_ports/1 checked: each a memory of endpoints/1, the ports of its mode, names as strings
  defp memory_ports!(package, options, endpoints) do
    for {name, ports} <- package.memory_ports(options), into: %{} do
      mode =
        case endpoints[name] do
          {:memory, mode, _, _, _} -> mode
          _ -> raise ArgumentError, "#{inspect(package)}: memory_ports/1 names #{inspect(name)}, not a memory of endpoints/1"
        end

      allowed = if mode == :w, do: [:adr, :dat_w, :we], else: [:adr, :dat_r]

      unless is_map(ports) and Enum.all?(ports, fn {k, v} -> k in allowed and is_binary(v) end),
        do: raise(ArgumentError, "#{inspect(package)}: memory_ports/1 for #{inspect(name)} (:#{mode}): a map of #{Enum.map_join(allowed, ", ", &inspect/1)} to strings, not #{inspect(ports)}")

      {name, ports}
    end
  end

  # verilog/1 checked against the endpoints, as the backend takes it: one entry per module, its ports each bound to an
  # endpoint, a subsignal of pads, the board's clock or a constant
  defp verilog!(package, options, endpoints) do
    modules = if function_exported?(package, :verilog, 1), do: package.verilog(options), else: %{}
    bad = fn msg -> raise ArgumentError, "#{inspect(package)}.verilog/1: #{msg}" end
    unless is_map(modules), do: bad.("a map of name => module, got #{inspect(modules)}")

    described =
      for {key, spec} <- Enum.sort(modules) do
        unless identifier?(key), do: bad.("#{inspect(key)}: a module's name is a lowercase identifier (a-z, 0-9, _)")
        bad = fn msg -> bad.("#{key}: #{msg}") end
        unless is_map(spec), do: bad.("a map with module:, sources:, ports: (parameters:, sdc:), got #{inspect(spec)}")

        case Map.keys(spec) -- [:module, :sources, :parameters, :ports, :sdc] do
          [] -> :ok
          unknown -> bad.("unknown keys #{inspect(unknown)} (module:, sources:, parameters:, ports:, sdc:)")
        end

        unless is_binary(spec[:module]) and spec[:module] =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/,
          do: bad.("module: is the Verilog module's name, a string, got #{inspect(spec[:module])}")

        sources = spec[:sources]

        unless is_list(sources) and sources != [] and Enum.all?(sources, &is_binary/1),
          do: bad.("sources: are the module's files, a list of absolute paths, got #{inspect(sources)}")

        for path <- sources do
          unless Path.type(path) == :absolute, do: bad.("sources: #{path} is no absolute path (Path.expand(..., __DIR__))")
          unless Path.extname(path) in [".v", ".sv"], do: bad.("sources: #{path} is no .v or .sv file")
          unless File.regular?(path), do: bad.("sources: #{path} does not exist")
        end

        parameters = Map.get(spec, :parameters, %{})

        unless is_map(parameters) and Enum.all?(parameters, fn {k, v} -> (is_atom(k) or is_binary(k)) and (is_integer(v) or is_binary(v)) end),
          do: bad.("parameters: name => an integer or a string, got #{inspect(parameters)}")

        sdc = Map.get(spec, :sdc, [])
        unless is_list(sdc) and Enum.all?(sdc, &is_binary/1), do: bad.("sdc: is a list of lines, strings, got #{inspect(sdc)}")
        ports = spec[:ports]
        unless is_map(ports) and ports != %{}, do: bad.("ports: a map of the module's port => where it goes, got #{inspect(ports)}")

        %{
          name: key,
          module: spec[:module],
          instance: "#{package.gateware()}_#{key}",
          sources: sources,
          parameters: for({k, v} <- Enum.sort_by(parameters, &to_string(elem(&1, 0))), do: [to_string(k), v]),
          sdc: sdc,
          ports: for({port, to} <- Enum.sort_by(ports, &to_string(elem(&1, 0))), do: verilog_port!(port, to, endpoints, bad))
        }
      end

    bound = for m <- described, p <- m.ports, p[:endpoint] != nil, do: {m.name, p}

    for {name, e} <- endpoints, match?({:clock, :module, _}, module_clock(e)) do
      case for({m, %{kind: :clock, endpoint: ^name} = p} <- bound, do: "#{m}.#{p.port}") do
        [_] -> :ok
        [] -> bad.("the clock #{name} ({:clock, :module, period}) is driven by no module port: {:out, #{inspect(name)}}")
        many -> bad.("the clock #{name} is driven by #{Enum.join(many, ", ")}: by one port")
      end
    end

    for {name, {:pads, pins, _}} <- endpoints do
      used = for {_, %{kind: :pads, endpoint: ^name} = p} <- bound, do: p[:subsignal]
      if used == [], do: bad.("the pads #{name} go to no module port: {:inout, {:pads, #{inspect(name)}}}")
      if length(used) != length(Enum.uniq(used)), do: bad.("the pads #{name} go to two module ports")
      subs = if Keyword.keyword?(pins), do: Keyword.keys(pins), else: [nil]
      if nil in used and length(used) > 1, do: bad.("the pads #{name} go to a port whole and to ports by subsignal")
      if nil in used and subs != [nil], do: bad.("the pads #{name} have subsignals #{inspect(subs)}: {dir, {:pads, #{inspect(name)}, subsignal}}")
    end

    for {name, n} <- Enum.frequencies(for {_, %{kind: :wire, direction: :out, endpoint: e}} <- bound, do: e), n > 1,
        do: bad.("the wire #{name} is driven by #{n} module ports: by one")

    described
  end

  defp verilog_port!(port, to, endpoints, bad) do
    unless (is_atom(port) and port != nil) or is_binary(port), do: bad.("a port's name is an atom, got #{inspect(port)}")
    port = to_string(port)
    unless port =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, do: bad.("#{port}: no Verilog port name")
    bad = fn msg -> bad.("#{port}: #{msg}") end

    case to do
      {:in, value} when is_integer(value) and value >= 0 ->
        %{port: port, direction: :in, kind: :constant, value: value}

      {:in, {:clock, :board, hz}} ->
        unless is_integer(hz) and hz > 0, do: bad.("{:clock, :board, hz}: hz is the board clock's frequency in Hz, got #{inspect(hz)}")
        %{port: port, direction: :in, kind: :board_clock, hz: hz}

      {dir, {:pads, name}} when dir in [:in, :out, :inout] ->
        unless match?({:pads, _, _}, endpoints[name]), do: bad.("#{inspect(name)} is no {:pads, ...} endpoint of the package")
        %{port: port, direction: dir, kind: :pads, endpoint: name, subsignal: nil}

      {dir, {:pads, name, sub}} when dir in [:in, :out, :inout] ->
        case endpoints[name] do
          {:pads, pins, _} ->
            unless Keyword.keyword?(pins) and Keyword.has_key?(pins, sub),
              do: bad.("#{inspect(sub)} is no subsignal of the pads #{name}")

          _ ->
            bad.("#{inspect(name)} is no {:pads, ...} endpoint of the package")
        end

        %{port: port, direction: dir, kind: :pads, endpoint: name, subsignal: sub}

      {:in, name} when is_atom(name) ->
        unless match?({:wire, _}, endpoints[name]), do: bad.("{:in, #{inspect(name)}}: no wire of the package ({:wire, width})")
        %{port: port, direction: :in, kind: :wire, endpoint: name}

      {:out, name} when is_atom(name) ->
        case endpoints[name] do
          {:clock, :module, _} -> %{port: port, direction: :out, kind: :clock, endpoint: name}
          {:clock, :module, _, _} -> %{port: port, direction: :out, kind: :clock, endpoint: name}
          {:wire, _} -> bad.("{:out, #{inspect(name)}}: give the clock the module drives the wire on, {:out, #{inspect(name)}, clock: c}")
          _ -> bad.("{:out, #{inspect(name)}}: no wire or {:clock, :module, period} of the package")
        end

      {:out, name, opts} when is_atom(name) ->
        unless match?({:wire, _}, endpoints[name]), do: bad.("{:out, #{inspect(name)}, ...}: no wire of the package ({:wire, width})")
        clock = Keyword.keyword?(opts) && Keyword.keys(opts) == [:clock] && opts[:clock]

        unless clock == :sys or match?({:clock, _, _}, endpoints[clock]) or match?({:clock, :module, _, _}, endpoints[clock]),
          do: bad.("{:out, #{inspect(name)}, clock: c}: c is :sys or a clock of the package, got #{inspect(opts)}")

        %{port: port, direction: :out, kind: :wire, endpoint: name, clock: clock}

      _ ->
        bad.("#{inspect(to)}: {:in, wire}, {:in, integer}, {:in, {:clock, :board, hz}}, {:out, wire, clock: c}, " <>
               "{:out, clock}, or {:in | :out | :inout, {:pads, name}} / {..., {:pads, name, subsignal}}")
    end
  end

  # endpoints/1 checked, in one form: name => {:register, mode, width, written} | {:source, type, depth, ready} |
  # {:memory, mode, {width, signed}, depth, offset} | {:sink, type} | {:port, mode, width}
  defp endpoints!(package, options) do
    endpoints = if function_exported?(package, :endpoints, 1), do: package.endpoints(options), else: %{}
    bad = fn msg -> raise ArgumentError, "#{inspect(package)}.endpoints/1: #{msg}" end
    unless is_map(endpoints), do: bad.("a map of name => endpoint, got #{inspect(endpoints)}")
    for {name, _} <- endpoints, not is_atom(name), do: bad.("an endpoint's name is an atom, got #{inspect(name)}")

    checked =
      Map.new(endpoints, fn
        {name, {:register, mode, width}} -> {name, {:register, mode, width, []}}
        {name, {:register, mode, width, opts}} -> {name, {:register, mode, width, opts}}
        {name, {:source, type, opts}} -> {name, {:source, type, opts}}
        {name, {:memory, mode, type, depth}} -> {name, {:memory, mode, type, depth, []}}
        {name, {:memory, mode, type, depth, opts}} -> {name, {:memory, mode, type, depth, opts}}
        {name, {:sink, type}} -> {name, {:sink, type}}
        {name, {:port, mode, width}} -> {name, {:port, mode, width}}
        {name, {:wire, width}} -> {name, {:wire, width}}
        {name, {:pins, mode, pins}} -> {name, {:pins, mode, pins, []}}
        {name, {:pins, mode, pins, opts}} -> {name, {:pins, mode, pins, opts}}
        {name, {:bus, pins}} -> {name, {:bus, pins, []}}
        {name, {:bus, pins, opts}} -> {name, {:bus, pins, opts}}
        {name, {:clock, pin, period}} -> {name, {:clock, pin, period}}
        {name, {:clock, :module, period, opts}} -> {name, {:clock, :module, period, opts}}
        {name, {:pads, pins}} -> {name, {:pads, pins, []}}
        {name, {:pads, pins, opts}} -> {name, {:pads, pins, opts}}
        {name, other} -> bad.("#{inspect(name)}: {:register, :r | :w, width[, written: name]}, {:source, type, buffer: depth}, " <>
                              "{:memory, :r | :w, type, depth[, at: offset]}, {:sink, type}, {:port, :in | :out, width}, {:wire, width}, " <>
                              "{:pins, :in | :out, pins[, opts]}, {:bus, pins[, opts]}, {:pads, pins[, opts]}, {:clock, pin, period_ns} or " <>
                              "{:clock, :module, period_ns[, related: clock]}, " <>
                              "got #{inspect(other)}")
      end)

    # (what the package says itself, blocks/0 and types/0, agrees with them)
    {of_ends, types_of_ends} = of_ends(checked)
    said = fn f -> if function_exported?(package, f, 0), do: apply(package, f, []), else: %{} end
    blocks = Map.merge(of_ends, said.(:blocks))
    types = Map.merge(types_of_ends, said.(:types))

    checked =
      Map.new(checked, fn
        {name, {:register, mode, width, opts}} = e ->
          unless mode in [:r, :w], do: bad.("#{name}: a register is :r or :w, got #{inspect(mode)}")
          unless is_integer(width) and width in 1..32, do: bad.("#{name}: a register is 1 to 32 bits, got #{inspect(width)}")

          written =
            case Keyword.validate(List.wrap(opts), [:written]) do
              {:ok, o} -> o[:written]
              {:error, keys} -> bad.("#{name}: unknown option(s) #{inspect(keys)} (written:)")
            end

          if written != nil and (mode != :w or not is_atom(written) or is_boolean(written)),
            do: bad.("#{name}: written: names the event of a written register (:w), got #{inspect(written)}")

          elem(e, 0) |> then(&{&1, {:register, mode, width, written}})

        {name, {:source, type, opts}} ->
          unless blocks[name] == {:source, 0}, do: bad.("#{name}: a source endpoint is a block {:source, 0}, blocks/0 says #{inspect(blocks[name])}")

          # (the description and the SoC backend know those by name)
          if name in builtin_names() or String.starts_with?(Atom.to_string(name), ["hw__", "__"]),
            do: bad.("#{name}: a name of a built-in block or stage; give the source another name")

          {depth, ready} =
            case Keyword.validate(List.wrap(opts), [:buffer, :ready]) do
              {:ok, o} -> {o[:buffer], o[:ready]}
              {:error, keys} -> bad.("#{name}: unknown option(s) #{inspect(keys)} (buffer:, ready:)")
            end

          unless ready == nil or (is_atom(ready) and ready not in [true, false]),
            do: bad.("#{name}: ready: names the level that tells the circuits the source takes a word, got #{inspect(ready)}")

          unless is_integer(depth) and depth >= 2 and Bitwise.band(depth, depth - 1) == 0,
            do: bad.("#{name}: buffer: a power of two, at least 2, got #{inspect(depth)}")

          type = source_type!(type, name, bad)

          unless match?({nil, declared} when declared != nil, types[name]) and EHLS.Compiler.block_type(elem(types[name], 1)) == type,
            do: bad.("#{name}: the source is #{inspect(types[name])} in types/0, its endpoint gives #{inspect(type_spec(type))}")

          {name, {:source, type, depth, ready}}

        {name, {:memory, mode, type, depth, opts}} ->
          unless mode in [:r, :w], do: bad.("#{name}: a memory is :w (the CPU writes, the circuits read) or :r, got #{inspect(mode)}")

          {w, signed} =
            case (try do EHLS.Compiler.block_type(type) rescue _ -> nil end) do
              {w, s} when w in [8, 16, 32] -> {w, s}
              _ -> bad.("#{name}: a memory's elements are :u8, :u16, :u32 or signed (:s8, ...), got #{inspect(type)}")
            end

          # (two elements at least, as a tuple of the state in block RAM: EHLS.ClockedMemory)
          unless is_integer(depth) and depth >= 2 and Bitwise.band(depth, depth - 1) == 0 and depth * w >= 32,
            do: bad.("#{name}: a memory's depth is a power of two, at least two elements and one 32-bit word, got #{inspect(depth)}")

          at =
            case Keyword.validate(List.wrap(opts), [:at]) do
              {:ok, o} -> o[:at]
              {:error, keys} -> bad.("#{name}: unknown option(s) #{inspect(keys)} (at:)")
            end

          if at != nil and not (is_integer(at) and at >= 0 and rem(at, 4) == 0),
            do: bad.("#{name}: at: a byte offset in the package's memory window, a multiple of 4, got #{inspect(at)}")

          {name, {:memory, mode, {w, signed}, depth, at}}

        {name, {:sink, type}} ->
          unless blocks[name] == {:sink, 0}, do: bad.("#{name}: a sink endpoint is a block {:sink, 0} (no argument: its circuit has the initial value), blocks/0 says #{inspect(blocks[name])}")

          if name in builtin_names() or String.starts_with?(Atom.to_string(name), ["hw__", "__"]),
            do: bad.("#{name}: a name of a built-in block or stage; give the sink another name")

          type = sink_type!(type, name, bad)

          unless match?({declared, nil} when declared != nil, types[name]) and EHLS.Compiler.block_type(elem(types[name], 0)) == type,
            do: bad.("#{name}: the sink is #{inspect(types[name])} in types/0, its endpoint takes #{inspect(type_spec(type))}")

          {name, {:sink, type}}

        {name, {:port, mode, width}} ->
          unless mode in [:in, :out],
            do: bad.("#{name}: a port is :in (the package's circuits drive it, the application reads it) or :out (the other way), got #{inspect(mode)}")

          unless is_integer(width) and width in 1..64, do: bad.("#{name}: a port is 1 to 64 bits, got #{inspect(width)}")
          {name, {:port, mode, width}}

        {name, {:wire, width}} ->
          unless is_integer(width) and width in 1..64, do: bad.("#{name}: a wire is 1 to 64 bits, got #{inspect(width)}")
          {name, {:wire, width}}

        {name, {:pins, mode, pins, opts}} ->
          unless mode in [:in, :out], do: bad.("#{name}: pins are :in or :out (a bus is {:bus, pins}), got #{inspect(mode)}")
          {name, {:pins, mode, pad_pins!(name, pins, 64, bad), pad_options!(name, mode, opts, bad)}}

        {name, {:bus, pins, opts}} ->
          # (driven while its enable, an endpoint of its own, is 1)
          {name, {:bus, pad_pins!(name, pins, 64, bad), pad_options!(name, :bus, opts, bad)}}

        {name, {:clock, :module, period}} ->
          unless is_number(period) and period >= 0.001, do: bad.("#{name}: a clock's period is in ns, 0.001 (1 ps) or more, got #{inspect(period)}")
          {name, {:clock, :module, period}}

        {name, {:clock, :module, period, opts}} ->
          unless is_number(period) and period >= 0.001, do: bad.("#{name}: a clock's period is in ns, 0.001 (1 ps) or more, got #{inspect(period)}")
          {name, {:clock, :module, period, related_clock!(name, period, opts, endpoints, bad)}}

        {name, {:pads, pins, opts}} ->
          {name, {:pads, pads_pins!(name, pins, bad), pads_options!(name, opts, bad)}}

        {name, {:clock, pin, period}} ->
          unless is_binary(pin) and pin =~ ~r/\A\S+\z/, do: bad.("#{name}: a clock is one pin, a string, got #{inspect(pin)}")
          # (LiteX constrains it in whole ps)
          unless is_number(period) and period >= 0.001, do: bad.("#{name}: a clock's period is in ns, 0.001 (1 ps) or more, got #{inspect(period)}")
          {name, {:clock, pin, period}}
      end)

    # a pad's timing is against a clock of the package's
    for {name, e} <- checked, timing = pad_timing(e), timing != nil do
      case checked[timing[:clock]] do
        {:clock, :module, _, _} -> bad.("#{name}: timing: clock: #{inspect(timing[:clock])} is a clock of a Verilog module; a pin's timing is against a clock pin ({:clock, pin, period_ns})")
        {:clock, :module, _} -> bad.("#{name}: timing: clock: #{inspect(timing[:clock])} is a clock of a Verilog module; a pin's timing is against a clock pin ({:clock, pin, period_ns})")
        {:clock, _, _} -> :ok
        _ -> bad.("#{name}: timing: clock: #{inspect(timing[:clock])} is no clock of the package ({:clock, pin, period_ns})")
      end
    end

    names =
      Map.keys(checked) ++ for({_, {:register, _, _, w}} <- checked, w != nil, do: w) ++
        for({_, {:source, _, _, r}} <- checked, r != nil, do: r) ++ for({_, {:bus, _, %{enable: e}}} <- checked, do: e)

    # (they name CSRs, JSON keys and Erlang atoms in the generated files)
    for n <- names, not identifier?(n),
        do: bad.("#{inspect(n)}: an endpoint's name is a lowercase identifier (a-z, 0-9, _)")

    if length(names) != length(Enum.uniq(names)), do: bad.("a name used twice: #{inspect(names -- Enum.uniq(names))}")

    # its blocks are its sources and sinks (its circuits make no other kind yet)
    for {block, _} <- blocks, not match?({:source, _, _, _}, checked[block]) and not match?({:sink, _}, checked[block]),
        do: bad.("the block #{inspect(block)} of blocks/0 has no source or sink endpoint (a package written in elixir-hls " <>
                 "has sources {:source, 0} and sinks {:sink, 0} only)")
    place_memories(checked, bad)
  end

  # a pin, a list, or the subsignals of one resource (a keyword list of one pin each)
  defp pads_pins!(name, pins, bad) do
    if is_list(pins) and pins != [] and Keyword.keyword?(pins) do
      for {sub, pin} <- pins do
        unless identifier?(sub), do: bad.("#{name}: a subsignal's name is a lowercase identifier, got #{inspect(sub)}")
        unless is_binary(pin) and pin =~ ~r/\A\S+\z/, do: bad.("#{name}: the subsignal #{sub} is one pin, a string, got #{inspect(pin)}")
      end

      subs = Keyword.keys(pins)
      if length(subs) != length(Enum.uniq(subs)), do: bad.("#{name}: a subsignal given twice: #{inspect(subs -- Enum.uniq(subs))}")
      pins
    else
      pad_pins!(name, pins, 64, bad)
    end
  end

  defp pads_options!(name, opts, bad) do
    keys = [:io_standard, :pull, :drive, :vccio, :diff_termination]
    unless Keyword.keyword?(opts), do: bad.("#{name}: the options of pads are a keyword list, got #{inspect(opts)}")

    case Keyword.validate(opts, keys) do
      {:ok, _} -> :ok
      {:error, unknown} -> bad.("#{name}: unknown option #{inspect(unknown)} for pads (#{Enum.map_join(keys, ", ", &"#{&1}:")})")
    end

    unless is_binary(Keyword.get(opts, :io_standard, "")), do: bad.("#{name}: io_standard: is a string, \"LVCMOS33\"")
    unless Keyword.get(opts, :pull, :none) in [:up, :down, :none], do: bad.("#{name}: pull: is :up, :down or :none")
    unless Keyword.get(opts, :drive, 1) |> then(&(is_integer(&1) and &1 > 0)), do: bad.("#{name}: drive: is a current in mA, an integer")
    unless is_binary(Keyword.get(opts, :vccio, "")), do: bad.("#{name}: vccio: is the bank's voltage, a string, \"3.3\"")
    unless Keyword.get(opts, :diff_termination, :off) == :off, do: bad.("#{name}: diff_termination: is :off")

    # (a pull only when given: no PULL_MODE on a differential output)
    %{io_standard: Keyword.get(opts, :io_standard, "LVCMOS33"), pull: opts[:pull], drive: opts[:drive],
      vccio: opts[:vccio], diff_termination: opts[:diff_termination]}
  end

  defp pad_timing({:pins, _, _, %{timing: timing}}), do: timing
  defp pad_timing({:bus, _, %{timing: timing}}), do: timing
  defp pad_timing(_), do: nil

  defp pad_pins!(name, pins, most, bad) do
    pins = if is_binary(pins), do: [pins], else: pins

    unless is_list(pins) and pins != [] and length(pins) <= most and Enum.all?(pins, &(is_binary(&1) and &1 =~ ~r/\A\S+\z/)),
      do: bad.("#{name}: pins are a pin or a list of 1 to #{most}, strings (\"j4:0\", a ball), got #{inspect(pins)}")

    pins
  end

  # io_standard: (the pins' I/O standard), pull: (an input's), timing: (against a clock of the package: an input's
  # arrival window after its edge, min: / max:, and an output's setup: / hold: at the device it drives, in ns)
  defp pad_options!(name, mode, opts, bad) do
    unless Keyword.keyword?(opts), do: bad.("#{name}: the options of pins are a keyword list, got #{inspect(opts)}")
    keys = %{out: [:io_standard, :timing], in: [:io_standard, :pull, :timing], bus: [:enable, :io_standard, :pull, :timing]}[mode]

    case Keyword.validate(opts, keys) do
      {:ok, _} -> :ok
      {:error, unknown} -> bad.("#{name}: unknown option #{inspect(unknown)} for #{mode} pins (#{Enum.map_join(keys, ", ", &"#{&1}:")})")
    end

    unless is_binary(Keyword.get(opts, :io_standard, "")), do: bad.("#{name}: io_standard: is a string, \"LVCMOS33\"")
    unless Keyword.get(opts, :pull, :none) in [:up, :down, :none], do: bad.("#{name}: pull: is :up, :down or :none")

    timing =
      with timing when timing != nil <- opts[:timing] do
        delays = %{in: [:min, :max], out: [:setup, :hold], bus: [:min, :max, :setup, :hold]}[mode]

        unless Keyword.keyword?(timing) and match?({:ok, _}, Keyword.validate(timing, [:clock | delays])) and
                 is_atom(timing[:clock]) and timing[:clock] != nil and Enum.all?(delays, &is_number(timing[&1])),
          do: bad.("#{name}: timing: is [clock: name, #{Enum.map_join(delays, ", ", &"#{&1}: ns")}], got #{inspect(timing)}")

        if mode != :out and timing[:min] > timing[:max], do: bad.("#{name}: timing: min: is at most max:")
        Map.new(timing)
      end

    if mode == :bus and not (is_atom(opts[:enable]) and opts[:enable] not in [nil, true, false]),
      do: bad.("#{name}: a bus names its enable, an endpoint of one bit it is driven while 1: enable: name")

    options = %{io_standard: Keyword.get(opts, :io_standard, "LVCMOS33"), pull: Keyword.get(opts, :pull, :none), timing: timing}
    if mode == :bus, do: Map.put(options, :enable, opts[:enable]), else: options
  end

  # the memories' offsets in the package's window: those given (at:) first, then the others by name, each at
  # the lowest offset free for it, aligned to its size; none overlapping
  defp place_memories(endpoints, bad) do
    memories = for {name, {:memory, _, {w, _}, depth, at}} <- endpoints, do: {name, div(depth * w, 8), at}
    {given, free} = Enum.split_with(Enum.sort(memories), fn {_, _, at} -> at != nil end)

    placed =
      Enum.reduce(given, [], fn {name, bytes, at}, acc ->
        if o = Enum.find(acc, fn {_, b, a} -> at < a + b and a < at + bytes end),
          do: bad.("#{name}: at: #{at} overlaps the memory #{elem(o, 0)}")

        [{name, bytes, at} | acc]
      end)

    placed =
      Enum.reduce(free, placed, fn {name, bytes, nil}, acc ->
        at = Stream.iterate(0, &(&1 + bytes)) |> Enum.find(fn at -> not Enum.any?(acc, fn {_, b, a} -> at < a + b and a < at + bytes end) end)
        [{name, bytes, at} | acc]
      end)

    offsets = Map.new(placed, fn {name, _, at} -> {name, at} end)

    Map.new(endpoints, fn
      {name, {:memory, mode, type, depth, _}} -> {name, {:memory, mode, type, depth, offsets[name]}}
      e -> e
    end)
  end

  defp source_type!(type, name, bad) do
    t = try do
      EHLS.Compiler.block_type(type)
    rescue
      _ -> bad.("#{name}: a source's type is :uN / :sN or a tuple of them, got #{inspect(type)}")
    end

    if t in [nil, :any, :same] or Enum.any?(fields(t), fn {w, _} -> w > 32 end),
      do: bad.("#{name}: a source's type is :uN / :sN (up to 32 bits) or a tuple of them, got #{inspect(type)}")

    t
  end

  # a sink's type: an integer of up to 64 bits, or a tuple of fields of up to 32 bits (a link's lanes)
  defp sink_type!(type, name, bad) do
    t = try do
      EHLS.Compiler.block_type(type)
    rescue
      _ -> nil
    end

    case t do
      {w, _} when is_integer(w) and w in 1..64 -> t
      {:tuple, _} ->
        fs = try do fields(t) rescue _ -> [] end

        if fs != [] and Enum.all?(fs, fn {w, _} -> w in 1..32 end),
          do: t,
          else: bad.("#{name}: a sink's tuple has one field at least, each of 1 to 32 bits, got #{inspect(type)}")
      _ -> bad.("#{name}: a sink's type is :uN / :sN (up to 64 bits) or a tuple of fields of up to 32 bits, got #{inspect(type)}")
    end
  end

  # a type as lists, for JSON: [width, signed], a tuple the list of its fields'
  defp type_list({:tuple, ts}), do: Enum.map(ts, &type_list/1)
  defp type_list({w, s}), do: [w, s]

  # [{width, signed}] of a scalar or a tuple (nested tuples flattened)
  defp fields({:tuple, ts}), do: Enum.flat_map(ts, &fields/1)
  defp fields({w, s}) when is_integer(w), do: [{w, s}]

  defp identifier?(name) when is_atom(name) and not is_boolean(name) and name != nil,
    do: Atom.to_string(name) =~ ~r/\A[a-z][a-z0-9_]*\z/

  defp identifier?(_), do: false

  defp type_spec({:tuple, ts}), do: ts |> Enum.map(&type_spec/1) |> List.to_tuple()
  defp type_spec({w, s}), do: :"#{if s, do: "s", else: "u"}#{w}"

  defp builtin_names do
    # (stages the description knows by name, and the pipeline's own syntax)
    stages = [:hold, :broadcast, :subscribe, :level_changes, :latest, :ticks, :map, :transform, :filter, :chunk_every,
              :zip, :zip_with, :to_stream, :to_event, :to_value, :to_clocked, :input, :output, :sync, :cdc, :reg, :clock_domain]
    stages ++ for(p <- every_default(), Code.ensure_loaded?(p), {b, _} <- elem(used(p), 1), do: b)
  end

  # the language's blocks and the built-in packages of the SoC backends a module may end up with: the build's when
  # it has one, else every known one (the one its packages are for: defaults/1). Their names a package may not take
  defp every_default do
    socs = if soc = EHLS.Backend.soc(), do: [soc], else: EHLS.Backend.all(:soc)
    [EHLS.Blocks.Own | for(soc <- socs, Code.ensure_loaded?(soc), p <- soc.blocks(), uniq: true, do: p)]
  end

  # the circuit modules by name: their source files are found once they are compiled (priv/hls_compile.sh)
  defp circuit_modules(package, caller) do
    own = caller in package.circuits()

    for m <- package.circuits() do
      unless is_atom(m) and String.starts_with?(Atom.to_string(m), "Elixir."),
        do: raise(ArgumentError, "#{inspect(package)}.circuits/0: Elixir modules (MyPkg.Circuits), got #{inspect(m)}")

      %{module: inspect(m), own: own}
    end
  end

  # a clock a module drives, as {:clock, :module, period} (related: or not); else nil
  defp module_clock({:clock, :module, period}), do: {:clock, :module, period}
  defp module_clock({:clock, :module, period, _}), do: {:clock, :module, period}
  defp module_clock(_), do: nil

  # related: another clock the package's modules drive, from the same source, edges coinciding (one PLL's outputs, a
  # divider's): the circuits cross between their domains with cdc mode: :related. One level (the other names none;
  # several may name the same one, and are related to each other too), an integer ratio of the periods; the SDC that
  # times them together is the module's (its sdc:)
  defp related_clock!(name, period, opts, endpoints, bad) do
    unless Keyword.keyword?(opts) and Keyword.keys(opts) == [:related],
      do: bad.("#{name}: a module clock's options are [related: clock], got #{inspect(opts)}")

    other = opts[:related]

    case endpoints[other] do
      {:clock, :module, p} when other != name ->
        ratio = max(p, period) / min(p, period)
        unless abs(ratio - round(ratio)) <= 0.001,
          do: bad.("#{name}: related clocks need an integer ratio of periods, got #{period} and #{p} (#{inspect(other)})")

      {:clock, :module, _, _} when other != name ->
        bad.("#{name}: related: #{inspect(other)}, which is related to another clock itself: name that one")

      _ ->
        bad.("#{name}: related: #{inspect(other)} is no other clock of the package's modules ({:clock, :module, period})")
    end

    [related: other]
  end

  defp json_endpoint(name, {:register, mode, width, written}),
    do: %{name: name, kind: :register, mode: mode, width: width, written: written}

  defp json_endpoint(name, {:source, type, depth, ready}),
    do: %{name: name, kind: :source, fields: Enum.map(fields(type), &Tuple.to_list/1), buffer: depth, ready: ready}

  defp json_endpoint(name, {:memory, mode, {w, signed}, depth, offset}),
    do: %{name: name, kind: :memory, mode: mode, width: w, signed: signed, depth: depth, offset: offset}

  defp json_endpoint(name, {:sink, type}),
    do: %{name: name, kind: :sink, fields: Enum.map(fields(type), &Tuple.to_list/1)}

  defp json_endpoint(name, {:port, mode, width}), do: %{name: name, kind: :port, mode: mode, width: width}
  defp json_endpoint(name, {:wire, width}), do: %{name: name, kind: :wire, width: width}

  defp json_endpoint(name, {:pins, mode, pins, opts}),
    do: Map.merge(%{name: name, kind: :pins, mode: mode, pins: pins, width: length(pins)}, opts)

  defp json_endpoint(name, {:bus, pins, opts}), do: Map.merge(%{name: name, kind: :bus, pins: pins, width: length(pins)}, opts)
  defp json_endpoint(name, {:clock, :module, period, opts}),
    do: %{name: name, kind: :clock, module: true, pins: [], width: 1, period: period, related: opts[:related]}

  defp json_endpoint(name, {:clock, :module, period}), do: %{name: name, kind: :clock, module: true, pins: [], width: 1, period: period}
  defp json_endpoint(name, {:clock, pin, period}), do: %{name: name, kind: :clock, pins: [pin], width: 1, period: period}

  defp json_endpoint(name, {:pads, pins, opts}) do
    pads =
      if Keyword.keyword?(pins),
        do: %{subsignals: for({sub, pin} <- pins, do: [sub, pin]), width: length(pins)},
        else: %{pins: pins, width: length(pins)}

    Map.merge(Map.merge(%{name: name, kind: :pads}, pads), opts)
  end

  # what definstance's input / output see of them (EHLS.Wiring ports/3): registers in :sys
  defp endpoint_ports(endpoints) do
    Enum.reduce(endpoints, %{}, fn
      {name, {:register, :w, width, written}}, acc ->
        acc = Map.put(acc, name, %{direction: :in, width: width, ports: [name], clock: :sys})
        # (written: a pulse, the cycle after each write: no level, so no reset)
        if written, do: Map.put(acc, written, %{direction: :in, width: 1, ports: [written], clock: :sys, event: true}), else: acc

      {name, {:register, :r, width, _}}, acc ->
        Map.put(acc, name, %{direction: :out, width: width, ports: [name], clock: :sys})

      {name, {:source, type, depth, ready}}, acc ->
        source = %{fields: Enum.map(fields(type), &Tuple.to_list/1), buffer: depth, ready: ready}
        acc = Map.put(acc, name, %{direction: :out, width: 0, ports: [name], source: source})
        # (in the domain of the source's output: EHLS.Wiring checks that the circuits read it there)
        if ready, do: Map.put(acc, ready, %{direction: :in, width: 1, ports: [ready], ready: name}), else: acc

      # the values a sink takes: an event of the package's own circuits
      {name, {:sink, type}}, acc ->
        width = type |> fields() |> Enum.map(&elem(&1, 0)) |> Enum.sum()
        Map.put(acc, name, %{direction: :in, width: width, ports: [name], clock: :sys, sink: type_list(type)})

      # a level between the package's own circuits and the application's: its direction the application's (the
      # circuits see the other one)
      {name, {:port, mode, width}}, acc ->
        Map.put(acc, name, %{direction: mode, width: width, ports: [name], clock: :sys, wire: true})

      # the package's pins (its own circuits read and drive them): pins, a bus (in: its pins, out: its data, and its
      # enable, an endpoint of its own on the bus's timing), a clock
      {name, {:pins, mode, pins, opts}}, acc ->
        Map.put(acc, name, %{direction: mode, width: length(pins), ports: [name], pad: mode, timing: opts.timing})

      {name, {:bus, pins, opts}}, acc ->
        acc
        |> Map.put(name, %{direction: :bus, width: length(pins), ports: [name], pad: :bus, timing: opts.timing})
        |> Map.put(opts.enable, %{direction: :out, width: 1, ports: [opts.enable], pad: :enable, timing: opts.timing})

      {name, {:clock, _, _}}, acc ->
        Map.put(acc, name, %{direction: :in, width: 1, ports: [name], pad: :clock})

      # (a clock related to another of the package's: cdc mode: :related between their domains)
      {name, {:clock, :module, _, opts}}, acc ->
        Map.put(acc, name, %{direction: :in, width: 1, ports: [name], pad: :clock, related: opts[:related]})

      # (a Verilog module's: no level of the circuits)
      {name, {:pads, pins, _}}, acc ->
        Map.put(acc, name, %{direction: :in, width: length(pins), ports: [name], pad: :pads})

      # a level between the package's own circuits, in any clock domain: one drives it, others read it
      {name, {:wire, width}}, acc ->
        Map.put(acc, name, %{direction: :wire, width: width, ports: [name], inner: true})

      # read(name, at) or write(name, at, data, when: we) in the package's circuits (EHLS.Wiring), no input or output
      {name, {:memory, mode, {w, signed}, depth, _}}, acc ->
        Map.put(acc, name, %{direction: :memory, width: 0, ports: [name], memory: %{mode: mode, width: w, signed: signed, depth: depth}})
    end)
  end

  defp json_entry(t) when is_tuple(t), do: Tuple.to_list(t) |> Enum.map(&json_entry/1)
  defp json_entry(a) when is_atom(a), do: Atom.to_string(a)
  defp json_entry(i) when is_integer(i), do: i

  @doc false
  # options (keyword lists, nested) as JSON-able maps; atoms as strings
  def json_options(o) when is_map(o), do: Map.new(o, fn {k, v} -> {k, json_options(v)} end)

  def json_options(o) when is_list(o) do
    if Keyword.keyword?(o) and o != [] do
      Map.new(o, fn {k, v} -> {Atom.to_string(k), json_options(v)} end)
    else
      Enum.map(o, &json_options/1)
    end
  end

  def json_options(a) when is_atom(a) and a not in [nil, true, false], do: Atom.to_string(a)
  def json_options(v), do: v

  @doc """
  The packages every module gets besides its own: the language's blocks (`EHLS.Blocks.Own`), then the SoC
  backend's built-in ones. The SoC backend is the build's (`EHLS.Backend.soc/0`); without one, the one the module's
  packages are for (`soc/0`) when they agree on it, since their circuits always end up in that SoC; else none.
  A build that says it has none (`EHLS_SOC=none`) has none.
  """
  def defaults(packages \\ []) do
    case EHLS.Backend.soc() || if(EHLS.Backend.none?(:soc), do: nil, else: packages_soc(packages)) do
      nil -> [EHLS.Blocks.Own]
      soc -> [EHLS.Blocks.Own | soc.blocks()]
    end
  end

  # the SoC backend the packages are for, when they name one and the same one, and it is known
  defp packages_soc(packages) do
    names =
      for p <- packages, Code.ensure_loaded?(p), function_exported?(p, :soc, 0), name = p.soc(), name != nil,
          uniq: true, do: name

    case names do
      [name] -> EHLS.Backend.known(:soc, name)
      _ -> nil
    end
  end

  @doc false
  # raises unless every package is for the SoC backend in use (none: not checked)
  def check_soc!(packages) do
    with soc when soc != nil <- EHLS.Backend.soc() do
      for p <- packages, p.soc() != soc.name() do
        raise ArgumentError,
              "use EHLS: #{inspect(p)} is for the SoC backend #{inspect(p.soc())}, this build uses #{inspect(soc.name())}"
      end
    end

    :ok
  end

  @doc false
  # name => {kind, arity, gateware} over the given packages (the defaults first; a later
  # package wins over an earlier one with the same block name)
  def table(packages) do
    for {p, blocks, _} <- all_used(packages), {name, {kind, arity}} <- blocks, into: %{} do
      {name, {kind, arity, p.gateware()}}
    end
  end

  @doc false
  # the gateware names of the packages written in elixir-hls (circuits/0)
  def circuit_gateware(packages) do
    for {p, _, _} <- packages, function_exported?(p, :circuits, 0), do: p.gateware()
  end

  @doc false
  # name => {in, out} of the blocks that say, as types
  def types(packages) do
    for {_, _, types} <- all_used(packages), {name, {in_, out}} <- types, into: %{} do
      {name, {EHLS.block_type(in_), EHLS.block_type(out)}}
    end
  end

  @doc false
  # can this source of the packages wait until it is read? (endpoint_ports: the module's, EHLS.Compiler; a source of a
  # package written in elixir-hls waits with ready: in its endpoints)
  def waits?(packages, name, endpoint_ports \\ %{}) do
    # the package whose block it is (the last to name it, as table/1)
    case all_used(packages) |> Enum.filter(fn {_, blocks, _} -> Map.has_key?(blocks, name) end) |> List.last() do
      nil ->
        false

      {p, _, _} ->
        gateware = p.gateware()

        (function_exported?(p, :waits, 0) and name in p.waits()) or
          (function_exported?(p, :circuits, 0) and
             match?(%{source: %{ready: r}, ports: [%{provider: ^gateware}]} when r != nil, endpoint_ports[name]))
    end
  end

  @doc false
  # [{name, gateware}] for the peripherals asked for; raises on one no package provides
  def peripherals(packages, names) do
    for name <- names do
      case Enum.find(packages, &(name in &1.peripherals())) do
        nil ->
          raise ArgumentError,
                "use EHLS: no package in #{inspect(packages)} provides the peripheral #{inspect(name)}"

        p ->
          {name, p.gateware()}
      end
    end
  end
end
