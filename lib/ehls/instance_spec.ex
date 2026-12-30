defmodule EHLS.InstanceSpec do
  @moduledoc false
  # The types of a `definstance`, from its `@spec`:
  #
  #     @spec total_hw(list(u8)) :: u16
  #     definstance total_hw(xs), do: total(xs)
  #
  # What the types are says what the instance is: `stream(t)`, one of streams; values, one of levels (EHLS.Level); a list among them, one called as a
  # function (EHLS.ListArgs); `memory`, beside streams, one on the board's memory (EHLS.MemoryArgs). For these the names in the head get their types
  # back (`xs :: list(u8)`), an argument that is a stream stays a name. What an instance of streams takes and gives by its functions is compared with
  # the @spec where it is built (EHLS.Compiler), and its ends have the types written there.

  alias EHLS.Definition

  # The instances with the types in their heads, those that are none of streams. @hw_instance_specs: name => %{args: [{name, type}], ret: type, kind:}
  def read(instances, defs, env) do
    ctx = context(defs, env)
    written = for {:spec, spec, _} <- Module.get_attribute(env.module, :spec) || [], {name, s} <- [spec(spec)], do: {name, s}
    functions = for {head, _, _} <- defs, into: MapSet.new(), do: elem(signature(head), 0)

    {instances, specs} =
      Enum.map_reduce(instances, %{}, fn {head, opts, chain, line}, specs ->
        {name, args} = EHLS.Pipeline.head!(head)

        EHLS.Error.compile(env.file, line, fn ->
          # (one without arguments that wires values together makes no function: it may have the name of one, whose @spec it is then)
          if name in functions and args != [], do: raise(ArgumentError, "definstance #{name}: a function of this module has that name; the name tells a circuit from a function")
          own = for {^name, s} <- written, name not in functions, do: s
          spec = one(name, args, own, chain, ctx)
          if spec, do: longest!(name, spec, chain, ctx)
          {{{name, elem(head, 1), typed(args, spec)}, opts, chain, line}, if(spec, do: Map.put(specs, name, spec), else: specs)}
        end)
      end)

    Module.put_attribute(env.module, :hw_instance_specs, specs)
    instances
  end

  @doc false
  def of(module, name), do: (Module.get_attribute(module, :hw_instance_specs) || %{})[name]

  @doc false
  # the parts an instance is cut into (EHLS.CpuStage): the first takes what it took, the last gives what it gave
  def put(module, name, spec), do: Module.put_attribute(module, :hw_instance_specs, Map.put(Module.get_attribute(module, :hw_instance_specs) || %{}, name, spec))

  # ---- one instance

  # (an instance without arguments takes nothing of the CPU: what it gives is what its last function gives)
  defp one(_, [], [], _, _), do: nil
  defp one(name, [], _, _, _), do: raise(ArgumentError, "definstance #{name}: an instance without arguments has no @spec: take it away")

  defp one(name, args, own, chain, ctx) do
    if Enum.any?(args, &match?({:"::", _, [_, _]}, &1)), do: raise(ArgumentError, "definstance #{name}: the types of its arguments are in its @spec, as those of a def:#{suggested(name, args, chain, ctx)}")
    names = for a <- args, do: name!(a, name)
    if :out in names, do: raise(ArgumentError, "definstance #{name}: an argument cannot be called out, the name of the result")
    if names != Enum.uniq(names), do: raise(ArgumentError, "definstance #{name}: two arguments of the same name")

    case own do
      [] ->
        raise ArgumentError, "definstance #{name}: a @spec says what it takes and gives:#{suggested(name, args, chain, ctx)}"

      [{:when, _}] ->
        raise ArgumentError, "definstance #{name}: its @spec has a type variable (when): a circuit has one type for each port"

      [{types, ret}] when length(types) == length(args) ->
        types = Enum.map(types, &type(&1, ctx))
        ret = type(ret, ctx)
        kind = kind!(name, types, ret)
        %{args: Enum.zip(names, types), ret: ret, kind: kind}

      [{types, _}] ->
        raise ArgumentError, "definstance #{name}: it has #{length(args)} argument(s), and its @spec #{length(types)}"

      _ ->
        raise ArgumentError, "definstance #{name}: one @spec for an instance, as a circuit has one type for each port"
    end
  end

  # a longest length of the lists that come out is one the function that gives them has too
  defp longest!(name, %{ret: ret} = spec, chain, ctx) do
    list = with({:stream, _, [t]} <- ret, do: t)

    with {_, n} when n != nil <- element(list) do
      given = gives(chain, Map.new(spec.args), Map.put(ctx, :values?, spec.kind == :values))
      given = with({:stream, _, [t]} <- given, do: t)

      case given && element(given) do
        {_, m} when m != nil and m <= n -> :ok
        {_, m} -> raise ArgumentError, "definstance #{name}: its @spec says #{Macro.to_string(list)}, and its functions give #{if m, do: "lists of up to #{m}", else: "lists of any length"}"
        nil -> raise ArgumentError, "definstance #{name}: its @spec says #{Macro.to_string(list)}, and nothing here says how long the lists are: list(..)"
      end
    end
  end

  defp name!({v, _, c}, _) when is_atom(v) and is_atom(c), do: v
  defp name!(a, name), do: raise(ArgumentError, "definstance #{name}: an argument is a name, got #{Macro.to_string(a)}")

  defp typed(args, nil), do: args
  defp typed(args, %{kind: :streams}), do: args
  defp typed(args, spec), do: Enum.zip_with(args, spec.args, fn a, {_, t} -> if(stream?(t), do: a, else: {:"::", [], [a, t]}) end)

  defp spec({:when, _, [{:"::", _, [{name, _, _}, _]}, _]}), do: {name, {:when, nil}}
  defp spec({:"::", _, [{name, _, args}, ret]}), do: {name, {if(is_list(args), do: args, else: []), ret}}
  defp spec(_), do: {nil, nil}

  # a type of the @spec: the module's names for types replaced, `memory` for EHLS.Memory.t()
  defp type(t, ctx) do
    case t do
      {{:., _, [{:__aliases__, _, _} = al, :t]}, _, []} -> if(Macro.expand(al, ctx.env) == EHLS.Memory, do: {:memory, [], nil}, else: t)
      _ -> ctx.named.(t)
    end
  end

  # what the instance is; what its types cannot be together
  defp kind!(name, types, ret) do
    for t <- types, not (stream?(t) or memory?(t) or list?(t) or Definition.value?(t)), do: no_type!(name, t)

    streams? = Enum.any?(types, &(stream?(&1) or memory?(&1)))
    if streams? and not Enum.all?(types, &(stream?(&1) or memory?(&1))), do: raise(ArgumentError, "definstance #{name}: its @spec has streams beside values or lists: an instance has the one or the other. A value beside a stream is an instance of its own, read where it is taken, map(&f(&1, k_hw(:value)))")

    cond do
      streams? and not (ret == :ok or stream?(ret)) ->
        raise ArgumentError, "definstance #{name}: an instance of streams gives a stream, `:: stream(t)`, or, where nothing comes out, `:: :ok`; its @spec says #{Macro.to_string(ret)}"

      streams? ->
        if Enum.any?(types, &memory?/1), do: :memory, else: :streams

      ret == :ok or stream?(ret) ->
        raise ArgumentError, "definstance #{name}: an instance of #{if Enum.any?(types, &list?/1), do: "lists", else: "values"} gives a value or a list; its @spec says #{Macro.to_string(ret)}"

      not (list?(ret) or Definition.value?(ret)) ->
        no_type!(name, ret)

      true ->
        :values
    end
  end

  defp parts({f, _, [t | _]}) when f in [:stream, :list], do: parts(t)
  defp parts(t), do: with([] <- Definition.others(t), do: [t])
  defp no_type!(name, t), do: raise(ArgumentError, "definstance #{name}: its @spec has #{Enum.map_join(parts(t), ", ", &Macro.to_string/1)}, not a type of EHLS (u1..u64, s1..s64, tuples of them, tuple(t, n), {:a, u8} | :b with an atom of its own first in each; list(t), stream(t), memory)")

  @doc false
  def stream?({:stream, _, [t]}), do: list?(t) or Definition.value?(t)
  def stream?(_), do: false

  @doc false
  def list?({:list, _, [t]}), do: Definition.value?(t)
  def list?({:list, _, [t, n]}), do: is_integer(n) and n >= 1 and Definition.value?(t)
  def list?([t]), do: Definition.value?(t)
  def list?(_), do: false

  defp memory?({:memory, _, c}) when is_atom(c) or c == [], do: true
  defp memory?(_), do: false

  @doc false
  # {the type of an element, the longest length or nil} of a list's type, nil of another
  def element({:list, _, [t, n]}), do: {t, n}
  def element({:list, _, [t]}), do: {t, nil}
  def element([t]), do: {t, nil}
  def element(_), do: nil

  # ---- the @spec an instance without one is to have: what its body says, as far as that is quickly seen (`...` where it is not)

  defp context(defs, env) do
    heads = for {head, _, _} <- defs, {f, ps, ret} = signature(head), into: %{}, do: {f, {ps, ret}}
    instances = for {:spec, s, _} <- Module.get_attribute(env.module, :spec) || [], {f, {ps, ret}} when is_list(ps) <- [spec(s)], not is_map_key(heads, f), into: %{}, do: {f, {ps, ret}}
    %{env: env, named: Definition.named(env.module), heads: Map.merge(instances, heads)}
  end

  defp signature({:when, _, [h, _]}), do: signature(h)
  defp signature({:"::", _, [{f, _, ps}, ret]}), do: {f, for({:"::", _, [_, t]} <- ps || [], do: t), ret}

  @doc false
  # {the arguments' types, the result's} of a function, here or in another module; nil of what is none
  def signature_of(f, ctx) do
    case f do
      f when is_atom(f) ->
        ctx.heads[f]

      {{:., _, [{:__aliases__, _, _} = al, f]}, _, _} ->
        mod = Macro.expand(al, ctx.env)

        with true <- is_atom(mod) and mod != ctx.env.module, {:module, _} <- Code.ensure_compiled(mod), true <- function_exported?(mod, :__ehls_sources__, 0) do
          Enum.find_value(mod.__ehls_sources__().defs, fn {head, _, _} -> with({^f, ps, ret} <- signature(head), do: {ps, ret}, else: (_ -> nil)) end)
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp suggested(name, args, chain, ctx) do
    values? = Enum.any?(args, fn a -> with({:"::", _, [_, t]} <- a, do: not memory?(t), else: (_ -> false)) end) or not streams?(chain, ctx)
    names = for a <- args, do: with({:"::", _, [v, _]} <- a, do: v)
    given = for {:"::", _, [{v, _, _}, t]} <- args, into: %{}, do: {v, t}
    ctx = Map.merge(ctx, %{values?: values?, names: for({v, _, _} <- names, do: v)})
    taken = taken(chain, ctx)
    types = for {v, _, _} <- names, do: Map.get(given, v) || Map.get(taken, v) || if(values?, do: nil, else: {:stream, [], [{:..., [], nil}]})
    vars = Map.new(for {{v, _, _}, t} <- Enum.zip(names, types), do: {v, t})
    ret = gives(chain, vars, ctx) || if(values?, do: nil, else: {:stream, [], [{:..., [], nil}]})
    show = fn t -> (t || {:..., [], nil}) |> Macro.to_string() end
    "\n\n    @spec #{name}(#{Enum.map_join(types, ", ", show)}) :: #{show.(ret)}\n    definstance #{name}(#{Enum.map_join(names, ", ", &Macro.to_string/1)}) ...\n"
  end

  # whether a body is written of streams: with the functions of EHLS.Stream and its like, or one that takes a stream
  @of_streams [:map, :filter, :transform, :zip_with, :chunk_every, :concat, :flat_map, :each, :latest, :read, :write, :hold, :run, :broadcast, :ehls_get_and_update, :ehls_update]
  defp streams?(chain, ctx) do
    chain
    |> Macro.prewalk(false, fn
      e, true -> {e, true}
      {f, _, args} = e, _ when is_list(args) -> {e, f in @of_streams or match?({:., _, [{:__aliases__, _, [:EHLS | _]}, _]}, f) or with({ps, _} <- signature_of(if(is_atom(f), do: f, else: e), ctx), do: Enum.any?(ps, &match?({:stream, _, _}, &1)), else: (_ -> false))}
      e, _ -> {e, false}
    end)
    |> elem(1)
  end

  # name => type, of the arguments that a function takes as they are
  defp taken(chain, ctx) do
    note = fn all, {v, _, c}, t when is_atom(v) and is_atom(c) and t != nil -> if(v in ctx.names, do: Map.put_new(all, v, t), else: all)
              all, _, _ -> all end

    chain
    |> Macro.prewalk(%{}, fn e, all ->
      all =
        case with({:|>, _, [a, {f, m, args}]} <- e, do: {f, m, [a | if(is_list(args), do: args, else: [])]}) do
          {f, _, [a, fun | _]} when f in [:map, :filter] -> note.(all, a, with({[t | _], _} <- captured(fun, ctx), do: str(t), else: (_ -> nil)))
          {:transform, _, [a, _, fun | _]} -> note.(all, a, with({[t | _], _} <- captured(fun, ctx), do: str(t), else: (_ -> nil)))
          {:zip_with, _, [a, b, fun | _]} -> with({[s, t], _} <- captured(fun, ctx), do: all |> note.(a, str(s)) |> note.(b, str(t)), else: (_ -> all))
          {f, _, [_ | _] = args} = call -> with({ps, _} when length(ps) == length(args) <- signature_of(if(is_atom(f), do: f, else: call), ctx), do: Enum.zip(args, ps) |> Enum.reduce(all, fn {a, t}, all -> note.(all, a, if(ctx.values?, do: t, else: str(t))) end), else: (_ -> all))
          _ -> all
        end

      {e, all}
    end)
    |> elem(1)
  end

  defp str({:stream, _, _} = t), do: t
  defp str(t), do: {:stream, [], [t]}

  defp captured({:&, _, [{:/, _, [{f, _, c}, _]}]}, ctx) when is_atom(f) and is_atom(c), do: signature_of(f, ctx)
  defp captured({:&, _, [{:/, _, [{{:., _, _}, _, _} = f, _]}]}, ctx), do: signature_of(f, ctx)
  defp captured({:&, _, [{f, _, args} = call]}, ctx) when is_list(args), do: signature_of(if(is_atom(f), do: f, else: call), ctx)
  defp captured(_, _), do: nil

  @doc false
  # the type of what a body gives: `stream(t)`, `:ok` where nothing comes out, a value's type, nil where it is not quickly seen
  def gives({:__block__, _, es}, vars, ctx) do
    {init, [last]} = Enum.split(es, -1)
    vars = Enum.reduce(init, vars, fn {:=, _, [{v, _, c}, e]}, vars when is_atom(v) and is_atom(c) -> Map.put(vars, v, gives(e, vars, ctx)); _, vars -> vars end)
    gives(last, vars, ctx)
  end

  def gives({:=, _, [_, e]}, vars, ctx), do: gives(e, vars, ctx)
  def gives({v, _, c}, vars, _) when is_atom(v) and is_atom(c), do: vars[v]
  def gives({a, b}, vars, ctx), do: with({:{}, _, [t, u]} <- gives({:{}, [], [a, b]}, vars, ctx), do: {t, u})
  def gives({:{}, _, es}, vars, ctx), do: with(ts = Enum.map(es, &gives(&1, vars, ctx)), do: if(nil in ts, do: nil, else: {:{}, [], ts}))
  def gives({:|>, _, [a, {f, m, args}]}, vars, ctx), do: gives({f, m, [a | if(is_list(args), do: args, else: [])]}, vars, ctx)
  # (in an instance of values nothing but functions: one named as a stage is the module's)
  def gives({f, _, _}, _, %{values?: true, heads: heads}) when is_map_key(heads, f), do: heads |> Map.fetch!(f) |> elem(1)
  def gives({f, _, _}, _, _) when f in [:run, :hold, :write, :each, :broadcast], do: :ok
  def gives({f, _, [a | _]}, vars, ctx) when f in [:filter, :latest], do: gives(a, vars, ctx)
  def gives({:map, _, [_, fun | _]}, _, ctx), do: with({_, ret} <- captured(fun, ctx), do: str(ret), else: (_ -> nil))
  def gives({:zip_with, _, [_, _, fun | _]}, _, ctx), do: with({_, ret} <- captured(fun, ctx), do: str(ret), else: (_ -> nil))
  def gives({:zip_with, _, [_, {:fn, _, [{:->, _, [_, {f, _, _} = call]}]}]}, _, ctx), do: with({_, ret} <- signature_of(if(is_atom(f), do: f, else: call), ctx), do: str(ret), else: (_ -> nil))
  def gives({:transform, _, [_, _, fun | _]}, _, ctx), do: stepped(captured(fun, ctx))
  def gives({:ehls_get_and_update, _, [_, _, fun | _]}, _, ctx), do: stepped(captured(fun, ctx))
  def gives({:concat, _, [a]}, vars, ctx), do: with({:stream, m, [l]} <- gives(a, vars, ctx), {t, _} <- element(l), do: {:stream, m, [t]}, else: (_ -> nil))
  def gives({:chunk_every, _, [a, n]}, vars, ctx) when is_integer(n), do: with({:stream, m, [t]} <- gives(a, vars, ctx), do: {:stream, m, [{:list, [], [t, n]}]}, else: (_ -> nil))
  def gives({f, _, args} = call, _, ctx) when is_list(args), do: with({_, ret} <- signature_of(if(is_atom(f), do: f, else: call), ctx), do: if(ctx[:values?] || ret == :ok, do: ret, else: str(ret)), else: (_ -> nil))
  def gives(_, _, _), do: nil

  # (a function with a state gives a list of what goes on, or the one value)
  defp stepped({_, {out, _}}), do: str(with({t, _} <- element(out), do: t, else: (_ -> out)))
  defp stepped(_), do: nil
end
