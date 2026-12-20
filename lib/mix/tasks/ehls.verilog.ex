defmodule Mix.Tasks.Ehls.Verilog do
  @shortdoc "Writes the design as Verilog: one placed circuit, or the whole SoC without a CPU"
  @moduledoc """
  Compiles like `mix ehls.compile` (every kernel checked in simulation), then writes the design as Verilog, in one
  of two forms:

      mix ehls.verilog --instance NAME [--module MODULE] [--out DIR] [--with FILE]... FILE.ex...
      mix ehls.verilog --soc [--out DIR] [--with FILE]... FILE.ex...

  ## --instance

  One `definstance ..., on: :fpga` as one self-contained Verilog file, for another tool flow or to compare it with
  the module it replaces.

  Writes `<out>/verilog/<MODULE>.v` (MODULE defaults to NAME): the instance's wiring and the circuits it
  instantiates. NAME is the instance's name, or `Module.name` when several modules have one of that name.

  Its ports are those of the packages its inputs and outputs are wired to:

    * every plain value port of theirs (`c:EHLS.Blocks.level_ports/1` with one of `ports:`, its name), an input or
      an output (0 when the instance does not drive it); the clocks and resets of the instance's `clock_domain`s are
      among them;
    * each of their wires (`{:wire, width}`) the instance reads, an input, or drives, an output, and each clock a
      module of theirs drives (`{:clock, :module, period}`) that one of its `clock_domain`s uses, an input, named as
      in the package: by itself the module has no other side for them (a package whose circuits are connected by
      wires can so write each of them out);
    * each memory a package shares with the CPU (`{:memory, ...}` in `c:EHLS.Blocks.endpoints/1`) and the instance uses as a word port on
      `sys_clk`, as the SoC backend lays it out (32-bit words, the elements packed little-endian): `<name>_adr`, and
      `<name>_dat_w` with `<name>_we` (any bit writes the whole word) for a `:w` memory, `<name>_dat_r` (a clock
      later) for an `:r` one; `c:EHLS.Blocks.memory_ports/1` names them otherwise; with them `sys_clk`, and
      `sys_rst` when the instance uses the system domain otherwise.

  An instance that uses more than these (CPU registers, streams to or from the CPU, sinks, pins, a block's stages)
  is refused: it needs a SoC. So are two ports of one name.

  The file is Verilog-2005. A reset synchronizer the wiring needs (a `clock_domain` with `reset_sys:`, a queue's
  side) is a module of the file's own, `<MODULE>_reset_sync`: the reset asserted at once, released two clocks later.
  Memory contents are in the file (no `$readmemh` data file), and the file depends on the sources only.

  ## --soc

  The whole design as the board's SoC without a CPU, for a testbench that drives it as the CPU would. Writes
  `<out>/verilog/top.v` (the memories' contents, `top_*.init`, next to it and read by absolute path), `sources.txt` (the Verilog it
  instantiates, one absolute path per line) and `csr.vh`:

    * `top`'s ports: `sys_clk`, `sys_rst`, a Wishbone master (32-bit data, word addresses) `wb_adr`, `wb_dat_w`,
      `wb_dat_r`, `wb_sel`, `wb_cyc`, `wb_stb`, `wb_ack`, `wb_we`, and the pins the packages ask for (a connector
      pin, `"j4:3"`, is made when asked for, a simulation having no board; a board's resource is refused);
    * `csr.vh`: `` `define CSR_<REGION>_<NAME> `` for each CSR's byte address (as the C's
      `CSR_<REGION>_<NAME>_ADDR`, the CSRs at 0xf0000000), `` `define MEM_<REGION> `` for each bus window's, such as
      a package's memories `MEM_<GATEWARE>_MEM`.

  It holds the circuits, the packages (registers, memories, pins) and pipelines of blocks alone; a pipeline with CPU
  ends is refused, as it reads and writes the CPU's memory by DMA and there is none. Events (queues, broadcasts) keep their CSRs
  (`CSR_HWSTREAM_EV_*`), for a testbench to poll: there is no CPU to take the interrupt.

  Block packages written in Python come from `EHLS_BLOCKS` (their roots, separated by `:`), as in a board build. The
  file is for simulators: reset synchronizers are flip-flops, as in LiteX's simulation, and every combinational
  block runs once at the start.

  ## Options

  Those of `mix ehls.compile` (circuits), and `--sys-clk-hz N`: the system clock the circuits are built for
  (`sample` ticks; with `--soc` a testbench shortens a "second" with a small one), default 50000000. The SoC backend is LiteX (`EHLS_SOC=litex`, set when unset); needs python3
  with LiteX, as a board build does.
  """
  use Mix.Task

  @switches [instance: :string, module: :string, soc: :boolean, sys_clk_hz: :integer]
  @usage "usage: mix ehls.verilog --instance NAME [--module MODULE] FILE.ex... | mix ehls.verilog --soc FILE.ex..."

  @impl true
  def run(args) do
    {opts, rest} = take_switches(args)

    sys_clk_hz = opts[:sys_clk_hz] || 50_000_000
    if sys_clk_hz <= 0, do: Mix.raise("--sys-clk-hz #{sys_clk_hz}: a frequency in Hz")

    cond do
      opts[:soc] && (opts[:instance] || opts[:module]) -> Mix.raise("--soc writes the whole design: no --instance, --module")
      opts[:soc] -> soc(rest, sys_clk_hz)
      opts[:instance] -> instance(opts, rest, sys_clk_hz)
      true -> Mix.raise(@usage)
    end
  end

  defp instance(opts, rest, sys_clk_hz) do
    name = opts[:instance]
    module = opts[:module] || name |> String.split(".") |> List.last()

    unless module =~ ~r/^[A-Za-z_][A-Za-z0-9_]*$/,
      do: Mix.raise("--module #{module}: a Verilog module name (letters, digits, _)")

    {hw, dir} = compile(rest)
    wiring = wiring!(hw, name)
    target = Path.join(dir, module <> ".v")

    case System.cmd("python3", [script("hls_verilog.py"), hw, wiring, module, target, to_string(sys_clk_hz)], stderr_to_stdout: true) do
      {_, 0} -> Mix.shell().info("#{wiring} -> #{Path.relative_to_cwd(target)}")
      {log, _} -> Mix.raise("mix ehls.verilog: #{wiring}:\n#{log}")
    end
  end

  defp soc(rest, sys_clk_hz) do
    {hw, dir} = compile(rest)

    case System.cmd("python3", [script("hls_soc.py"), hw, dir, to_string(sys_clk_hz)], stderr_to_stdout: true) do
      {_, 0} -> Mix.shell().info("the SoC -> #{Path.relative_to_cwd(Path.join(dir, "top.v"))}, sources.txt, csr.vh")
      {log, _} -> Mix.raise("mix ehls.verilog --soc:\n#{log}")
    end
  end

  # mix ehls.compile with the LiteX backend: its hw/, and verilog/ for what this task writes
  defp compile(rest) do
    soc!()
    Mix.Tasks.Ehls.Compile.run(rest)
    {compile_opts, _, _} = OptionParser.parse(rest, switches: [out: :string])
    out = Mix.Tasks.Ehls.Compile.out_dir(compile_opts)
    dir = Path.join(out, "verilog")
    File.mkdir_p!(dir)
    {Path.join(out, "hw"), dir}
  end

  defp script(name), do: Path.join([to_string(:code.priv_dir(:elixir_hls)), "backend", "litex", name])

  # this task's switches out of the arguments, the rest for mix ehls.compile
  defp take_switches(args) do
    {opts, rest} =
      Enum.reduce(@switches, {[], args}, fn {key, type}, {opts, args} ->
        flag = "--" <> String.replace(to_string(key), "_", "-")

        case Enum.split_while(args, &(&1 != flag)) do
          {before, [^flag | after_]} when type == :boolean -> {[{key, true} | opts], before ++ after_}
          {before, [^flag, value | after_]} -> {[{key, value(key, type, value)} | opts], before ++ after_}
          {_, [^flag]} -> Mix.raise("#{flag}: needs a value")
          _ -> {opts, args}
        end
      end)

    {opts, rest}
  end

  defp value(_, :string, v), do: v

  defp value(key, :integer, v) do
    case Integer.parse(v) do
      {n, ""} -> n
      _ -> Mix.raise("--#{String.replace(to_string(key), "_", "-")} #{v}: an integer")
    end
  end

  # the LiteX SoC backend, which writes the wirings this task reads
  defp soc! do
    case System.get_env("EHLS_SOC") do
      v when v in [nil, ""] ->
        if Application.get_env(:elixir_hls, :soc) in [nil, :litex, EHLS.SoC.LiteX],
          do: System.put_env("EHLS_SOC", "litex"),
          else: Mix.raise("mix ehls.verilog: the SoC backend is LiteX (config :elixir_hls, soc:)")

      "litex" ->
        :ok

      v ->
        Mix.raise("mix ehls.verilog: the SoC backend is LiteX, not EHLS_SOC=#{v}")
    end
  end

  @doc false
  # the wiring of the instance: by its name, or Module.name
  def wiring!(hw, name) do
    path = Path.join(hw, "wirings.json")
    names = if File.exists?(path), do: path |> File.read!() |> JSON.decode!() |> Enum.map(& &1["name"]), else: []

    # (a name given whole wins over the ones it ends)
    matches = if name in names, do: [name], else: Enum.filter(names, &String.ends_with?(&1, "." <> name))

    case matches do
      [one] ->
        one

      [] ->
        Mix.raise("mix ehls.verilog: no definstance #{name} on: :fpga in the files (#{Enum.join(names, ", ")})")

      several ->
        Mix.raise("mix ehls.verilog: #{name} is several instances (#{Enum.join(several, ", ")}): give Module.#{name}")
    end
  end
end
