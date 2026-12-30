defmodule EHLS.NxPasses do
  @moduledoc false
  # The calculation of a `defn` (EHLS.Nx) as functions of lists (EHLS.FiniteList) and what places them.
  #
  # The depth of a value: how many reductions lie one behind the other on the way to it. What is of the depth d is known once the lists went
  # through d times. So with D the depth of the result:
  #
  #   s0 = vals_0(value)                  the single values of the depth 0 that something later needs
  #   s1 = vals_1({reds_0(xs, ys, s0), s0})     the reductions of the pass 0, then the values of the depth 1
  #   ...
  #   last(xs, ys, sD)                    the elements of the result
  #
  # Each pass calculates its elements from the arguments again, which are read again. But where the last pass's elements are made of elements
  # calculated before (kept), the pass before it gives these, `wide`, and `last` goes through them twice, for the reductions first: EHLS.FiniteList
  # has a memory for it. An argument the last pass needs besides goes along with them.

  @reductions [:sum, :reduce_max, :reduce_min]

  def apart, do: "use EHLS and use EHLS.Nx are of two modules: the defn functions in one, the definstance that places them in the other"

  # {the functions' source, plan}
  def source(name, g, types, lists, value, longest, result, given) do
    depth = Enum.reduce(Enum.sort(g.nodes), %{}, fn {i, n}, d -> Map.put(d, i, (n.args |> refs() |> Enum.map(&d[&1]) |> Enum.max(fn -> 0 end)) + if(n.op in @reductions, do: 1, else: 0)) end)
    c = %{name: name, f: "#{name}_nx", nodes: g.nodes, depth: depth, types: types, longest: longest, tables: g.tables, lists: lists, given: given, groups: Map.get(result, :groups, 1), once: result[:once] == true}
    c = Map.put(c, :params, params(c))
    vector = result[:vector] && refs(result.vector)
    # (the values that come out with a vector: before it, and after it)
    heads = if vector, do: refs(List.wrap(result.head) ++ Enum.concat(result.tail)), else: result.value |> leaves() |> refs()
    roots = heads ++ (vector || [])
    used = for({i, %{op: :parameter}} <- g.nodes, do: position(g.nodes[i])) |> MapSet.new()

    for {t, k} <- Enum.with_index(types), not Enum.any?(positions(types, k), &(&1 in used)) or roots == [],
        do: raise(ArgumentError, "defn #{name}: its argument #{k + 1}, #{shown(t)}, has no part in the result")

    last = roots |> Enum.map(&depth[&1]) |> Enum.max()
    kept = if vector && last > 0, do: kept(c, vector, last), else: []
    {kept, reds} = {kept, for(d <- 0..(last - 1)//1, do: for({i, n} <- Enum.sort(g.nodes), n.op in @reductions, depth[i] == d + 1, do: i))}
    if Enum.any?(through(c, [], (vector || []) ++ kept), &(c.nodes[&1].op == :place)), do: raise(ArgumentError, "defn #{name}: the place of an element (Nx.iota/2) is known only in what is summed, or the largest or smallest of")

    # a pass that takes the places of its elements counts them: one more so far
    {c, reds} =
      Enum.map_reduce(reds, c, fn l, c ->
        if Enum.any?(through(c, [], args(c, l)), &(c.nodes[&1].op == :place)) do
          i = map_size(c.nodes)
          {l ++ [i], %{c | nodes: Map.put(c.nodes, i, %{op: :count, args: [], vec: false, range: {0, longest * by(c)}}), depth: Map.put(depth, i, 0)}}
        else
          {l, c}
        end
      end)
      |> then(fn {reds, c} -> {c, reds} end)

    # what of each kept element there is: with the arguments that the last pass or its reductions need besides
    kept = if kept == [], do: [], else: Enum.uniq(kept ++ used(c, kept, vector ++ args(c, List.last(reds))))
    if kept != [] and longest == nil, do: raise(ArgumentError, "defn #{name}: the circuit keeps the elements of the last pass: it needs to know how many at most, tensor(t, {n})")

    # the values each depth hands on, from the last one back
    targets = fn
      d when d == last -> vector || []
      d when d == last - 1 and kept != [] -> kept ++ args(c, Enum.at(reds, d))
      d -> args(c, Enum.at(reds, d))
    end

    direct = fn d -> if(kept != [] and d == last, do: scalars(c, kept, targets.(d)), else: scalars(c, [], targets.(d))) end

    carried =
      Enum.reduce((last - 1)..0//-1, %{last => Enum.uniq(direct.(last) ++ heads)}, fn d, all ->
        before = needs(c, Enum.at(reds, d), all[d + 1])
        # (in the last pass over kept elements the reductions' own values come with the pass before's)
        Map.put(all, d, Enum.sort(Enum.uniq(direct.(d) ++ before)))
      end)

    passes = for d <- 0..(last - 1)//1, kept == [] or d < last - 1, do: {d, used_lists(c, [], args(c, Enum.at(reds, d)))}
    wide = if kept != [], do: used_lists(c, [], kept)
    # (a list kept as it is given, a matrix' sums: nothing is calculated before the last pass)
    given? = match?([^kept], wide) and with({:list, t, _} <- Enum.at(types, position(c.nodes[hd(kept)])), do: type(t) == tuple_type(c, kept))
    final = if vector && kept == [], do: used_lists(c, [], vector)

    for vs <- Enum.map(passes, &elem(&1, 1)) ++ [wide, final], vs != nil, length(vs) > 2,
        do: raise(ArgumentError, "defn #{name}: an element of #{length(vs)} lists at a time, and a circuit takes two: calculate with two, and the result with the third")

    # whether what comes after the pass d takes more than its reductions
    on = for {d, _} <- passes, into: %{}, do: {d, needs(c, Enum.at(reds, d), if(d + 1 == last and vector == nil, do: heads, else: carried[d + 1])) != []}
    first = if value, do: patterns(c, value, carried[0], [])
    plan = %{name: name, by: by(c), head: vector != nil and result.head != nil, tail: if(vector, do: length(result.tail), else: 0), f: c.f, lists: lists, value: value, last: last, arity: length(given), given: given, parts: length(parts(given)), passes: passes, wide: wide, given?: given?, final: final, carried: Map.new(carried, fn {d, l} -> {d, l != []} end), joined: on}

    functions = [
      # (of several vectors at a time there is no function for the lists of one)
      if(c.groups == 1, do: cpu(c, plan)),
      parts_together(c, value),
      for({t, k} <- Enum.sort_by(c.tables, &elem(&1, 0)) |> Enum.map(fn {k, t} -> {t, k} end), do: "@#{c.f}_t#{k} #{inspect(t, limit: :infinity)}\n"),
      if(value && carried[0] != [], do: values(c, 0, type(Enum.at(types, value)), first, carried[0], [])),
      for {d, vs} <- passes do
        next = if d + 1 == last and vector == nil, do: result.value, else: carried[d + 1]
        before = if on[d], do: carried[d], else: []
        [reductions(c, "#{d}", vs, carried[d], Enum.at(reds, d)), joined(c, d, Enum.at(reds, d), before), after_pass(c, d, Enum.at(reds, d), before, next, result)]
      end,
      if(wide, do: [if(not given?, do: [element(c, "wide", wide, carried[last - 1], kept, nil), mapped(c, "wide", wide, carried[last - 1], tuple_type(c, kept))]), kept_pass(c, last, kept, carried, List.last(reds), result)]),
      if(final, do: [element(c, "last", final, carried[last], result.vector, result), whole(c, final, carried[last], result)]),
      outputs(c, result)
    ]

    given = fn vs -> vs && Enum.map(vs, &argument(c, &1)) end
    plan = %{plan | passes: for({d, vs} <- passes, do: {d, given.(vs)}), wide: given.(wide), final: given.(final)}
    {functions |> List.flatten() |> Enum.reject(&is_nil/1) |> Enum.join("\n"), plan}
  end

  # ---- the graph

  defp refs(args), do: Enum.filter(args, &is_integer/1)
  defp leaves({:tuple, l}), do: Enum.flat_map(l, &leaves/1)
  defp leaves(x), do: [x]
  defp args(c, reds), do: Enum.flat_map(reds, &refs(c.nodes[&1].args)) |> Enum.uniq()
  defp position(%{op: :parameter, args: [{:position, p} | _]}), do: p
  defp parameter?(c, i), do: c.nodes[i].op == :parameter
  defp vec?(c, i), do: c.nodes[i].vec

  # the places of the argument k among all single types
  defp positions(types, k) do
    from = types |> Enum.take(k) |> Enum.map(&size/1) |> Enum.sum()
    Enum.to_list(from..(from + size(Enum.at(types, k)) - 1))
  end

  defp size({:tuple, ts}), do: ts |> Enum.map(&size/1) |> Enum.sum()
  defp size(_), do: 1

  # (of a vector the elements of a row, in order)
  defp params(c), do: for({i, %{op: :parameter, args: [{:position, p}, {:lane, _}]}} <- Enum.sort(c.nodes), do: {p, i}) |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

  # how many elements a row has
  defp by(c), do: with({:list, {:tuple, ts}, _} <- Enum.at(c.types, hd(c.lists)), do: div(length(ts), c.groups), else: (_ -> 1))

  # the vectors calculated before the last pass which its elements are made of. (And the sums of a matrix, the first list then: they come once)
  defp kept(c, vector, last), do: kept(c, vector, last, []) |> Enum.uniq() |> Enum.sort()
  defp kept(_, [], _, acc), do: acc

  defp kept(c, [i | rest], last, acc) do
    cond do
      c.once and vec?(c, i) and parameter?(c, i) and position(c.nodes[i]) == 0 -> kept(c, rest, last, [i | acc])
      not vec?(c, i) or parameter?(c, i) -> kept(c, rest, last, acc)
      c.depth[i] < last -> kept(c, rest, last, [i | acc])
      true -> kept(c, refs(c.nodes[i].args) ++ rest, last, acc)
    end
  end

  # the vectors' values that `targets` are calculated through, those in `have` at hand
  defp through(c, have, targets), do: through(c, targets, MapSet.new(have), MapSet.new())
  defp through(_, [], _, seen), do: seen

  defp through(c, [i | rest], have, seen) do
    if i in seen or i in have or not vec?(c, i), do: through(c, rest, have, seen), else: through(c, refs(c.nodes[i].args) ++ rest, have, MapSet.put(seen, i))
  end

  # the arguments' elements among them
  defp used(c, have, targets), do: c |> through(have, targets) |> Enum.filter(&parameter?(c, &1)) |> Enum.sort_by(&{position(c.nodes[&1]), &1})
  # the arguments, in their order, each the elements of its row
  defp used_lists(c, have, targets), do: c |> used(have, targets) |> Enum.map(&position(c.nodes[&1])) |> Enum.uniq() |> Enum.map(&c.params[&1])

  # the single values their calculation takes
  defp scalars(c, have, targets), do: c |> through(have, targets) |> Enum.flat_map(&refs(c.nodes[&1].args)) |> Enum.reject(&vec?(c, &1)) |> Enum.uniq() |> Enum.sort()

  # the values of depths before, which `targets` are calculated from besides the reductions `reds`
  defp needs(c, reds, targets) do
    d = c.depth[hd(reds)]
    walk = fn walk, i, acc ->
      cond do
        i in reds -> acc
        c.depth[i] < d -> [i | acc]
        true -> Enum.reduce(refs(c.nodes[i].args), acc, &walk.(walk, &1, &2))
      end
    end

    Enum.reduce(targets, [], &walk.(walk, &1, &2)) |> Enum.uniq()
  end

  # ---- types and names

  defp bits({lo, hi}) when lo >= 0, do: {:u, max(len(hi), 1)}
  defp bits({lo, hi}), do: {:s, max(len(max(hi, 0)), len(-lo - 1)) + 1}
  def len(0), do: 0
  def len(x), do: length(Integer.digits(x, 2))

  def type({:list, t, nil}), do: "list(#{type(t)})"
  def type({:list, t, n}), do: "list(#{type(t)}, #{n})"
  def type({:tuple, ts}), do: "{#{Enum.map_join(ts, ", ", &type/1)}}"
  def type({s, n}), do: "#{s}#{n}"
  # (as the @spec has it)
  defp shown({:list, {:tuple, [t | _] = row}, n}), do: shown({:list, t, n && n * length(row)})
  defp shown(t), do: type(t)

  defp node_type(c, i), do: c.nodes[i].range |> bits() |> type()
  defp tuple([x]), do: x
  defp tuple(l), do: "{#{Enum.join(l, ", ")}}"
  defp tuple_type(c, l), do: l |> Enum.map(&node_type(c, &1)) |> tuple()
  defp var(i) when is_integer(i), do: "v#{i}"
  defp var({:const, x}) when x < 0, do: "(#{x})"
  defp var({:const, x}), do: "#{x}"
  # a name in a pattern, `_` for what nothing takes
  defp pattern(l, taken), do: l |> Enum.map(&if(&1 in taken, do: var(&1), else: "_")) |> tuple()

  # the value argument taken apart
  defp patterns(c, k, targets, have) do
    taken = taken(c, have, targets)
    {p, _} = shape(Enum.at(c.types, k), hd(positions(c.types, k)), fn pos -> with([i] <- c.params[pos], true <- i in taken, do: var(i), else: (_ -> "_")) end)
    p
  end

  defp shape({:tuple, ts}, at, f) do
    {l, at} = Enum.map_reduce(ts, at, &shape(&1, &2, f))
    {tuple(l), at}
  end

  defp shape(_, at, f), do: {f.(at), at + 1}

  # ---- the calculation of `targets` from what is in `have`

  defp closure(c, have, targets), do: closure(c, targets, MapSet.new(have), MapSet.new())
  defp closure(_, [], _, seen), do: seen
  defp closure(c, [i | rest], have, seen) do
    if i in seen or i in have, do: closure(c, rest, have, seen), else: closure(c, refs(c.nodes[i].args) ++ rest, have, MapSet.put(seen, i))
  end

  # what it takes by name, of `have` and the arguments
  defp taken(c, have, targets) do
    made = closure(c, have, targets)
    Enum.uniq(targets ++ Enum.flat_map(made, &refs(c.nodes[&1].args))) |> Enum.filter(&(&1 in have or parameter?(c, &1)))
  end

  defp lines(c, have, targets) do
    for i <- closure(c, have, targets) |> Enum.sort(), not parameter?(c, i), do: "  #{var(i)} = #{expression(c, i)}\n"
  end

  @infix %{add: "+", subtract: "-", multiply: "*", left_shift: "<<<", right_shift: ">>>", bitwise_and: "&&&", bitwise_or: "|||"}
  @compare %{equal: "==", not_equal: "!=", less: "<", greater: ">", less_equal: "<=", greater_equal: ">="}

  defp expression(c, i) do
    n = c.nodes[i]
    [x, y, z] = Enum.take(Enum.map(n.args, &if(is_integer(&1) or match?({:const, _}, &1), do: var(&1), else: &1)) ++ [nil, nil, nil], 3)
    truth = fn e -> "if(#{e}, do: 1, else: 0)" end

    case n.op do
      :place -> cut(n, "at + #{n.args[:lane]}")
      :take -> "Enum.at(@#{c.f}_t#{elem(x, 1)}, #{y})"
      :select -> "if(#{x} != 0, do: #{y}, else: #{z})"
      :logical_and -> truth.("#{x} != 0 and #{y} != 0")
      :logical_or -> truth.("#{x} != 0 or #{y} != 0")
      :logical_xor -> truth.("(#{x} != 0) != (#{y} != 0)")
      :logical_not -> truth.("#{x} == 0")
      op when is_map_key(@compare, op) -> truth.("#{x} #{@compare[op]} #{y}")
      op when is_map_key(@infix, op) -> cut(n, "#{x} #{@infix[op]} #{y}")
      :bitwise_xor -> cut(n, "bxor(#{x}, #{y})")
      op when op in [:min, :max] -> cut(n, "#{op}(#{x}, #{y})")
      :clip -> cut(n, "min(max(#{x}, #{y}), #{z})")
      :abs -> cut(n, "abs(#{x})")
      :negate -> cut(n, "0 - #{x}")
      :bitwise_not -> cut(n, if(elem(n.range, 0) < 0 or elem(n.range, 1) == 0, do: "-1 - #{x}", else: "#{elem(n.range, 1)} - #{x}"))
      :as_type -> cut(n, x)
      :count_leading_zeros -> clz(c, n, x)
    end
  end

  # the bits a value has, counted in the type it had in Nx
  defp clz(c, n, x) do
    [i, {:bits, w}] = n.args
    {lo, hi} = c.nodes[i].range
    has = "Enum.reduce(0..#{max(len(max(hi, 0)), 1) - 1}, 0, fn i, n -> if(#{x} >>> i != 0, do: i + 1, else: n) end)"
    if lo < 0, do: cut(n, "if(#{x} < 0, do: 0, else: #{w} - #{has})"), else: cut(n, "#{w} - #{has}")
  end

  # as wide as its range
  defp cut(n, e) do
    {s, w} = bits(n.range)
    "#{if s == :s, do: "signed", else: "unsigned"}(#{e}, #{w})"
  end

  # ---- the functions

  defp function(name, params, type, head, body), do: "@doc false\n@spec #{name}(#{Enum.join(params, ", ")}) :: #{type}\ndef #{name}(#{Enum.join(head, ", ")}) do\n#{body}\nend\n"

  # the values of a depth, from {what the reductions gave, the values handed on}
  defp values(c, d, type, pattern, targets, have), do: function("#{c.f}_vals_#{d}", [type], tuple_type(c, targets), [pattern], [lines(c, have, targets), "  ", tuple(Enum.map(targets, &var/1))])

  defp after_pass(c, d, reds, before, next, result) do
    have = reds ++ before
    {type, targets, out} = if is_list(next), do: {tuple_type(c, next), next, tuple(Enum.map(next, &var/1))}, else: {type(result.type), refs(leaves(next)), shaped(next)}
    taken = taken(c, have, targets)
    in_type = if before == [], do: tuple_type(c, reds), else: "{#{tuple_type(c, reds)}, #{tuple_type(c, before)}}"
    in_pattern = if before == [], do: pattern(reds, taken), else: "{#{pattern(reds, taken)}, #{pattern(before, taken)}}"
    function("#{c.f}_vals_#{d + 1}", [in_type], type, [in_pattern], [lines(c, have, targets), "  ", out])
  end

  defp shaped({:tuple, l}), do: "{#{Enum.map_join(l, ", ", &shaped/1)}}"
  defp shaped(x), do: var(x)

  defp joined(_, _, _, []), do: nil
  defp joined(c, d, reds, before), do: function("#{c.f}_with_#{d}", [tuple_type(c, reds), tuple_type(c, before)], "{#{tuple_type(c, reds)}, #{tuple_type(c, before)}}", ["r", "s"], "  {r, s}")

  # an element of `targets` from one of each of the lists (or of the kept ones)
  defp element(c, f, vs, before, targets, result) do
    have = Enum.concat(vs) ++ before
    targets_too = refs(targets) ++ if(result, do: refs(Enum.concat(result.tail)), else: [])
    taken = taken(c, have, targets_too)
    s = if before == [], do: [], else: [tuple_type(c, before)]
    p = if before == [], do: [], else: [pattern(before, taken)]
    function("#{c.f}_#{f}_of", Enum.map(vs, &tuple_type(c, &1)) ++ s, if(result, do: type(result.list), else: tuple_type(c, targets)), Enum.map(vs, &pattern(&1, taken)) ++ p, [lines(c, have, targets_too), "  ", if(result, do: c |> grouped(targets) |> with_tail(result, &var/1), else: tuple(Enum.map(targets, &var/1)))])
  end

  # the result's elements, of several vectors a tuple of each one's
  defp grouped(c, vector), do: vector |> Enum.map(&var/1) |> Enum.chunk_every(div(length(vector), c.groups)) |> Enum.map(&tuple/1) |> tuple()

  # and the values that come after the vector: the same ones with each element
  defp with_tail(element, %{tail: []}, _), do: element
  defp with_tail(element, %{tail: tail}, text), do: tuple([element | Enum.map(tail, fn l -> l |> Enum.map(text) |> tuple() end)])

  # what is made of those elements where the instance is: the vector, and each of the values
  defp outputs(c, %{tail: [_ | _]} = result) do
    {:tuple, [element | tail]} = result.list
    all = type(result.list)
    [function("#{c.f}_vector", ["list(#{all})"], "list(#{type(element)})", ["all"], "  Enum.map(all, &elem(&1, 0))"),
     for {t, k} <- Enum.with_index(tail) do
       zero = with({:tuple, ts} <- t, do: tuple(List.duplicate("0", length(ts))), else: (_ -> "0"))
       [function("#{c.f}_value_#{k}", ["list(#{all})"], type(t), ["all"], "  Enum.reduce(all, #{zero}, &#{c.f}_latest_#{k}/2)"),
        function("#{c.f}_latest_#{k}", [all, type(t)], type(t), ["one", "_"], "  elem(one, #{k + 1})")]
     end]
  end

  defp outputs(_, _), do: []

  defp list_type(c, v), do: type(Enum.at(c.types, argument(c, v)))
  defp list_types(c, vs, before), do: Enum.map(vs, &list_type(c, &1)) ++ if(before == [], do: [], else: [tuple_type(c, before)])
  defp names(vs, before), do: Enum.take(["xs", "ys"], length(vs)) ++ if(before == [], do: [], else: ["s"])

  defp each(c, f, vs, before) do
    s = if before == [], do: "", else: ", s"
    if length(vs) == 1, do: "Enum.map(xs, &#{c.f}_#{f}_of(&1#{s}))", else: "Enum.zip_with(xs, ys, &#{c.f}_#{f}_of(&1, &2#{s}))"
  end

  defp mapped(c, f, vs, before, type), do: function("#{c.f}_#{f}", list_types(c, vs, before), "list(#{type})", names(vs, before), "  " <> each(c, f, vs, before))

  defp whole(c, vs, before, result) do
    head = result.head && ("[" <> first(c, "s", before, result) <> " | ")
    function("#{c.f}_last", list_types(c, vs, before), "list(#{type(result.list)})", names(vs, before), "  #{head}#{each(c, "last", vs, before)}#{if head, do: "]"}")
  end

  # the value before a vector, the last of its row
  defp first(c, s, l, result) do
    value = &if(is_integer(&1), do: field(s, l, &1), else: var(&1))
    result.head |> List.wrap() |> Enum.map(&tuple(List.duplicate("0", by(c) - 1) ++ [value.(&1)])) |> tuple() |> with_tail(result, value)
  end

  defp field(s, [_], _), do: s
  defp field(s, l, i), do: "elem(#{s}, #{Enum.find_index(l, &(&1 == i))})"

  defp start(c, i) do
    {lo, hi} = c.nodes[i].range
    case c.nodes[i].op do
      op when op in [:sum, :count] -> "0"
      :reduce_max -> "#{lo}"
      :reduce_min -> "#{hi}"
    end
  end

  defp starts(c, reds), do: reds |> Enum.map(&start(c, &1)) |> tuple()

  # the reductions of a pass with one more element: `red_<d>_of(x, y, s, so_far)`
  defp step(c, d, element_types, patterns, have, before, reds) do
    targets = args(c, reds)
    taken = taken(c, have ++ before, targets)
    t = tuple_type(c, reds)
    sums = for {r, k} <- Enum.with_index(reds) do
      case c.nodes[r] do
        %{op: :count} = n -> cut(n, "at + #{by(c)}")
        %{op: :sum, args: [x]} = n -> cut(n, "a#{k} + #{var(x)}")
        %{op: :reduce_max, args: [x]} = n -> cut(n, "max(#{var(x)}, a#{k})")
        %{op: :reduce_min, args: [x]} = n -> cut(n, "min(#{var(x)}, a#{k})")
      end
    end

    s = if before == [], do: [], else: [tuple_type(c, before)]
    p = if before == [], do: [], else: [pattern(before, taken)]
    function("#{c.f}_red_#{d}_of", element_types ++ s ++ [t], t, patterns.(taken) ++ p ++ [tuple(for {r, k} <- Enum.with_index(reds), do: if(c.nodes[r].op == :count, do: "at", else: "a#{k}"))], [lines(c, have ++ before, targets), "  ", tuple(sums)])
  end

  defp reductions(c, d, vs, before, reds) do
    f = "#{c.f}_red_#{d}_of"
    {x, call} = if length(vs) == 1, do: {"xs, ", "x"}, else: {"xs, ys, ", "x, y"}
    fun = if before == [], do: "&#{f}/#{length(vs) + 1}", else: "fn #{call}, so_far -> #{f}(#{call}, s, so_far) end"

    [step(c, d, Enum.map(vs, &tuple_type(c, &1)), fn taken -> Enum.map(vs, &pattern(&1, taken)) end, Enum.concat(vs), before, reds),
     function("#{c.f}_reds_#{d}", list_types(c, vs, before), tuple_type(c, reds), names(vs, before), "  Enum.#{if length(vs) == 1, do: "reduce", else: "zip_reduce"}(#{x}#{starts(c, reds)}, #{fun})")]
  end

  # the last pass over what the one before it calculated: first its reductions, then the result's elements
  defp kept_pass(c, last, kept, carried, reds, result) do
    {before, now} = {carried[last - 1], carried[last]}
    f = "#{c.f}_red_#{last - 1}_of"
    s? = scalars(c, kept, args(c, reds)) != []
    given = if s?, do: before, else: []
    fun = if s?, do: "fn w, so_far -> #{f}(w, s, so_far) end", else: "&#{f}/2"
    targets = refs(result.vector ++ Enum.concat(result.tail))
    taken = taken(c, kept ++ now, targets)
    in_types = ["list(#{tuple_type(c, kept)}, #{c.longest})"] ++ if(before == [], do: [], else: [tuple_type(c, before)])
    reduced = "Enum.reduce(ws, #{starts(c, reds)}, #{fun})"
    head = result.head && (first(c, "e", now, result) <> " | ")

    [
      step(c, last - 1, [tuple_type(c, kept)], fn taken -> [pattern(kept, taken)] end, kept, given, reds),
      after_pass(c, last - 1, reds, before, now, result),
      function("#{c.f}_last_of", [tuple_type(c, kept), tuple_type(c, now)], type(result.list), [pattern(kept, taken), pattern(now, taken)], [lines(c, kept ++ now, targets), "  ", c |> grouped(result.vector) |> with_tail(result, &var/1)]),
      function("#{c.f}_last", in_types, "list(#{type(result.list)})", ["ws"] ++ if(before == [], do: [], else: ["s"]),
        "  e = #{c.f}_vals_#{last}(#{if before == [], do: reduced, else: "{#{reduced}, s}"})\n  #{if head, do: "[#{head}"}Enum.map(ws, fn w -> #{c.f}_last_of(w, e) end)#{if head, do: "]"}")
    ]
  end

  @doc false
  # which arguments what comes after a matrix' product has: the sums in the weights' place, no x and no blocks' scales, `gone` (EHLS.Nx.source/6)
  def after_product(args, gone) do
    down = fn k -> k - Enum.count(gone, &(&1 != nil and &1 < k)) end

    Enum.flat_map(args, fn
      {:arg, k} -> if(k in gone, do: [], else: [{:arg, down.(k)}])
      {:pair, p, k} -> if(k in gone, do: [{:part, p}], else: [{:pair, p, down.(k)}])
      a -> [a]
    end)
  end

  # the function itself, on the CPU
  defp cpu(c, plan) do
    call = fn f, vs, d -> "#{c.f}_#{f}(#{Enum.join(Enum.map(vs, &"x#{argument(c, &1)}") ++ if(plan.carried[d], do: ["s#{d}"], else: []), ", ")})" end
    # (the arguments as the defn has them)
    parts = parts(plan.given)
    params = for a <- plan.given do
      case a do
        {:arg, k} -> "x#{k}"
        {:pair, p, k} -> "{p#{p}, x#{k}}"
        {:part, p} -> "p#{p}"
      end
    end
    together = if parts == [], do: "", else: "  x#{plan.value} = #{tuple(Enum.map(parts, &"p#{&1}"))}\n"

    # (in rows, in the circuit from its inputs on)
    rows = if plan.by == 1, do: "", else: for(k <- plan.lists, do: "  x#{k} = x#{k} |> Enum.chunk_every(#{plan.by}) |> Enum.map(&List.to_tuple/1)\n")

    body = [
      together,
      rows,
      if(plan.value, do: "  s0 = #{c.f}_vals_0(x#{plan.value})\n", else: ""),
      for({d, vs} <- plan.passes, do: "  s#{d + 1} = #{c.f}_vals_#{d + 1}(#{if plan.joined[d], do: "{#{call.("reds_#{d}", vs, d)}, s#{d}}", else: call.("reds_#{d}", vs, d)})\n"),
      cond do
        plan.wide -> "  #{c.f}_last(#{if plan.given?, do: "x#{argument(c, hd(plan.wide))}", else: call.("wide", plan.wide, plan.last - 1)}#{if plan.carried[plan.last - 1], do: ", s#{plan.last - 1}"})"
        plan.final -> "  " <> call.("last", plan.final, plan.last)
        true -> "  s#{plan.last}"
      end
    ]

    body = cond do
      plan.tail > 0 ->
        values = Enum.map_join(0..(plan.tail - 1), ", ", &"#{c.f}_value_#{&1}(all)")
        rows = "Enum.map(all, &elem(&1, 0))" <> if(plan.by > 1, do: " |> Enum.flat_map(&Tuple.to_list/1)", else: "") <> if(plan.by > 1 and plan.head, do: " |> Enum.drop(#{plan.by - 1})", else: "")
        "  all =\n  (\n#{body}\n  )\n  {#{rows}, #{values}}"
      true -> body
    end

    body = if plan.tail == 0 and plan.by > 1 and (plan.wide || plan.final), do: "  ys =\n  (\n#{body}\n  )\n  |> Enum.flat_map(&Tuple.to_list/1)\n  #{if plan.head, do: "Enum.drop(ys, #{plan.by - 1})", else: "ys"}", else: body
    "def #{c.name}(#{Enum.join(params, ", ")}) do\n#{body}\nend\n"
  end

  defp parts(given), do: for({kind, p} <- Enum.map(given, &{elem(&1, 0), elem(&1, 1)}), kind != :arg, do: p)

  # the values that come from several places as the one tuple: in_1(a, b), in_2({a, b}, c), ...
  defp parts_together(c, value) do
    n = length(parts(c.given))

    for k <- 1..(n - 1)//1, {:tuple, ts} = Enum.at(c.types, value) do
      ts = Enum.map(ts, &type/1)
      names = Enum.map(0..k, &"p#{&1}")
      function("#{c.f}_in_#{k}", [tuple(Enum.take(ts, k)), Enum.at(ts, k)], tuple(Enum.take(ts, k + 1)), [tuple(Enum.take(names, k)), List.last(names)], ["  ", tuple(names)])
    end
  end

  defp argument(c, [i | _]), do: Enum.find(c.lists, &(hd(positions(c.types, &1)) == position(c.nodes[i])))

  # ---- where an instance places it

  @doc false
  # an instance's body with the calls of a module's `defn`s (`Calc.f(xs, ys)`, EHLS.Nx) as what they are made of: the values of each depth
  # streams with names, the functions those of Calc.Lists
  def place({head, opts, chain, line} = instance, env) do
    statements = case chain do
      {:__block__, _, l} -> l
      e -> [e]
    end

    {placed, {_, n}} =
      Enum.flat_map_reduce(statements, {[], 0}, fn s, {_, n} ->
        {s, {before, n}} = calls(s, env, {[], n})
        {before ++ results(s), {[], n}}
      end)

    if n == 0, do: instance, else: {head, opts, if(match?([_], placed), do: hd(placed), else: {:__block__, [], placed}), line}
  end

  # {ys, at} = Calc.f(xs), where values come after the vector: a stream of the vector and one of each value
  defp results({:=, m, [names, {:hw_nx_results, _, [plan, out]}]}) do
    names = case names do
      {:{}, _, l} -> l
      {a, b} -> [a, b]
      e -> [e]
    end

    if length(names) != plan.tail + 1 or not Enum.all?(names, &match?({v, _, c} when is_atom(v) and is_atom(c), &1)), do: apart!(plan, m)
    f = fn name -> {:&, m, [{:/, m, [{{:., m, [{:__aliases__, [alias: false], [plan.lists_of]}, :"#{plan.f}_#{name}"]}, [no_parens: true] ++ m, []}, 1]}]} end
    all = {:"hw_nx#{plan.nth}_all", m, nil}
    parts = ["vector" | for(k <- 0..(plan.tail - 1), do: "value_#{k}")]
    [{:=, m, [all, out]} | for({{v, _, _} = name, part} <- Enum.zip(names, parts), not String.starts_with?(Atom.to_string(v), "_"), do: {:=, m, [name, {:|>, m, [all, {:map, m, [f.(part)]}]}]})]
  end

  defp results(s) do
    Macro.prewalk(s, fn
      {:hw_nx_results, m, [plan, _]} -> apart!(plan, m)
      e -> e
    end)
    |> List.wrap()
  end

  defp apart!(plan, m), do: raise(%EHLS.Error{message: "#{plan.name} gives a vector and #{plan.tail} value(s) after it, each a stream with a name: {ys#{Enum.map(1..plan.tail, &", v#{&1}")}} = #{plan.name}(..)", line: m[:line]})

  # the calls inside one first
  defp calls({:|>, m, [lhs, {{:., _, [{:__aliases__, _, _} = al, f]} = dot, fm, args}]} = e, env, acc) when is_atom(f) and is_list(args) do
    if plan(al, f, length(args) + 1, fm, env), do: calls({dot, fm, [lhs | args]}, env, acc), else: deeper(e, m, env, acc)
  end

  defp calls({:&, m, [{:/, _, [{{:., _, [{:__aliases__, _, _} = al, f]}, _, []}, n]}]} = e, env, acc) when is_atom(f) and is_integer(n) do
    if plan(al, f, n, m, env), do: raise(%EHLS.Error{message: "the defn #{f} is placed as a call, #{Macro.to_string(al)}.#{f}(xs, ..): it may be several circuits", line: m[:line]})
    {e, acc}
  end

  defp calls({{:., _, [{:__aliases__, _, _} = al, f]}, m, args} = e, env, acc) when is_atom(f) and is_list(args) do
    case plan(al, f, length(args), m, env) do
      nil ->
        deeper(e, m, env, acc)

      plan ->
        {args, acc} = Enum.map_reduce(args, acc, &calls(&1, env, &2))
        chain(plan, args, m, acc)
    end
  end

  defp calls({_, m, _} = e, env, acc) when is_list(m), do: deeper(e, m, env, acc)
  defp calls({a, b}, env, acc) do
    {a, acc} = calls(a, env, acc)
    {b, acc} = calls(b, env, acc)
    {{a, b}, acc}
  end
  defp calls(l, env, acc) when is_list(l), do: Enum.map_reduce(l, acc, &calls(&1, env, &2))
  defp calls(e, _, acc), do: {e, acc}

  # how a call is placed; nil: no function of a module of `use EHLS.Nx`
  defp plan(al, f, arity, m, env) do
    mod = Macro.expand(al, env)

    with true <- is_atom(mod) and mod != env.module, {:module, ^mod} <- Code.ensure_compiled(mod), true <- function_exported?(mod, :__ehls_nx__, 0) do
      lists = Code.ensure_compiled!(mod.__ehls_nx__().lists)
      plans = lists.__ehls_nx_plans__()

      case plans do
        %{{^f, ^arity} => plan} -> Map.put(plan, :lists_of, lists)
        _ -> raise(%EHLS.Error{message: "#{inspect(mod)}.#{f}/#{arity} is no circuit: " <> why(mod, f, plans), line: m[:line]})
      end
    else
      _ -> nil
    end
  end

  defp why(mod, f, plans) do
    case for({{^f, n}, _} <- plans, do: n) do
      [n] -> "#{f} takes #{n} argument(s)"
      _ -> if(Enum.any?(mod.__info__(:functions), &(elem(&1, 0) == f)), do: "its defn needs a @spec, #{f}(tensor(s16, {1024}), ..) :: ..", else: "there is no such defn")
    end
  end

  defp deeper({f, _, args}, m, env, acc) do
    {f, acc} = if is_tuple(f), do: calls(f, env, acc), else: {f, acc}
    {args, acc} = calls(args, env, acc)
    {{f, m, args}, acc}
  end

  # (a matrix: streams of the weights' words and of x's, the sums the first vector of what is calculated from them)
  defp chain(%{matrix: _} = plan, given, m, {before, n}) do
    given = Enum.zip(plan.args, given)
    weights = given |> hd() |> elem(1)

    stream = fn which -> Enum.find_value(given, fn
      {{:arg, k}, l} when k == which -> l
      {{:pair, _, k}, {_, l}} when k == which -> l
      {{:pair, _, k}, e} when k == which -> raise(%EHLS.Error{message: "a value and a vector are one argument, given as two streams, {exps, xs}, got #{Macro.to_string(e)}", line: m[:line]})
      _ -> nil
    end) end

    f = fn name -> {:., m, [{:__aliases__, [alias: false], [plan.lists_of]}, :"#{plan.f}_#{name}"]} end
    weights = if plan.scales, do: {:zip_with, m, [weights, stream.(plan.scales), {:&, m, [{:/, m, [{f.("scaled"), [no_parens: true] ++ m, []}, 2]}]}]}, else: weights
    sums = {f.("sums"), m, [weights, stream.(plan.x)]}

    if plan.rest == nil do
      {sums, {before, n + 1}}
    else
      others = for {a, e} <- tl(given), e <- (case a do
        {:arg, k} when k in [plan.x, plan.scales] -> []
        {:pair, _, k} when k in [plan.x, plan.scales] -> [elem(e, 0)]
        _ -> [e]
      end), do: e

      chain(Map.put(plan.rest, :lists_of, plan.lists_of), [sums | others], m, {before, n})
    end
  end

  defp chain(plan, given, m, {before, n}) do
    # (functions of Calc.Lists, as written there: Calc.Lists.f(..), &Calc.Lists.f/1)
    f = fn name -> {:., m, [{:__aliases__, [alias: false], [plan.lists_of]}, :"#{plan.f}_#{name}"]} end
    capture = fn g, n -> {:&, m, [{:/, m, [{g, [no_parens: true] ++ m, []}, n]}]} end
    args = arguments(plan, given, m, fn k, a, b -> {:zip_with, m, [a, b, capture.(f.("in_#{k}"), 2)]} end)
    twice = [plan.wide || [], plan.final || [] | Enum.map(plan.passes, &elem(&1, 1))] |> Enum.concat() |> Enum.frequencies()

    for {k, times} <- twice, times > 1, not read?(Enum.at(args, k)) do
      raise %EHLS.Error{message: "#{plan.name}: the circuit goes through its #{if plan.parts == 0, do: "argument", else: "vector"} #{k + 1} #{times} times, each time reading it: write read(mem, places) there, got #{Macro.to_string(Enum.at(args, k))}", line: m[:line]}
    end

    s = fn d -> {:"hw_nx#{n}_#{d}", m, nil} end
    pipe = fn a, b -> {:|>, m, [a, b]} end
    map = fn a, g -> pipe.(a, {:map, m, [capture.(g, 1)]}) end
    # f(xs, ys, s) of lists, the first before the pipe
    call = fn g, vs, d ->
      [first | rest] = Enum.map(vs, &Enum.at(args, &1)) ++ if(plan.carried[d], do: [s.(d)], else: [])
      if rest == [], do: pipe.(first, {g, m, []}), else: {g, m, [first | rest]}
    end

    start = if plan.value, do: [{:=, m, [s.(0), map.(Enum.at(args, plan.value), f.("vals_0"))]}], else: []

    steps =
      for {d, vs} <- plan.passes do
        reds = call.(f.("reds_#{d}"), vs, d)
        with_s = if plan.joined[d], do: {:zip_with, m, [reds, s.(d), capture.(f.("with_#{d}"), 2)]}, else: reds
        {:=, m, [s.(d + 1), map.(with_s, f.("vals_#{d + 1}"))]}
      end

    {steps, out} =
      cond do
        plan.wide ->
          wide = if plan.given?, do: Enum.at(args, hd(plan.wide)), else: call.(f.("wide"), plan.wide, plan.last - 1)
          {steps, if(plan.carried[plan.last - 1], do: pipe.(wide, {f.("last"), m, [s.(plan.last - 1)]}), else: pipe.(wide, {f.("last"), m, []}))}

        plan.final ->
          {steps, call.(f.("last"), plan.final, plan.last)}

        # (its last values are the result)
        true ->
          {most, [{:=, _, [_, e]}]} = Enum.split(steps, -1)
          {most, e}
      end

    out = if plan.tail > 0, do: {:hw_nx_results, m, [Map.put(plan, :nth, n), out]}, else: out
    {out, {before ++ start ++ steps, n + 1}}
  end

  # a stream for each vector, and one of all the values
  defp arguments(%{parts: 0}, given, _, _), do: given

  defp arguments(plan, given, m, zip) do
    {vectors, parts} =
      for {a, e} <- Enum.zip(plan.given, given), reduce: {[], []} do
        {ls, ps} ->
          case {a, e} do
            {{:arg, _}, l} -> {ls ++ [l], ps}
            {{:part, _}, p} -> {ls, ps ++ [p]}
            {{:pair, _, _}, {p, l}} -> {ls ++ [l], ps ++ [p]}
            _ -> raise(%EHLS.Error{message: "#{plan.name}: a value and a vector are one argument of it, given as two streams, {exps, xs}, got #{Macro.to_string(e)}", line: m[:line]})
          end
      end

    [first | rest] = parts
    value = rest |> Enum.with_index(1) |> Enum.reduce(first, fn {p, k}, all -> zip.(k, all, p) end)
    vectors ++ [value]
  end

  defp read?({:|>, _, [_, {:read, _, [_]}]}), do: true
  defp read?({:read, _, [_, _]}), do: true
  defp read?(_), do: false
end
