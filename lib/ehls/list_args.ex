defmodule EHLS.ListArgs do
  @moduledoc false
  # `@spec total_hw(list(u8)) :: u16`, `definstance total_hw(xs), do: total(xs)`: an instance called as the function it places, a list in and a result
  # out.
  #
  # The circuit is that of `definstance total_hw(lists), do: lists |> map(&total/1)`: here the body, calls of functions, becomes the one over
  # streams, each argument a stream of what one call gives. The functions of the module (wrapper/2) put each argument into a list, call the
  # instance (its functions under a name of their own, inner/1) and take the one result out.
  #
  # An instance of values and no list is one of levels (EHLS.Level), unless its body has a function of lists. (The types in the head are those of the
  # @spec, EHLS.InstanceSpec.)

  # the instances with those of lists as instances of streams, these noted in @hw_list_args: name => the arguments that are lists
  def read(instances, defs, env) do
    heads = for {head, _, _} <- defs, {:"::", _, [{f, _, ps}, ret]} = unguarded(head), into: %{}, do: {f, {for({:"::", _, [_, t]} <- ps, do: t), ret}}
    for {head, opts, chain, line} = i <- instances do
      {name, _} = EHLS.Pipeline.head!(head)
      spec = EHLS.InstanceSpec.of(env.module, name)

      if spec != nil and spec.kind == :values and (Enum.any?([spec.ret | Keyword.values(spec.args)], &EHLS.InstanceSpec.list?/1) or lists?(chain, heads)) do
        EHLS.Error.compile(env.file, line, fn ->
          for {k, _} <- opts, k != :on, do: raise(ArgumentError, "definstance #{name}: unknown option #{k} (an instance of a list takes on:)")
          args = spec.args
          vars = Map.new(args)

          with [{v, t}] <- args, {a, nil} <- Enum.find(EHLS.Tagged.members(t) || [], &(&1 in [start: nil, stop: nil])),
            do: raise(ArgumentError, "definstance #{name}: #{v} may be #{inspect(a)}, and #{name}(#{inspect(a)}) #{a}s the circuit: another name for the atom")

          EHLS.InstanceSpec.put(env.module, name, %{kind: :streams, args: for({v, t} <- args, do: {v, {:stream, [], [t]}}), ret: {:stream, [], [spec.ret]}})
          Module.put_attribute(env.module, :hw_list_args, Map.put(Module.get_attribute(env.module, :hw_list_args) || %{}, name, for({_, t} <- args, do: EHLS.InstanceSpec.list?(t))))
          {{name, elem(head, 1), for({v, _} <- args, do: {v, [], nil})}, opts, body(chain, vars, %{name: name, heads: heads}), line}
        end)
      else
        i
      end
    end
  end

  # whether an instance is one of these (`module` being compiled)
  def one?(module, name), do: is_map_key(Module.get_attribute(module, :hw_list_args) || %{}, name)

  defp unguarded({:when, _, [h, _]}), do: h
  defp unguarded(h), do: h

  # a call of a function with a list in its @spec
  defp lists?(chain, heads) do
    chain
    |> Macro.prewalker()
    |> Enum.any?(fn
      {f, _, a} when is_map_key(heads, f) and is_list(a) -> with({ps, ret} <- heads[f], do: Enum.any?([ret | ps], &EHLS.InstanceSpec.list?/1))
      _ -> false
    end)
  end

  # ---- the body: calls of functions, and names for what they give

  defp body({:__block__, m, es}, vars, ctx) do
    {es, _} =
      es
      |> Enum.with_index(1)
      |> Enum.map_reduce(vars, fn
        {{:=, em, [{v, _, c} = var, e]}, i}, vars when is_atom(v) and is_atom(c) ->
          if is_map_key(vars, v), do: raise(ArgumentError, "definstance #{ctx.name}: #{v} has a value already: another name")
          if i == length(es), do: {expr(e, vars, ctx), vars}, else: {{:=, em, [var, expr(e, vars, ctx)]}, Map.put(vars, v, nil)}

        {e, i}, vars ->
          if i < length(es), do: raise(ArgumentError, "definstance #{ctx.name}: nothing takes what #{Macro.to_string(e)} gives")
          {expr(e, vars, ctx), vars}
      end)

    {:__block__, m, es}
  end

  defp body(e, vars, ctx) do
    if match?({v, _, c} when is_atom(v) and is_atom(c), e), do: raise(ArgumentError, "definstance #{ctx.name}: nothing happens to #{Macro.to_string(e)}")
    expr(e, vars, ctx)
  end

  defp expr({v, _, c} = var, vars, ctx) when is_atom(v) and is_atom(c) do
    if not is_map_key(vars, v), do: raise(ArgumentError, "definstance #{ctx.name}: #{v} is neither an argument nor a name given before")
    var
  end

  # (as Elixir reads a pipe)
  defp expr({:|>, _, [a, {f, m, rest}]}, vars, ctx) when is_atom(f) and (is_list(rest) or is_atom(rest)),
    do: expr({f, m, [a | if(is_list(rest), do: rest, else: [])]}, vars, ctx)

  defp expr({f, m, [_ | _] = args} = e, vars, ctx) when is_atom(f) do
    case ctx.heads do
      %{^f => {params, ret}} ->
        if length(params) != length(args), do: raise(ArgumentError, "definstance #{ctx.name}: #{f} takes #{length(params)} argument(s), got #{length(args)}")
        for {{v, _, c}, t} <- Enum.zip(args, params), is_atom(c), given = vars[v], do: same!(v, given, f, t, ctx)
        args = for a <- args, do: expr(a, vars, ctx)
        placed = fn n -> {:&, m, [{:/, m, [{f, m, nil}, n]}]} end

        case args do
          [a] -> {:|>, m, [a, {:map, m, [placed.(1)]}]}
          [a, b] -> {:zip_with, m, [a, b, placed.(2)]}
          _ ->
            if not Enum.any?([ret | params], &EHLS.InstanceSpec.list?/1), do: raise(ArgumentError, "definstance #{ctx.name}: #{f} takes #{length(args)} values and no list: a function of one or two, or of a tuple")
            {f, m, args}
        end

      _ ->
        no_call!(e, vars, ctx)
    end
  end

  defp expr(e, vars, ctx), do: no_call!(e, vars, ctx)

  @streams [:map, :filter, :transform, :chunk_every, :concat, :zip_with, :flat_map, :run, :hold, :read, :write]

  defp no_call!({f, _, [_ | _]} = e, _vars, ctx) when f in @streams do
    raise ArgumentError,
          "definstance #{ctx.name}: #{Macro.to_string(e)}: #{f} is of streams, and an argument with a type is one value or one list: write it in a function (Enum.map(xs, &f/1)) and call that here"
  end

  defp no_call!(e, _vars, ctx),
    do: raise(ArgumentError, "definstance #{ctx.name}: the body of an instance of a list is a call of this module's functions with a @spec, their arguments those of the instance or other such calls, got #{Macro.to_string(e)}")

  # (their widths are compared where the circuit is built)
  defp same!(v, given, f, wanted, ctx) do
    if EHLS.InstanceSpec.list?(given) != EHLS.InstanceSpec.list?(wanted),
      do: raise(ArgumentError, "definstance #{ctx.name}: #{v} is #{Macro.to_string(given)} in its @spec, and #{f} takes #{Macro.to_string(wanted)}")
  end

  # ---- the functions of the module

  defp inner(name), do: :"__#{name}_of_lists__"

  # `quoted`, the instance of streams, its functions under inner/1, and those called as the function
  def wrapper(quoted, name, gives_list?, lists) do
    inner = inner(name)

    quoted =
      Macro.prewalk(quoted, fn
        {^name, m, args} when is_list(args) -> {inner, m, args}
        n -> n
      end)

    vars = for i <- 1..length(lists), do: Macro.var(:"hw_a#{i}", __MODULE__)
    guard = for({v, true} <- Enum.zip(vars, lists), do: quote(do: is_list(unquote(v)) or is_binary(unquote(v)))) |> Enum.reduce(true, &quote(do: unquote(&2) and (unquote(&1))))
    # (one result comes out; it is a value or a list, whatever the arguments came as)
    opts = if gives_list?, do: quote(do: opts ++ [as: :list]), else: quote(do: [{:as, :list}, {:out, 1} | opts])

    # (generated: where the instance has no hardware its calls only raise, and Elixir would say that nothing comes back)
    quote generated: true do
      unquote(quoted)

      def unquote(name)(:start), do: unquote(inner)(:start)
      def unquote(name)(:stop), do: unquote(inner)(:stop)
      def unquote(name)(unquote_splicing(vars)) when unquote(guard), do: unquote(name)(unquote_splicing(vars), [])

      def unquote(name)(unquote_splicing(vars), opts) when unquote(guard) and is_list(opts) do
        case unquote(inner)(unquote_splicing(for v <- vars, do: [v]), unquote(opts)) do
          [result] -> result
          other -> other
        end
      end
    end
  end

  @doc false
  # the arguments and the result of a call as the instance of streams has them (EHLS.SimCalls)
  def streams(info, args) do
    if info[:called_as_function] do
      {args, more} = Enum.split(args, length(info.inputs))
      {for(a <- args, do: [a]) ++ more, &[&1]}
    else
      {args, & &1}
    end
  end
end
