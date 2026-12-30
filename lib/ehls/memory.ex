defmodule EHLS.Memory do
  @moduledoc """
  A memory that circuits and the CPU read and write. It is an `Agent`'s, as anything in Elixir is that processes share and change:

  ```elixir
  @type range :: {u32, u32}

  @spec add(memory, stream(range), stream(range), stream(range)) :: :ok
  definstance add(mem, xs, ys, to) do
    sums = zip_with(read(mem, xs), read(mem, ys), &sum/2)
    write(mem, to, sums)
  end

  {:ok, _} = Agent.start_link(fn -> EHLS.Memory.new(:s16, 1000) end, name: Vectors)

  Agent.update(Vectors, fn mem ->
    EHLS.Memory.write(mem, [{0, 3}, {10, 3}], [[1, 2, 3], [4, 5, 6]])
    add(mem, [{0, 3}], [{10, 3}], [{20, 3}])
    mem
  end)

  Agent.get(Vectors, &EHLS.Memory.read(&1, [{20, 3}]))    #=> [[5, 7, 9]]
  ```

  `mem` is a reference, as an ETS table or `:atomics`: `write/3`, and an instance that writes, change what is there and give `:ok`. What is calculated
  stays in functions (`sum`), what changes the memory is in the agent's. Each function given to the agent has the memory to itself until it is through.

  Such a reference is made in the process that has it, an agent or a `GenServer`, and used there. Elsewhere it raises.
  Several memories one function needs are one agent's, in a map. The rest is as with any `Agent`: a function that takes longer than
  5 seconds needs its `timeout`, `Agent.update(Vectors, fun, :infinity)`; an error in it ends the agent, and a supervisor starts it anew with a memory of zeros.

  Where the memory is, how it is made says: `new/2` in the board's memory (the DDR), `of/2` in the FPGA, a block package's, for its circuit and the CPU.
  `load/3` is data in the board's memory that nobody writes, the weights of a model: a value like any other, needing no agent, for every process at any time.
  """
  @compile {:no_warn_undefined, :hw_kernels}
  import Bitwise

  # (package...: a block package's. place...: one of new/2, `id` its own, or, without, of load/3)
  defstruct [:package, :name, :index, :width, :signed, :depth, :writable, :owner, :place, :layout, :bytes, :id]

  @type t :: %__MODULE__{}

  @doc """
  The memory `name` of `package` (a module of `EHLS.Blocks`, an endpoint `{:memory, mode, type, depth}`), which its circuit and the CPU share. The
  package's registers hand the words over between the two: while a function here uses them, the CPU has them.
  """
  def of(package, name) when is_atom(package) and is_atom(name) do
    held!("EHLS.Memory.of")
    {index, width, signed, depth, writable} = :hw_kernels.memory(String.to_atom(package.gateware()), name)
    %__MODULE__{package: package, name: name, index: index, width: width, signed: signed, depth: depth, writable: writable, owner: self()}
  end

  @doc """
  A memory of `count` elements, all 0, for circuits and the CPU. `type`: an element's, `:s16` or a tuple of types, as for `EHLS.pack/2`. It is what `read/2` and
  `write/3` outside an instance go by; in an instance an element is what the `@spec` of the function next to `read` or `write` says.
  """
  def new(type, count) when is_integer(count) and count > 0 do
    held!("EHLS.Memory.new")
    layout = EHLS.Packing.bits!(type)
    bytes = count * EHLS.MemoryPlace.__size__(layout)
    __at__(EHLS.MemoryPlace.__make__(bytes), layout, bytes)
  end

  @doc false
  # one to write at a place there is: {a module with storage_give/2, storage_get/3 and storage_set/3, what it knows it by} (a runtime's package)
  def __at__(place, layout, bytes) do
    held!("EHLS.Memory")
    %__MODULE__{place: place, layout: layout, bytes: bytes, writable: true, id: make_ref(), owner: self()}
  end

  @doc """
  Data for circuits and the CPU, a binary as `EHLS.pack/2` makes it, `type` an element's: a memory that is only read, by any process.

  It is to be removed after 0.4.0, when an ordinary value given as an argument will do.

  What is too large to be a binary too comes in pieces, one after the other, from any enumerable, `bytes:` of them in all:

  ```elixir
  weights = File.stream!("model.bin", 2_097_152)
  model = EHLS.Memory.load(weights, Tuple.duplicate(:s8, 16), bytes: File.stat!("model.bin").size)
  ```

  A piece may end within an element. A circuit whose elements are of another type than the data's raises.
  """
  def load(data, type, opts \\ []) do
    layout = EHLS.Packing.bits!(type)
    {place, bytes} = EHLS.MemoryPlace.__load__(data, layout, Keyword.validate!(opts, [:bytes])[:bytes])
    %__MODULE__{place: place, layout: layout, bytes: bytes, writable: false}
  end

  # Only an agent (or a GenServer) makes one, and only it uses it: whoever wants something of the memory asks it, as with an ETS table that is private.
  # (its process says by what it was started; a Task's says who called it, too)
  defp held!(what) do
    unless :erlang.get(:"$ehls_holds_memories") == true or (:erlang.get(:"$initial_call") != :undefined and :erlang.get(:"$callers") == :undefined),
      do: raise(ArgumentError, "#{what}: a memory is an agent's: {:ok, agent} = Agent.start_link(fn -> #{what}(...) end), and Agent.update(agent, fn mem -> ... end) uses it")
  end

  @doc """
  What is in the memory now: for each range `{at, count}` the list of the `count` elements from number `at`.

      iex> mem = EHLS.Memory.load(<<0, 1, 4, 9, 16>>, :u8)
      iex> EHLS.Memory.read(mem, [{1, 2}, {4, 1}])
      [[1, 4], [16]]

  In an instance, `read(mem, ranges)`, the ranges are a stream of two `u32`, the circuit reads the memory itself, and a function of a list takes what
  it gives (`docs/syntax_and_rules.md`, "Memory").

  `type`: elements of another type than the memory was made for, as for `EHLS.pack/2`. In an instance the `@spec` of the next function says it.
  """
  def read(mem, ranges, type \\ nil)

  def read(%__MODULE__{place: nil} = m, ranges, nil) do
    current!(m)
    Enum.map(ranges, &words(m, &1))
  end

  def read(%__MODULE__{place: place} = m, ranges, type) when place != nil do
    current!(m)
    layout = type && EHLS.Packing.bits!(type)
    if m.id == nil and layout not in [nil, m.layout], do: raise(ArgumentError, "read(mem, ranges, type): the data's elements are #{inspect(EHLS.Packing.type(m.layout))}, not #{inspect(type)}")
    Enum.map(ranges, &EHLS.MemoryPlace.__get__(place, m.bytes, &1, layout || m.layout))
  end

  @doc """
  Puts each list in the place of its range `{at, count}`, and gives `:ok`. A list as long as its range: another one raises.

      iex> {:ok, agent} = Agent.start_link(fn -> EHLS.Memory.new(:s16, 100) end)
      iex> Agent.get(agent, &EHLS.Memory.write(&1, [{0, 3}, {7, 1}], [[1, 2, 3], [-4]]))
      :ok
      iex> Agent.get(agent, &EHLS.Memory.read(&1, [{1, 2}, {7, 1}]))
      [[2, 3], [-4]]

  In an instance, `write(mem, ranges, lists)`, the circuit writes the memory itself.
  `type` as for `read/3`.
  """
  def write(mem, ranges, lists, type \\ nil)

  def write(%__MODULE__{} = m, ranges, lists, type) when m.place != nil or type == nil do
    current!(m)
    written!(m)
    layout = type && EHLS.Packing.bits!(type)
    {ranges, lists} = {Enum.to_list(ranges), Enum.to_list(lists)}
    if length(ranges) != length(lists), do: raise(ArgumentError, "write(mem, ranges, lists): #{length(ranges)} ranges for #{length(lists)} lists")
    put = if m.place, do: &EHLS.MemoryPlace.__put__(m.place, m.bytes, &1, &2, layout || m.layout), else: &put_words(m, &1, &2)
    # (AtomVM has no Enum.zip/2)
    ranges |> :lists.zip(lists) |> Enum.each(fn {range, list} -> put.(range, list) end)
  end

  @doc false
  # an instance's memories under the names its circuit has them by, [{memory, names, written?}], while `fun` runs
  def __with__(memories, fun) do
    for {%{place: nil} = m, _, _} <- memories,
        do: raise(ArgumentError, "the memory #{m.name} of #{inspect(m.package)} is that package's circuit's, and an instance takes one of EHLS.Memory.new(type, count)")

    memories =
      for {m, names, written?} <- memories do
        if written?, do: written!(m)
        {m, EHLS.MemoryPlace.__places__(names, m.place, data(m)), written?}
      end

    run = fn ->
      for {m, places, _} <- memories, do: EHLS.MemoryPlace.__attach__(places, m.place, m.bytes, data(m))
      fun.()
    end

    # (another process may call the same circuit with a memory of its own)
    memories |> Enum.flat_map(&Kernel.elem(&1, 1)) |> alone(run)
  end

  # `run` while no other process has these places
  defp alone(places, run),
    do: places |> Enum.uniq() |> Enum.sort() |> Enum.reduce(run, fn place, run -> fn -> :global.trans({{__MODULE__, place}, self()}, run, [node()]) end end) |> then(& &1.())

  @doc false
  # an instance that stopped has its memories no more: one nobody else has is given back. (Those it calls may be at work for another process)
  def __let_go__(names), do: names |> EHLS.MemoryPlace.__places__() |> then(fn places -> alone(places, fn -> EHLS.MemoryPlace.__let_go__(places) end) end)

  # the layout of data, its one type; nil of a memory circuits write
  defp data(m), do: if(m.id == nil, do: m.layout)

  defp written!(%{writable: true}), do: :ok
  defp written!(%{place: nil} = m), do: raise(ArgumentError, "the memory #{m.name} of #{inspect(m.package)} is one the CPU reads (:r)")
  defp written!(_), do: raise(ArgumentError, "a memory of EHLS.Memory.load is only read: EHLS.Memory.new(type, count) makes one to write")

  @doc false
  # under these names from now on (EHLS.SimCalls)
  def __attach__(m, names), do: names |> EHLS.MemoryPlace.__places__(m.place, data(m)) |> EHLS.MemoryPlace.__attach__(m.place, m.bytes, data(m))

  # (data)
  defp current!(%{place: place, id: nil}) when place != nil, do: :ok

  defp current!(m) do
    unless m.owner == self(),
      do: raise(ArgumentError, "a memory is used in the agent that made it, Agent.update(agent, fn mem -> ... end) or Agent.get, and another process uses this one")

    if :erlang.get({__MODULE__, m.id}) == :lost,
      do: raise(ArgumentError, "a call that writes this memory ended in an error, and its circuit may still be writing: let the error end the agent, which begins anew with a new memory")
  end

  @doc false
  # not to be used any more: in the process that has it
  def __lost__(m), do: :erlang.put({__MODULE__, m.id}, :lost)

  @doc false
  # the memories an instance is given: this process's, none twice (data may be)
  def enter!(memories) do
    Enum.each(memories, &current!/1)
    ids = for %{id: id} when id != nil <- memories, do: id
    if ids != Enum.uniq(ids), do: raise(ArgumentError, "an instance takes one memory as two of its arguments: give each memory once")
  end

  # ---- a package's: words of 32 bits over the bus, the elements in them little-endian

  defp words(_, {_, 0}), do: []

  defp words(m, range) do
    inside!(m, range, "read(mem, ranges)")
    {first, skip, bytes} = span(m, range)
    <<_::binary-size(^skip), bin::binary-size(^bytes), _::binary>> = runtime().memory_read(m.index, first, padded(skip + bytes))
    size = m.width
    if m.signed, do: for(<<v::little-signed-size(^size) <- bin>>, do: v), else: for(<<v::little-size(^size) <- bin>>, do: v)
  end

  defp put_words(m, {at, count} = range, list) do
    if length(list) != count, do: raise(ArgumentError, "write(mem, ranges, lists): a list of #{length(list)} for the range {#{at}, #{count}}")
    {lo, hi} = if m.signed, do: {-(1 <<< (m.width - 1)), (1 <<< (m.width - 1)) - 1}, else: {0, (1 <<< m.width) - 1}

    for v <- list, not (is_integer(v) and v >= lo and v <= hi),
        do: raise(ArgumentError, "the memory #{m.name} holds #{if m.signed, do: "s", else: "u"}#{m.width}: cannot put #{inspect(v)}")

    if count > 0 do
      inside!(m, range, "write(mem, ranges, lists)")
      {first, skip, bytes} = span(m, range)
      size = m.width
      all = padded(skip + bytes)
      rest = all - skip - bytes
      # (a word is written whole: what stands beside the elements in the first and the last is read before)
      before = if skip > 0, do: binary_part(runtime().memory_read(m.index, first, 4), 0, skip), else: ""
      later = if rest > 0, do: binary_part(runtime().memory_read(m.index, first + all - 4, 4), 4 - rest, rest), else: ""
      runtime().memory_write(m.index, first, <<before::binary, for(v <- list, into: "", do: <<v::little-size(size)>>)::binary, later::binary>>)
    end

    :ok
  end

  defp inside!(m, {at, count}, what) do
    unless is_integer(at) and is_integer(count) and at >= 0 and count >= 0 and at + count <= m.depth,
      do: raise(ArgumentError, "#{what}: {#{inspect(at)}, #{inspect(count)}} is beyond the #{m.depth} elements of the memory #{m.name} of #{inspect(m.package)}")
  end

  # {the first word's place in bytes, the bytes before the elements in it, the elements' bytes}
  defp span(m, {at, count}) do
    from = div(at * m.width, 8)
    {from - rem(from, 4), rem(from, 4), div(count * m.width, 8)}
  end

  defp padded(bytes), do: div(bytes + 3, 4) * 4

  defp runtime, do: :hw_kernels.runtime()
end
