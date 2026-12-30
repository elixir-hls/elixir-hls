defmodule EHLS.NxCircuits do
  @moduledoc false
  # The instances of `use EHLS.Nx, circuits: true`: each `defn` with a @spec of tensors one, <module>.Circuits.<name>, which reads its arguments from the
  # board's memory and writes its result there. Made of the types and of how much goes together; EHLS.NxBoard knows what is where.
  #
  # An argument of an instance is one tuple, in elements of what is read there (`leaves` of what `source/2` gives has these):
  #
  #   {:matrix, t, {rows, columns}, together, lanes}   {at, next, words}: `together` parts, the first at the word `at`, each next one `next` words on. A part has
  #                                                    the words of every `together`-th row, one after the other, a word `lanes` weights of a row
  #   {:vector, t, n, group}                           {at, count}: groups of so many elements (and :across: as long as the matrix's rows)
  #   {:value, t}                                      {at, 1}
  #
  # and the place of the result last, {at, count}, where that is a vector: a value before it is the last of the group before its first one.

  alias EHLS.NxPasses

  @memory :"EHLS.Nx.tensors"
  def memory, do: @memory

  # {the source of the instances, %{{f, arity} => %{leaves, result}}}
  def source(mod, plans) do
    all = for {{f, n}, plan} <- Enum.sort(plans), do: {{f, n}, instance(mod, f, plan)}
    {Enum.map_join(all, "\n", fn {_, {text, _}} -> text end), Map.new(all, fn {key, {_, what}} -> {key, what} end)}
  end

  defp instance(mod, f, plan) do
    if Map.get(plan, :vectors, 1) > 1, do: raise(ArgumentError, "defn #{f}: vectors: #{plan.vectors} is for a definstance: the circuits of `circuits: true` take one vector at a time")
    if plan[:scales], do: raise(ArgumentError, "defn #{f}: a matrix in blocks with their scales is for a definstance: the circuits of `circuits: true` take tensor(t, {rows, columns})")
    if (plan[:rest] || plan)[:tail] not in [nil, 0], do: raise(ArgumentError, "defn #{f}: values after a vector in the result are for a definstance: the circuits of `circuits: true` give a vector, or a value and it")
    leaves = plan.shape |> Enum.with_index() |> Enum.flat_map(fn {s, k} -> leaves(s, k, plan) end)

    result =
      case plan.returns do
        {:vector, head?, t} -> {:vector, head?, t, plan.by}
        :value -> {:value, plan.type}
      end

    into? = match?({:vector, _, _, _}, result)
    types = Enum.map(leaves, &if(match?({:matrix, _, _, _, _}, &1), do: "{u32, u32, u32}", else: "{u32, u32}")) ++ if(into?, do: ["{u32, u32}"], else: [])
    count = length(types)
    places = tuple(types)
    getter = fn name, i, pattern, out -> function("#{f}_#{name}", [places], "{u32, u32}", [tuple(for(j <- 0..(count - 1), do: if(i == j, do: pattern, else: "_")))], out) end

    # (the weights first, side by side: the reads of an instance take the memory's ports in turn)
    {weights, before} =
      case leaves do
        [{:matrix, t, _, together, lanes} | _] -> weights(f, t, together, lanes, getter)
        _ -> {{"", nil}, []}
      end

    {statements, word} = weights
    places_of = for {leaf, i} <- Enum.with_index(leaves), not match?({:matrix, _, _, _, _}, leaf), do: getter.("at_#{i}", i, "p", "p")
    only = for {{:value, t}, i} <- Enum.with_index(leaves), do: only(f, i, NxPasses.type(t))
    read = fn i -> "at |> map(&#{f}_at_#{i}/1) |> read(#{inspect(@memory)})" end

    # each argument of the defn as {the names of its elements, the streams they are of}
    {arguments, {_, joins}} =
      Enum.map_reduce(plan.shape, {0, []}, fn s, {i, joins} ->
        value = fn i -> "#{read.(i)} |> map(&#{f}_only_#{i}/1)" end

        case s do
          {:matrix, _, _} -> {{"x#{i}", [word]}, {i + 1, joins}}
          {:list, _, _} -> {{"x#{i}", [read.(i)]}, {i + 1, joins}}
          {:pair, _, _} -> {{"{x#{i}, x#{i + 1}}", [value.(i), read.(i + 1)]}, {i + 2, joins}}
          {:tuple, _} ->
            {text, more, n} = together(f, s, i, value)
            {{"x#{i}", [text]}, {i + n, joins ++ more}}
          _ -> {{"x#{i}", [value.(i)]}, {i + 1, joins}}
        end
      end)

    placed =
      case arguments do
        [{"x" <> _, [stream]}] ->
          "#{stream} |> map(&#{inspect(mod)}.#{f}/1)"

        _ ->
          streams = Enum.flat_map(arguments, &elem(&1, 1))
          names = arguments |> Enum.map_join(", ", &elem(&1, 0))
          "zip_with([#{Enum.join(streams, ", ")}], fn [#{String.replace(names, ["{", "}"], "")}] -> #{inspect(mod)}.#{f}(#{names}) end)"
      end

    # (of what is written, how much)
    gives = with({:value, t} <- result, do: "stream(#{NxPasses.type(t)})", else: (_ -> "stream(u32)"))
    write = if into?, do: " |> write(at |> map(&#{f}_to/1), #{inspect(@memory)})", else: ""

    text = [
      function("#{f}_places", [places], places, ["places"], "places"),
      before, places_of, if(into?, do: getter.("to", count - 1, "p", "p"), else: ""), only, joins,
      "@spec #{f}(stream(#{places})) :: #{gives}\ndefinstance #{f}(places) do\n  at = map(places, &#{f}_places/1)\n#{statements}  #{placed}#{write}\nend\n"
    ]

    {text |> List.flatten() |> Enum.join("\n"), %{leaves: leaves, result: result, by: plan.by, again: plan[:again] == true}}
  end

  defp leaves({:matrix, t, sizes}, _, %{matrix: {together, lanes}}), do: [{:matrix, t, sizes, together, lanes}]
  defp leaves({:list, t, n}, k, %{matrix: {_, lanes}, across: k}), do: [{:vector, t, n, lanes, :across}]
  defp leaves({:list, t, n}, _, plan), do: [{:vector, t, n, plan.by}]
  defp leaves({:pair, v, l}, k, plan), do: [{:value, v} | leaves(l, k, plan)]
  defp leaves({:tuple, ts}, k, plan), do: Enum.flat_map(ts, &leaves(&1, k, plan))
  defp leaves(t, _, _), do: [{:value, t}]

  # {{statements, the stream's name}, functions}: a stream for each row of a block, joined two by two
  defp weights(f, {s, b}, together, lanes, getter) do
    if b * lanes > 256 or rem(256, b * lanes) != 0, do: raise(ArgumentError, "defn #{f}: parallel: #{lanes} weights of #{b} bits are no part of the 256 bits a port of the memory reads in a clock")
    if together not in [1, 2, 4, 8], do: raise(ArgumentError, "defn #{f}: parallel: 1, 2, 4 or 8 rows together, not #{together}")
    word = "tuple(#{s}#{b}, #{lanes})"
    rows = for r <- 0..(together - 1), do: getter.("row_#{r}", 0, "{at, #{if r == 0, do: "_", else: "next"}, words}", if(r == 0, do: "{at, words}", else: "{unsigned(at + #{r} * next, 32), words}"))
    reads = for r <- 0..(together - 1), do: "  w1_#{r} = at |> map(&#{f}_row_#{r}/1) |> read(#{inspect(@memory)})\n"

    joins =
      for n <- Stream.iterate(2, &(&1 * 2)) |> Enum.take_while(&(&1 <= together)) do
        half = div(n, 2)
        of = fn n -> tuple(List.duplicate(word, n)) end
        [a, b] = for v <- ["a", "b"], do: for(i <- 0..(half - 1), do: "#{v}#{i}")
        {[function("#{f}_beside_#{n}_of", [of.(half), of.(half)], of.(n), [tuple(a), tuple(b)], tuple(a ++ b)),
          function("#{f}_beside_#{n}", ["list(#{of.(half)})", "list(#{of.(half)})"], "list(#{of.(n)})", ["xs", "ys"], "Enum.zip_with(xs, ys, &#{f}_beside_#{n}_of/2)")],
         for(i <- 0..(div(together, n) - 1), do: "  w#{n}_#{i} = zip_with(w#{half}_#{2 * i}, w#{half}_#{2 * i + 1}, &#{f}_beside_#{n}/2)\n")}
      end

    {{Enum.join([reads | Enum.map(joins, &elem(&1, 1))]), "w#{together}_0"}, rows ++ Enum.map(joins, &elem(&1, 0))}
  end

  defp only(f, i, t) do
    [function("#{f}_only_#{i}", ["list(#{t})"], t, ["xs"], "Enum.reduce(xs, 0, &#{f}_latest_#{i}/2)"),
     function("#{f}_latest_#{i}", [t, t], t, ["x", "_"], "x")]
  end

  # {a stream of the tuple, functions, how many values}
  defp together(f, s, i, value) do
    ts = values(s)
    n = length(ts)
    names = for k <- 0..(n - 1), do: "v#{k}"
    {pattern, []} = nested(s, names)

    {text, functions} =
      Enum.reduce(1..(n - 1)//1, {value.(i), []}, fn k, {text, fs} ->
        {type, out} = if k == n - 1, do: {NxPasses.type(s), pattern}, else: {tuple(Enum.take(ts, k + 1)), tuple(Enum.take(names, k + 1))}
        join = function("#{f}_join_#{i}_#{k}", [tuple(Enum.take(ts, k)), Enum.at(ts, k)], type, [tuple(Enum.take(names, k)), Enum.at(names, k)], out)
        {"zip_with(#{text}, #{value.(i + k)}, &#{f}_join_#{i}_#{k}/2)", [join | fs]}
      end)

    {text, functions, n}
  end

  defp values({:tuple, ts}), do: Enum.flat_map(ts, &values/1)
  defp values(t), do: [NxPasses.type(t)]

  defp nested({:tuple, ts}, names) do
    {l, names} = Enum.map_reduce(ts, names, &nested/2)
    {tuple(l), names}
  end

  defp nested(_, [name | names]), do: {name, names}

  defp function(name, types, type, params, body), do: "@doc false\n@spec #{name}(#{Enum.join(types, ", ")}) :: #{type}\ndef #{name}(#{Enum.join(params, ", ")}), do: #{body}\n"
  defp tuple([x]), do: x
  defp tuple(l), do: "{#{Enum.join(l, ", ")}}"
end
