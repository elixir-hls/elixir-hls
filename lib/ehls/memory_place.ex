defmodule EHLS.MemoryPlace do
  @moduledoc false
  # Where a memory (EHLS.Memory) is: on a board the DDR, which the runtime has and circuits reach by a table of its pages, on a computer an array or a
  # binary. An instance has each of its memories by a name (EHLS.MemoryArgs), and here is what is under a name just now: {:place, place, bytes}, one to
  # write, or {data, layout, bytes of an element}, one of load.
  #
  # Between the calls the names stay: a circuit's table is written only for another memory than the one before.

  @compile {:no_warn_undefined, :hw_kernels}

  @doc false
  def __size__(layout), do: bytes(layout)

  @doc false
  def __make__(bytes) do
    rt = runtime()
    if rt, do: :code.ensure_loaded(rt)

    if rt && function_exported?(rt, :storage_make, 1) do
      case made(rt, bytes, 50) do
        {:ok, there} -> {rt, there}
        {:error, reason} -> raise ArgumentError, "EHLS.Memory.new: no memory of #{bytes} bytes: #{inspect(reason)}"
      end
    else
      if rt && function_exported?(rt, :storage_load, 2), do: raise(ArgumentError, "EHLS.Memory.new: #{inspect(rt)} has no storage_make/1: a newer version of the runtime's package")
      {:words, :atomics.new(div(bytes + 7, 8), signed: false)}
    end
  end

  # (what nobody uses any more is given back once the processes that had it notice, and a board's large pages are not always there at once)
  defp made(rt, bytes, tries) do
    with {:error, :enomem} when tries > 0 <- rt.storage_make(bytes) do
      :erlang.garbage_collect()
      Process.sleep(100)
      made(rt, bytes, tries - 1)
    end
  end

  @doc false
  # data nobody writes: {place, bytes}. On a computer the binary itself; the pieces of an enumerable go to a board's memory one by one
  def __load__(data, layout, total) do
    what = "EHLS.Memory.load"
    size = bytes(layout)
    total = total!(what, data, total)
    if total == 0 or rem(total, size) != 0, do: raise(ArgumentError, "#{what}: #{total} bytes are no whole number of elements of #{size}, one or more")

    case if(is_binary(data) and runtime() == nil, do: {:bin, data}, else: __make__(total)) do
      {:words, _} -> {{:bin, if(is_binary(data), do: data, else: whole(what, data, total))}, total}
      {:bin, _} = place -> {place, total}
      place -> with(:ok <- pieces(what, if(is_binary(data), do: [data], else: data), place, total), do: {place, total})
    end
  end

  defp total!(what, data, total) do
    cond do
      is_binary(data) and total in [nil, byte_size(data)] -> byte_size(data)
      is_binary(data) or not (is_integer(total) and total >= 0) -> raise(ArgumentError, "#{what}: bytes: is how many the pieces have together, not #{inspect(total)}")
      true -> total
    end
  end

  @doc false
  # an instance on the CPU reads a memory there
  def __cpu__?({kind, _}), do: kind in [:words, :bin]

  @doc false
  # what must not change while an instance is at work: the names it has a memory by, or their numbers in the circuits, which others may share. (What
  # is under a name an instance on the CPU reads; :persistent_term.put takes long, so not where a circuit does.)
  # `layout`: that of data, which is the one type they may take; nil of a memory for any
  def __places__(names, place, layout) do
    readers = if __cpu__?(place), do: [], else: Enum.flat_map(names, &:hw_kernels.storage/1)

    for {_, theirs} <- readers, layout != nil and theirs != flat(layout),
      do: raise(ArgumentError, "a circuit reads elements of #{shown(theirs)}, and those of the memory given are #{shown(flat(layout))} (EHLS.Memory.load)")

    if readers == [], do: names, else: readers |> numbers() |> Enum.map(&{:circuit, &1})
  end

  @doc false
  # the memory for those places of an instance, from now on
  def __attach__(places, place, bytes, layout) do
    there = if layout && __cpu__?(place), do: {elem(place, 1), layout, bytes(layout)}, else: {:place, place, bytes}
    # (the runtime knows whether they have it already: not after a new start of the FPGA)
    numbers = for {:circuit, n} <- places, do: n

    with {rt, memory} when numbers != [] <- place, {:error, reason} <- rt.storage_give(numbers, memory),
      do: raise(ArgumentError, "a memory for a circuit: #{inspect(reason)}#{if reason == :busy, do: ", it is still at work on the one before"}")

    for p <- places, is_atom(p), :persistent_term.get({__MODULE__, p}, nil) != there, do: :persistent_term.put({__MODULE__, p}, there)
    :ok
  end

  @doc false
  # the places of an instance's names, as __places__/3, whatever memory they have
  def __places__(names) do
    readers = if runtime(), do: Enum.flat_map(names, &:hw_kernels.storage/1), else: []
    if readers == [], do: names, else: readers |> numbers() |> Enum.map(&{:circuit, &1})
  end

  @doc false
  # these have no memory from now on
  def __let_go__(places) do
    for p <- places, is_atom(p), do: :persistent_term.erase({__MODULE__, p})
    with [_ | _] = numbers <- for({:circuit, n} <- places, do: n), do: clear(runtime(), Enum.map(numbers, &{&1, []}))
    :ok
  end

  @doc false
  def __get__(place, there, {at, count}, layout) do
    size = bytes(layout)
    if at < 0 or count < 0 or (at + count) * size > there, do: raise(ArgumentError, "read(mem, ranges): {#{at}, #{count}} is beyond its #{div(there, size)} elements")
    place |> fetch(at * size, count * size) |> EHLS.Packing.unpack(layout)
  end

  @doc false
  def __put__(place, there, {at, count}, list, layout) do
    size = bytes(layout)
    if length(list) != count, do: raise(ArgumentError, "write(mem, ranges, lists): a list of #{length(list)} for the range {#{at}, #{count}}")
    if at < 0 or (at + count) * size > there, do: raise(ArgumentError, "write(mem, ranges, lists): {#{at}, #{count}} is beyond its #{div(there, size)} elements")
    store(place, at * size, EHLS.Packing.pack(list, layout))
  end

  defp whole(what, pieces, total), do: what |> counted(pieces, total) |> Enum.map(&elem(&1, 1)) |> IO.iodata_to_binary()

  defp pieces(what, pieces, place, total), do: what |> counted(pieces, total) |> Enum.each(fn {at, piece} -> :ok = store(place, at, piece) end)

  # (a circuit that reads the name now ends soon; without an FPGA there is nothing to clear)
  defp clear(rt, readers, tries \\ 100) do
    case rt.storage_load(numbers(readers), "") do
      {:error, :busy} when tries > 0 ->
        Process.sleep(10)
        clear(rt, readers, tries - 1)

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  # each piece with the byte it begins at; raises where they are not `total` together
  defp counted(what, pieces, total) do
    wrong = fn n -> raise ArgumentError, "#{what}: the pieces have #{n} bytes, not the #{total} of bytes:" end

    Stream.transform(
      pieces,
      fn -> 0 end,
      fn piece, at when is_binary(piece) -> if(at + byte_size(piece) > total, do: wrong.("more"), else: {[{at, piece}], at + byte_size(piece)}) end,
      fn at -> if(at == total, do: {[], at}, else: wrong.(at)) end,
      fn _ -> :ok end
    )
  end

  # the name's in the circuits, one for all that reach it
  defp numbers(users), do: users |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

  # on the board, the runtime module the generated hw_kernels names; nil on a computer (no hw_kernels)
  defp runtime do
    if :erlang.function_exported(:hw_kernels, :runtime, 0) or match?({:module, _}, :code.ensure_loaded(:hw_kernels)),
      do: :hw_kernels.runtime()
  end

  defp shown([n]), do: inspect(EHLS.Packing.type(n))
  defp shown(ns), do: inspect(EHLS.Packing.type(List.to_tuple(ns)))

  defp flat(layout) when is_tuple(layout), do: layout |> Tuple.to_list() |> Enum.flat_map(&flat/1)
  defp flat(n), do: [n]

  defp bytes(layout), do: layout |> flat() |> Enum.map(&value_bytes(abs(&1))) |> Enum.sum()
  defp value_bytes(n) when n <= 8, do: 1
  defp value_bytes(n) when n <= 16, do: 2
  defp value_bytes(n) when n <= 32, do: 4
  defp value_bytes(_), do: 8

  # one range's elements
  defp elements(range, name, layout) do
    case get(name) do
      {:place, _, _} = place -> elements(range, name, layout, place)
      {data, theirs, _} -> if flat(theirs) == flat(layout), do: elements(range, name, layout, data), else: other_type!(name, theirs, layout)
    end
  end

  defp elements({at, count}, name, layout, data) do
    size = bytes(layout)
    there = if is_binary(data), do: byte_size(data), else: elem(data, 2)
    if (at + count) * size > there, do: raise(ArgumentError, "read(#{shown_name(name)}, ranges): {#{at}, #{count}} is beyond its #{div(there, size)} elements")
    bin = if is_binary(data), do: binary_part(data, at * size, count * size), else: fetch(elem(data, 1), at * size, count * size)
    EHLS.Packing.unpack(bin, layout)
  end

  # one list to its range, or on from one into the next of a list of them
  defp put(list, ranges, name, layout) when is_list(ranges) do
    count = ranges |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    if length(list) != count, do: raise(ArgumentError, "write(#{shown_name(name)}, ranges, lists): a list of #{length(list)} for ranges of #{count} together")
    [] = Enum.reduce(ranges, list, fn {_, n} = range, list -> with({part, list} <- Enum.split(list, n), ^n <- put(part, range, name, layout), do: list) end)
    count
  end

  defp put(list, {at, count}, name, layout) do
    size = bytes(layout)

    case get(name) do
      {:place, place, there} ->
        if length(list) != count, do: raise(ArgumentError, "write(#{shown_name(name)}, ranges, lists): a list of #{length(list)} for the range {#{at}, #{count}}")
        if (at + count) * size > there, do: raise(ArgumentError, "write(#{shown_name(name)}, ranges, lists): {#{at}, #{count}} is beyond its #{div(there, size)} elements")
        store(place, at * size, EHLS.Packing.pack(list, layout))
        count

      _ ->
        raise ArgumentError, "write(#{shown_name(name)}, ranges, lists): a memory of EHLS.Memory.load is only read"
    end
  end

  # a place's bytes: the runtime's, the memory the circuits reach, or here an array of words of 8 bytes, a byte's place in it as in a binary
  defp fetch(_, _, 0), do: ""
  defp fetch({:bin, bin}, at, n), do: binary_part(bin, at, n)

  defp fetch({:words, words}, at, n) do
    first = div(at, 8)
    for(w <- first..div(at + n - 1, 8), into: "", do: <<:atomics.get(words, w + 1)::64>>) |> binary_part(at - 8 * first, n)
  end

  defp fetch({rt, there}, at, n), do: rt.storage_get(there, at, n)

  defp store(_, _, ""), do: :ok

  defp store({:words, words}, at, <<bin::binary>>) do
    n = min(8 - rem(at, 8), byte_size(bin))
    <<part::binary-size(^n), rest::binary>> = bin
    word(words, div(at, 8) + 1, rem(at, 8), part)
    store({:words, words}, at + n, rest)
  end

  defp store({rt, there}, at, bin), do: rt.storage_set(there, at, bin)

  defp word(words, i, 0, <<w::64>>), do: :atomics.put(words, i, w)

  # (another process may write the bytes beside these)
  defp word(words, i, skip, part) do
    old = :atomics.get(words, i)
    n = byte_size(part)
    <<before::binary-size(^skip), _::binary-size(^n), later::binary>> = <<old::64>>
    <<new::64>> = <<before::binary, part::binary, later::binary>>
    if :atomics.compare_exchange(words, i, old, new) != :ok, do: word(words, i, skip, part)
  end

  defp get(name) do
    :persistent_term.get({__MODULE__, name}, nil) ||
      raise ArgumentError, "#{shown_name(name)}: no memory there: an instance is given one with each call"
  end

  defp other_type!(name, theirs, layout),
    do: raise(ArgumentError, "read(#{shown_name(name)}, ranges): the data's elements are #{shown(flat(theirs))}, and the function takes #{shown(flat(layout))}")

  @doc false
  # bytes of a place (EHLS.NxBoard)
  def bytes_at(name, at, n), do: with({:place, place, _} <- get(name), do: fetch(place, at, n))
  @doc false
  def bytes_to(name, at, bin), do: with({:place, place, _} <- get(name), do: store(place, at, bin))

  @doc false
  # all bytes under a name (mix ehls.sim --calls)
  def __bytes__(name) do
    case get(name) do
      {:place, place, n} -> fetch(place, 0, n)
      {bin, _, _} -> bin
    end
  end

  @doc false
  # for an instance on the CPU, whose next function takes elements of `layout`: the lists as they go there, {x, some, last}
  def __read__([], _name, _layout, _zero), do: []
  def __read__(ranges, name, layout, zero), do: ranges |> Enum.map(&elements(&1, name, layout)) |> EHLS.__lists__(zero, nil, EHLS)

  @doc false
  # an instance on the CPU, before it reads or writes: raises where one call reads what it writes, as the circuit does both at once.
  # reads, writes: [{ranges, layout}], the ranges {at, count} or, of a list of them, {range, some, last}
  def __apart__(reads, writes, name, instance) do
    all = for({how, users} <- [reads: reads, writes: writes], {ranges, layout} <- users, size = bytes(layout), range <- ranges, {at, n} <- one_range(range), n > 0, do: {at * size, (at + n) * size, how, {at, n}, size})
    all |> Enum.sort() |> meet(nil, nil, name, instance)
  end

  defp one_range({{_, _} = range, some, _}), do: if(some == 1, do: [range], else: [])
  defp one_range(range), do: [range]

  # in the order they begin: each with the one of the other kind that reaches furthest so far
  defp meet([], _, _, _, _), do: :ok

  defp meet([{from, _, how, _, _} = one | rest], read, write, name, instance) do
    other = if how == :reads, do: write, else: read
    if other != nil and elem(other, 1) > from, do: together!(one, other, name, instance)
    {read, write} = if how == :reads, do: {further(one, read), write}, else: {read, further(one, write)}
    meet(rest, read, write, name, instance)
  end

  defp further(one, other), do: if(other == nil or elem(one, 1) > elem(other, 1), do: one, else: other)

  defp together!(one, other, name, instance) do
    [{_, _, _, read, r}, {_, _, _, write, w}] = Enum.sort_by([one, other], &elem(&1, 2))
    sizes = if r != w, do: " (elements of #{r} bytes read, of #{w} written)"

    raise ArgumentError,
          "definstance #{instance}: one call reads #{inspect(read)} of #{shown_name(name)} and writes #{inspect(write)}#{sizes}, which overlap: a circuit " <>
            "may do both at once, so what it reads there is not certain. Write to another place, or make it two calls"
  end

  # (a memory as an argument, EHLS.MemoryArgs: <module>.<instance>.<argument>)
  defp shown_name(name), do: if(Atom.to_string(name) =~ ~r/^[A-Z].*\./, do: name |> Atom.to_string() |> String.split(".") |> List.last(), else: inspect(name))

  @doc false
  # the same for lists to write: how many elements each whole one had, and what is left of both streams
  # (`several?`: the ranges as lists of them, {range, some, last})
  def __write__(elements, ranges, name, layout, several?)
  def __write__(elements, ranges, name, layout, false), do: write(elements, ranges, name, layout, [], [])

  def __write__(elements, ranges, name, layout, true) do
    {whole, begun} = whole_lists(ranges, [], [])
    {counts, elements, left} = write(elements, whole, name, layout, [], [])
    {counts, elements, EHLS.__lists__(left, {0, 0}, nil, EHLS) ++ begun}
  end

  # {the lists whose last element is there, the elements after them}
  defp whole_lists([], held, lists), do: {Enum.reverse(lists), Enum.reverse(held)}
  defp whole_lists([{_, _, 1} = e | rest], held, lists), do: whole_lists(rest, [], [for({x, 1, _} <- Enum.reverse([e | held]), do: x) | lists])
  defp whole_lists([e | rest], held, lists), do: whole_lists(rest, [e | held], lists)

  defp write(elements, [range | ranges], name, layout, held, counts) do
    case elements do
      [{x, some, last} | rest] ->
        held = if some == 1, do: [x | held], else: held
        if last == 1, do: write(rest, ranges, name, layout, [], [put(Enum.reverse(held), range, name, layout) | counts]), else: write(rest, [range | ranges], name, layout, held, counts)

      [] ->
        {Enum.reverse(counts), for(x <- Enum.reverse(held), do: {x, 1, 0}), [range | ranges]}
    end
  end

  defp write(elements, [], _name, _layout, [], counts), do: {Enum.reverse(counts), elements, []}
end
