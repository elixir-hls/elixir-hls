defmodule EHLS.Definition do
  @moduledoc false
  # `def` with a `@spec` of EHLS's types (elixir-hls-dev#196). Each clause is kept as it is defined (@on_definition gives it
  # unexpanded); at the end of the module it is put together with its @spec into {head, body, env}, the types in the
  # head, for the circuit.
  #
  # The function itself stays the one Elixir compiled. It is what runs on the CPU and what a simulation compares with:
  # plain integers, not cut to the types. A circuit cuts, so a value that leaves its type shows as a mismatch there.
  #
  # The head is marked (`{:"::", [ehls_def: %{module: m, attrs: values}], ...}`): a `def` is any function of these types,
  # not only one meant as a circuit, so one that is not placed and cannot be a circuit is no error (EHLS.Compiler).

  @scalars for s <- ["u", "s"], n <- 1..64, do: :"#{s}#{n}"

  # @on_definition
  def __on_definition__(env, :def, name, args, guards, body) when is_list(body) do
    # (what the compiler itself defines at the end of the module is no source)
    unless Module.get_attribute(env.module, :hw_defs_read) do
      code = {args, guards, body}
      values = for a <- attributes(code), Module.has_attribute?(env.module, a), do: {a, Module.get_attribute(env.module, a)}
      defs = Module.get_attribute(env.module, :hw_defs) || []
      Module.put_attribute(env.module, :hw_defs, [{name, code, values, env} | defs])
    end
  end

  def __on_definition__(_env, _kind, _name, _args, _guards, _body), do: :ok

  # The module's definitions with a @spec of EHLS's types in their order, {head, body, env}
  def read(env) do
    defs = Enum.reverse(Module.get_attribute(env.module, :hw_defs) || [])
    Module.put_attribute(env.module, :hw_defs_read, true)
    specs = specs(env)

    clauses = for {name, {args, guards, body}, values, at} <- defs, specs[{name, length(args)}], do: {name, args, guards, body, values, at}
    live = clauses |> Enum.group_by(fn {name, args, _, _, _, _} -> {name, length(args)} end) |> Map.new(fn {f, cs} -> {f, live(cs, f, env.module)} end)

    for {name, args, _, _, _, _} = clause <- clauses, clause in live[{name, length(args)}], do: clause(clause, specs[{name, length(args)}])
  end

  # the clauses the module has at its end: of a function defined again after `defoverridable`, the last ones
  defp live(clauses, function, module) do
    case Module.get_definition(module, function) do
      {:v1, _, _, now} when now != [] -> Enum.take(clauses, -length(now))
      _ -> clauses
    end
  end

  defp clause({name, args, guards, body, values, at}, [{types, ret} | _] = specs) do
    # an argument written _ gets a name: the circuit has a port for it
    args = for {a, i} <- Enum.with_index(args), do: if(match?({:_, _, c} when is_atom(c), a), do: {:"_hw__unused#{i}", [], nil}, else: a)
    params = Enum.zip_with(args, types, &{:"::", [], [&1, &2]})
    head = {:"::", [ehls_def: %{module: at.module, attrs: values, specs: specs |> Enum.map(&Macro.to_string(Tuple.to_list(&1))) |> Enum.uniq() |> length()}], [{name, [], params}, ret]}

    # when a when b: either (what may raise in a guard, and so fail only that one, is in no circuit)
    head =
      case guards do
        [] -> head
        [g | gs] -> {:when, [], [head, Enum.reduce(gs, g, &{:or, [], [&2, &1]})]}
      end

    {head, body, at}
  end

  # {name, arity} => the module's specs written in EHLS's types only, the module's own names for such types (`@type
  # sample :: s16`, `@type fir :: {u8, tuple(sample, 8)}`) replaced by what they are
  defp specs(env) do
    own = own_types(env.module)

    for {:spec, {:"::", _, [{name, _, args}, ret]}, _} <- Module.get_attribute(env.module, :spec) || [],
        is_atom(name) and is_list(args) and args != [],
        types = Enum.map(args, &expand(&1, own, [])),
        ret = expand(ret, own, []),
        Enum.all?([ret | types], &type?/1),
        reduce: %{} do
      acc -> Map.update(acc, {name, length(args)}, [{types, ret}], &[{types, ret} | &1])
    end
  end

  # a type with the module's own names for types replaced by what they are
  def named(module) do
    own = own_types(module)
    &expand(&1, own, [])
  end

  # the module's types without parameters: name => what it is
  defp own_types(module) do
    for a <- [:type, :typep], {_, {:"::", _, [{t, _, c}, type]}, _} <- Module.get_attribute(module, a) || [],
        is_atom(t) and (is_atom(c) or c == []), into: %{}, do: {t, type}
  end

  # (a scalar's name keeps its meaning whatever the module says it is, a name within itself is left)
  # x :: u8 in a type: the type with a name
  defp expand({:"::", _, [{n, _, c}, t]}, own, within) when is_atom(n) and is_atom(c), do: expand(t, own, within)

  defp expand({t, _, c} = type, own, within) when is_atom(t) and (is_atom(c) or c == []) do
    if t in @scalars or t in within or not is_map_key(own, t), do: type, else: expand(own[t], own, [t | within])
  end

  defp expand({t, m, args}, own, within) when is_atom(t) and is_list(args), do: {t, m, Enum.map(args, &expand(&1, own, within))}
  defp expand({a, b}, own, within), do: {expand(a, own, within), expand(b, own, within)}
  defp expand([t], own, within), do: [expand(t, own, within)]
  defp expand(t, _own, _within), do: t

  # {:add, u8} | {:keep, u8, u8} | :none (EHLS.Tagged)
  defp type?({:|, _, _} = t), do: with([_ | _] = ms <- EHLS.Tagged.members(t), do: Enum.all?(ms, fn {_, ts} -> Enum.all?(ts || [], &held?/1) end), else: (_ -> false))
  defp type?({a, b}), do: type?(a) and type?(b)
  defp type?({:{}, _, ts}), do: Enum.all?(ts, &type?/1)
  defp type?([t]), do: type?(t)
  defp type?({t, _, [e, n]}) when t in [:tuple, :list], do: is_integer(n) and type?(e)
  defp type?({:list, _, [t]}), do: type?(t)
  defp type?({:stream, _, [t]}), do: type?(t)
  defp type?({t, _, c}) when is_atom(t) and (is_atom(c) or c == []), do: t in @scalars
  defp type?(_), do: false

  @doc false
  # a value's type: no list, no stream
  def value?(t), do: held?(t)

  # (what stands within one: integers and tuples of them, no list)
  defp held?({a, b}), do: held?(a) and held?(b)
  defp held?({:{}, _, ts}), do: Enum.all?(ts, &held?/1)
  defp held?({:tuple, _, [e, n]}), do: is_integer(n) and held?(e)
  defp held?({l, _, [_ | _]}) when l in [:list, :stream], do: false
  defp held?(l) when is_list(l), do: false
  defp held?(t), do: type?(t)

  # What to say of `name`, placed and no circuit's function: the types of its @spec that EHLS does not have; "" when
  # that is not why
  def why_not(name, module) do
    own = own_types(module)

    for {:spec, {:"::", _, [{^name, _, args}, ret]}, _} <- Module.get_attribute(module, :spec) || [], is_list(args),
        t <- Enum.map(args ++ [ret], &expand(&1, own, [])), o <- others(t), uniq: true do
      Macro.to_string(o)
    end
    |> case do
      [] -> ""
      ts -> "; its @spec has #{Enum.join(ts, ", ")}, not a type of EHLS (u1..u64, s1..s64, tuples of them, tuple(t, n), list(t, n), list(t), stream(t), {:a, u8} | {:b, u8, u8} | :c with an atom of its own first in each)"
    end
  end

  @doc false
  # what in a type is none of EHLS's
  def others({a, b}), do: others(a) ++ others(b)
  def others({:{}, _, ts}), do: Enum.flat_map(ts, &others/1)
  def others([t]), do: others(t)
  def others(t), do: if(type?(t), do: [], else: [t])

  # the mark of a definition's head: its module and the attributes it reads, as they were where it is defined
  def mark({:when, _, [h, _]}), do: mark(h)
  def mark({:"::", m, _}), do: Keyword.fetch!(m, :ehls_def)

  # Of functions of one name with different numbers of arguments, a `def` that no circuit here reaches is Elixir's only, where another of them is
  # reached (`chains` the instances' bodies): a circuit is known by its function's name
  def called(defs, chains) do
    key = fn {head, _, _} -> with({:"::", _, [{f, _, ps}, _]} when is_list(ps) <- with({:when, _, [h, _]} <- head, do: h), do: {f, length(ps)}, else: (_ -> nil)) end
    names = defs |> Enum.map(key) |> Enum.uniq() |> Enum.reject(&is_nil/1) |> Enum.frequencies_by(&elem(&1, 0))

    if Enum.any?(names, fn {_, n} -> n > 1 end) do
      bodies = Enum.group_by(defs, key, &elem(&1, 1))
      reached = reach(Enum.flat_map(chains, &calls/1), bodies, MapSet.new())
      # (a name nothing here reaches: of those the other functions call, for the modules that place these)
      some = for {f, _} <- reached, into: MapSet.new(), do: f
      others = for {{f, _}, bodies} <- bodies, {g, _} = k <- calls(bodies), g != f and g not in some and is_map_key(names, g), into: MapSet.new(), do: k
      reached = MapSet.union(reached, others)
      some = MapSet.union(some, MapSet.new(others, &elem(&1, 0)))
      Enum.reject(defs, fn d -> with({f, _} = k <- key.(d), do: names[f] > 1 and f in some and k not in reached, else: (_ -> false)) end)
    else
      defs
    end
  end

  defp reach([], _, seen), do: seen
  defp reach([k | rest], bodies, seen), do: if(k in seen or not is_map_key(bodies, k), do: reach(rest, bodies, seen), else: reach(Enum.flat_map(bodies[k], &calls/1) ++ rest, bodies, MapSet.put(seen, k)))

  defp calls(e) do
    {_, found} =
      Macro.prewalk(e, [], fn
        {:|>, _, [x, {f, m, args}]}, acc when is_atom(f) and is_list(args) -> {{f, m, [x | args]}, [{f, length(args) + 1} | acc]}
        {:/, _, [{f, _, c}, k]} = n, acc when is_atom(f) and is_atom(c) and is_integer(k) -> {n, [{f, k} | acc]}
        {f, _, args} = n, acc when is_atom(f) and is_list(args) -> {n, [{f, length(args)} | acc]}
        n, acc -> {n, acc}
      end)

    found
  end

  # a circuit is known by its function's name: one number of arguments of each
  def one_arity!(name, heads) do
    case heads |> Enum.map(&length(params(&1))) |> Enum.uniq() |> Enum.sort() do
      [_] ->
        :ok

      arities ->
        raise ArgumentError, "#{Enum.map_join(arities, " and ", &"#{name}/#{&1}")} both have EHLS's types: a circuit is known by its function's name, rename one"
    end
  end

  # What only a `def` can do that a circuit cannot; ArgumentError, as the compiler's own.
  # clauses: [{head, body, line}], the body a def's: [do: ...] or with rescue, after, ...
  def check!(name, clauses, module) do
    if String.contains?(Atom.to_string(name), "__") and not is_map_key(mark(elem(hd(clauses), 0)), :made),
      do: raise(ArgumentError, "a name with __ is kept for the circuits EHLS makes, rename it")

    one_arity!(name, Enum.map(clauses, &elem(&1, 0)))

    {head, _, _} = hd(clauses)
    if mark(head).specs > 1, do: raise(ArgumentError, "one @spec for all the clauses of #{name}, as a circuit has one type for each port")

    for {head, body, _} <- clauses do
      for {:"::", _, [{:\\, _, _}, _]} <- params(head),
        do: raise(ArgumentError, "a default argument is not a circuit's: give the value where it is placed")

      # the function on the CPU has the attribute's value where it is defined, the circuit the last one
      for {a, value} <- mark(head).attrs, Module.get_attribute(module, a) !== value,
        do: raise(ArgumentError, "@#{a} is set again below: a function's circuit takes one value of it, use another name")

      for {:hw__at, _, [{:@, _, [{t, _, _}]}, _]} <- nodes(body), values = Module.get_attribute(module, t),
          not (is_list(values) and values != [] and Enum.all?(values, &is_integer/1)),
          do: raise(ArgumentError, "@#{t} must be a list of integers")
    end

    :ok
  end

  @doc """
  A name twice in a pattern, `{x, x}` or `f(x, x)`, means the values are the same: a pattern of a circuit gives each place a name of its own,
  so this becomes `{x, y} when x == y`. Not in the last clause, which takes whatever the others leave, nor in `{x, x} = e`: where the values
  differ Elixir stops, and a circuit has no value to give. `clauses`: a function's, `[{head, body, line}]`.
  """
  def names_once(clauses) do
    last = length(clauses) - 1

    for {{head, body, line}, i} <- Enum.with_index(clauses) do
      {guard, {:"::", hm, [{f, m, params}, ret]}} = with({:when, _, [h, g]} <- head, do: {g, h}, else: (h -> {nil, h}))

      {params, guard} =
        if is_list(params) and (i < last or guard != nil),
          do: with({ps, {_, same}} <- Enum.map_reduce(params, {MapSet.new(), []}, &param_once/2), do: {ps, all_of(guard, same)}),
          else: {params, guard}

      head = {:"::", hm, [{f, m, params}, ret]}
      {if(guard, do: {:when, [], [head, guard]}, else: head), Macro.prewalk(body, &arms_once/1), line}
    end
  end

  # flat_map's clauses the same way, the last one too: a step none of them takes is an error there
  def clauses_once(arms), do: for(arm <- arms, do: arm_once(arm, false))

  # (cond's are conditions, no patterns)
  defp arms_once({k, m, args}) when k in [:case, :fn, :for] and is_list(args) do
    arms = &(&1 |> Enum.with_index() |> Enum.map(fn {arm, i} -> arm_once(arm, i == length(&1) - 1) end))

    if k == :fn,
      do: {k, m, arms.(args)},
      else: {k, m, Enum.map(args, fn a -> if(Keyword.keyword?(a), do: Enum.map(a, fn {:do, [{:->, _, _} | _] = as} -> {:do, arms.(as)}; o -> o end), else: a) end)}
  end

  defp arms_once(e), do: e

  defp arm_once({:->, m, [[{:when, wm, ps_and_g}], b]}, _) do
    {ps, [g]} = Enum.split(ps_and_g, -1)
    {ps, {_, same}} = Enum.map_reduce(ps, {MapSet.new(), []}, &once/2)
    {:->, m, [[{:when, wm, ps ++ [all_of(g, same)]}], b]}
  end

  defp arm_once(arm, true), do: arm

  defp arm_once({:->, m, [ps, b]}, _) do
    case Enum.map_reduce(ps, {MapSet.new(), []}, &once/2) do
      {_, {_, []}} -> {:->, m, [ps, b]}
      {ps, {_, same}} -> {:->, m, [[{:when, [], ps ++ [all_of(nil, same)]}], b]}
    end
  end

  defp all_of(guard, same), do: Enum.reduce(same, guard, fn s, g -> if(g, do: {:and, [], [s, g]}, else: s) end)

  defp param_once({:"::", m, [{:\\, dm, [p, d]}, t]}, seen), do: with({p, seen} <- once(p, seen), do: {{:"::", m, [{:\\, dm, [p, d]}, t]}, seen})
  defp param_once({:"::", m, [p, t]}, seen), do: with({p, seen} <- once(p, seen), do: {{:"::", m, [p, t]}, seen})
  defp param_once(p, seen), do: {p, seen}

  # (not in <<n, x::size(n)>>, where a name is used again, nor what is pinned)
  defp once({k, _, _} = p, seen) when k in [:<<>>, :^, :@], do: {p, seen}
  defp once({:_, _, c} = p, seen) when is_atom(c), do: {p, seen}

  defp once({v, m, c} = p, {names, same}) when is_atom(v) and is_atom(c) do
    # (the same name of a macro's is another)
    key = {v, m[:counter], c}

    if key in names do
      again = {:"hw__s#{System.unique_integer([:positive])}", [], nil}
      {again, {names, [{:==, [], [p, again]} | same]}}
    else
      {p, {MapSet.put(names, key), same}}
    end
  end

  defp once({f, m, args}, seen) when is_list(args), do: with({args, seen} <- Enum.map_reduce(args, seen, &once/2), do: {{f, m, args}, seen})
  defp once({a, b}, seen), do: with({[a, b], seen} <- Enum.map_reduce([a, b], seen, &once/2), do: {{a, b}, seen})
  defp once(ps, seen) when is_list(ps), do: Enum.map_reduce(ps, seen, &once/2)
  defp once(p, seen), do: {p, seen}

  # a def's body, [do: body], as one expression
  def body!([do: body]), do: body
  def body!(body) when is_list(body), do: raise(ArgumentError, "#{body |> Keyword.delete(:do) |> Keyword.keys() |> Enum.join(", ")} in a function: not in a circuit")

  # The names of the definitions the instances place, with all they use. clauses: [{name, body}]
  def used(clauses, instances) do
    bodies = Enum.group_by(clauses, &elem(&1, 0), &elem(&1, 1))
    # called, f(x), or captured, &f/1 (a variable of the name is neither)
    names = fn asts ->
      asts
      |> nodes()
      |> Enum.flat_map(fn
        {:&, _, [{:/, _, [{n, _, c}, _]}]} when is_atom(n) and is_atom(c) -> [n]
        {n, _, args} when is_atom(n) and is_list(args) -> [n]
        _ -> []
      end)
      |> Enum.filter(&is_map_key(bodies, &1))
      |> Enum.uniq()
    end

    reach(names.(instances), bodies, names, MapSet.new())
  end

  defp reach([], _bodies, _names, seen), do: seen

  defp reach([n | rest], bodies, names, seen) do
    if n in seen,
      do: reach(rest, bodies, names, seen),
      else: reach(names.(bodies[n]) ++ rest, bodies, names, MapSet.put(seen, n))
  end

  # The types used in the module's specs and types, for those it does not define itself
  def types(env) do
    written =
      for a <- [:spec, :callback, :macrocallback, :type, :typep, :opaque], {_, ast, _} <- Module.get_attribute(env.module, a) || [],
          n <- nodes(ast), do: n

    used =
      for {t, _, c} <- written, is_atom(t), uniq: true do
        {t, if(is_list(c), do: length(c), else: 0)}
      end

    for {t, n} <- used, type = type(t, n), not Module.defines_type?(env.module, {t, n}) do
      quote do
        @typedoc false
        @type unquote(type)
      end
    end
  end

  defp type(t, 0) when t in @scalars do
    <<sign, bits::binary>> = Atom.to_string(t)
    n = String.to_integer(bits)
    # (a range in a type has its negative number as written, -(128))
    {low, high} = if sign == ?s, do: {{:-, [], [2 ** (n - 1)]}, 2 ** (n - 1) - 1}, else: {0, 2 ** n - 1}
    quote do: unquote({t, [], nil}) :: unquote(low)..unquote(high)
  end

  defp type(:tuple, 2), do: quote(do: tuple(_t, _n) :: tuple())
  defp type(:list, 2), do: quote(do: list(t, _n) :: [t])
  defp type(:stream, 1), do: quote(do: stream(t) :: Enumerable.t(t))
  defp type(:memory, 0), do: quote(do: memory :: EHLS.Memory.t())
  defp type(_, _), do: nil

  # ---- the values of a type, for the checks on the host. A type as a .sig has it: "s16", a tuple a list of them

  # `words` (a value's leaves, any integers) as a value of `type`, each cut to its leaf: what a circuit takes from them
  def value(words, type) do
    {v, []} = shaped(type, words)
    v
  end

  defp shaped(types, words) when is_list(types) do
    {vs, rest} = Enum.map_reduce(types, words, &shaped/2)
    {List.to_tuple(vs), rest}
  end

  defp shaped(type, [w | rest]) do
    {n, s} = scalar(type)
    {EHLS.wrap(w, n, s), rest}
  end

  # the first leaf of `value` that its type does not hold, as text ("65536 is outside u16"), or nil. An output list's
  # elements are each of `type`
  def outside(values, type) when is_list(values), do: Enum.find_value(values, &outside(&1, type))
  def outside(value, types) when is_tuple(value) and is_list(types), do: Enum.zip(Tuple.to_list(value), types) |> Enum.find_value(fn {v, t} -> outside(v, t) end)
  # (a tuple of one leaf given as the leaf, and the other way)
  def outside({value}, type), do: outside(value, type)
  def outside(value, [type]), do: outside(value, type)

  # (Enum.at past a table's end is nil)
  def outside(value, type) when not is_integer(value) or is_list(type), do: "#{inspect(value)} is outside #{text(type)}"

  def outside(value, type) do
    {n, s} = scalar(type)
    if EHLS.wrap(value, n, s) == value, do: nil, else: "#{value} is outside #{type}"
  end

  defp text(types) when is_list(types), do: "{#{Enum.map_join(types, ", ", &text/1)}}"
  defp text(type), do: type

  # the function on the host. One a `def` stops in (an index of a tuple past its end): the message says where
  def call(module, fun, args, false), do: apply(module, fun, args)

  def call(module, fun, args, true) do
    apply(module, fun, args)
  rescue
    e ->
      reraise "#{inspect(module)}.#{fun}(#{Enum.map_join(args, ", ", &inspect(&1, charlists: :as_lists, limit: 8))}) stops: " <>
                "#{e |> Exception.message() |> String.split() |> Enum.join(" ")} (its @spec allows these values, or a state left its type)",
              __STACKTRACE__
  end

  # what it gives, with a comparison's true and false as the circuit's 1 and 0
  def bits(true), do: 1
  def bits(false), do: 0
  def bits(vs) when is_list(vs), do: Enum.map(vs, &bits/1)
  def bits(v) when is_tuple(v), do: v |> Tuple.to_list() |> bits() |> List.to_tuple()
  def bits(v), do: v

  defp scalar(<<sign, n::binary>>), do: {String.to_integer(n), sign == ?s}

  defp params({:when, _, [h, _]}), do: params(h)
  defp params({:"::", _, [{_, _, ps}, _]}), do: ps

  defp attributes(code), do: for({:@, _, [{a, _, c}]} <- nodes(code), is_atom(a) and is_atom(c), uniq: true, do: a)

  defp nodes(ast), do: ast |> Macro.prewalk([], &{&1, [&1 | &2]}) |> elem(1)
end
