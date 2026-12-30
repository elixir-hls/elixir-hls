defmodule EHLS.Outputs do
  @moduledoc false
  # How many elements a function of an element and a state gives: `{list, next_state}`, as Stream.transform's.
  #
  # The type says at most how many, `{[u8], s}` one, `{list(u8, n), s}` n. A function whose every end is a list of one, `{[y], s}`, gives one for
  # each element: its circuit is that of `y` itself, without a count, and a call of its instance needs no `out:`. Seen here from its body:
  # ends in branches, a list that has a name (`out = if c, do: [a], else: [b]`, `{out, n} = ...`), what another such function gives.
  #
  # `EHLS.Agent`'s functions give the value itself, `{y, next_state}`, as Agent.get_and_update's.

  @doc """
  Of the functions `fns`, [%{name, head, body}], those among `written` (by whoever uses EHLS, not made by it): name => :value (its result is no
  list), :list, or {:one, ret, body}, the form of one element
  """
  def kinds(fns, written) do
    by_name = for f <- fns, f.name in written, into: %{}, do: {f.name, f}
    Enum.reduce(Map.keys(by_name), %{}, &kind(&1, by_name, &2))
  end

  defp kind(name, by_name, known) do
    if is_map_key(known, name) do
      known
    else
      %{head: head, body: body} = by_name[name]

      case element(ret(head)) do
        nil ->
          # (of an element and a state at all: what is not stops where it is placed)
          if(match?({_, _}, ret(head)) and args(head) > 1, do: Map.put(known, name, :value), else: known)

        {:many, _} ->
          Map.put(known, name, :list)

        {:one, t, s} ->
          # (:list while it is looked at: one that calls itself is no circuit)
          known = Enum.reduce(called(body, by_name), Map.put(known, name, :list), &kind(&1, by_name, &2))
          # (a name left over got its value elsewhere, an argument: nothing says it is a list of one)
          with({:ok, body, names} when names == %{} <- one(body, [0], known), do: Map.put(known, name, {:one, {t, s}, body}), else: (_ -> known))
      end
    end
  end

  defp element({[t], s}), do: {:one, t, s}
  defp element({{:list, _, [t, 1]}, s}), do: {:one, t, s}
  defp element({{:list, _, [_, _]} = l, _}), do: {:many, l}
  defp element(_), do: nil

  defp ret({:when, _, [h, _]}), do: ret(h)
  defp ret({:"::", _, [_, ret]}), do: ret

  defp args({:when, _, [h, _]}), do: args(h)
  defp args({:"::", _, [{_, _, args}, _]}), do: length(args)

  defp with_ret({:when, m, [h, g]}, ret), do: {:when, m, [with_ret(h, ret), g]}
  defp with_ret({:"::", m, [call, _]}, ret), do: {:"::", m, [call, ret]}

  defp called(body, by_name) do
    {_, names} = Macro.prewalk(body, [], fn
      {f, _, a} = n, acc when is_atom(f) and is_list(a) -> {n, if(is_map_key(by_name, f), do: [f | acc], else: acc)}
      n, acc -> {n, acc}
    end)

    Enum.uniq(names)
  end

  @doc "`f` as its circuit has it: the form of one element where it gives one, and `{[y], s} = g(x, s)` where it calls such a function"
  def form(%{name: name, head: head, body: body}, kinds) do
    {head, body, tail?} = with({:one, ret, body} <- kinds[name], do: {with_ret(head, ret), body, true}, else: (_ -> {head, body, false}))
    {head, calls(body, name, kinds, tail?)}
  end

  # The calls of functions of one element: the end of another such function, or taken apart by {[y], s} = f(x, s)
  defp calls(body, name, kinds, tail?) do
    ones = for {f, {:one, _, _}} <- kinds, into: MapSet.new(), do: f
    if MapSet.size(ones) == 0, do: body, else: walk(body, %{name: name, ones: ones}, tail?)
  end

  defp walk({:__block__, m, es}, c, tail?) do
    {init, last} = Enum.split(es, -1)
    # (r = g(x, s), then r)
    names = if tail?, do: for({r, _, x} <- last, is_atom(r) and is_atom(x), do: r), else: []
    init = for e <- init, do: (case e do {:=, em, [{r, _, x} = p, e]} when is_atom(x) -> {:=, em, [p, walk(e, c, r in names)]}; e -> walk(e, c, false) end)
    {:__block__, m, init ++ Enum.map(last, &walk(&1, c, tail?))}
  end

  defp walk({k, m, [x, [{:do, _} | _] = kw]}, c, tail?) when k in [:if, :unless], do: {k, m, [walk(x, c, false), for({w, e} <- kw, do: {w, walk(e, c, tail?)})]}
  defp walk({:cond, m, [[do: arms]]}, c, tail?), do: {:cond, m, [[do: for({:->, am, [ps, e]} <- arms, do: {:->, am, [walk(ps, c, false), walk(e, c, tail?)]})]]}

  defp walk({:case, m, [x, [do: arms]]}, c, tail?) do
    if one_call?(x, c),
      do: {:case, m, [called_with(x, c), [do: for({:->, am, [[p], e]} <- arms, do: {:->, am, [[taken!(p, x, c)], walk(e, c, tail?)]})]]},
      else: {:case, m, [walk(x, c, false), [do: for({:->, am, [ps, e]} <- arms, do: {:->, am, [ps, walk(e, c, tail?)]})]]}
  end

  defp walk({:=, m, [{v, _, x} = p, e]}, c, true) when is_atom(v) and is_atom(x), do: {:=, m, [p, walk(e, c, true)]}
  defp walk({:=, m, [p, e]}, c, _), do: if(one_call?(e, c), do: {:=, m, [taken!(p, e, c), called_with(e, c)]}, else: {:=, m, [p, walk(e, c, false)]})

  # (where it is placed, &f(&1, &2, k))
  defp walk({:&, _, _} = e, _, _), do: e

  defp walk({f, m, a} = e, c, tail?) when is_list(a) do
    if one_call?(e, c) do
      if not tail?, do: not_taken!(e, c)
      called_with(e, c)
    else
      {walk(f, c, false), m, walk(a, c, false)}
    end
  end

  defp walk({a, b}, c, _), do: {walk(a, c, false), walk(b, c, false)}
  defp walk(l, c, _) when is_list(l), do: Enum.map(l, &walk(&1, c, false))
  defp walk(e, _, _), do: e

  defp one_call?({f, _, a}, c) when is_atom(f) and is_list(a), do: f in c.ones
  defp one_call?(_, _), do: false
  defp called_with({f, m, a}, c), do: {f, m, walk(a, c, false)}

  defp taken!({:when, m, [p, g]}, e, c), do: {:when, m, [taken!(p, e, c), g]}
  defp taken!({[{:|, _, _}], _}, e, c), do: not_taken!(e, c)
  defp taken!({[y], s}, _, _), do: {y, s}
  defp taken!(_, e, c), do: not_taken!(e, c)

  defp not_taken!({f, m, _} = e, c) do
    EHLS.Error.at(m[:line], fn ->
      raise ArgumentError, "#{c.name}: #{f} gives {[y], next_state}, a list: {[y], s} = #{Macro.to_string(e)}, then y"
    end)
  end

  # ---- a body with its list at `path` (of a tuple's parts, [] itself) as the list's one element: {:ok, body, names}, or :no.
  # names: what has to be such a list too where it gets its value, name => {path, how often it stands there}

  defp one({:__block__, m, es}, path, known) do
    {init, [last]} = Enum.split(es, -1)

    with {:ok, last, names} <- one(last, path, known),
         {:ok, init, names} <- lines(Enum.reverse(init), [last], names, known) do
      {:ok, {:__block__, m, init}, names}
    end
  end

  defp one({k, m, [c, [do: a, else: b]]}, path, known) when k in [:if, :unless] do
    with {:ok, [a, b], names} <- each([a, b], path, known), do: {:ok, {k, m, [c, [do: a, else: b]]}, names}
  end

  defp one({:case, m, [x, [do: arms]]}, path, known), do: with({:ok, arms, names} <- arms(arms, path, known), do: {:ok, {:case, m, [x, [do: arms]]}, names})
  defp one({:cond, m, [[do: arms]]}, path, known), do: with({:ok, arms, names} <- arms(arms, path, known), do: {:ok, {:cond, m, [[do: arms]]}, names})

  # (the last line gives its value a name)
  defp one({:=, m, [{v, _, c} = p, e]}, path, known) when is_atom(v) and is_atom(c),
    do: with({:ok, e, names} <- one(e, path, known), do: {:ok, {:=, m, [p, e]}, names})

  defp one([{:|, _, _}], [], _), do: :no
  defp one([x], [], _), do: {:ok, x, %{}}
  defp one({v, _, c} = e, path, _) when is_atom(v) and is_atom(c), do: {:ok, e, %{v => {path, 1}}}
  defp one({a, b}, [0 | path], known), do: with({:ok, a, names} <- one(a, path, known), do: {:ok, {a, b}, names})
  defp one({a, b}, [1 | path], known), do: with({:ok, b, names} <- one(b, path, known), do: {:ok, {a, b}, names})

  defp one({:{}, m, es}, [k | path], known) when k < length(es),
    do: with({:ok, e, names} <- one(Enum.at(es, k), path, known), do: {:ok, {:{}, m, List.replace_at(es, k, e)}, names})

  defp one({f, _, a} = e, [0], known) when is_atom(f) and is_list(a), do: if(match?({:one, _, _}, known[f]), do: {:ok, e, %{}}, else: :no)
  defp one(_, _, _), do: :no

  defp arms(arms, path, known) do
    with {:ok, bodies, names} <- each(for({:->, _, [_, b]} <- arms, do: b), path, known),
         # (a pattern's name for it hides one outside)
         false <- Enum.any?(arms, fn {:->, _, [ps, _]} -> Enum.any?(names, fn {v, _} -> uses(ps, v) > 0 end) end),
         do: {:ok, Enum.zip_with(arms, bodies, fn {:->, m, [ps, _]}, b -> {:->, m, [ps, b]} end), names},
         else: (_ -> :no)
  end

  defp each(es, path, known) do
    Enum.reduce_while(es, {:ok, [], %{}}, fn e, {:ok, done, names} ->
      with {:ok, e, more} <- one(e, path, known), %{} = names <- both(names, more), do: {:cont, {:ok, done ++ [e], names}}, else: (_ -> {:halt, :no})
    end)
  end

  defp both(a, b) do
    Enum.reduce_while(b, a, fn {v, {path, n}}, a ->
      case a[v] do
        nil -> {:cont, Map.put(a, v, {path, n})}
        {^path, k} -> {:cont, Map.put(a, v, {path, k + n})}
        _ -> {:halt, :no}
      end
    end)
  end

  # the lines before, the last first: one that gives such a name its value becomes the one element's
  defp lines([], done, names, _), do: {:ok, done, names}

  defp lines([{:=, m, [p, e]} = line | rest], done, names, known) do
    here = for {v, {path, n}} <- names, at = place(p, v), do: {v, at ++ path, n}

    case here do
      [] ->
        lines(rest, [line | done], names, known)

      [{v, path, n}] ->
        # (nowhere but where it stands for its one element, and given once)
        with true <- uses(done, v) == n and uses(p, v) == 1 and uses(e, v) == 0 and uses(rest, v) == 0,
             {:ok, e, more} <- one(e, path, known),
             %{} = names <- both(Map.delete(names, v), more),
             do: lines(rest, [{:=, m, [p, e]} | done], names, known),
             else: (_ -> :no)

      _ ->
        :no
    end
  end

  defp lines([line | rest], done, names, known), do: lines(rest, [line | done], names, known)

  # where v stands in a pattern of tuples, nil: not there
  defp place({v, _, c}, v) when is_atom(c), do: []
  defp place({a, b}, v), do: place({:{}, [], [a, b]}, v)
  defp place({:{}, _, ps}, v), do: Enum.find_value(Enum.with_index(ps), fn {p, k} -> with(at when at != nil <- place(p, v), do: [k | at]) end)
  defp place(_, _), do: nil

  defp uses(ast, v), do: ast |> Macro.prewalk(0, fn {^v, _, c} = n, k when is_atom(c) -> {n, k + 1}; n, k -> {n, k} end) |> elem(1)

  # ---- where they are placed

  @doc "`transform` takes functions that give a list, an agent the others: `ast` as it is, or an error that says how it is written"
  def check!(ast, name, kinds, signature) do
    Macro.prewalk(ast, fn
      {:transform, m, args} = n when is_list(args) ->
        for f <- captured(args), kinds[f] == :value do
          EHLS.Error.at(m[:line], fn ->
            raise ArgumentError, "definstance #{name}: transform(init, &#{f}/2): #{f} gives a list of its outputs and the next state, as Stream.transform's function: " <>
                                   as_list(f, signature.(f))
          end)
        end

        n

      {k, m, args} = n when k in [:ehls_get_and_update, :ehls_update] and is_list(args) ->
        for f <- captured(args), kinds[f] not in [nil, :value] do
          EHLS.Error.at(m[:line], fn ->
            raise ArgumentError, "definstance #{name}: EHLS.Agent.#{String.replace_prefix("#{k}", "ehls_", "")}(agent, &#{f}/2): #{f} gives the value itself and the next state, " <>
                                   "{y, next}, as Agent.get_and_update's function, and no list"
          end)
        end

        n

      n ->
        n
    end)
  end

  defp as_list(f, {y, s}) do
    t = Macro.to_string({[y], s})
    "{[y], next} where it says {y, next}, {[], next} for none, and in its @spec #{f}(...) :: #{t}"
  end

  defp as_list(_, _), do: "{[y], next}, or {[], next} for none"

  defp captured(args) do
    for {:&, _, [e]} <- args, f <- (case e do
      {:/, _, [{f, _, c}, 2]} when is_atom(f) and is_atom(c) -> [f]
      {f, _, [{:&, _, [1]}, {:&, _, [2]} | _]} when is_atom(f) -> [f]
      _ -> []
    end), do: f
  end
end
