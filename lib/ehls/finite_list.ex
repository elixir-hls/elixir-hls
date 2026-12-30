defmodule EHLS.FiniteList do
  @moduledoc false
  # Functions of finite lists (docs/syntax_and_rules.md, "Lists"): `def f(x, ws)` with `list(t, n)` or `list(t)` in its @spec,
  # its body functions of `Enum`. An element of such a stream is a whole list. On the CPU it is the function as written.
  #
  # In a circuit a list goes over a link as its elements, each with two bits: `{x, some, last}`. `last`: the list ends here;
  # `some` 0: there is no element, which an empty list says once, with `last`. The function becomes here one of an element
  # and a state, `<f>__list`, as `transform` places it: a `def` too, so that what it computes is not cut to the types.
  #
  # Of the lists one flows: it is gone through once, element by element, and need not have a longest length. A second one is
  # kept, in a memory of its n places: it is taken first, whole (the block hw__turns takes the two in turns and gives
  # `{which, a, b, some, last}`). Two gone through in step need no memory (hw__pairs: `{a, b, some, last}`, to the end of the
  # shorter one). A reduction whose value the rest needs comes before it: the list goes through twice, the second time from
  # a memory of its n places (hw__again: `{which, x, some, last}`, `which` 0 the first time).
  #
  # An argument that is no list is a value for each list (for each two): the block hw__beside puts it beside every element, `{v, element}`,
  # until the list has ended.
  #
  # A function that uses each part's first element for those after it gives none for that one. So that a list still ends with an element, the
  # block hw__whole before it takes a last part of one element away, and gives the element before it `last` (or, with none, an empty list).
  #
  # A list made from a value (or two), `for i <- a..b//1, do: ..`, is counted by the block hw__times: `<f>__list_times` gives it `{value, how many}`, the
  # block `{value, i, some, last}` for each, and `<f>__list` the element.
  #
  # A reduction whose accumulator is a list, of parts as long as it (`List.duplicate(v, size)`), keeps it in a memory of as many places as
  # `size`'s type has. The block hw__rows puts each part's element of the other list beside the part's own (`row`), then, both lists
  # ended, asks for the places (`which` 1): `{which, size, x, p, some_x, some_p, row, place, first, last}`, size only where it is a value.

  @reductions [:reduce, :zip_reduce]

  # {instances, defs} with the placed functions of lists as transforms, and the definitions these need added. A list
  # function is no circuit by itself: it is taken out
  def place(instances, defs, env) do
    {lists, others} = Enum.split_with(defs, fn {head, _, _} -> list_function?(head) end)

    # (a function or an instance of the module's own of that name is meant first)
    own_read? = Enum.any?(defs, fn {head, _, _} -> match?({:read, _, _}, signature(head)) end) or Enum.any?(instances, fn {head, _, _, _} -> match?({:read, _}, EHLS.Pipeline.head!(head)) end)
    own_write? = Enum.any?(defs, fn {head, _, _} -> match?({:write, _, _}, signature(head)) end) or Enum.any?(instances, fn {head, _, _, _} -> match?({:write, _}, EHLS.Pipeline.head!(head)) end)
    reads? = fn chain -> (not own_read? and reads?(chain)) or (not own_write? and writes?(chain)) or parts?(chain) end

    if lists == [] and not Enum.any?(instances, fn {_, _, chain, _} -> reads?.(chain) end) do
      {instances, defs, []}
    else
      fns = Enum.group_by(lists, fn {head, _, _} -> name(head) end)
      types = for {head, _, _} <- others, {n, ps, ret} = signature(head), into: %{}, do: {n, {ps, ret}}
      # the other modules' functions brought in, which those made call there
      far = for {head, _, _} <- others, mark = EHLS.Definition.mark(head), mark.module != env.module, into: %{}, do: {name(head), mark.module}
      heads = for {head, _, _} <- others, into: %{}, do: {name(head), head}
      ctx = %{fns: fns, types: types, heads: heads, module: env.module, env: env, far: far, own_read?: own_read?, own_write?: own_write?}

      {instances, made} =
        Enum.map_reduce(instances, %{}, fn {head, opts, chain, line} = instance, made ->
          EHLS.Error.compile(env.file, line, fn ->
            {iname, args} = EHLS.Pipeline.head!(head)

            if uses?(chain, fns) or reads?.(chain) do
              if Keyword.get(opts, :on, EHLS.placement()) == :fpga and on_cpu?(chain),
                do: raise(ArgumentError, "definstance #{iname}: an instance with functions of lists runs in one place, the FPGA or the CPU: a stage on: :cpu is not there yet")

              streams = for {v, _, c} <- args, is_atom(v) and is_atom(c), into: MapSet.new(), do: v
              {chain, made} = instance(chain, streams, Map.merge(ctx, %{name: iname, line: line, overflow: opts[:overflow]}), made)
              {{head, opts, chain, line}, made}
            else
              {instance, made}
            end
          end)
        end)

      made = made |> Map.values() |> Enum.sort_by(&elem(&1, 0))
      {instances, others ++ for({_, def, _} <- made, do: def), for({_, _, quoted} <- made, do: there(quoted, far))}
    end
  end

  defp there(quoted, far) do
    Macro.prewalk(quoted, fn
      {f, m, args} when is_map_key(far, f) and is_list(args) -> {{:., m, [Map.fetch!(far, f), f]}, m, args}
      n -> n
    end)
  end

  def list_function?({:when, _, [h, _]}), do: list_function?(h)
  def list_function?({:"::", _, [{_, _, params}, ret]}) when is_list(params),
    do: list?(ret) or Enum.any?(params, fn {:"::", _, [_, t]} -> list?(t) end)
  def list_function?(_), do: false

  defp list?({:list, _, a}) when is_list(a), do: true
  defp list?([_]), do: true
  defp list?(_), do: false

  # {element type, longest length or nil}
  defp element({:list, _, [t, n]}), do: {t, n}
  defp element({:list, _, [t]}), do: {t, nil}
  defp element([t]), do: {t, nil}
  defp element(_), do: nil

  # read(ranges, :name), or ranges |> read(:name)
  defp reads?(chain) do
    chain |> Macro.prewalk(false, fn n, acc -> {n, acc or match?({:read, _, [_, _]}, n) or match?({:|>, _, [_, {:read, _, [_]}]}, n)} end) |> elem(1)
  end

  # lists |> write(ranges, :name), or write(lists, ranges, :name)
  defp writes?(chain) do
    chain |> Macro.prewalk(false, fn n, acc -> {n, acc or match?({:write, _, [_, _, _]}, n) or match?({:|>, _, [_, {:write, _, [_, _]}]}, n)} end) |> elem(1)
  end

  # values |> chunk_every(n)
  defp parts?(chain) do
    chain |> Macro.prewalk(false, fn n, acc -> {n, acc or match?({:|>, _, [_, {:chunk_every, _, [_]}]}, n)} end) |> elem(1)
  end

  defp uses?(chain, fns) do
    chain
    |> Macro.prewalk(false, fn
      {f, _, a} = n, _ when is_map_key(fns, f) and (is_list(a) or is_atom(a)) -> {n, true}
      n, acc -> {n, acc}
    end)
    |> elem(1)
  end

  defp on_cpu?(chain), do: chain |> Macro.prewalk(false, fn n, acc -> {n, acc or (match?({:on, p} when is_atom(p), n) and elem(n, 1) != :fpga)} end) |> elem(1)

  defp name({:when, _, [h, _]}), do: name(h)
  defp name({:"::", _, [{n, _, _}, _]}), do: n

  defp signature({:when, _, [h, _]}), do: signature(h)
  defp signature({:"::", _, [{n, _, params}, ret]}), do: {n, for({:"::", _, [_, t]} <- params, do: t), ret}

  # ---- the instance's body

  defp instance({:__block__, m, stmts}, streams, ctx, made) do
    {stmts, {_, _, made}} =
      Enum.map_reduce(stmts, {streams, %{types: arguments(ctx)}, made}, fn
        {:=, em, [{v, _, c} = var, e]} = written, {streams, kinds, made} when is_atom(v) and is_atom(c) ->
          {e, kind, made} = expr(EHLS.Join.normalize(e, streams), kinds, Map.put(ctx, :streams, streams), made)
          # (its elements' type: what the functions that take v say, below)
          made = if match?({:hw__read, _, [_, _]}, e), do: Map.put(made, {:read, v}, []), else: made
          made = if n = parts(e, made), do: Map.put(made, {:parts, v}, n), else: made
          if written == List.last(stmts), do: ends!(kind, ctx)
          kinds = %{kinds | types: Map.put(kinds.types, v, type_of(elem(written, 2) |> List.last(), kinds.types, ctx))}
          {{:=, em, [var, e]}, {MapSet.put(streams, v), Map.put(kinds, {:kind, v}, kind), made}}

        written, {streams, kinds, made} ->
          {e, kind, made} = expr(EHLS.Join.normalize(written, streams), kinds, Map.put(ctx, :streams, streams), made)
          taken!(e, ctx)
          if written == List.last(stmts), do: ends!(kind, ctx)
          {e, {streams, kinds, made}}
      end)

    {types, made} = Map.split_with(made, &match?({{of, _}, _} when of in [:read, :parts], &1))

    stmts =
      for s <- stmts do
        case s do
          {:=, em, [{v, _, _} = var, {:hw__read, _, [_, _]} = read]} -> {:=, em, [var, named(read, v, Enum.uniq_by(types[{:read, v}], &Macro.to_string(elem(&1, 0))), ctx)]}
          s -> s
        end
      end

    {{:__block__, m, stmts}, made}
  end

  defp instance(e, streams, ctx, made) do
    {e, kind, made} = expr(EHLS.Join.normalize(e, streams), %{types: arguments(ctx)}, Map.put(ctx, :streams, streams), made)
    taken!(e, ctx)
    ends!(kind, ctx)
    {e, made}
  end

  defp named(read, v, uses, ctx) do
    case uses do
      [{type, f}] ->
        typed(read, type, f)

      [] ->
        taken!(read, ctx)

      _ ->
        raise ArgumentError, "definstance #{ctx.name}: #{v} is read once, as elements of one type, and #{Enum.map_join(uses, " and ", &"#{elem(&1, 1)} takes #{Macro.to_string(elem(&1, 0))}")}: read it for each"
    end
  end

  # (a circuit is as wide as its elements, which nothing says then)
  defp taken!({:hw__read, _, [_, _]}, ctx), do: raise(ArgumentError, "definstance #{ctx.name}: no function takes what read(...) gives")
  defp taken!(_, _), do: :ok

  # lists go to the CPU as over a link, `{x, some, last}`: the instance's calls put them together again (EHLS.__lists_out__/6)
  defp ends!({:list, v}, ctx) do
    if ctx.overflow == :drop, do: raise(ArgumentError, "definstance #{ctx.name}: its output is lists, and overflow: :drop drops elements, the ends of lists too: end it in concat(), which gives the elements")
    Module.put_attribute(ctx.module, :hw_list_outputs, Map.put(Module.get_attribute(ctx.module, :hw_list_outputs) || %{}, ctx.name, v))
  end

  defp ends!({:each, v}, ctx) when v != nil, do: Module.put_attribute(ctx.module, :hw_list_each, Map.put(Module.get_attribute(ctx.module, :hw_list_each) || %{}, ctx.name, v))
  defp ends!(_, _), do: :ok

  # whether an instance's output is lists
  def output?(module, instance), do: is_map_key(Module.get_attribute(module, :hw_list_outputs) || %{}, instance)

  # the argument an instance gives a list for each element (or list) of, nil where none is known
  def lists_of(module, instance), do: (Module.get_attribute(module, :hw_list_outputs) || %{})[instance]

  # whether a function's lists are as long as the one it goes through (of two in step: as the shorter one)
  def as_long?(module, name) do
    k = Atom.to_string(name)
    Enum.any?(Module.get_attribute(module, :hw_lists_as_long) || [], &(k == "#{&1}" or String.starts_with?(k, "#{&1}__m_")))
  end

  # the argument of whose lists an instance gives a value each
  def each(module, instance), do: Map.get(Module.get_attribute(module, :hw_list_each) || %{}, instance)

  # (of an instance's own, one for each type)
  defp parts_name(f, more, n, t, made) do
    name = :"#{f}#{more}__chunks#{n}"

    case made[name] do
      {_, {{:"::", _, [{_, _, [{:"::", _, [_, of]} | _]}, _]}, _, _}, _} -> if(Macro.to_string(of) == Macro.to_string(t), do: name, else: parts_name(f, "_#{String.length(more)}", n, t, made))
      nil -> name
    end
  end

  # the type of a stream, nil where it is not known (or has atoms: EHLS.Tagged)
  defp type_of(e, types, ctx) do
    heads = Map.merge(ctx.types, Map.new(ctx.fns, fn {f, [{h, _, _} | _]} -> {f, with({_, ps, ret} <- signature(h), do: {ps, ret})} end))
    t = EHLS.InstanceSpec.gives(e, types, %{heads: heads, env: ctx.env})
    if t && t |> Macro.prewalk(false, fn n, a -> {n, a or match?({:|, _, _}, n)} end) |> elem(1), do: nil, else: t
  end

  defp arguments(ctx), do: with(%{args: args} <- EHLS.InstanceSpec.of(ctx.module, ctx.name), do: Map.new(args), else: (_ -> %{}))

  # how long the lists of a stream are that chunk_every(n) made, nil of another
  defp parts({:|>, _, [_, {:transform, _, [0, {:&, _, [{:/, _, [{name, _, _}, 2]}]}]}]}, made) when is_map_key(made, name) do
    with [_, n] <- Regex.run(~r/__chunks(\d+)$/, Atom.to_string(name)), do: String.to_integer(n)
  end

  defp parts({v, _, c}, made) when is_atom(v) and is_atom(c), do: made[{:parts, v}]
  defp parts(_, _), do: nil

  # {expression, what its stream is of ({:list, v}: as many lists as the argument v has, {:each, v}: a value for each of these, :value, or {:arg, v}: an argument, which is what the function wants), made}
  defp expr({:|>, m, [lhs, {:concat, cm, args}]}, kinds, ctx, made) when args in [nil, []] do
    at(cm, ctx, fn ->
      # the function before it gives the elements themselves
      case lhs do
        {:zip_with, zm, [a, b, fun]} -> zip(zm, a, b, fun, true, kinds, ctx, made)
        {:|>, _, [first, stage]} -> on_pipe(m, first, stage, true, kinds, ctx, made)
        _ -> raise ArgumentError, "concat() follows a function that gives a list, list(t)"
      end
    end)
  end

  # data read by the name an instance has its memory by (EHLS.MemoryArgs): a list for each range, its elements' type the next function's (typed/3)
  defp expr({:|>, _, [ranges, {:read, m, [name]}]}, kinds, %{own_read?: false} = ctx, made), do: expr({:read, m, [ranges, name]}, kinds, ctx, made)

  # (a clocked circuit reads the memory of an endpoint by its name, one element: EHLS.Wiring)
  defp expr({:read, _, [name, _]} = e, _kinds, _ctx, made) when is_atom(name) and name != nil, do: {e, :value, made}

  defp expr({:read, m, [ranges, name]}, kinds, %{own_read?: false} = ctx, made) do
    {ranges, kind, made} = expr(ranges, kinds, ctx, made)

    at(m, ctx, fn ->
      unless EHLS.MemoryArgs.slot?(name), do: no_name!("read(ranges, #{Macro.to_string(name)})", "read(mem, ranges)")
      if match?({:list, _}, kind), do: raise(ArgumentError, "read(mem, ranges) takes ranges {at, count}, and what comes before it gives lists")
    end)

    # (as many lists as ranges: known where these are an argument)
    {{:hw__read, m, [ranges, name]}, {:list, if(match?({k, _} when k in [:arg, :each], kind), do: from(kind))}, made}
  end

  defp expr({:|>, _, [_, {:read, m, [name, _]}]}, _kinds, %{own_read?: false} = ctx, _made) when is_atom(name),
    do: at(m, ctx, fn -> no_name!("read(ranges, #{inspect(name)}, layout)", "read(mem, ranges)") end)

  # lists into the places of their ranges in a memory (EHLS.MemoryArgs): how many elements each had, once they are there. The elements' type is
  # that of the function that gives them
  defp expr({:|>, _, [lists, {:write, m, [ranges, name]}]}, kinds, %{own_write?: false} = ctx, made) do
    {lists, from, made} = expr(lists, kinds, ctx, made)
    {ranges, kind, made} = expr(EHLS.Join.normalize(ranges, ctx.streams), kinds, ctx, made)

    at(m, ctx, fn ->
      unless EHLS.MemoryArgs.slot?(name), do: no_name!("write(lists, ranges, #{Macro.to_string(name)})", "write(mem, ranges, lists)")
      if match?({:hw__read, _, _}, lists) or match?({:arg, _}, from), do: raise(ArgumentError, "write(mem, ranges, lists) takes what a function gives, list(t) in its @spec: that says what the elements are")
      unless match?({:list, _}, from), do: raise(ArgumentError, "write(mem, ranges, lists) takes lists, and what comes before it gives single values")
    end)

    # (a list of ranges for each list to write: it goes on from one into the next)
    several? = match?({:list, _}, kind)
    {ranges, made} = if several?, do: typed(ranges, {:list, [], [{u(32), u(32)}]}, "write(mem, ranges, lists)", made, ctx), else: {ranges, made}
    as_many = if kind != :value, do: from(kind)
    with v when v != nil <- from(from), r when r != nil <- as_many, do: pair(ctx, r, v)
    {{:hw__write, m, [lists, ranges, name, several?]}, {:each, as_many}, made}
  end

  # a stream in parts of n, each a list: the elements go on as they come, every n-th one is the last of its list. Their type is that of the
  # function before
  defp expr({:|>, m, [before, {:chunk_every, cm, [n]}]}, kinds, ctx, made) do
    {lhs, kind, made} = expr(before, kinds, ctx, made)

    at(cm, ctx, fn ->
      unless is_integer(n) and n >= 1, do: raise(ArgumentError, "chunk_every(n): n is an integer from 1 on, got #{Macro.to_string(n)}")
      if match?({:list, _}, kind), do: raise(ArgumentError, "chunk_every(#{n}) takes single values, and what comes before it gives lists")

      # their type is that of the function before, or what that of the arguments says
      {f, head, t} =
        with {:|>, _, [_, {:map, _, [{:&, _, [{:/, _, [{f, _, _}, 1]}]}]}]} <- before,
             head when head != nil <- ctx.heads[f] || with([{head, _, _} | _] <- ctx.fns[f], do: head) do
          {f, head, elem(signature(head), 2)}
        else
          _ ->
            case type_of(before, kinds.types, ctx) do
              {:stream, _, [t]} -> {ctx.name, nil, t}
              _ -> raise ArgumentError, "chunk_every(#{n}) follows map(&f/1), a function that gives a value: its @spec says what the elements are"
            end
        end

      name = parts_name("#{f}", "", n, t, made)
      for a <- [:hw_list_givers | if(n == 1, do: [:hw_lists_of_one], else: [])], do: Module.put_attribute(ctx.module, a, [name | Module.get_attribute(ctx.module, a) || []])
      [x, k] = for v <- ~w(x k)a, do: {:"hw__#{v}", [], nil}
      count = u(max(length(Integer.digits(n - 1, 2)), 1))
      last = quote(do: unquote(k) == unquote(n - 1))
      body = quote(do: {{unquote(x), 1, if(unquote(last), do: 1, else: 0)}, if(unquote(last), do: 0, else: unquote(k) + 1)})
      def = definition(name, [{x, t}, {k, count}], {{:{}, [], [t, u(1), u(1)]}, count}, body, cm[:line] || 0, head, ctx.module)
      {{:|>, m, [lhs, {:transform, cm, [0, {:&, cm, [{:/, cm, [{name, cm, nil}, 2]}]}]}]}, {:list, nil}, Map.put_new(made, name, {name, def, quoted(def)})}
    end)
  end

  defp expr({:|>, _, [_, {:write, m, [_, name, _]}]}, _kinds, %{own_write?: false} = ctx, _made) when is_atom(name),
    do: at(m, ctx, fn -> no_name!("write(lists, ranges, #{inspect(name)}, layout)", "write(mem, ranges, lists)") end)

  defp expr({:|>, m, [lhs, stage]}, kinds, ctx, made), do: on_pipe(m, lhs, stage, false, kinds, ctx, made)
  # (EHLS.Calls: as many come out for each step as the instance called gives)
  defp expr({:hw__calls, m, [steps, clauses]}, kinds, ctx, made) do
    {steps, kind, made} = expr(steps, kinds, ctx, made)
    at(m, ctx, fn -> if match?({:list, _}, kind), do: raise(ArgumentError, "flat_map takes steps, and what comes before it gives lists") end)
    {{:hw__calls, m, [steps, clauses]}, :value, made}
  end

  defp expr({:zip_with, m, [a, b, fun]}, kinds, ctx, made), do: zip(m, a, b, fun, false, kinds, ctx, made)
  defp expr({v, _, c} = e, kinds, _ctx, made) when is_atom(v) and is_atom(c), do: {e, Map.get(kinds, {:kind, v}, {:arg, v}), made}
  defp expr(e, _kinds, _ctx, made), do: {e, :value, made}

  defp no_name!(call, now),
    do: raise(ArgumentError, "#{call}: a memory has no name: it is an argument of the instance, `memory` in its @spec, and this is #{now} (EHLS.Memory)")

  # f(a, b, ..), its first argument before the pipe
  defp on_pipe(_m, lhs, {f, sm, [_ | _] = rest}, concat?, kinds, ctx, made) when is_map_key(ctx.fns, f),
    do: place(sm, f, [lhs | rest], concat?, kinds, ctx, made)

  defp on_pipe(m, lhs, stage, concat?, kinds, ctx, made) do
    {lhs, kind, made} = expr(lhs, kinds, ctx, made)

    {f, sm} =
      case stage do
        {:map, sm, [{:&, _, [{:/, _, [{f, _, _}, 1]}]}]} when is_atom(f) -> {f, sm}
        {f, sm, a} when is_atom(f) and a in [nil, []] -> {f, sm}
        {f, sm, _} -> {if(is_map_key(ctx.fns, f) or uses?(stage, ctx.fns), do: {:other, stage}, else: f), sm}
      end

    at(sm, ctx, fn ->
      cond do
        match?({:other, _}, f) ->
          raise ArgumentError, "a function of lists is placed as map(&f/1), zip_with(a, b, &f/2) or zip_with([a, b, ..], fn [x, y, ..] -> f(x, y, ..) end), its arguments streams, got #{Macro.to_string(stage)}"

        is_map_key(ctx.fns, f) ->
          s = step(f, ctx)
          if length(s.params) != 1, do: raise(ArgumentError, "map(&#{f}/1): #{f} takes #{length(s.params)} arguments")

          if values?(s) do
            values!(s, [kind])
            {placed, made} = place_made(m, sm, &{:|>, m, [lhs, {:map, sm, [&1]}]}, s, concat?, made, ctx)
            {placed, gives(s, concat?, of(kind)), made}
          else
            if single?(kind), do: raise(ArgumentError, "#{f} takes a list, and what comes before it gives single values")
            takes_lists(ctx, [kind])
            {stages, made} = made(s, concat?, made, ctx)
            {lhs, made} = typed(lhs, s.flow, f, made, ctx)
            lhs = if s.again, do: {:hw__again, sm, [lhs | Tuple.to_list(element(s.flow))]}, else: whole(lhs, elem(element(s.flow), 0), s, concat?, sm)
            {ended({:|>, m, [lhs, put_line(stages, sm)]}, s, concat?, sm), gives(s, concat?, from(kind)), made}
          end

        concat? ->
          raise ArgumentError, "concat() follows a function that gives a list, list(t)"

        match?({:list, _}, kind) ->
          raise ArgumentError, "what comes before #{Macro.to_string(stage)} gives lists: concat() gives their elements, or place a function of a list"

        true ->
          # (a value for each, however the function of map is written)
          {{:|>, m, [lhs, stage]}, if(match?({:map, _, [_]}, stage) and kind != :value, do: {:each, from(kind)}, else: :value), made}
      end
    end)
  end

  defp zip(m, a, b, {:&, _, [{:/, _, [{f, _, _}, 2]}]}, concat?, kinds, ctx, made) when is_map_key(ctx.fns, f),
    do: place(m, f, [a, b], concat?, kinds, ctx, made)

  defp zip(m, a, b, fun, concat?, kinds, ctx, made) do
    {a, ka, made} = expr(a, kinds, ctx, made)
    {b, kb, made} = expr(b, kinds, ctx, made)

    at(m, ctx, fn ->
      cond do
        (is_tuple(ka) and elem(ka, 0) == :list) or (is_tuple(kb) and elem(kb, 0) == :list) ->
          raise ArgumentError, "zip_with of lists takes a function of two lists, got #{Macro.to_string(fun)}"

        concat? ->
          raise ArgumentError, "concat() follows a function that gives a list, list(t)"

        true ->
          {{:zip_with, m, [a, b, fun]}, if(as_many?(ctx, ka, kb), do: ka, else: :value), made}
      end
    end)
  end

  # a value for each list of one argument, or of two that have as many (the lists `write` takes, and their ranges)
  defp as_many?(ctx, {:each, a}, {:each, b}) when a != nil and b != nil, do: b in alike([a], pairs(ctx.module, ctx.name))
  defp as_many?(_, _, _), do: false

  defp alike(vs, pairs) do
    case Enum.uniq(vs ++ for({a, b} <- pairs, a in vs or b in vs, v <- [a, b], do: v)) do
      ^vs -> vs
      more -> alike(more, pairs)
    end
  end

  # f of several streams: one or two of lists, the others of a value for each list
  defp place(m, f, args, concat?, kinds, ctx, made) do
    {args, made} =
      Enum.map_reduce(args, made, fn a, made ->
        {e, kind, made} = expr(EHLS.Join.normalize(a, ctx.streams), kinds, ctx, made)
        {{e, kind}, made}
      end)

    at(m, ctx, fn ->
      s = step(f, ctx)
      if length(s.params) != length(args), do: raise(ArgumentError, "zip_with(a, b, &#{f}/2) or #{f}(a, ..): #{f} takes #{length(s.params)} argument(s), and #{length(args)} are given")
      if values?(s), do: place_values(m, s, args, concat?, ctx, made), else: place_lists(m, s, args, concat?, ctx, made)
    end)
  end

  # f(a, b) of two streams of values, a list for each two
  defp place_values(m, s, [{a, ka}, {b, kb}] = args, concat?, ctx, made) do
    for {{v, _}, {e, _}} <- Enum.zip(s.params, args), do: stream!(s.name, v, e)
    values!(s, [ka, kb])
    if of(ka) && of(kb), do: pair(ctx, of(ka), of(kb))
    {placed, made} = place_made(m, m, &{:zip_with, m, [a, b, &1]}, s, concat?, made, ctx)
    {placed, gives(s, concat?, of(ka) && of(kb)), made}
  end

  # the function made of one of values, `at` its streams; or the two it is with the block that counts between them
  defp place_made(m, sm, at, s, concat?, made, ctx) do
    {stage, made} = made(s, concat?, made, ctx)

    case s do
      %{times: {fun, name, def, quoted, value_t}} ->
        {{:|>, m, [{:hw__times, sm, [at.(fun), value_t, concat?]}, put_line(stage, sm)]}, Map.put_new(made, name, {name, def, quoted})}

      _ ->
        {at.(stage), made}
    end
  end

  defp place_lists(m, %{name: f} = s, args, concat?, ctx, made) do
    {lists, values} = Enum.zip(s.params, args) |> Enum.split_with(fn {{_, t}, _} -> list?(t) end)
    # (what the block takes itself: the size of a list that is an accumulator)
    own = fn {{v, _}, _} -> s.rows != nil and v == s.rows.size end

    for {{v, _}, {e, _}} <- lists ++ values, do: stream!(f, v, e)

    for {_, {_, k}} <- lists, single?(k), do: raise(ArgumentError, "#{f} takes #{if length(lists) == 2, do: "two lists", else: "a list"}, and a stream here gives single values")
    for {{v, _}, {_, {:list, _}}} <- values, do: raise(ArgumentError, "#{f}: #{v} is a value for each list, and what comes in there gives lists")
    takes_lists(ctx, for({_, {_, k}} <- lists, do: k))
    # the arguments that say how many there are, all alike
    with [first | others] <- for({_, {_, k}} <- lists ++ values, k != :value, v = from(k), do: v), do: for(o <- others, do: pair(ctx, first, o))
    {stages, made} = made(s, concat?, made, ctx)
    bit = u(1)

    {joined, token, made} =
      case lists do
        [first, second] when s.rows != nil ->
          [{{_, ta}, {ea, _}}, {{_, tb}, {eb, _}}] = if elem(elem(first, 0), 0) == s.rows.flow, do: [first, second], else: [second, first]
          {ea, made} = typed(ea, ta, f, made, ctx)
          {eb, made} = typed(eb, tb, f, made, ctx)
          [ta, tb] = for t <- [ta, tb], do: elem(element(t), 0)
          {size, size_t} = with({{_, t}, {e, _}} <- Enum.find(values, own), do: {e, t}, else: (nil -> {s.rows.size, nil}))
          {{:hw__rows, m, [ea, eb, size, ta, tb, size_t, s.rows.bits]}, rows_token(ta, tb, size_t, s.rows.bits), made}

        [{_, {e, _}}] ->
          {e, made} = typed(e, s.flow, f, made, ctx)
          {t, n} = element(s.flow)
          if s.again, do: {{:hw__again, m, [e, t, n]}, [bit, t, bit, bit], made}, else: {e, [t, bit, bit], made}

        [{_, {a, _}}, {_, {b, _}}] ->
          # in step, or the kept one first
          {join, [{ea, ta}, {eb, tb}]} =
            case {s.pairs, s.kept_at} do
              {[ta, tb], _} -> {:hw__pairs, [{a, ta}, {b, tb}]}
              {nil, 0} -> {:hw__turns, [{a, s.kept}, {b, s.flow}]}
              {nil, 1} -> {:hw__turns, [{b, s.kept}, {a, s.flow}]}
            end

          {ea, made} = typed(ea, ta, f, made, ctx)
          {eb, made} = typed(eb, tb, f, made, ctx)
          [ta, tb] = for t <- [ta, tb], do: elem(element(t), 0)
          {{join, m, [ea, eb, ta, tb]}, if(join == :hw__pairs, do: [{:{}, [], [ta, tb]}, bit, bit], else: [bit, ta, tb, bit, bit]), made}
      end

    joined = whole(joined, hd(token), s, concat?, m)

    # (the element says whether its list comes a second time or is the second of two: the value is for both)
    twice? = s.again or s.kept != nil or s.rows != nil

    {joined, _, _} =
      values
      |> Enum.reject(own)
      |> Enum.reverse()
      |> Enum.reduce({joined, {:{}, [], token}, 0}, fn {{_, t}, {e, _}}, {joined, token, depth} ->
        {{:hw__beside, m, [e, joined, t, token, depth, twice?]}, {:{}, [], [t, token]}, depth + 1}
      end)

    {ended({:|>, m, [joined, put_line(stages, m)]}, s, concat?, m), gives(s, concat?, Enum.find_value(lists ++ values, fn {_, {_, k}} -> k != :value and from(k) end) || nil), made}
  end

  # a last part of one element gives none: the list ends with the element before it (without its ends that does not matter)
  defp whole(list, t, %{whole: n}, false, m) when is_integer(n), do: {:hw__whole, m, [list, t, n]}
  defp whole(list, _, _, _, _), do: list

  # a last part that gives none, known at the list's end only: this end goes to the element before it
  defp ended(lists, %{whole: :end, ret: ret}, false, m), do: {:hw__whole, m, [lists, elem(element(ret), 0), 0]}
  defp ended(lists, _, _, _), do: lists

  defp stream!(f, v, e) when is_number(e), do: raise(ArgumentError, "#{f}: #{v} is a stream, got #{e}: a value that never changes is written in a function around #{f}")
  defp stream!(_, _, _), do: :ok

  defp values?(s), do: Map.get(s, :values?, false)
  defp values!(s, kinds), do: if(Enum.any?(kinds, &match?({:list, _}, &1)), do: raise(ArgumentError, "#{s.name} takes a value, and what comes before it gives lists"))
  # the argument a stream has as many of (from/1), nil too where it has not: values computed otherwise
  defp of(:value), do: nil
  defp of(kind), do: from(kind)

  defp gives(_, true, _), do: :value
  defp gives(s, false, v), do: {if(s.gives_list?, do: :list, else: :each), v}

  defp single?(kind), do: kind == :value or match?({:each, _}, kind)

  # (e, what the function takes, the function): a read, or a name of one, has these elements
  defp typed(e, type, f, made, ctx) do
    {t, longest} = element(type)
    if longest != nil, do: longest!(e, longest, f, ctx)
    n = parts(e, made)
    if is_integer(longest) and n != nil and n > longest, do: raise(ArgumentError, "#{f} takes lists of up to #{longest}, and chunk_every(#{n}) gives some of #{n}")

    case e do
      {:hw__read, _, _} -> {typed(e, t, f), made}
      {v, _, c} when is_atom(v) and is_atom(c) and is_map_key(made, {:read, v}) -> {e, Map.update!(made, {:read, v}, &[{t, f} | &1])}
      _ -> {e, made}
    end
  end

  defp typed({:hw__read, m, [ranges, name]}, t, f), do: {:hw__read, Keyword.put(m, :function, f), [ranges, name, t]}

  # an argument's lists, as long as the @spec says, into a function that takes up to so many elements
  defp longest!({v, _, c}, longest, f, ctx) when is_atom(v) and is_atom(c) do
    with %{args: args} <- EHLS.InstanceSpec.of(ctx.module, ctx.name), {^v, {:stream, _, [t]}} <- List.keyfind(args, v, 0), {_, n} <- EHLS.InstanceSpec.element(t), true <- n == nil or n > longest,
      do: raise(ArgumentError, "definstance #{ctx.name}: #{v} is #{Macro.to_string(t)} in its @spec, and #{f} takes lists of up to #{longest}: list(.., #{longest})")
  end

  defp longest!(_, _, _, _), do: :ok

  # @hw_list_inputs: the instances' arguments whose elements are lists
  defp takes_lists(ctx, kinds) do
    all = Module.get_attribute(ctx.module, :hw_list_inputs) || %{}
    Module.put_attribute(ctx.module, :hw_list_inputs, Map.update(all, ctx.name, for({:arg, v} <- kinds, do: v), &(for({:arg, v} <- kinds, do: v) ++ &1)))
  end

  # the argument a stream of lists has as many lists as (a function gives one for one), nil: not one alone
  defp from({_, v}), do: v

  # @hw_list_pairs: the arguments taken together, a list of each: a call gives as many of both
  defp pair(ctx, a, b) do
    all = Module.get_attribute(ctx.module, :hw_list_pairs) || %{}
    if a && b, do: Module.put_attribute(ctx.module, :hw_list_pairs, Map.update(all, ctx.name, [{a, b}], &[{a, b} | &1]))
  end

  def pairs(module, instance), do: Map.get(Module.get_attribute(module, :hw_list_pairs) || %{}, instance, [])

  def input?(module, instance, name), do: name in Map.get(Module.get_attribute(module, :hw_list_inputs) || %{}, instance, [])

  defp put_line({f, m, a}, at), do: {f, Keyword.merge(m, Keyword.take(at, [:line])), a}
  defp at(m, ctx, f), do: EHLS.Error.at(m[:line] || ctx.line, f)

  defp made(s, concat?, made, ctx) do
    if concat? and not s.gives_list?, do: raise(ArgumentError, "concat() follows a function that gives a list: #{s.name} gives a single value")
    gname = :"#{s.name}__list#{if concat?, do: "_concat"}"
    if s.gives_list? and not concat?, do: Module.put_attribute(ctx.module, :hw_list_givers, [gname | Module.get_attribute(ctx.module, :hw_list_givers) || []])
    if s[:same?], do: Module.put_attribute(ctx.module, :hw_lists_as_long, [gname | Module.get_attribute(ctx.module, :hw_lists_as_long) || []])
    if s[:one?], do: Module.put_attribute(ctx.module, :hw_lists_of_one, [gname | Module.get_attribute(ctx.module, :hw_lists_of_one) || []])
    {stage, def, quoted} = s.make.(gname, concat?)
    {stage, Map.put_new(made, gname, {gname, def, quoted})}
  end

  # ---- a function of lists as one of an element and a state

  defp step(f, ctx) do
    [{head, [do: body], at}] =
      case ctx.fns[f] do
        [{_, [do: _], _}] = one -> one
        [{_, _, _}] -> raise ArgumentError, "#{f}: rescue or after in a function: not in a circuit"
        _ -> raise ArgumentError, "#{f}: a function of lists has one clause"
      end

    if match?({:when, _, _}, head), do: raise(ArgumentError, "#{f}: a function of lists has no guard")
    {:"::", _, [{_, _, params}, ret]} = head

    params =
      for {{:"::", _, [v, t]}, i} <- Enum.with_index(params, 1) do
        case v do
          {name, _, c} when is_atom(name) and is_atom(c) -> {name, t}
          _ -> if(list?(t), do: raise(ArgumentError, "#{f}: a list is taken by a name, got #{Macro.to_string(v)}"), else: {:"argument #{i}", t})
        end
      end

    names = for {v, t} <- params, list?(t), do: v
    if length(names) > 2, do: raise(ArgumentError, "#{f} takes #{length(names)} lists: one or two")
    # the others: a value each, as the head writes them
    {:"::", _, [{_, _, written}, _]} = head
    values = for {:"::", _, [v, t]} <- written, not list?(t), do: {v, t}
    c = Map.merge(ctx, %{f: f, ret: ret, lists: names, params: Map.new(params), values: values})

    if names == [] do
      values_step(params, body, c, at, head)
    else
      {firsts, binds, before, body} = passes(calls(body), c)

      case into_list(body, c) do
        nil -> step(f, params, names, {firsts, binds, before, body}, c, at, head)
        rows -> rows_step(params, rows, {firsts, binds, before}, c, at, head)
      end
    end
  end

  # one that takes no list and gives [x]: an element of its own list for each value (of a stream, or of two)
  defp values_step(params, body, c, at, head) do
    {binds, last} = with({:__block__, _, es} <- body, do: {Enum.drop(es, -1), List.last(es)}, else: (e -> {[], e}))
    if length(params) not in [1, 2], do: raise(ArgumentError, "#{c.f} takes #{length(params)} streams: one or two (values that belong together are one stream of tuples)")

    case last do
      {:for, _, _} -> times_step(params, binds, nil, last, c, at, head)
      [{:|, _, [h, {:for, _, _} = f]}] -> times_step(params, binds, {h}, f, c, at, head)
      _ -> one_step(params, binds, one(last), c, at, head)
    end
  end

  defp one_step(params, binds, x, c, at, head) do
    if x == nil,
      do: raise(ArgumentError, "#{c.f} gives a list and takes none: a function of lists goes through one of its arguments, gives one value, [x], or a list made by for i <- a..b//1, do: ..")

    {t, _} = element(c.ret)

    make = fn gname, concat? ->
      {y, y_t} = if concat?, do: {elem(x, 0), t}, else: {{:{}, [], [elem(x, 0), 1, 1]}, {:{}, [], [t, u(1), u(1)]}}
      def = definition(gname, for({v, t} <- c.values, do: {v, written_out(t)}), y_t, block(binds ++ [y]), at, head, c.module)
      {{:&, [], [{:/, [], [{gname, [], nil}, length(params)]}]}, def, quoted(def)}
    end

    %{name: c.f, params: params, gives_list?: true, one?: true, values?: true, make: make}
  end

  # for i <- a..b//1, do: e, and [h | ..] of it: <f>__list_times gives the values and how many there are, and for each of them the function made is
  # given the values and its number
  defp times_step(params, binds, first, {:for, _, args}, c, at, head) do
    {i, from, to, e} = counted(args, c)
    {t, _} = element(c.ret)
    [k, some, last, state, n] = for v <- ~w(k some last state n)a, do: {:"hw__#{v}", [], nil}
    # (each value whole, and as the head writes it)
    values = for {{v, t}, n} <- Enum.with_index(c.values), do: {{:"hw__value#{n}", [], nil}, v, written_out(t)}
    all = fn one -> with([v] <- Enum.map(values, one), do: v, else: (vs -> {:{}, [], vs})) end
    {value, value_t} = {all.(&elem(&1, 0)), all.(&elem(&1, 2))}
    taken = for({v, as, _} <- values, do: {:=, [], [as, v]}) ++ binds

    # none: from past to
    count = if constant?(from) and constant?(to), do: Macro.escape(max(to - from + 1, 0)), else: quote(do: if(unquote(n) > 0, do: unquote(n), else: 0))
    given = if constant?(from) and constant?(to), do: [], else: [quote(do: unquote(n) = unquote(to) - unquote(from) + 1)]
    count = if first, do: quote(do: unquote(count) + 1), else: count
    times = :"#{c.f}__list_times"
    times_def = definition(times, for({v, _, t} <- values, do: {v, t}), {:{}, [], [value_t, u(33)]}, block(used(taken, given ++ [count]) ++ given ++ [{:{}, [], [value, count]}]), at, head, c.module)
    fun = {:&, [], [{:/, [], [{times, [], nil}, length(values)]}]}

    make = fn gname, concat? ->
      # (the first one is number 0)
      number = if first, do: quote(do: unquote(k) - 1), else: k
      number = if from == 0, do: number, else: quote(do: unquote(from) + unquote(number))
      # (as wide as the range's ends are, not as the count)
      number = {:hw__within, [], [number, from, to]}
      {stmts, e} = call({:fn, [], [{:->, [], [[i], e]}]}, [number], "for")
      # (for the one before them, and where there is none, nothing of it is computed: i is not in the range)
      e = block(stmts ++ [e])
      e = if first, do: quote(do: if(unquote(k) == 0, do: unquote(elem(first, 0)), else: unquote(e))), else: e
      y = {:hw__element, [], nil}
      stmts = [quote(do: unquote(y) = if(unquote(some) == 1, do: unquote(e), else: unquote(zero(t))))]
      e = y
      note(c.module, gname, ["times", c.values |> Enum.map(&words(elem(&1, 1))) |> Enum.sum(), Atom.to_string(times), length(values)])
      taken = used(taken, stmts ++ [e])
      token = {{:{}, [], [value, k, some, last]}, {:{}, [], [value_t, u(33), u(1), u(1)]}}

      if concat? do
        # (an empty list's one element is none)
        y = quote(do: {if(unquote(some) == 1, do: [unquote(e)], else: []), unquote(state)})
        def = definition(gname, [token, {state, u(1)}], {{:list, [], [t, 1]}, u(1)}, block(taken ++ stmts ++ [y]), at, head, c.module)
        {{:transform, [], [0, {:&, [], [{:/, [], [{gname, [], nil}, 2]}]}]}, def, quoted(def)}
      else
        def = definition(gname, [token], {:{}, [], [t, u(1), u(1)]}, block(taken ++ stmts ++ [{:{}, [], [e, some, last]}]), at, head, c.module)
        {{:map, [], [{:&, [], [{:/, [], [{gname, [], nil}, 1]}]}]}, def, quoted(def)}
      end
    end

    %{name: c.f, params: params, gives_list?: true, values?: true, make: make, times: {fun, times, times_def, quoted(times_def), value_t}}
  end

  # {i, a, b, e} of for i <- a..b//1, do: e
  defp counted([{:<-, _, [{i, _, x} = var, range]}, [do: e]], c) when is_atom(i) and is_atom(x) do
    case range do
      {:"..//", _, [a, b, 1]} -> {var, a, b, e}
      {:.., _, [a, b]} when is_integer(a) and is_integer(b) and a <= b -> {var, a, b, e}
      {:.., _, [a, b]} -> raise ArgumentError, "#{c.f}: #{Macro.to_string(range)} counts down where #{Macro.to_string(b)} is below #{Macro.to_string(a)}: write #{Macro.to_string(a)}..#{Macro.to_string(b)}//1, which is empty then"
      {:"..//", _, [_, _, step]} -> raise ArgumentError, "#{c.f}: for goes up by 1 in a circuit, got //#{Macro.to_string(step)}: compute with i in the element"
      _ -> raise ArgumentError, "#{c.f}: a list made from a value: for i <- a..b//1, do: .., got #{Macro.to_string(range)}"
    end
  end

  defp counted(args, c), do: raise(ArgumentError, "#{c.f}: a list made from a value: for i <- a..b//1, do: .. (one range, no filter, no options), got #{Macro.to_string({:for, [], args})}")

  defp constant?(n), do: is_integer(n)

  # the statements whose names those after them read, the names nothing reads as _name
  defp used(binds, after_them) do
    {binds, _} =
      List.foldr(binds, {[], names(after_them)}, fn {:=, m, [to, e]}, {kept, read} ->
        if Enum.any?(names(to), &(&1 in read)) do
          to = Macro.prewalk(to, fn {v, m, x} when is_atom(v) and is_atom(x) and v != :_ -> {if(v in read, do: v, else: :"_#{v}"), m, x}; p -> p end)
          {[{:=, m, [to, e]} | kept], names(e) ++ read}
        else
          {kept, read}
        end
      end)

    binds
  end

  # (tuple(t, n) as an argument alone is a chunk's)
  defp written_out({:tuple, _, [t, n]}) when is_integer(n), do: {:{}, [], List.duplicate(t, n)}
  defp written_out(t), do: t

  # {x} of [x], nil: something else
  defp one([{:|, _, _}]), do: nil
  defp one([x]), do: {x}
  defp one(_), do: nil

  defp step(f, params, names, {firsts, binds, before, body}, c, at, head) do
    ret = c.ret
    plan = body |> plan(c) |> Map.merge(%{firsts: firsts, binds: binds, head: before})
    in_step? = is_list(plan.flow)
    kept = names -- List.wrap(plan.flow)
    for l <- List.wrap(plan.flow), do: once!(body, l, c)
    over = firsts |> Enum.map(& &1.list) |> Enum.uniq()

    base = %{whole: if(Map.get(plan, :whole_only?), do: :end, else: Map.has_key?(plan, :split) && plan.chunk), name: f, params: params, ret: ret, gives_list?: list?(ret), one?: list?(ret) and one(body) != nil,
             # (an element for each of the list it goes through)
             same?: plan.each != nil and plan.chunk == nil and before == nil, flow: if(not in_step?, do: c.params[plan.flow]), kept: nil, kept_at: nil, pairs: nil, again: false, rows: nil}

    case {kept, over} do
      {[], []} when in_step? ->
        Map.merge(base, %{pairs: for(l <- names, do: c.params[l]), make: &make(&1, &2, plan, nil, c, at, head)})

      {[], []} ->
        Map.put(base, :make, &make(&1, &2, plan, nil, c, at, head))

      {[], [l]} when not in_step? ->
        {t, n} = element(c.params[l])
        if n == nil, do: raise(ArgumentError, "#{f}: #{l} is gone through twice, so the circuit keeps it: write its longest length, list(#{Macro.to_string(t)}, n)")
        unless is_integer(n) and n >= 1, do: raise(ArgumentError, "#{f}: #{l} is a list of up to n elements, list(t, n)")
        Map.merge(base, %{again: true, make: &make(&1, &2, plan, nil, c, at, head)})

      {[], _} ->
        raise ArgumentError, "#{f}: a list reduced first and then gone through in step with another is not there yet"

      {[k], over} when over not in [[], [k]] ->
        raise ArgumentError, "#{f}: #{hd(over -- [k])} is gone through twice, and #{k} kept: that is not there yet"

      {[k], _} ->
        if before != nil, do: raise(ArgumentError, "#{f}: [value | list] of a function that keeps #{k} is not there yet")
        {_, n} = element(c.params[k])

        if n == nil do
          raise ArgumentError, "#{f}: #{k} is read again for each part of #{plan.flow}, so the circuit keeps it: " <>
                                 "write its longest length, list(#{Macro.to_string(elem(element(c.params[k]), 0))}, n)"
        end

        unless is_integer(n) and n >= 1, do: raise(ArgumentError, "#{f}: #{k} is a list of up to n elements, list(t, n)")

        # (names that depend on its length)
        lengths = Enum.reduce(binds, [], fn {:=, _, [to, e]}, known -> if(lengths?(e) or Enum.any?(names(e), &(&1 in known)), do: names(to) ++ known, else: known) end)

        if Enum.any?(firsts, &(lengths?(&1.acc) or Enum.any?(names(&1.acc), fn v -> v in lengths end))),
          do: raise(ArgumentError, "#{f}: a reduction of #{k} begins with the length of #{k}, which is known only at its end: add it to the result")

        Map.merge(base, %{kept: c.params[k], kept_at: Enum.find_index(names, &(&1 == k)), make: &make(&1, &2, plan, k, c, at, head)})
    end
  end

  # a |> f(b) as f(a, b), and what goes through Enum.zip(a, b) as what goes through both
  defp calls(ast) do
    ast
    |> Macro.prewalk(fn
      {:|>, _, [_, _]} = p ->
        [{first, _} | rest] = Macro.unpipe(p)
        Enum.reduce(rest, first, fn {call, pos}, acc -> Macro.pipe(acc, call, pos) end)

      n ->
        n
    end)
    |> Macro.prewalk(&zipped/1)
  end

  defp zipped(ast) do
    {x, y, acc} = {{:hw__zip_x, [], nil}, {:hw__zip_y, [], nil}, {:hw__zip_acc, [], nil}}

    with {f, args} when f in [:zip, :map, :reduce] <- enum(ast),
         {a, b, name, args} <- (case {f, args} do
           {:zip, [a, b]} -> {a, b, :zip_with, [{:fn, [], [{:->, [], [[x, y], {x, y}]}]}]}
           {:map, [over, fun]} -> with({:zip, [a, b]} <- enum(over), {:ok, fun} <- of_two(fun, x, y, []), do: {a, b, :zip_with, [fun]})
           {:reduce, [over, from, fun]} -> with({:zip, [a, b]} <- enum(over), {:ok, fun} <- of_two(fun, x, y, [acc]), do: {a, b, :zip_reduce, [from, fun]})
           _ -> nil
         end) do
      {{:., m, [enum, _]}, cm, _} = ast
      {{:., m, [enum, name]}, cm, [a, b | args]}
    else
      _ -> ast
    end
  end

  # a function of a pair as one of two
  defp of_two({:fn, m, [{:->, am, [[{p, q} | rest], body]}]}, _, _, _), do: {:ok, {:fn, m, [{:->, am, [[p, q | rest], body]}]}}
  defp of_two({:fn, m, [{:->, am, [[{v, _, c} = pair | rest], body]}]}, x, y, _) when is_atom(v) and is_atom(c) and v != :when, do: {:ok, {:fn, m, [{:->, am, [[x, y | rest], block([{:=, [], [pair, {x, y}]}, body])]}]}}
  # (of_pair: whose @spec says how wide an accumulator is)
  defp of_two({:&, _, [{:/, _, [{f, m, c}, _]}]}, x, y, rest) when is_atom(f) and is_atom(c), do: {:ok, {:fn, [of_pair: f], [{:->, [], [[x, y | rest], {f, m, [{x, y} | rest]}]}]}}
  defp of_two(_, _, _, _), do: :error

  defp enum({{:., _, [{:__aliases__, _, [:Enum]}, f]}, _, args}), do: {f, args}
  defp enum(_), do: nil

  # What is computed: %{flow, chunk: nil | :kept | n, each: function of an element (map), or reduce: %{...}, value: the
  # result's expression with the reduction as the variable hw__acc}
  defp plan({:__block__, _, [one]}, c), do: plan(one, c)

  defp plan(body, c) do
    case enum(body) do
      {:map, [over, fun]} ->
        unless list?(c.ret), do: raise(ArgumentError, "#{c.f}: Enum.map gives a list, and the @spec says #{Macro.to_string(c.ret)}")

        with {:chunk_every, [flow, count | rest]} <- enum(over),
             # (count, count, :discard)
             true <- rest == [] or match?([_, :discard], rest) and Macro.to_string(hd(rest)) == Macro.to_string(count) do
          {row, row_body} = one_argument(fun, c)
          flow = list!(flow, c)
          plan = reduction(calls(row_body), row, elem(element(c.ret), 0), c)
          count = count!(count, flow, c)
          plan |> Map.merge(%{flow: flow, chunk: count}) |> Map.put(:whole_only?, rest != [] and count != 1)
        else
          nil -> %{flow: list!(over, c), chunk: nil, each: fun, reduce: nil, value: nil}
          _ -> not_yet(over, c)
        end

      # each part's first element put to those after it
      {:flat_map, [over, fun]} ->
        unless list?(c.ret), do: raise(ArgumentError, "#{c.f}: Enum.flat_map gives a list, and the @spec says #{Macro.to_string(c.ret)}")

        with {:chunk_every, [flow, n]} <- enum(over),
             {:fn, _, [{:->, _, [[[{:|, _, [first, {rest, _, x}]}]], inner]}]} when is_atom(rest) and is_atom(x) <- fun,
             {:map, [over_rest, each]} <- enum(calls(inner)),
             # (with the place of each: Enum.with_index(rest))
             {{^rest, _, y}, counted?} when is_atom(y) <- with({:with_index, [l]} <- enum(over_rest), do: {l, true}, else: (_ -> {over_rest, false})) do
          unless is_integer(n) and n >= 2, do: raise(ArgumentError, "#{c.f}: Enum.chunk_every(list, n) with fn [first | rest] -> ... end: n is an integer from 2 on, got #{Macro.to_string(n)}")
          # (length(rest) too, which `names` leaves out)
          rest? = each |> Macro.prewalk(false, fn e, a -> {e, a or match?({^rest, _, z} when is_atom(z), e)} end) |> elem(1)
          if rest?, do: raise(ArgumentError, "#{c.f}: #{rest} is gone through once, by Enum.map: it is not there for an element's calculation")
          own = bound(first, %{}, "first")
          %{flow: list!(flow, c), chunk: n, each: renamed(each, own), split: renamed(first, own), counted: counted?, reduce: nil, value: nil}
        else
          _ -> not_yet(body, c)
        end

      # two lists in step
      {:zip_with, [a, b, fun]} ->
        unless list?(c.ret), do: raise(ArgumentError, "#{c.f}: Enum.zip_with gives a list, and the @spec says #{Macro.to_string(c.ret)}")
        %{flow: two!(list!(a, c), list!(b, c), body, c), chunk: nil, each: fun, reduce: nil, value: nil}

      nil ->
        if reduces?(body), do: whole(body, c), else: not_yet(body, c)

      {f, _} when f in @reductions ->
        whole(body, c)

      _ ->
        not_yet(body, c)
    end
  end

  defp whole(body, c) do
    case {list?(c.ret), one(body)} do
      {false, _} -> reduction(body, nil, c.ret, c)
      # a list of the one value
      {true, {x}} -> x |> reduction(nil, elem(element(c.ret), 0), c) |> Map.put(:single, true)
      {true, nil} -> raise ArgumentError, "#{c.f}: a reduction gives one value, and the @spec says #{Macro.to_string(c.ret)}: [value] is a list of it"
    end
  end

  defp reduces?(ast), do: ast |> Macro.prewalk(false, fn n, a -> {n, a or match?({f, _} when f in @reductions, enum(n))} end) |> elem(1)

  defp not_yet(ast, c) do
    raise ArgumentError,
          "#{c.f}: of lists a circuit can compute Enum.map(list, f), Enum.zip(a, b), Enum.zip_with(a, b, f), Enum.reduce(list, acc, f), Enum.zip_reduce(a, b, acc, f), and " <>
            "list |> Enum.chunk_every(n), or Enum.chunk_every(n, n, :discard), |> Enum.map(fn part -> one of the reductions of it end), list |> Enum.chunk_every(n) |> Enum.flat_map(fn [first | rest] -> Enum.map(rest, f) end); got #{Macro.to_string(ast)}"
  end

  # an expression with one reduction in it, over `row` (nil: over an argument)
  defp reduction(body, row, type, c) do
    {value, found} =
      Macro.prewalk(body, [], fn n, found ->
        case enum(n) do
          {f, args} when f in @reductions -> {{:hw__acc, [], nil}, [{n, f, args} | found]}
          _ -> {n, found}
        end
      end)

    case found do
      [{node, f, args}] ->
        {over, acc, fun} =
          case {f, args} do
            {:reduce, [l, acc, fun]} -> {[l], acc, fun}
            {:zip_reduce, [a, b, acc, fun]} -> {[a, b], acc, fun}
            _ -> not_yet(node, c)
          end

        names = for l <- over, do: if(row != nil and match?({^row, _, x} when is_atom(x), l), do: :hw__row, else: list!(l, c))

        flow =
          cond do
            row != nil and :hw__row not in names -> raise(ArgumentError, "#{c.f}: #{Macro.to_string(node)} does not read #{row}, the part it is for")
            row != nil -> :hw__row
            # two in step, unless the length of one is asked for: known once it is kept
            length(names) == 2 and not lengths?(body) -> two!(hd(names), List.last(names), node, c)
            true -> Enum.find(names, hd(names), &(elem(element(c.params[&1]), 1) == nil))
          end

        if length(Enum.uniq(names)) != length(names), do: raise(ArgumentError, "#{c.f}: #{Macro.to_string(node)} reads one list twice")
        whole? = match?({:hw__acc, _, nil}, value)

        %{flow: flow, chunk: nil, each: nil, value: value,
          reduce: %{lists: names, acc: acc, fun: fun, type: acc_type(fun, length(names), if(whole?, do: type), node, c)}}

      [] ->
        not_yet(body, c)

      _ ->
        raise ArgumentError, "#{c.f}: one reduction at a time (reduce with a tuple as the accumulator computes several values together)"
    end
  end

  defp two!(a, a, node, c), do: raise(ArgumentError, "#{c.f}: #{Macro.to_string(node)} reads one list twice")
  defp two!(a, b, _node, _c), do: [a, b]

  defp lengths?(ast), do: ast |> Macro.prewalk(false, fn n, a -> {n, a or match?({:length, _, [_]}, n)} end) |> elem(1)

  # What comes before the last expression: {the reductions of a whole list whose values the rest needs, `v = expression` with
  # them as variables, h of [h | list] or nil, the last expression}
  defp passes(body, c) do
    {binds, last} =
      case body do
        {:__block__, _, es} -> {Enum.drop(es, -1), List.last(es)}
        e -> {[], e}
      end

    for b <- binds, not match?({:=, _, [_, _]}, b), do: not_yet(b, c)
    {head, last} = with [{:|, _, [h, rest]}] <- last, do: {h, rest}, else: (_ -> {nil, last})
    if head != nil and one(last) != nil, do: raise(ArgumentError, "#{c.f}: [value | [value]] is a list of two: that is not there yet")
    if head != nil and not list?(c.ret), do: raise(ArgumentError, "#{c.f}: [value | list] is a list, and the @spec says #{Macro.to_string(c.ret)}")

    {binds, firsts} = Enum.map_reduce(binds, [], &firsts(&1, &2, c))
    {head, firsts} = firsts(head, firsts, c)

    # those within a function given to Enum
    {last, firsts} =
      case last do
        {{:., _, [{:__aliases__, _, [:Enum]}, _]} = f, m, args} ->
          {args, firsts} =
            Enum.map_reduce(args, firsts, fn
              {k, fm, a}, firsts when k in [:fn, :&] ->
                {a, firsts} = firsts(a, firsts, c)
                {{k, fm, a}, firsts}

              a, firsts ->
                {a, firsts}
            end)

          {{f, m, args}, firsts}

        e ->
          {e, firsts}
      end

    after_one = after_firsts(firsts, binds)

    for f <- firsts, Enum.any?(names(f.acc), &(&1 in after_one)),
      do: raise(ArgumentError, "#{c.f}: #{f.list} is gone through a third time, for a reduction that begins with what another one gives: that is not there yet")

    {Enum.reverse(firsts), binds, head, last}
  end

  # the names that depend on what one of the first reductions gives
  defp after_firsts(firsts, binds),
    do: Enum.reduce(binds, for(f <- firsts, do: elem(f.value, 0)), fn {:=, _, [to, e]}, known -> if(Enum.any?(names(e), &(&1 in known)), do: names(to) ++ known, else: known) end)

  defp firsts(ast, firsts, c) do
    Macro.prewalk(ast, firsts, fn n, firsts ->
      with {:reduce, [{l, _, x}, acc, fun]} when is_atom(l) and is_atom(x) <- enum(n), true <- l in c.lists do
        v = {:"hw__first#{length(firsts)}", [], nil}
        {v, [%{list: l, acc: acc, fun: fun, type: acc_type(fun, 1, nil, n, c), value: v} | firsts]}
      else
        _ -> {n, firsts}
      end
    end)
  end

  # the accumulator's type: that of the function's result, or, the reduction being what is returned, the result's
  # (Elixir's own, no @spec of the module's: as wide as what the function gives)
  defp acc_type({:&, _, [{:/, _, [{g, _, x}, 2]}]}, 1, type, _node, %{types: types}) when g in [:min, :max] and is_atom(x) and type != nil and not is_map_key(types, g), do: type

  defp acc_type({:&, _, [{:/, _, [{g, _, x}, n]}]}, lists, _type, _node, c) when is_atom(g) and is_atom(x) do
    case c.types[g] do
      {ps, ret} when length(ps) == n and n == lists + 1 -> ret
      nil -> raise ArgumentError, "#{c.f}: #{g} has no @spec of EHLS's types"
      _ -> raise ArgumentError, "#{c.f}: #{g}/#{n} takes #{lists} element(s) and the accumulator"
    end
  end

  defp acc_type({:fn, [of_pair: f], _}, 2, type, node, c), do: acc_type({:&, [], [{:/, [], [{f, [], nil}, 2]}]}, 1, type, node, c)

  defp acc_type(_fun, _lists, nil, node, c),
    do: raise(ArgumentError, "#{c.f}: how wide the accumulator of #{Macro.to_string(node)} is, is not known: give it a function with a @spec, &f/#{2}")

  defp acc_type(_fun, _lists, type, _node, _c), do: type

  defp list!({v, _, x} = var, c) when is_atom(v) and is_atom(x), do: if(v in c.lists, do: v, else: not_yet(var, c))
  defp list!(other, c), do: not_yet(other, c)

  defp count!(n, _flow, _c) when is_integer(n) and n >= 1, do: n

  defp count!({:length, _, [l]} = e, flow, c) do
    case list!(l, c) do
      ^flow -> raise ArgumentError, "#{c.f}: #{Macro.to_string(e)}: the length of a list that flows is known only at its end"
      _ -> :kept
    end
  end

  defp count!(e, _flow, c), do: raise(ArgumentError, "#{c.f}: Enum.chunk_every(list, n): n is an integer or length(another list), got #{Macro.to_string(e)}")

  defp one_argument({:fn, _, [{:->, _, [[{v, _, x}], body]}]}, _c) when is_atom(v) and is_atom(x), do: {v, body}
  defp one_argument(fun, c), do: raise(ArgumentError, "#{c.f}: Enum.map of the parts takes fn part -> ... end, got #{Macro.to_string(fun)}")

  # the flowing list is gone through once
  defp once!(body, flow, c) do
    n = body |> Macro.prewalk(0, fn {^flow, _, x} = v, n when is_atom(x) -> {v, n + 1}; v, n -> {v, n} end) |> elem(1)

    if n > 1 do
      raise ArgumentError, "#{c.f}: #{flow} is read #{n} times: a list the circuit goes through element by element is read once" <>
                             if(length(c.lists) == 1, do: " (reading it again after its end is not there yet)", else: "")
    end
  end

  # ---- the definition made

  defp make(gname, concat?, plan, kept, c, at, head) do
    [x, a, b, some, last, which, pos, len, acc, new, mem, k, start, known] =
      for(v <- ~w(x a b some last which pos len acc new kept k start known)a, do: {:"hw__#{v}", [], nil})

    pairs? = is_list(plan.flow)
    again? = plan.firsts != [] and kept == nil

    {flow_t, flow_n} =
      if pairs? do
        [{ta, na}, {tb, nb}] = for l <- c.lists, do: element(c.params[l])
        {{:{}, [], [ta, tb]}, if(na && nb, do: min(na, nb), else: na || nb)}
      else
        element(c.params[flow(plan, c, kept)])
      end

    # an element with the values beside it
    beside = fn e, of -> List.foldr(c.values, e, fn v, e -> {:{}, [], [of.(v), e]} end) end
    pattern = &beside.(&1, fn {v, _} -> v end)
    pattern_t = &beside.(&1, fn {_, t} -> t end)
    x = if kept, do: b, else: x
    # what a function of the elements in step takes: a of the first argument, b of the second, in the order written
    of = fn l -> if(l == hd(c.lists), do: a, else: b) end
    xs = if pairs?, do: Enum.map(plan.flow, of), else: [x]
    x = if pairs?, do: {:{}, [], [a, b]}, else: x
    out_t = with {t, _} <- element(c.ret), do: t, else: (nil -> c.ret)
    token = fn y -> if concat?, do: y, else: {:{}, [], [y, some, last]} end
    token_t = if not list?(c.ret) or concat?, do: out_t, else: {:{}, [], [out_t, u(1), u(1)]}
    element_t = {:{}, [], [flow_t, u(1), u(1)]}

    cond do
      # the first element of each part is kept, and nothing comes out for it. A list does not end with one (hw__whole; without its ends no matter)
      Map.has_key?(plan, :split) ->
        if kept != nil or again? or plan.head != nil, do: raise(ArgumentError, "#{c.f}: Enum.flat_map(fn [first | rest] -> ... end) in a function that reduces a list too, or gives a value before it, is not there yet")
        first = {:hw__first, [], nil}
        end_ = plan.chunk - 1
        xs = if plan.counted, do: [{x, quote(do: unsigned(unquote(pos) - 1, unquote(bits(end_))))}], else: xs
        {stmts, e} = call(plan.each, xs, "each")
        next = {quote(do: if(unquote(last) == 1 or unquote(pos) == unquote(end_), do: 0, else: unquote(pos) + 1)), quote(do: if(unquote(pos) == 0, do: unquote(x), else: unquote(first)))}
        # (for a part's first one nothing of it is computed: there is no `first` yet)
        {rest?, y} = {{:hw__rest, [], nil}, {:hw__element, [], nil}}
        stmts = plan.binds ++ [quote(do: unquote(rest?) = if(unquote(pos) != 0 and unquote(some) == 1, do: 1, else: 0)), quote(do: unquote(y) = if(unquote(rest?) == 1, do: unquote(block([{:=, [], [plan.split, first]}] ++ stmts ++ [e])), else: unquote(zero(out_t))))]

        out =
          if concat?,
            do: quote(do: if(unquote(rest?) == 1, do: [unquote(y)], else: [])),
            else: quote(do: if(unquote(rest?) == 1 or unquote(last) == 1, do: [{unquote(y), unquote(rest?), unquote(last)}], else: []))

        note(c.module, gname, [0, nil, flow_n], c)
        st_t = {u(bits(end_)), flow_t}
        params = [{pattern.({:{}, [], [x, some, last]}), pattern_t.(element_t)}, {{pos, first}, st_t}]
        def = definition(gname, params, {{:list, [], [token_t, 1]}, st_t}, block(stmts ++ [{out, next}]), at, head, c.module)
        {{:transform, [], [{0, zero(flow_t)}, {:&, [], [{:/, [], [{gname, [], nil}, 2]}]}, [hw__memory: []]]}, def, quoted(def)}

      # each element by itself: no state
      plan.reduce == nil and kept == nil and not concat? and not again? and plan.head == nil ->
        {stmts, y} = call(plan.each, xs, "each")
        body = block(plan.binds ++ stmts ++ [token.(y)])
        def = definition(gname, [{pattern.({:{}, [], [x, some, last]}), pattern_t.(element_t)}], token_t, body, at, head, c.module)
        note(c.module, gname, [0, nil, flow_n], c)
        {{:map, [], [{:&, [], [{:/, [], [{gname, [], nil}, 1]}]}]}, def, quoted(def)}

      true ->
        {kept_t, n} = if kept, do: element(c.params[kept]), else: {nil, 1}
        size = pow2(n)
        index_bits = bits(size - 1)
        zips? = plan.reduce != nil and length(plan.reduce.lists) == 2 and not pairs?

        # the place in the part, or in the kept list: the bits it needs
        pos_bits =
          case plan.chunk do
            :kept -> index_bits
            m when is_integer(m) -> max(bits(m - 1), index_bits)
            nil when zips? -> bits(n)
            nil -> index_bits
          end

        pos? = kept != nil or plan.chunk != nil
        # (within the kept list when the parts are as long as it)
        guard? = zips? and plan.chunk != :kept
        index = if pos_bits > index_bits, do: quote(do: unsigned(unquote(pos), unquote(index_bits))), else: pos

        value = fn e -> Macro.prewalk(e, fn
          {:length, _, [{^kept, _, z}]} when is_atom(z) -> len
          {:hw__acc, _, nil} -> new
          e -> e
        end) end

        # an accumulator that begins with what is known only once its list is there (a value beside it): put in with the first element
        late? = fn acc -> acc != nil and kept == nil and names(acc) != [] end
        begins = fn acc, v, now -> quote(do: unquote(now) = if(unquote(start) == 1, do: unquote(acc), else: unquote(v))) end

        # the reductions before: each with its accumulator, which has its value once the list was there
        firsts =
          for {f, i} <- Enum.with_index(plan.firsts) do
            v = {:"hw__first_acc#{i}", [], nil}
            late = names(f.acc) != []
            now = if late, do: {:"hw__first_now#{i}", [], nil}, else: v
            {stmts, e} = call(f.fun, [if(kept, do: a, else: x), now], "first#{i}")
            new = quote(do: unquote(f.value) = if(unquote(which) == 0 and unquote(some) == 1, do: unquote(e), else: unquote(now)))
            # (the second time through the value stands: its list has begun before)
            begin = if late, do: [quote(do: unquote(now) = if(unquote(which) == 0 and unquote(start) == 1, do: unquote(f.acc), else: unquote(v)))], else: []
            zero = if late, do: zero(f.type), else: f.acc
            %{value: f.value, stmts: begin ++ stmts ++ [new], late: late, state: {v, f.type, zero, quote(do: if(unquote(last) == 1, do: unquote(zero), else: unquote(v))), f.value}}
          end

        # the kept list's length after an element of it
        next_len = quote(do: if(unquote(last) == 1, do: unquote(pos) + unquote(some), else: unquote(len)))
        # what the rest is computed with: a length named there is the new one with the kept list's last element, for the
        # accumulator that begins with it
        binds = Macro.prewalk(plan.binds, fn e -> if(value.(e) == len, do: known, else: e) end)
        known? = binds != plan.binds
        before = if(known?, do: [quote(do: unquote(known) = if(unquote(which) == 0, do: unquote(next_len), else: unquote(len)))], else: []) ++
                   ordered(firsts, Enum.map(binds, value))

        {acc0, acc_t, compute, y} =
          if plan.reduce do
            r = plan.reduce
            args = if pairs?, do: Enum.map(r.lists, of), else: for(l <- r.lists, do: if(l == kept, do: k, else: x))
            late = not again? and late?.(r.acc)
            now = if late, do: {:hw__now, [], nil}, else: acc
            {stmts, e} = call(value.(r.fun), args ++ [now], "step")
            stmts = if late, do: [begins.(value.(r.acc), acc, now) | stmts], else: stmts
            some? = quote(do: unquote(some) == 1)
            some? = if guard?, do: quote(do: unquote(some?) and unquote(pos) < unquote(len)), else: some?
            read = if zips?, do: [quote(do: unquote(k) = elem(unquote(mem), unquote(index)))], else: []
            {value.(r.acc), r.type, read ++ stmts ++ [quote(do: unquote(new) = if(unquote(some?), do: unquote(e), else: unquote(now)))], value.(plan.value)}
          else
            {stmts, e} = call(value.(plan.each), xs, "each")
            {nil, nil, stmts, e}
          end

        compute = before ++ compute

        # the part ends with this element
        ends =
          case plan.chunk do
            nil -> quote(do: unquote(last) == 1)
            :kept -> quote(do: unquote(last) == 1 or unquote(pos) + 1 == unquote(len))
            m -> quote(do: unquote(last) == 1 or unquote(pos) == unquote(m - 1))
          end

        single? = Map.get(plan, :single, false)
        # a last part shorter than the others gives nothing: the end of the list comes without an element then (hw__whole)
        full =
          if Map.get(plan, :whole_only?, false) do
            if plan.head != nil, do: raise(ArgumentError, "#{c.f}: Enum.chunk_every(list, n, n, :discard) in a function that gives a value before its list is not there yet")
            of_part = if plan.chunk == :kept, do: quote(do: unquote(pos) + 1 == unquote(len)), else: quote(do: unquote(pos) == unquote(plan.chunk - 1))
            quote(do: unquote(some) == 1 and unquote(of_part))
          end

        gives =
          cond do
            single? -> ends
            full != nil and concat? -> full
            plan.reduce == nil and (concat? or plan.head != nil) -> quote(do: unquote(some) == 1)
            plan.reduce == nil -> true
            concat? or plan.head != nil -> quote(do: (unquote(ends)) and unquote(some) == 1)
            true -> ends
          end

        y =
          cond do
            single? and not concat? -> {:{}, [], [y, 1, 1]}
            full != nil and not concat? -> {:{}, [], [y, quote(do: if(unquote(full), do: 1, else: 0)), last]}
            list?(c.ret) -> token.(y)
            true -> y
          end

        out = if gives == true, do: [y], else: quote(do: if(unquote(gives), do: [unquote(y)], else: []))
        # [h | list]: h with the last element of the first time through, or together with the first element
        first = if plan.head != nil, do: if(concat?, do: value.(plan.head), else: {:{}, [], [value.(plan.head), 1, quote(do: 1 - unquote(some))]})
        head? = first != nil and not again?
        late_acc? = plan.reduce != nil and not again? and late?.(plan.reduce.acc)
        start? = head? or late_acc? or Enum.any?(firsts, & &1.late)

        out =
          if head?,
            do: quote(do: if(unquote(start) == 1, do: if(unquote(gives), do: [unquote(first), unquote(y)], else: [unquote(first)]), else: unquote(out))),
            else: out

        early = if first != nil, do: quote(do: if(unquote(last) == 1, do: [unquote(first)], else: [])), else: []

        next_pos =
          cond do
            plan.chunk != nil -> quote(do: if(unquote(ends), do: 0, else: unquote(pos) + 1))
            guard? -> quote(do: if(unquote(last) == 1, do: 0, else: if(unquote(pos) < unquote(len), do: unquote(pos) + 1, else: unquote(pos))))
            true -> 0
          end

        # an accumulator that begins with the kept list's length
        first_acc = Macro.postwalk(acc0, fn e -> if(e == len, do: next_len, else: e) end)
        next_acc = quote(do: if(unquote(ends), do: unquote(acc0), else: unquote(new)))

        # the state's values, of those there are: {variable, type, from the start, after an element of the flowing list,
        # after one of the kept list}
        state =
          Enum.filter(
            [
              pos? && {pos, u(pos_bits), 0, next_pos, if(again?, do: pos, else: quote(do: if(unquote(last) == 1, do: 0, else: unquote(pos) + 1)))},
              kept && {len, u(bits(n)), 0, len, next_len},
              plan.reduce && {acc, acc_t, if(kept || again? || late_acc?, do: zero(acc_t), else: acc0), next_acc, first_acc},
              kept && {mem, {:tuple, [], [kept_t, size]}, quote(do: Tuple.duplicate(unquote(zero(kept_t)), unquote(size))), mem, quote(do: put_elem(unquote(mem), unquote(index), unquote(a)))},
              start? && {start, u(1), 1, last, last},
              # (a state there must be)
              kept == nil && plan.reduce == nil && not again? && not start? && {pos, u(1), 0, 0, 0}
            ],
            & &1
          ) ++ Enum.map(firsts, & &1.state)

        tuple = fn vs -> {:{}, [], vs} end
        st = tuple.(for {v, _, _, _, _} <- state, do: v)
        st_t = tuple.(for {_, t, _, _, _} <- state, do: t)
        flowing = {out, tuple.(for {_, _, _, s, _} <- state, do: s)}
        {st, st_t, flowing, init} =
          case state do
            [{v, t, i, s, _}] -> {v, t, {out, s}, i}
            _ -> {st, st_t, flowing, tuple.(for {_, _, i, _, _} <- state, do: i)}
          end

        {params, body} =
          cond do
            again? ->
              taking = {early, if(match?([_], state), do: state |> hd() |> elem(4), else: tuple.(for {_, _, _, _, s} <- state, do: s))}
              pick = quote(do: if(unquote(which) == 0, do: unquote(taking), else: unquote(flowing)))
              {[{pattern.(tuple.([which, x, some, last])), pattern_t.(tuple.([u(1), flow_t, u(1), u(1)]))}], block(compute ++ [pick])}

            kept ->
            taking = {[], tuple.(for {_, _, _, _, s} <- state, do: s)}
            pick = quote(do: if(unquote(which) == 0, do: unquote(taking), else: unquote(flowing)))
            {[{pattern.(tuple.([which, a, b, some, last])), pattern_t.(tuple.([u(1), kept_t, flow_t, u(1), u(1)]))}], block(compute ++ [pick])}

            true ->
              {[{pattern.(tuple.([x, some, last])), pattern_t.(element_t)}], block(compute ++ [flowing])}
          end

        # (the lists its check on the host gives it: legal/2)
        note(c.module, gname, [if(plan.chunk == :kept, do: 1, else: 0), if(kept, do: n), if(again?, do: -flow_n, else: flow_n)], c)
        def = definition(gname, params ++ [{st, st_t}], {{:list, [], [token_t, if(head?, do: 2, else: 1)]}, st_t}, body, at, head, c.module)
        opts = [[hw__memory: if(kept, do: [:hw__kept], else: [])]]
        {{:transform, [], [init, {:&, [], [{:/, [], [{gname, [], nil}, 2]}]} | opts]}, def, quoted(def)}
    end
  end

  # ---- a list as the accumulator

  # list |> Enum.chunk_every(size) |> Enum.zip_reduce(ps, List.duplicate(v, size), fn row, p, sums -> Enum.zip_with(row, sums, f) end), and
  # Enum.map of it: what there is of it, nil for another expression
  defp into_list(body, c) do
    {over, each} = with({:map, [inner, fun]} <- enum(body), true <- duplicate(inner) != nil, do: {inner, fun}, else: (_ -> {body, nil}))

    with {value, count} <- duplicate(over) do
      {:zip_reduce, [a, b, _, fun]} = enum(over)
      said = "#{c.f}: a reduction whose accumulator is a list: list |> Enum.chunk_every(size) |> Enum.zip_reduce(others, List.duplicate(value, size), fn part, other, sums -> Enum.zip_with(part, sums, f) end)"

      {l, size, p, at} =
        case {enum(a), enum(b)} do
          {{:chunk_every, [l, n]}, nil} -> {list!(l, c), n, list!(b, c), 0}
          {nil, {:chunk_every, [l, n]}} -> {list!(l, c), n, list!(a, c), 1}
          _ -> raise ArgumentError, said <> "; got #{Macro.to_string(over)}"
        end

      if l == p, do: two!(l, p, over, c)
      unless list?(c.ret), do: raise(ArgumentError, "#{c.f}: this gives a list, and the @spec says #{Macro.to_string(c.ret)}")
      if Macro.to_string(size) != Macro.to_string(count), do: raise(ArgumentError, said <> ": the parts and the accumulator are of one size, got #{Macro.to_string(size)} and #{Macro.to_string(count)}")
      {size, bits} = size!(size, c)

      with {:fn, fm, [{:->, am, [[_, _, {sums, _, x}] = params, body]}]} when is_atom(sums) and is_atom(x) <- fun,
           {row, _, y} when is_atom(row) and is_atom(y) <- Enum.at(params, at),
           {stmts, last} <- with({:__block__, _, es} <- body, do: {Enum.drop(es, -1), List.last(es)}, else: (e -> {[], e})),
           {:zip_with, [{u, _, _} = one, {v, _, _} = two, g]} when {u, v} in [{row, sums}, {sums, row}] <- enum(last),
           [] <- Enum.filter(names([g | stmts]), &(&1 in [row, sums])) do
        {inner, e} = call(g, [one, two], "place")
        %{flow: l, other: p, size: size, bits: bits, value: value, each: each, at: at, names: names([value | stmts] ++ [g]),
          fun: {:fn, fm, [{:->, am, [params, block(stmts ++ inner ++ [e])]}]}, type: place_type(e, each, c)}
      else
        _ -> raise ArgumentError, said <> ", the function's last expression Enum.zip_with of the part and the accumulator; got #{Macro.to_string(fun)}"
      end
    end
  end

  # {v, n} of a zip_reduce that begins with List.duplicate(v, n)
  defp duplicate(e) do
    with {:zip_reduce, [_, _, {{:., _, [list, :duplicate]}, _, [v, n]}, _]} <- enum(e), List <- (with({:__aliases__, _, as} <- list, do: Module.concat(as))), do: {v, n}, else: (_ -> nil)
  end

  # the size and the bits of a place: a number, or a value beside the lists, whose type says how many places there are
  defp size!(n, _c) when is_integer(n) and n >= 1, do: {n, bits(n - 1)}

  defp size!({v, _, x} = e, c) when is_atom(v) and is_atom(x) do
    with {_, {t, _, _}} <- Enum.find(c.values, &match?({{^v, _, _}, _}, &1)),
         "u" <> digits <- Atom.to_string(t),
         {bits, ""} <- Integer.parse(digits) do
      if bits > 16, do: raise(ArgumentError, "#{c.f}: #{v} is a u#{bits}, and the circuit keeps a list of as many places as #{v} may say: write how large it gets, u9 for up to 511")
      {v, bits}
    else
      _ -> size!(nil, Map.put(c, :got, Macro.to_string(e)))
    end
  end

  defp size!(e, c), do: raise(ArgumentError, "#{c.f}: the size of a list that is an accumulator is an integer or an argument of a type uN, got #{c[:got] || Macro.to_string(e)}")

  # how wide a place is: what the function that computes it gives; without one after it, an element of the result
  defp place_type({g, _, args}, _each, %{types: types}) when is_atom(g) and is_list(args) and is_map_key(types, g), do: elem(types[g], 1)
  defp place_type(_e, nil, c), do: elem(element(c.ret), 0)

  defp place_type(e, _each, c),
    do: raise(ArgumentError, "#{c.f}: how wide the elements of the accumulator are is not known: let a function with a @spec give them, got #{Macro.to_string(e)}")

  defp rows_token(ta, tb, size_t, bits) do
    bit = u(1)
    [bit] ++ List.wrap(size_t) ++ [ta, tb, bit, bit, bit, u(bits), bit, bit]
  end

  defp rows_step(params, rows, {firsts, binds, before}, c, at, head) do
    if before != nil, do: raise(ArgumentError, "#{c.f}: [value | list] of a list that was an accumulator is not there yet")
    known = after_firsts(firsts, binds)
    bound = for {:=, _, [to, _]} <- binds, v <- names(to), do: v

    if v = Enum.find([rows.size, rows.flow, rows.other], &(&1 in bound)),
      do: raise(ArgumentError, "#{c.f}: #{v} is bound again before the reduction, and the circuit takes the parts by the argument: give #{c.f} the value to use")

    if v = Enum.find(rows.names, &(&1 in known)),
      do: raise(ArgumentError, "#{c.f}: #{if String.starts_with?("#{v}", "hw__"), do: "a reduction", else: v} is known only at the lists' end, and the accumulator's elements are computed before: use it in an Enum.map after them")

    c = %{c | values: Enum.reject(c.values, fn {v, _} -> match?({name, _, x} when is_atom(x) and name == rows.size, v) end)}

    %{name: c.f, params: params, gives_list?: true, flow: nil, kept: nil, kept_at: nil, pairs: nil, again: false, rows: rows,
      make: &make_rows(&1, &2, rows, firsts, binds, c, at, head)}
  end

  defp make_rows(gname, concat?, rows, firsts, binds, c, at, head) do
    [which, x, p, some_x, some_p, row, place, first, last, acc, sum, mem, start] =
      for(v <- ~w(which x p some_x some_p row place first last acc sum kept start)a, do: {:"hw__#{v}", [], nil})

    [{tx, _}, {tp, _}] = for l <- [rows.flow, rows.other], do: element(c.params[l])
    size_t = if is_atom(rows.size), do: c.params[rows.size]
    {out_t, _} = element(c.ret)
    beside = fn e, of -> List.foldr(c.values, e, fn v, e -> {:{}, [], [of.(v), e]} end) end

    # the reductions of either list, as its elements come
    firsts =
      for {f, i} <- Enum.with_index(firsts) do
        [v, now] = for n <- ~w(acc now), do: {:"hw__first_#{n}#{i}", [], nil}
        {e, some} = if f.list == rows.flow, do: {x, some_x}, else: {p, some_p}
        late = names(f.acc) != []
        {stmts, new} = call(f.fun, [e, now], "first#{i}")
        begin = if late, do: quote(do: unquote(now) = if(unquote(start) == 1, do: unquote(f.acc), else: unquote(v))), else: {:=, [], [now, v]}
        zero = if late, do: zero(f.type), else: f.acc

        %{value: f.value, late: late, stmts: [begin] ++ stmts ++ [quote(do: unquote(f.value) = if(unquote(some) == 1, do: unquote(new), else: unquote(now)))],
          state: {v, f.type, zero, quote(do: if(unquote(last) == 1, do: unquote(zero), else: unquote(f.value)))}}
      end

    args = if rows.at == 0, do: [x, p, acc], else: [p, x, acc]
    {stmts, e} = call(rows.fun, args, "step")
    {after_it, y} = if rows.each, do: call(rows.each, [acc], "each"), else: {[], acc}
    y = if concat?, do: y, else: {:{}, [], [y, 1, last]}
    start? = Enum.any?(firsts, & &1.late)

    state =
      [{mem, {:tuple, [], [rows.type, Bitwise.bsl(1, rows.bits)]}, quote(do: Tuple.duplicate(unquote(zero(rows.type)), unquote(Bitwise.bsl(1, rows.bits)))),
        quote(do: put_elem(unquote(mem), unquote(place), unquote(sum)))},
       # (a state beside the memory there must be)
       if(start? or firsts == [], do: {start, u(1), 1, last})] ++ Enum.map(firsts, & &1.state)

    state = Enum.filter(state, & &1)
    tuple = fn vs -> {:{}, [], vs} end
    [vars, types, zeros, next] = for i <- 0..3, do: tuple.(for s <- state, do: elem(s, i))
    # (the memory written in a part only)
    {:{}, _, [_ | rest]} = next
    asked = quote(do: if(unquote(which) == 1, do: [unquote(y)], else: []))

    body =
      ordered(firsts, binds) ++
        [quote(do: unquote(acc) = if(unquote(first) == 1, do: unquote(rows.value), else: elem(unquote(mem), unquote(place))))] ++
        stmts ++ [{:=, [], [sum, e]}] ++ after_it ++
        [quote(do: if(unquote(row) == 1, do: unquote({[], next}), else: unquote({asked, tuple.([mem | rest])})))]

    size = if size_t, do: [{rows.size, [], nil}], else: []
    token = tuple.([which] ++ size ++ [x, p, some_x, some_p, row, place, first, last])
    token_t = tuple.(rows_token(tx, tp, size_t, rows.bits))
    out_t = if concat?, do: out_t, else: tuple.([out_t, u(1), u(1)])
    # (not every function reads all of them)
    read = names(body)
    taken = &Macro.prewalk(&1, fn {v, m, x} = e when is_atom(v) and is_atom(x) -> if(v == :_ or v in read, do: e, else: {:"_#{v}", m, x}); e -> e end)
    params = [{taken.(beside.(token, &elem(&1, 0))), beside.(token_t, &elem(&1, 1))}, {taken.(vars), types}]
    note(c.module, gname, ["rows", c.values |> Enum.map(&words(elem(&1, 1))) |> Enum.sum(), words(tx), words(tp), if(size_t, do: nil, else: rows.size), rows.bits])
    def = definition(gname, params, {{:list, [], [out_t, 1]}, types}, block(body), at, head, c.module)
    {{:transform, [], [zeros, {:&, [], [{:/, [], [{gname, [], nil}, 2]}]}, [hw__memory: [:hw__kept]]]}, def, quoted(def)}
  end

  defp flow(%{flow: :hw__row}, c, kept), do: hd(c.lists -- [kept])
  defp flow(%{flow: f}, _c, _kept), do: f

  defp definition(gname, params, ret, body, at, head, module) do
    mark = if(head, do: EHLS.Definition.mark(head), else: %{attrs: [], specs: 1}) |> Map.merge(%{made: true, module: module})
    {{:"::", [ehls_def: mark], [{gname, [], for({v, t} <- params, do: {:"::", [], [v, t]})}, ret]}, [do: body], at}
  end

  defp quoted({{:"::", _, [{gname, _, params}, _]}, [do: body], _}) do
    body = Macro.prewalk(body, fn {:hw__within, _, args} -> quote(do: elem({unquote_splicing(args)}, 0)); e -> e end)
    args = for {:"::", _, [v, _]} <- params, do: v

    quote generated: true do
      @doc false
      def unquote(gname)(unquote_splicing(args)) do
        # (not every function reads all of them)
        _ = {unquote_splicing(for v <- names(args), not String.starts_with?(Atom.to_string(v), "_"), do: {v, [], nil})}
        unquote(body)
      end
    end
  end

  # the variables an expression names
  defp names(e) do
    e
    |> Macro.prewalk([], fn
      {:length, _, [_]}, vs -> {nil, vs}
      {:/, _, [{g, _, x}, n]}, vs when is_atom(g) and is_atom(x) and is_integer(n) -> {nil, vs}
      {v, _, x} = e, vs when is_atom(v) and is_atom(x) -> {e, [v | vs]}
      e, vs -> {e, vs}
    end)
    |> elem(1)
  end

  # the statements before the last expression: a reduction as late as its value is asked for, after what it begins with
  defp ordered(firsts, binds) do
    {stmts, left} =
      Enum.flat_map_reduce(binds, firsts, fn {:=, _, [_, e]} = bind, left ->
        n = left |> Enum.with_index(1) |> Enum.reduce(0, fn {f, i}, n -> if(elem(f.value, 0) in names(e), do: i, else: n) end)
        {now, left} = Enum.split(left, n)
        {Enum.flat_map(now, & &1.stmts) ++ [bind], left}
      end)

    stmts ++ Enum.flat_map(left, & &1.stmts)
  end

  # @hw_list_steps: the functions made, the shortest and longest length of the list kept, the longest of the one that flows; with values
  # beside the elements, how many words these are
  defp note(module, gname, bounds, c) do
    bounds = if c.values == [], do: bounds, else: bounds ++ [c.values |> Enum.map(fn {_, t} -> words(t) end) |> Enum.sum()]
    note(module, gname, bounds)
  end

  defp words({:{}, _, ts}), do: ts |> Enum.map(&words/1) |> Enum.sum()
  defp words({a, b}), do: words(a) + words(b)
  defp words({:tuple, _, [t, n]}), do: n * words(t)
  defp words(_), do: 1

  defp note(module, gname, bounds),
    do: Module.put_attribute(module, :hw_list_steps, Map.put(Module.get_attribute(module, :hw_list_steps) || %{}, gname, bounds))

  # whether a stage's function gives a list's elements, {x, some, last}, one after the other
  def gives_list?(module, name) do
    k = Atom.to_string(name)
    Enum.any?(Module.get_attribute(module, :hw_list_givers) || [], &(k == "#{&1}" or String.starts_with?(k, "#{&1}__")))
  end

  # .. a list of one, [x]
  def gives_one?(module, name) do
    k = Atom.to_string(name)
    Enum.any?(Module.get_attribute(module, :hw_lists_of_one) || [], &(k == "#{&1}" or String.starts_with?(k, "#{&1}__m_")))
  end

  # what a kernel's .sig says of it ("lists"), nil for one that is none; f__list__m_hw__kept is f__list
  def bounds(module, kernel) do
    k = Atom.to_string(kernel)
    Enum.find_value(Module.get_attribute(module, :hw_list_steps) || %{}, fn {g, b} -> if(k == "#{g}" or String.starts_with?(k, "#{g}__m_"), do: b) end)
  end

  @doc false
  # Random elements (each its values, [x.., some, last] or [which, a.., b.., some, last]) as lists follow each other in a
  # circuit: some, last and which made so. bounds: [shortest, longest] of the kept list (nil: there is one list), the longest of the flowing one or nil;
  # -n: a list of up to n, each of them twice, [which, x.., some, last]
  # A fourth bound: so many words before these are a value for the list, the same with each of its elements
  # ["rows", ..]: what hw__rows gives of lists of these: the words of the values beside it, of an element of each list, the size where it is a number, the
  # bits of a place
  # ["times", ..]: what hw__times gives, [values.., i, some, last]: the words of the values, and the function that says how many (`module`'s, of one
  # value or two; `arg`: the type of an element, as in a .sig)
  def legal(elements, bounds, module, arg)

  def legal(elements, ["times", beside, times, arity], module, [value_t | _]) do
    Stream.unfold(elements, fn
      [] ->
        nil

      [e | rest] ->
        v = Enum.take(e, beside)
        value = EHLS.Definition.value(v, value_t)
        {_, n} = apply(module, String.to_existing_atom(times), if(arity == 1, do: [value], else: Tuple.to_list(value)))
        # (of a long one its beginning and its end)
        numbers = if n > 12, do: Enum.concat(0..7, (n - 3)..(n - 1)), else: Enum.to_list(0..(n - 1)//1)
        {if(n == 0, do: [v ++ [0, 0, 1]], else: for(i <- numbers, do: v ++ [i, 1, if(i == n - 1, do: 1, else: 0)])), rest}
    end)
    |> Stream.concat()
    |> Enum.take(length(elements))
  end

  def legal(elements, bounds, _module, _arg), do: legal(elements, bounds)

  def legal(elements, ["rows", beside, kx, kp, size, bits]) do
    Stream.unfold(elements, fn
      [] ->
        nil

      [e | _] = es ->
        n = size || min(:rand.uniform(if(:rand.uniform(6) == 1, do: 40, else: 6)), Bitwise.bsl(1, bits) - 1)
        rows = :rand.uniform(6) - 1
        {count_x, count_p} = {max(rows * n - if(:rand.uniform(3) == 1, do: :rand.uniform(n) - 1, else: 0), 0), max(rows + :rand.uniform(5) - 3, 0)}
        words = fn i -> Enum.at(es, rem(i, length(es))) |> Enum.drop(beside + if(size, do: 1, else: 2)) end
        list = fn count, from, k -> if(count == 0, do: [{words.(0) |> Enum.slice(from, k), 0, 1}], else: for(i <- 0..(count - 1), do: {words.(i) |> Enum.slice(from, k), 1, if(i == count - 1, do: 1, else: 0)})) end
        {out, _, _, _, _} = EHLS.CpuInstance.rows(nil, list.(count_x, 0, kx), list.(count_p, kx, kp), if(size, do: [], else: [n]), size, List.duplicate(0, kx), List.duplicate(0, kp))
        made = for t <- out, do: Enum.take(e, beside) ++ List.flatten(Tuple.to_list(t))
        {made, Enum.drop(es, length(made))}
    end)
    |> Enum.concat()
    |> Enum.take(length(elements))
  end

  def legal(elements, [low, high, n, beside]) do
    twice? = high != nil or (n != nil and n < 0)
    {values, elements} = elements |> Enum.map(&Enum.split(&1, beside)) |> Enum.unzip()

    legal(elements, [low, high, n])
    |> Enum.map_reduce(values, fn e, [v | rest] ->
      ends? = List.last(e) == 1 and (not twice? or hd(e) == 1)
      {v ++ e, if(ends?, do: rest ++ [v], else: [v | rest])}
    end)
    |> elem(0)
  end

  def legal(elements, [_, nil, n]) when is_integer(n) and n < 0 do
    Stream.unfold(elements, fn
      [] -> nil
      es -> Enum.split(es, if(:rand.uniform(4) == 1, do: -n, else: :rand.uniform(min(-n, 40) + 1) - 1) |> max(1))
    end)
    |> Enum.flat_map(fn es ->
      # (an empty list now and then)
      some = if match?([_], es) and :rand.uniform(2) == 1, do: 0, else: 1
      list = for {[_ | e], i} <- Enum.with_index(es, 1), do: Enum.drop(e, -2) ++ [some, if(i == length(es), do: 1, else: 0)]
      for which <- 0..1, e <- list, do: [which | e]
    end)
    |> Enum.take(length(elements))
  end

  def legal(elements, bounds), do: legal(elements, bounds, 0, nil, [])

  defp legal([], _bounds, _which, _left, acc), do: Enum.reverse(acc)

  defp legal(es, [low, high, most] = bounds, which, nil, acc) do
    n =
      case {which, :rand.uniform(4)} do
        {0, 1} when high != nil -> high
        {0, _} when high != nil -> low + :rand.uniform(high - low + 1) - 1
        {_, 1} -> :rand.uniform(3) - 1
        _ -> :rand.uniform(3 * (high || 5))
      end

    n = if most != nil and (which == 1 or high == nil), do: min(n, most), else: n
    legal(es, bounds, which, n, acc)
  end

  defp legal([e | es], [_, high, _] = bounds, which, left, acc) do
    values = Enum.drop(e, -2) ++ [min(left, 1), if(left <= 1, do: 1, else: 0)]
    values = if high, do: [which | tl(values)], else: values
    if left <= 1,
      do: legal(es, bounds, if(high, do: 1 - which, else: 0), nil, [values | acc]),
      else: legal(es, bounds, which, left - 1, [values | acc])
  end

  # {statements, expression} of a function called with these arguments: &g/n, fn a, b -> e end, &(&1 + &2). The names a
  # function written in place binds are its own (`tag`): the statements stand among those of the function around it.
  defp call({:&, _, [{:/, _, [{g, _, x}, n]}]}, args, _tag) when is_atom(g) and is_atom(x) and n == length(args), do: {[], {g, [], args}}

  defp call({:&, _, [e]}, args, _tag),
    do: {[], Macro.prewalk(e, fn {:&, _, [i]} when is_integer(i) -> Enum.at(args, i - 1); n -> n end)}

  defp call({:fn, _, [{:->, _, [params, body]}]}, args, tag) when length(params) == length(args) do
    own = Enum.reduce(params, %{}, &bound(&1, &2, tag))
    binds = for {p, a} <- Enum.zip(params, args), do: {:=, [], [renamed(p, own), a]}
    es = with {:__block__, _, es} <- body, do: es, else: (e -> [e])

    {es, _} =
      Enum.map_reduce(es, own, fn
        {:=, m, [to, e]}, own ->
          e = renamed(e, own)
          own = bound(to, own, tag)
          {{:=, m, [renamed(to, own), e]}, own}

        e, own ->
          {renamed(e, own), own}
      end)

    {binds ++ Enum.drop(es, -1), List.last(es)}
  end

  defp call(fun, args, _tag), do: raise(ArgumentError, "a function of #{length(args)} argument(s), one clause, expected: got #{Macro.to_string(fun)}")

  # the names a pattern binds, each with what it is called among the statements
  defp bound(pattern, own, tag) do
    pattern
    |> Macro.prewalk(own, fn
      {v, _, x} = e, own when is_atom(v) and is_atom(x) and v != :_ -> {e, Map.put(own, v, :"hw__#{tag}_#{v}")}
      e, own -> {e, own}
    end)
    |> elem(1)
  end

  defp renamed(e, own) do
    Macro.prewalk(e, fn
      # (a function's name, not a variable: marked as one for the walk)
      {:/, m, [{g, gm, x}, n]} when is_atom(g) and is_atom(x) and is_integer(n) -> {:/, m, [{g, [{:hw__name, true} | gm], x}, n]}
      {v, m, x} = e when is_atom(v) and is_atom(x) -> if(m[:hw__name], do: e, else: {Map.get(own, v, v), m, x})
      e -> e
    end)
  end

  defp block([one]), do: one
  defp block(es), do: {:__block__, [], es}

  defp zero({a, b}), do: {:{}, [], [zero(a), zero(b)]}
  defp zero({:{}, _, ts}), do: {:{}, [], Enum.map(ts, &zero/1)}
  defp zero({:tuple, _, [t, n]}), do: {:{}, [], List.duplicate(zero(t), n)}
  defp zero(_), do: 0

  defp u(n), do: {:"u#{n}", [], nil}
  defp pow2(n), do: Bitwise.bsl(1, bits(n - 1))
  defp bits(0), do: 1
  defp bits(n), do: length(Integer.digits(n, 2))
end
