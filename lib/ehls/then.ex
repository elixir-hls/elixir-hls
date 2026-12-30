defmodule EHLS.Then do
  @moduledoc false
  # `x |> then(fun)`, Elixir's, before anything else looks at a function or an instance: the call `fun` makes, with `x` in it.
  # `xs |> f() |> then(&write(mem, to, &1))` is `write(mem, to, xs |> f())`, the same circuit.
  #
  # What stands in one place takes `x` there. Used more than once, or taken apart by a fn's pattern, `x` gets a name in a
  # line before, computed once: `then(x, fn {a, b} -> a + b end)` is `{a', b'} = x` and `a' + b'`. Inside a branch or a fn there is no
  # line before it, and a fn may have several clauses or lines: `case x do ... end`.

  @doc "`body` without `then`, where `then/2` is Kernel's in `env`"
  def read(body, env) do
    if Macro.Env.lookup_import(env, {:then, 2}) == [macro: Kernel] and uses?(body), do: whole(body), else: body
  end

  defp uses?(body), do: body |> Macro.prewalk(false, fn n, acc -> {n, acc or match?({:then, _, [_ | _]}, n)} end) |> elem(1)

  defp whole([{:do, body} | rest]), do: [{:do, whole(body)} | rest]

  defp whole(body) do
    es = with({:__block__, _, es} <- body, do: es, else: (_ -> [body]))
    {es, _} = Enum.flat_map_reduce(es, 0, fn e, n -> with({e, {lines, _, n}} <- walk(e, {[], 0, n}), do: {Enum.reverse(lines) ++ [e], n}) end)

    case {body, es} do
      {{:__block__, m, _}, es} -> {:__block__, m, es}
      {_, [e]} -> e
      {_, es} -> {:__block__, [], es}
    end
  end

  # {lines before this one, how deep in branches and fns, names made}
  @inside [:fn, :&, :for, :with, :if, :unless, :case, :cond, :__block__, :and, :or, :&&, :||]
  defp walk(e, acc) do
    Macro.traverse(e, acc,
      fn
        {f, _, a} = e, {lines, depth, n} when f in @inside and is_list(a) -> {e, {lines, depth + 1, n}}
        e, acc -> {e, acc}
      end,
      fn
        {f, _, a} = e, {lines, depth, n} when f in @inside and is_list(a) -> {e, {lines, depth - 1, n}}
        {:|>, _, [x, {:then, m, [fun]}]}, acc -> then_(x, fun, m, acc)
        {:then, m, [x, fun]}, acc -> then_(x, fun, m, acc)
        e, acc -> {e, acc}
      end)
  end

  defp then_(x, {:&, _, [{:/, _, [{{:., _, _} = f, m, []}, 1]}]}, _, acc), do: {{f, Keyword.delete(m, :no_parens), [x]}, acc}
  defp then_(x, {:&, _, [{:/, _, [{f, m, c}, 1]}]}, _, acc) when is_atom(f) and is_atom(c), do: {{f, m, [x]}, acc}

  defp then_(x, {:&, _, [body]}, m, {_, _, n} = acc) do
    v = {:"hw__then#{m[:line]}_#{n}", [], nil}
    body = Macro.prewalk(body, fn {:&, _, [1]} -> v; e -> e end)
    applied(x, v, body, m, acc)
  end

  defp then_(x, {:fn, _, [{:->, _, [[p], body]}]} = f, m, acc) do
    if match?({:when, _, _}, p) or match?({:__block__, _, _}, body), do: cases(x, f, m, acc), else: applied(x, p, body, m, acc)
  end

  defp then_(x, {:fn, _, _} = f, m, acc), do: cases(x, f, m, acc)
  defp then_(x, f, m, acc), do: {{{:., m, [f]}, m, [x]}, acc}

  defp cases(x, {:fn, _, clauses}, m, acc), do: {{:case, m, [x, [do: clauses]]}, acc}

  defp applied(x, p, body, m, {lines, depth, n}) do
    alone = match?({v, _, c} when is_atom(v) and is_atom(c), p) and p

    cond do
      alone && in_place?(body, elem(alone, 0), match?({v, _, c} when is_atom(v) and is_atom(c), x) or match?({:&, _, [_]}, x)) ->
        {renamed(body, %{elem(alone, 0) => x}), {lines, depth, n}}

      depth > 0 ->
        {{:case, m, [x, [do: [{:->, m, [[p], body]}]]]}, {lines, depth, n + 1}}

      true ->
        # (names of its own: those of the fn are not seen after it)
        names = for v <- vars(p), into: %{}, do: {v, {:"hw__then#{m[:line]}_#{n}_#{v}", [], nil}}
        {renamed(body, names), {[{:=, m, [renamed(p, names), x]} | lines], depth, n + 1}}
    end
  end

  # may the value stand where v is: once (or a variable, anywhere), and not where the body gives a name a value, which the value may use
  defp in_place?(body, v, variable?) do
    {_, {binds?, uses}} =
      Macro.prewalk(body, {false, 0}, fn
        {f, _, a} = e, {_, uses} when f in [:fn, :for, :=, :case, :with] and is_list(a) -> {e, {true, uses}}
        {^v, _, c} = e, {binds?, uses} when is_atom(c) -> {e, {binds?, uses + 1}}
        e, acc -> {e, acc}
      end)

    not binds? and (uses == 1 or (uses > 1 and variable?))
  end

  defp vars(p) do
    {_, vs} = Macro.prewalk(p, [], fn
      {:@, _, _}, vs -> {nil, vs}
      {v, _, c} = e, vs when is_atom(v) and is_atom(c) and v != :_ -> {e, [v | vs]}
      e, vs -> {e, vs}
    end)

    Enum.uniq(vs)
  end

  # (a fn inside that takes a name of its own hides ours)
  defp renamed({:fn, m, clauses}, names) do
    {:fn, m, for({:->, cm, [ps, body]} <- clauses, do: {:->, cm, [ps, renamed(body, Map.drop(names, vars(ps)))]})}
  end

  defp renamed({:@, _, _} = e, _), do: e
  defp renamed({v, _, c} = e, names) when is_atom(v) and is_atom(c), do: Map.get(names, v, e)
  defp renamed({f, m, a}, names), do: {renamed(f, names), m, renamed(a, names)}
  defp renamed({a, b}, names), do: {renamed(a, names), renamed(b, names)}
  defp renamed(l, names) when is_list(l), do: Enum.map(l, &renamed(&1, names))
  defp renamed(e, _), do: e
end
