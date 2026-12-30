defmodule EHLS.Placed do
  @moduledoc false
  # How a body over streams places the functions of values and lists: as Elixir's Stream takes them,
  #
  #     map(xs, &f/1)                                      a function of an element
  #     zip_with(xs, ys, &f/2)                             of one of each
  #     zip_with([xs, ys, zs], fn [x, y, z] -> f(x, y, z) end)
  #
  # and never as f(xs): xs is a stream, and f takes one of its elements. Functions of streams and instances take the stream itself, `xs |> smooth()`.
  #
  # Here the calls that say otherwise are errors, and those the compiler has a form of its own for become that: f(xs, ys, zs) of several streams
  # (EHLS.FiniteList), and the functions of EHLS.Nx, any of which is a call (EHLS.NxPasses).

  alias EHLS.InstanceSpec

  def read(instances, defs, env) do
    heads = for {head, _, _} <- defs, {f, ps, ret} = signature(head), into: %{}, do: {f, {ps, ret}}
    ctx = %{env: env, heads: heads, direct?: false}

    for {head, opts, chain, line} <- instances do
      {name, _} = EHLS.Pipeline.head!(head)

      EHLS.Error.compile(env.file, line, fn ->
        spec = InstanceSpec.of(env.module, name)

        if spec != nil and spec.kind == :values do
          {head, opts, chain, line}
        else
          # (a function on values wired together, k_hw(:value) |> f(), takes the value itself: what is left as streams is looked at later, left!/3)
          wired? = EHLS.Wiring.wiring?(chain) or EHLS.Wiring.stream_bridges?(chain, true)
          {head, opts, walk(chain, Map.merge(ctx, %{what: "definstance #{name}", direct?: wired?})), line}
        end
      end)
    end
  end

  @doc false
  # The body of a stream function that an instance places, the same way: on the CPU, where it runs as it is written, f would be given the whole
  # stream. One of these runs on the CPU only where no instance places it, and is then any Elixir.
  def check!(head, body, defs, env) do
    if head |> signature() |> elem(1) |> Enum.any?(&InstanceSpec.stream?/1), do: body(head, body, defs, env)
    :ok
  end

  @doc false
  # .. and that body as the compiler has it (EHLS.StreamBody)
  def body(head, body, defs, env) do
    {f, _, _} = signature(head)
    heads = for {h, _, _} <- defs, {g, ps, ret} = signature(h), into: %{}, do: {g, {ps, ret}}
    walk(EHLS.Definition.body!(body), %{env: env, heads: heads, direct?: false, what: "#{f}", values: values(head)})
  end

  # the parameters that are no streams
  defp values({:when, _, [h, _]}), do: values(h)
  defp values({:"::", _, [{_, _, ps}, _]}), do: for({:"::", _, [{v, _, c}, t]} <- ps, is_atom(v), is_atom(c), not InstanceSpec.stream?(t), do: v)

  @doc false
  # the streams of an instance that wires values too, once these are taken out
  def left!(name, chain, functions) do
    heads = for {f, %{params: ps, ret: ret}} <- functions, into: %{}, do: {f, {ps, ret}}
    walk(chain, %{env: nil, heads: heads, direct?: false, what: "definstance #{name}"})
    chain
  end

  defp signature({:when, _, [h, _]}), do: signature(h)
  defp signature({:"::", _, [{f, _, ps}, ret]}), do: {f, for({:"::", _, [_, t]} <- ps, do: t), ret}

  # ---- an expression whose value is a stream (or a statement of several)

  defp walk({:__block__, m, es}, ctx), do: {:__block__, m, Enum.map(es, &walk(&1, ctx))}

  # {ys, at} = .. |> unzip(), of a function of EHLS.Nx with several results
  defp walk({:=, m, [names, {:|>, _, [e, {:unzip, _, a}]}]}, ctx) when a in [[], nil], do: apart(m, names, e, ctx)
  defp walk({:=, m, [names, {:unzip, _, [e]}]}, ctx), do: apart(m, names, e, ctx)
  defp walk({:=, m, [v, e]}, ctx), do: {:=, m, [v, walk(e, ctx)]}
  defp walk({:unzip, m, _}, ctx), do: at(m, fn -> raise ArgumentError, "#{ctx.what}: unzip() gives several streams, each with a name: {ys, last} = ... |> unzip()" end)

  # (written there, and looked at where they are placed)
  defp walk({k, _, _} = e, _) when k in [:fn, :&], do: e

  defp walk({:|>, m, [xs, {:zip_with, zm, [{:fn, _, _} = fun]}]}, ctx) when is_list(xs), do: zip(m, zm, xs, fun, ctx)
  defp walk({:zip_with, m, [xs, fun]}, ctx) when is_list(xs), do: zip(m, m, xs, fun, ctx)
  defp walk({:|>, _, [a, {:zip_with, zm, [b, fun]}]} = e, ctx), do: joined(e, zm, a, b, fun, ctx)
  defp walk({:zip_with, m, [a, b, fun]} = e, ctx), do: joined(e, m, a, b, fun, ctx)
  defp walk({:|>, _, [a, {:map, m, [fun]}]} = e, ctx), do: mapped(e, m, a, fun, ctx)
  defp walk({:map, m, [a, fun]} = e, ctx), do: mapped(e, m, a, fun, ctx)

  defp walk({:|>, m, [a, {f, fm, args} = stage]}, ctx) do
    args = if is_list(args), do: args, else: []
    called!(f, fm, [a | args], ctx)
    {:|>, m, [walk(a, ctx), put_elem(stage, 2, if(is_list(elem(stage, 2)), do: Enum.map(args, &walk(&1, ctx)), else: elem(stage, 2)))]}
  end

  defp walk({f, m, args}, ctx) when is_list(args) do
    called!(f, m, args, ctx)
    {f, m, Enum.map(args, &walk(&1, ctx))}
  end

  defp walk({a, b}, ctx), do: {walk(a, ctx), walk(b, ctx)}
  defp walk(l, ctx) when is_list(l), do: Enum.map(l, &walk(&1, ctx))
  defp walk(e, _), do: e

  defp mapped({k, km, _} = e, m, a, fun, ctx) do
    case fun do
      {:&, _, [{:/, _, [{{:., _, _}, _, _} = f, 1]}]} -> if(nx?(f, ctx), do: call(f, m, [walk(a, ctx)]), else: rest(e, ctx))
      _ -> if k == :|>, do: {:|>, km, [walk(a, ctx), {:map, m, [fun]}]}, else: rest(e, ctx)
    end
  end

  defp joined(e, m, a, b, fun, ctx) do
    case fun do
      {:&, _, [{:/, _, [{{:., _, _}, _, _} = f, 2]}]} -> if(nx?(f, ctx), do: call(f, m, [walk(a, ctx), walk(b, ctx)]), else: rest(e, ctx))
      _ -> rest(e, ctx)
    end
  end

  # (map and zip_with are functions of streams themselves)
  defp rest({:|>, m, [a, {f, fm, args}]}, ctx), do: {:|>, m, [walk(a, ctx), {f, fm, Enum.map(args, &walk(&1, ctx))}]}
  defp rest({f, m, args}, ctx), do: {f, m, Enum.map(args, &walk(&1, ctx))}

  defp call({dot, m, _}, line, args), do: {dot, m |> Keyword.delete(:no_parens) |> Keyword.merge(Keyword.take(line, [:line])), args}

  defp apart(m, names, e, ctx) do
    case walk(e, ctx) do
      {{:., _, _}, _, _} = call -> if(nx?(call, ctx), do: {:=, m, [names, call]}, else: no_parts!(m, ctx))
      _ -> no_parts!(m, ctx)
    end
  end

  defp no_parts!(m, ctx), do: at(m, fn -> raise ArgumentError, "#{ctx.what}: unzip() follows a function of EHLS.Nx that gives values after its vector, {ys, last} = xs |> map(&Calc.f/1) |> unzip()" end)

  # zip_with([xs, ys, zs], fn [x, y, z] -> f(x, y, z) end)
  defp zip(m, zm, xs, fun, ctx) do
    at(m, fn ->
      if length(xs) < 2, do: raise(ArgumentError, "#{ctx.what}: zip_with([a, b, ..], fun) takes two streams or more")

      with {:fn, _, [{:->, _, [[names], {f, fm, args} = call]}]} when is_list(names) and length(names) == length(xs) and is_list(args) <- fun,
           true <- Enum.all?(names, &name?/1),
           {:ok, streams} <- given(args, Map.new(Enum.zip(for({v, _, _} <- names, do: v), Enum.map(xs, &walk(&1, ctx))))) do
        sig = InstanceSpec.signature_of(if(is_atom(f), do: f, else: call), ctx)

        cond do
          nx?(call, ctx) ->
            {f, fm, streams}

          Enum.any?(streams, &(not one?(&1))) ->
            raise ArgumentError, "#{ctx.what}: #{Macro.to_string(call)}: a tuple of two streams' elements is for a function of EHLS.Nx: zip_with(a, b, &f/2), f giving the tuple, comes before it"

          sig == nil ->
            raise ArgumentError, "#{ctx.what}: #{Macro.to_string(call)}: zip_with([a, b, ..], fn [x, y, ..] -> f(x, y, ..) end) takes a function with a @spec of EHLS's types"

          length(streams) == 2 ->
            [a, b] = streams
            {:zip_with, zm, [a, b, {:&, fm, [{:/, fm, [if(is_atom(f), do: {f, fm, nil}, else: {f, [no_parens: true] ++ fm, []}), 2]}]}]}

          Enum.any?(elem(sig, 0), &InstanceSpec.list?/1) ->
            {f, fm, streams}

          true ->
            raise ArgumentError, "#{ctx.what}: #{Macro.to_string(call)}: #{length(streams)} streams go together into a function with a list among its arguments, or one of EHLS.Nx. Of values two at a time: zip_with(zip_with(a, b, &pair/2), c, &f/2)"
        end
      else
        _ -> raise ArgumentError, "#{ctx.what}: zip_with([a, b, c], fn [x, y, z] -> f(x, y, z) end): its function is one call with a name for each stream, each once, got #{Macro.to_string(fun)}"
      end
    end)
  end

  defp name?({v, _, c}), do: is_atom(v) and is_atom(c)
  defp name?(_), do: false
  defp one?({a, b}), do: is_tuple(a) and not is_tuple(b)
  defp one?(_), do: true

  # the call's arguments with the streams in the names' places, each once
  defp given(args, streams) do
    {args, left} =
      Enum.map_reduce(args, streams, fn
        {v, _, c}, left when is_atom(v) and is_atom(c) -> Map.pop(left, v, :none)
        {{v, _, c}, {w, _, d}}, left when is_atom(v) and is_atom(c) and is_atom(w) and is_atom(d) -> with({a, left} <- Map.pop(left, v, :none), {b, left} <- Map.pop(left, w, :none), do: {if(:none in [a, b], do: :none, else: {a, b}), left})
        _, left -> {:none, left}
      end)

    if :none in args or left != %{}, do: :error, else: {:ok, args}
  end

  # a function of EHLS.Nx (its module's), Calc.f(..)
  defp nx?({{:., _, [{:__aliases__, _, _} = al, _]}, _, _}, %{env: env}) when env != nil do
    mod = Macro.expand(al, env)
    is_atom(mod) and mod != env.module and match?({:module, _}, Code.ensure_compiled(mod)) and function_exported?(mod, :__ehls_nx__, 0)
  end

  defp nx?(_, _), do: false

  # f called with a stream, where f takes a value or a list
  defp called!(_, _, _, %{direct?: true}), do: :ok
  defp called!(f, _, _, _) when is_atom(f) and f in [:|>, :=, :{}, :%{}, :"::"], do: :ok

  defp called!(f, m, args, ctx) do
    call = {f, m, args}
    sig = ctx.heads[f] || (ctx.env && not is_atom(f) && InstanceSpec.signature_of(call, ctx))

    cond do
      nx?(call, ctx) -> at(m, fn -> raise ArgumentError, "#{ctx.what}: #{shown(call)}: #{name(f)} is a function of tensors, not of streams of them: #{hint(f, args, ctx)}" end)
      sig in [nil, false] -> :ok
      Enum.any?(elem(sig, 0), &match?({:stream, _, _}, &1)) -> :ok
      not Enum.any?(args, &stream?(&1, ctx)) -> :ok
      true -> at(m, fn -> raise ArgumentError, "#{ctx.what}: #{shown(call)}: #{name(f)} takes #{if Enum.any?(elem(sig, 0), &InstanceSpec.list?/1), do: "a list", else: "a value"}, one element of the stream: #{hint(f, args, ctx)}" end)
    end
  end

  # what may be a stream: a name, or what a pipe or another call gives. A level, k_hw(:value), and a constant are none
  defp stream?({_, _, [:value]}, _), do: false
  defp stream?({:@, _, _}, _), do: false
  defp stream?({:-, _, [n]}, _) when is_integer(n), do: false
  defp stream?({{:., _, [{:__aliases__, _, [:EHLS, :GPIO]}, _]}, _, _}, _), do: false
  defp stream?({a, b}, ctx), do: stream?(a, ctx) or stream?(b, ctx)
  defp stream?({v, _, c}, ctx) when is_atom(v) and is_atom(c), do: v not in Map.get(ctx, :values, [])
  # (in a stream function, whose streams are its arguments, what is made of values is one)
  defp stream?({_, _, args}, %{values: _} = ctx), do: Enum.any?(args, &stream?(&1, ctx))
  defp stream?({_, _, _}, _), do: true
  defp stream?(_, _), do: false

  defp hint(f, args, ctx) do
    stream? = &stream?(&1, ctx)
    text = &shown/1
    streams = Enum.flat_map(args, fn a -> with({b, c} <- a, do: [b, c], else: (_ -> [a])) end) |> Enum.filter(stream?)

    cond do
      length(args) == 1 and length(streams) == 1 -> "#{text.(hd(streams))} |> map(&#{name(f)}/1)"
      length(streams) == 1 -> "#{text.(hd(streams))} |> map(&#{name(f)}(#{Enum.map_join(args, ", ", &if(stream?.(&1), do: "&1", else: text.(&1)))}))"
      length(args) == 2 and length(streams) == 2 -> "zip_with(#{Enum.map_join(args, ", ", text)}, &#{name(f)}/2)"
      true ->
        # (an element of xs is x)
        names = for e <- streams, do: with({v, _, c} when is_atom(v) and is_atom(c) <- e, [_, one] <- Regex.run(~r/^(.*[^aius])s$/, "#{v}"), do: one, else: (_ -> nil))
        names = if nil in names or names != Enum.uniq(names), do: for(i <- 0..(length(streams) - 1), do: <<?a + rem(i, 26)>>), else: names

        {inside, []} =
          Enum.map_reduce(args, names, fn a, ns ->
            cond do
              match?({_, _}, a) -> with([x, y | ns] <- ns, do: {"{#{x}, #{y}}", ns})
              stream?.(a) -> {hd(ns), tl(ns)}
              true -> {text.(a), ns}
            end
          end)

        "zip_with([#{Enum.map_join(streams, ", ", text)}], fn [#{Enum.join(names, ", ")}] -> #{name(f)}(#{Enum.join(inside, ", ")}) end)"
    end
  end

  # (a module is known by its whole name here)
  defp shown(e), do: e |> Macro.to_string() |> String.replace("Elixir.", "")
  defp name(f) when is_atom(f), do: "#{f}"
  defp name({:., _, [al, f]}), do: "#{shown(al)}.#{f}"

  defp at(m, fun), do: EHLS.Error.at(m[:line], fun)
end
