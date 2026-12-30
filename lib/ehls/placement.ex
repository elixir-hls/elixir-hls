defmodule EHLS.Placement do
  @moduledoc false
  # Where a tuple of a transform's state is kept, registers or block RAM: chosen here, by its size and by how the step
  # uses it, the values the same either way. Written by hand only where the choice does not suit, at the initial value,
  # `transform({0, block_ram(Tuple.duplicate(0, 32))}, &step/2)` or `registers(...)`: a part is named by its place in the
  # state, not by a variable of the step. On the CPU both give the value itself (EHLS.Stream).

  @marks [:block_ram, :registers]

  # Smaller ones stay in registers (and a table in logic): the synthesis tools put them into LUTs anyway, and a stream's
  # transform takes an element a clock from registers, one in two clocks from a memory it reads and writes
  @entries 64
  @bits 1024

  @doc "is a tuple of `n` elements of `bits` bits each one for block RAM?"
  def large?(n, bits), do: n >= @entries and n * bits >= @bits

  @doc """
  The initial value without its marks, and the marks: `%{part => :block_ram | :registers}`, part the place in the state's tuple, or
  `:whole` of a state that is one tuple.
  """
  def marks(init) do
    init = Macro.prewalk(init, fn {:|>, _, [x, {f, m, []}]} when f in @marks -> {f, m, [x]}; n -> n end)

    {plain, marks} =
      case init do
        {f, _, [x]} when f in @marks -> {x, %{whole: f}}
        {a, b} -> [a, b] |> parts() |> then(fn {[a, b], marks} -> {{a, b}, marks} end)
        {:{}, m, xs} -> xs |> parts() |> then(fn {xs, marks} -> {{:{}, m, xs}, marks} end)
        other -> {other, %{}}
      end

    Macro.prewalk(plain, fn
      {f, _, [_]} = n when f in @marks ->
        raise ArgumentError, "#{Macro.to_string(n)}: #{f}(...) is a part of the initial state, {0, #{f}(Tuple.duplicate(0, 256))}, or all of it"

      n ->
        n
    end)

    {plain, marks}
  end

  defp parts(xs) do
    xs
    |> Enum.with_index()
    |> Enum.map_reduce(%{}, fn
      {{f, _, [x]}, k}, marks when f in @marks -> {x, Map.put(marks, k, f)}
      {x, _}, marks -> {x, marks}
    end)
  end

  @doc "the initial value as it is on the CPU"
  def plain(init), do: init |> marks() |> elem(0)

  @doc "what is large and yet not in block RAM, and why: said by `mix ehls.compile`"
  def note(module, text) do
    if EHLS.out_dir(module), do: IO.puts("not in block RAM: #{inspect(module)}: #{text}")
    :ok
  end

  @doc "inst(:state, name): a transform's state is not read from outside"
  def no_state!(inst, name) do
    raise ArgumentError,
          "#{inst}(:state, #{inspect(name)}): a transform's state is read by its own function only. What the CPU reads is an output: " <>
            "xs |> transform(0, &f/2) |> hold(#{inspect(name)}), read with #{inst}(:value, #{inspect(name)}); a state shared by functions and " <>
            "read by the CPU is an agent, EHLS.Agent.start_link(initial, name: Name), read with EHLS.Agent.get(Name, fun)"
  end

  @doc "the options that were: where they went"
  def gone!(opts, who) do
    if is_list(opts) and Keyword.keyword?(opts) do
      if Keyword.has_key?(opts, :memory),
        do: raise(ArgumentError, "#{who}: there is no option memory: the compiler places the state's tuples itself. Block RAM in any case is said at the " <>
                                   "initial value, transform({0, block_ram(Tuple.duplicate(0, 256))}, &f/2); a memory shared with the CPU is read(:name, at) and " <>
                                   "write(:name, at, data, when: we) in its package's circuits")

      if Keyword.has_key?(opts, :rom),
        do: raise(ArgumentError, "#{who}: there is no option rom: the compiler places the tables itself. Block RAM in any case is said beside the table, " <>
                                   "@ehls block_ram: :art")

      if Keyword.has_key?(opts, :name) and not Keyword.has_key?(opts, :agent),
        do: raise(ArgumentError, "#{who}: there is no option name: a state is read by its own function only. What the CPU reads is an output: " <>
                                   "xs |> transform(0, &f/2) |> hold(:level), read with instance(:value, :level); a state shared by functions and read by " <>
                                   "the CPU is an EHLS.Agent")
    end

    :ok
  end
end
