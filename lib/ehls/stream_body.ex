defmodule EHLS.StreamBody do
  @moduledoc false
  # Functions of streams that are more than one chain of stages:
  #
  #     @spec louder(stream(s16), stream(u8)) :: stream(s24)
  #     def louder(xs, ys) do
  #       levels = ys |> chunk_every(4) |> map(&largest/1)
  #       zip_with(xs |> chunk_every(4), levels, &scaled/2) |> concat()
  #     end
  #
  # An instance that calls one gets its body in the call's place, its streams the call's: the circuit is the one of the instance written so. The
  # others stay functions of their own (EHLS.Pipeline.expand/2), whose stages are looked at by themselves. The CPU runs both as they are written.

  alias EHLS.InstanceSpec

  # {instances, defs, taken}: these functions taken out of defs, as those of lists are (EHLS.FiniteList); taken: for the modules that call them
  def place(instances, defs, env) do
    streams = for {head, body, line} <- defs, {f, ps, _} = signature(head), Enum.any?(ps, fn {_, t} -> InstanceSpec.stream?(t) end), do: {f, head, body, line}
    many = many(streams, MapSet.new(for {f, head, body, _} <- streams, more?(head, body), do: f))

    if MapSet.size(many) == 0 do
      {instances, defs, []}
    else
      fns =
        for {f, _, _, _} = one <- streams, f in many, reduce: %{} do
          fns -> Map.update(fns, f, [one], &(&1 ++ [one]))
        end

      # (looked at where an instance calls it: one that none does may be any Elixir)
      read = fn f -> EHLS.Error.compile(env.file, elem(hd(fns[f]), 3), fn -> read(f, fns[f], defs, env) end) end

      instances =
        for {head, opts, chain, line} = instance <- instances do
          if calls?(chain, many) do
            {name, _} = EHLS.Pipeline.head!(head)
            {head, opts, EHLS.Error.compile(env.file, line, fn -> written(chain, %{fns: fns, read: read, name: "definstance #{name}", within: []}) end), line}
          else
            instance
          end
        end

      {taken, defs} = Enum.split_with(defs, fn {head, _, _} -> elem(signature(head), 0) in many end)
      {instances, defs, taken}
    end
  end

  # those that call one are of them too
  defp many(streams, many) do
    more = for {f, _, body, _} <- streams, f not in many, calls?(body, many), into: many, do: f
    if MapSet.size(more) == MapSet.size(many), do: many, else: many(streams, more)
  end

  defp more?(head, body) do
    {_, ps, ret} = signature(head)
    types = [ret | for({_, t} <- ps, do: t)]

    Enum.count(ps, fn {_, t} -> InstanceSpec.stream?(t) end) > 1 or Enum.any?(types, &lists?/1) or
      match?({:__block__, _, [_, _ | _]}, EHLS.Definition.body!(body)) or uses?(body, fn e -> match?({:chunk_every, _, [n]} when is_integer(n), e) or match?({:chunk_every, _, [_, _]}, e) or match?({:zip_with, _, _}, e) or match?({:concat, _, _}, e) end)
  end

  defp lists?({:stream, _, [t]}), do: InstanceSpec.list?(t)
  defp lists?(_), do: false

  defp calls?(e, fns), do: uses?(e, fn n -> match?({f, _, a} when is_atom(f) and (is_list(a) or is_atom(a)), n) and elem(n, 0) in fns end)
  defp uses?(e, is), do: e |> Macro.prewalk(false, fn n, a -> {n, a or is.(n)} end) |> elem(1)

  # its parameters and its body, the functions in it placed as an instance's are (EHLS.Placed)
  defp read(f, [{f, head, body, _}], defs, env) do
    if match?({:when, _, _}, head), do: raise(ArgumentError, "#{f}: a function of streams has no guard in a circuit")
    {_, ps, _} = signature(head)

    ps =
      for {v, t} <- ps do
        with {n, _, c} when is_atom(n) and is_atom(c) <- v, do: {n, InstanceSpec.stream?(t)}, else: (_ -> raise(ArgumentError, "#{f}: an argument of a function of streams is a name, got #{Macro.to_string(v)}"))
      end

    %{params: ps, body: EHLS.Placed.body(head, body, defs, env)}
  end

  defp read(f, _, _, _), do: raise(ArgumentError, "#{f}: a function of streams has one clause: in a circuit there is no value yet to choose by")

  defp signature({:when, _, [h, _]}), do: signature(h)
  defp signature({:"::", _, [{f, _, ps}, ret]}), do: {f, for({:"::", _, [v, t]} <- ps, do: {v, t}), ret}

  # ---- the calls in a body: what its functions name comes before the statement they are in

  defp written({:__block__, m, es}, ctx), do: {:__block__, m, Enum.flat_map(es, fn e -> {before, e} = put(e, ctx); before ++ [e] end)}

  defp written(e, ctx) do
    case put(e, ctx) do
      {[], e} -> e
      {before, e} -> {:__block__, [], before ++ [e]}
    end
  end

  defp put({k, _, _} = e, _) when k in [:fn, :&], do: {[], e}
  defp put({:=, m, [v, e]}, ctx), do: with({before, e} <- put(e, ctx), do: {before, {:=, m, [v, e]}})

  defp put({:|>, m, [a, {f, fm, args} = stage]}, ctx) do
    if is_atom(f) and is_map_key(ctx.fns, f) do
      call(f, fm[:line] || m[:line], [a | if(is_list(args), do: args, else: [])], ctx)
    else
      {before, a} = put(a, ctx)
      {more, stage} = put(stage, ctx)
      {before ++ more, {:|>, m, [a, stage]}}
    end
  end

  defp put({f, m, args} = e, ctx) when is_list(args) do
    if is_atom(f) and is_map_key(ctx.fns, f) do
      call(f, m[:line], args, ctx)
    else
      {args, before} = Enum.map_reduce(args, [], fn a, acc -> with({b, a} <- put(a, ctx), do: {a, acc ++ b}) end)
      {before, put_elem(e, 2, args)}
    end
  end

  defp put(es, ctx) when is_list(es), do: with({es, before} <- Enum.map_reduce(es, [], fn e, acc -> with({b, e} <- put(e, ctx), do: {e, acc ++ b}) end), do: {before, es})
  defp put(e, _), do: {[], e}

  defp call(f, line, args, ctx) do
    EHLS.Error.at(line, fn ->
      %{params: ps, body: body} = ctx.read.(f)
      if f in ctx.within, do: raise(ArgumentError, "#{ctx.name}: #{f} calls itself: a circuit has all its stages at once")
      if length(ps) != length(args), do: raise(ArgumentError, "#{ctx.name}: #{f} takes #{length(ps)} argument(s), and is given #{length(args)}")

      {args, before} = Enum.map_reduce(args, [], fn a, acc -> with({b, a} <- put(a, ctx), do: {a, acc ++ b}) end)
      # (its names are its own, another call's others)
      n = Process.put(:ehls_stream_body, Process.get(:ehls_stream_body, 0) + 1) || 0
      own = fn v, again -> {:"#{v}_#{f}_#{n}#{if again > 0, do: "_#{again}"}", [line: line], nil} end
      used = fn v -> body |> Macro.prewalk(0, fn e, k -> {e, k + if(match?({^v, _, c} when is_atom(c), e), do: 1, else: 0)} end) |> elem(1) end

      {given, named} =
        Enum.reduce(Enum.zip(ps, args), {%{}, []}, fn {{v, stream?}, a}, {given, named} ->
          if stream? and used.(v) == 0, do: raise(ArgumentError, "#{ctx.name}: #{f}: nothing happens to #{v}")
          # (a stream used twice is one with a name)
          if stream? and used.(v) > 1 and not match?({_, _, c} when is_atom(c), a),
            do: {Map.put(given, v, own.(v, 0)), named ++ [{:=, [line: line], [own.(v, 0), a]}]},
            else: {Map.put(given, v, a), named}
        end)

      with_names = fn e, names ->
        Macro.postwalk(e, fn
          {v, _, c} = e when is_atom(v) and is_atom(c) -> Map.get(names, v, e)
          {g, m, a} when is_list(m) and is_list(a) -> {g, Keyword.put(m, :line, line), a}
          e -> e
        end)
      end

      # (a name bound again, xs = xs |> .., is another stream from there on)
      {body, _} =
        Enum.map_reduce(Enum.with_index(statements(body), 1), given, fn
          {{:=, m, [{v, _, c}, e]}, at}, names when is_atom(v) and is_atom(c) -> {{:=, m, [own.(v, at), with_names.(e, names)]}, Map.put(names, v, own.(v, at))}
          {e, _}, names -> {with_names.(e, names), names}
        end)

      {init, [last]} = Enum.split(body, -1)
      ctx = %{ctx | within: [f | ctx.within]}
      init = Enum.flat_map(init, fn e -> with({b, e} <- put(e, ctx), do: b ++ [e]) end)

      case last do
        {:=, _, [v, _]} ->
          {more, last} = put(last, ctx)
          {before ++ named ++ init ++ more ++ [last], v}

        last ->
          {more, last} = put(last, ctx)
          {before ++ named ++ init ++ more, last}
      end
    end)
  end

  defp statements({:__block__, _, es}), do: es
  defp statements(e), do: [e]
end
