defmodule EHLS.MemoryArgs do
  @moduledoc false
  # `@spec add(memory, stream(range), stream(range), stream(range)) :: :ok`, `definstance add(mem, xs, ys, to)`: an instance that reads and writes a
  # memory it is given (EHLS.Memory). (EHLS.InstanceSpec puts `mem :: memory` in the head here.)
  #
  #     sums = zip_with(read(mem, xs), read(mem, ys), &sum/2)
  #     write(mem, to, sums)
  #
  # The circuit reaches the memory itself, by a table of its pages. So for the circuit each such argument is a name, `<module>.<instance>.<arg>`, and
  # the instance is one without it: `read(xs, name)`, `write(sums, to, name)`, what comes out how many each write wrote. The function of the module
  # (wrapper/2) puts the memory it is given under the name and calls the circuit: :ok once all is written.
  #
  # A circuit does its reads and writes at once, so a read written after a write to the same memory is refused.
  #
  # A list after writes, one element for each write, comes out once that is there.
  #
  # Steps, `each(steps, fn {x, to} -> add(mem, [x], [to]) end)`: flat_map's (EHLS.Calls), each instance's memory that of this one: their names are one in
  # the build (`same`). A step's circuit answers in any case, that it is done; the function leaves out what `[]` says is nothing (kept/3).

  # {the instances as those without memories, %{name => what wrapper/2 needs}, functions they place beside `defs`, the module's}
  def read(instances, defs, env) do
    heads = for {head, _, _, _} <- instances, {name, args} = EHLS.Pipeline.head!(head), Enum.any?(args, &memory?/1), into: %{}, do: {name, args(args)}

    {instances, infos} =
      Enum.map_reduce(instances, %{}, fn {head, opts, chain, line} = i, infos ->
        {name, args} = EHLS.Pipeline.head!(head)

        if is_map_key(heads, name) do
          EHLS.Error.compile(env.file, line, fn ->
            {chain, info} = instance(name, heads[name], chain, {heads, instances, defs}, env)
            result!(name, info.gives, env)
            {{{name, elem(head, 1), Enum.reject(args, &memory?/1)}, opts, chain, line}, Map.put(infos, name, info)}
          end)
        else
          {i, infos}
        end
      end)

    # the names of those called, and of those they call
    infos = Map.new(infos, fn {name, info} -> {name, %{info | slots: for({arg, slot} <- info.slots, do: {arg, slot, all(slot, infos, []) -- [slot]})}} end)

    for {head, _, _, line} <- instances, {name, _} = EHLS.Pipeline.head!(head), info = infos[name] do
      EHLS.Error.compile(env.file, line, fn ->
        names = for {arg, slot, more} <- info.slots, n <- [slot | more], do: {n, arg}

        for {n, [_, _ | _] = args} <- Enum.group_by(names, &elem(&1, 0), &elem(&1, 1)),
            do: raise(ArgumentError, "definstance #{name}: its steps give #{Enum.join(args, " and ")} to one argument, #{n}: a circuit has one memory there. Make another instance of the same body for the other memory")
      end)
    end

    Module.put_attribute(env.module, :hw_memory_info, infos)
    {instances, infos, for({_, %{after: {_, _} = d}} <- infos, do: after_def(d, env))}
  end

  # what the function gives is what its @spec says: :ok, or a stream, whose type is compared where the circuit is built. (The circuit of one that gives
  # :ok answers how many it wrote)
  defp result!(name, gives, env) do
    spec = EHLS.InstanceSpec.of(env.module, name)

    case {gives, spec.ret} do
      {:ok, :ok} -> EHLS.InstanceSpec.put(env.module, name, %{spec | ret: nil})
      {:ok, t} -> raise ArgumentError, "definstance #{name}: its @spec says `:: #{Macro.to_string(t)}`, and it only writes: `:: :ok`"
      {_, :ok} -> raise ArgumentError, "definstance #{name}: its @spec says `:: :ok`, and its last expression gives a stream: `:: stream(t)`"
      _ -> :ok
    end
  end

  defp all(slot, infos, seen) do
    if slot in seen do
      seen
    else
      found = for {_, i} <- infos, {^slot, theirs, more} <- i.same, do: [theirs | more]
      found |> Enum.concat() |> Enum.uniq() |> Enum.reduce([slot | seen], &all(&1, infos, &2))
    end
  end

  def memory?({:"::", _, [{v, _, c}, {:memory, _, m}]}) when is_atom(v) and is_atom(c) and (is_atom(m) or m == []), do: true
  def memory?(_), do: false

  # in the order of the head: {:memory, arg} | :stream
  defp args(args), do: for(a <- args, do: if(memory?(a), do: {:memory, a |> elem(2) |> hd() |> elem(0)}, else: :stream))

  @doc false
  # a name made here (or by EHLS.NxCircuits), none that a source may have
  def slot?(name), do: is_atom(name) and String.contains?(Atom.to_string(name), ".")
  defp slot(module, name, arg), do: :"#{inspect(module)}.#{name}.#{arg}"

  defp instance(name, args, chain, {heads, all, defs}, env, path \\ []) do
    if name in path, do: raise(ArgumentError, "definstance #{name}: it calls itself: a loop of streams")
    memories = for {:memory, m} <- args, do: m
    if memories != Enum.uniq(memories), do: raise(ArgumentError, "definstance #{name}: two of its memories have one name")
    if not Enum.member?(args, :stream), do: raise(ArgumentError, "definstance #{name}: beside its memory it takes a list: what to do for each element. What a source gives is written to the places in such a list: definstance #{name}(mem, to), do: write(mem, to, ticks(1000) |> map(&f/1) |> chunk_every(n))")

    ctx = %{name: name, args: args, heads: heads, all: all, defs: defs, env: env, path: [name | path], memories: memories, writes: [], same: [], after: nil, kept: nil}

    {inits, [last]} = chain |> exprs() |> Enum.split(-1)
    {done, ctx} = Enum.reduce(inits, {[], ctx}, &statement/2)
    {exprs, gives, wrote, ctx} = last(last, done, ctx)

    if ctx.writes != [], do: apart!(ctx.same, wrote, ctx)

    {{:__block__, [], exprs},
     %{args: args, slots: for(m <- memories, do: {m, slot(env.module, name, m)}), gives: gives, writes: wrote, same: Enum.uniq(ctx.same), after: ctx.after, kept: ctx.kept}}
  end

  # steps that read, of what is written while they do
  defp apart!(same, wrote, ctx) do
    for m <- wrote, slot = slot(ctx.env.module, ctx.name, m), List.keymember?(same, slot, 0),
        do: raise(ArgumentError, "definstance #{ctx.name}: steps of flat_map read #{m}, and the instance writes it: make the write an instance of its own, or a step, each(steps, fun)")
  end

  defp exprs({:__block__, _, es}), do: es
  defp exprs(e), do: [e]

  defp statement(e, {done, ctx}) do
    case {write(e, ctx), e} do
      {{m, w, ctx}, _} ->
        c = :"hw_count#{length(ctx.writes)}"
        {done ++ [{:=, [], [{c, [], nil}, w]}], %{ctx | writes: ctx.writes ++ [{m, c}]}}

      {nil, {:=, meta, [to, e]}} ->
        if write(e, ctx), do: raise(ArgumentError, "definstance #{ctx.name}: #{Macro.to_string(to)} = write(...): write gives :ok, and what it wrote is in the memory it was given")
        with {v, _, c} when is_atom(v) and is_atom(c) <- to, true <- v in ctx.memories, do: raise(ArgumentError, "definstance #{ctx.name}: #{v} = ...: #{v} is its memory, which stays the one it was given")
        {e, ctx} = streams(e, ctx)
        {done ++ [{:=, meta, [to, e]}], ctx}

      _ ->
        {e, ctx} = streams(e, ctx)
        {done ++ [e], ctx}
    end
  end

  # the last expression: {the instance's expressions, what the function gives, the memories written}. :ok, of writes and of steps that write; :list;
  # :some, of steps some of which give nothing
  defp last(e, done, ctx) do
    if write(e, ctx) do
      {exprs, ctx} = statement(e, {done, ctx})
      {written_last(exprs, ctx), :ok, wrote(ctx), ctx}
    else
      case steps(e, ctx) do
        nil ->
          {e, ctx} = streams(e, ctx)
          if ctx.writes == [], do: {done ++ [e], :list, [], ctx}, else: beside(e, done, ctx)

        {circuit, gives, wrote, ctx} ->
          if ctx.writes != [], do: raise(ArgumentError, "definstance #{ctx.name}: write(...) before steps that write: make the write a step of them, or an instance of its own")
          {done ++ [circuit], gives, wrote, ctx}
      end
    end
  end

  defp wrote(ctx), do: for({m, _} <- ctx.writes, uniq: true, do: m)

  # (one write is the last expression itself; more are joined, so that what comes out says all are there)
  defp written_last(exprs, %{writes: [{_, c}]}) do
    {writes, exprs} = Enum.split_with(exprs, &match?({:=, _, [{^c, _, _}, _]}, &1))
    [{:=, _, [_, w]}] = writes
    exprs ++ [w]
  end

  defp written_last(exprs, ctx), do: exprs ++ [joined(ctx)]

  # a list after writes: one element for each write, which comes out once that is there
  defp beside(e, done, ctx) do
    f = :"hw_with_memory_#{ctx.name}"
    joined = {:zip_with, [], [e, joined(ctx), {:&, [], [{:/, [], [{f, [], nil}, 2]}]}]}
    {done ++ [joined], :list, wrote(ctx), %{ctx | after: {f, type_of(e, done, ctx)}}}
  end

  defp joined(ctx) do
    [c | cs] = for {m, _} <- Enum.uniq_by(ctx.writes, &elem(&1, 0)), {^m, c} <- ctx.writes, do: c
    Enum.reduce(cs, {c, [], nil}, fn c, all -> quote(do: zip_with(unquote(all), unquote({c, [], nil}), &EHLS.Memory.Done.memory_written_both/2)) end)
  end

  # {the memory, the circuit's write, ctx} of `write(mem, to, lists)`; nil of another expression
  defp write({:|>, _, [mem, {:write, m, [to, lists]}]}, ctx), do: write({:write, m, [mem, to, lists]}, ctx)

  defp write({:write, meta, [mem, to, lists]} = e, ctx) do
    case mem do
      {m, _, c} when is_atom(m) and is_atom(c) ->
        if m in ctx.memories do
          {lists, ctx} = streams(lists, ctx)
          {to, ctx} = streams(to, ctx)
          {m, {:|>, meta, [lists, {:write, meta, [to, slot(ctx.env.module, ctx.name, m)]}]}, ctx}
        end

      _ ->
        if write(mem, ctx), do: raise(ArgumentError, "definstance #{ctx.name}: #{Macro.to_string(e)}: write gives :ok, not the memory: one after the other, write(mem, to, lists) each")
    end
  end

  defp write(_, _), do: nil

  # an expression of streams: its steps that read memories, then what it reads of one by the name
  defp streams(e, ctx) do
    {e, same} = Macro.prewalk(e, ctx.same, &looking(&1, &2, ctx))
    {plain(e, ctx), %{ctx | same: same}}
  end

  defp plain(e, ctx) do
    Macro.prewalk(e, fn
      {:|>, m, [{v, _, c}, {:read, _, [ranges]}]} = n when is_atom(v) and is_atom(c) -> if(v in ctx.memories, do: read(m, v, ranges, ctx), else: n)
      {:read, m, [{v, _, c}, ranges]} = n when is_atom(v) and is_atom(c) -> if(v in ctx.memories, do: read(m, v, ranges, ctx), else: n)
      {v, _, c} = n when is_atom(v) and is_atom(c) -> if(v in ctx.memories, do: only!(v, ctx), else: n)
      n -> n
    end)
  end

  defp only!(v, ctx), do: raise(ArgumentError, "definstance #{ctx.name}: #{v} is a memory: read(#{v}, ranges) and write(#{v}, ranges, lists) take it, and instances with a memory, in the steps of each and flat_map")

  defp read(m, v, ranges, ctx) do
    if List.keymember?(ctx.writes, v, 0),
      do: raise(ArgumentError, "definstance #{ctx.name}: read(#{v}, #{Macro.to_string(ranges)}) after write(#{v}, ...) in the same instance: a circuit does both at once. Read it before the write, or in the next call")

    {:read, m, [ranges, slot(ctx.env.module, ctx.name, v)]}
  end

  # flat_map(steps, fn x -> inst(mem, [x]) end), its steps instances that only read: those calls without the memories, and the names that are one
  defp looking({:flat_map, m, [_ | _] = args} = e, same, ctx) do
    case Enum.split(args, -1) do
      {steps, [{:fn, fm, clauses}]} ->
        {clauses, same} =
          Enum.map_reduce(clauses, same, fn {:->, cm, [head, body]} = clause, same ->
            {inits, [last]} = body |> exprs() |> Enum.split(-1)

            case Enum.find(inits ++ [last], &match?(%{wrote: [_ | _]}, called(&1, ctx))) do
              nil -> :ok
              e -> raise ArgumentError, "definstance #{ctx.name}: #{Macro.to_string(e)}: steps that write a memory are the instance's last expression, each(steps, fun) or flat_map(steps, fun)"
            end

            case called(last, ctx) do
              nil -> {clause, same}
              one -> {{:->, cm, [head, {:__block__, [], inits ++ [one.call]}]}, same ++ one.same}
            end
          end)

        {{:flat_map, m, steps ++ [{:fn, fm, clauses}]}, same}

      _ ->
        {e, same}
    end
  end

  defp looking(e, same, _), do: {e, same}

  # Steps that write, one after the other: each(steps, fn step -> instance(mem, [x]) end), and flat_map(steps, fn ..), whose steps give a list, or [] after
  # what they write. {the circuit's flat_map, what the function gives, the memories written, ctx}; nil of another expression
  defp steps({:|>, _, [xs, {f, m, [fun]}]}, ctx) when f in [:each, :flat_map], do: steps({f, m, [xs, fun]}, ctx)

  defp steps({f, m, [xs, {:fn, fm, clauses}]}, ctx) when f in [:each, :flat_map] do
    writes? = for({:->, _, [_, body]} <- clauses, e <- exprs(body), %{wrote: [_ | _]} <- [called(e, ctx)], do: e) != []

    cond do
      f == :flat_map and not writes? ->
        nil

      not writes? ->
        raise ArgumentError, "definstance #{ctx.name}: each(steps, fn step -> instance(mem, [...]) end): none of its steps writes a memory, and nobody has what they give: flat_map(steps, fun)"

      true ->
        done =
          for {:->, cm, [[head], body]} <- clauses do
            {before, one, kept} = step(exprs(body), f, ctx)
            call = if kept, do: one.call, else: Macro.update_meta(one.call, &Keyword.put(&1, :unread, true))
            {{:->, cm, [[head], {:__block__, [], before ++ [call]}]}, one, {head, kept}}
          end

        kept = for {_, _, k} <- done, do: k
        wrote = for m <- ctx.memories, Enum.any?(done, fn {_, one, _} -> m in one.wrote end), do: m
        {xs, ctx} = streams(xs, ctx)
        apart!(ctx.same, wrote, ctx)
        ctx = %{ctx | same: ctx.same ++ Enum.flat_map(done, &elem(&1, 1).same)}
        circuit = {:|>, m, [xs, {:flat_map, m, [{:fn, fm, for({c, _, _} <- done, do: c)}]}]}

        cond do
          f == :each -> {circuit, :ok, wrote, ctx}
          Enum.all?(kept, &elem(&1, 1)) -> {circuit, :list, wrote, ctx}
          true -> {circuit, :some, wrote, %{ctx | kept: {given_steps(xs, ctx, []), kept}}}
        end
    end
  end

  defp steps({:each, _, args}, ctx) when is_list(args), do: raise(ArgumentError, "definstance #{ctx.name}: each(steps, fn step -> instance(mem, [...]) end): its function is written there, with fn")
  defp steps(_, _), do: nil

  # one step: {what is before its call, the call, whether it gives something}
  defp step(es, f, ctx) do
    {inits, [last]} = Enum.split(es, -1)
    calls = for e <- es, one = called(e, ctx), do: {e, one}

    {at, one} =
      case calls do
        [one] -> one
        [] -> step!(last, f, ctx)
        [_, {second, _} | _] -> raise ArgumentError, "definstance #{ctx.name}: a step calls one instance, and #{Macro.to_string(second)} is the second"
      end

    kept =
      cond do
        f == :each and at == last -> false
        f == :each -> step!(last, f, ctx)
        last == [] -> false
        at == last and one.gives == :list and not match?({:=, _, _}, at) -> true
        at == last -> raise ArgumentError, "definstance #{ctx.name}: a step of flat_map gives a list, and #{Macro.to_string(last)} :ok: end the step in [], or take each(steps, fun) where none gives anything"
        same_name?(at, last) and one.gives == :list -> true
        true -> step!(last, f, ctx)
      end

    if not kept and one.wrote == [], do: raise(ArgumentError, "definstance #{ctx.name}: a step that only reads, #{Macro.to_string(at)}, and nobody has what it gives: leave such steps out before, filter(steps, fun)")
    {inits |> List.delete(at) |> Enum.map(&plain(&1, ctx)), one, kept}
  end

  # `ys = instance(mem, [x])`, then `ys`
  defp same_name?({:=, _, [{v, _, c}, _]}, {v, _, c}) when is_atom(v) and is_atom(c), do: true
  defp same_name?(_, _), do: false

  defp step!(last, :each, ctx), do: raise(ArgumentError, "definstance #{ctx.name}: a step of each ends in the instance it calls, instance(mem, [...]), got #{Macro.to_string(last)}")
  defp step!(last, _, ctx), do: raise(ArgumentError, "definstance #{ctx.name}: a step of flat_map ends in the instance it calls, instance(mem, [...]), or, after one that writes, in [], got #{Macro.to_string(last)}")

  # a call of an instance that takes memories: %{call: it without them, gives:, wrote: this instance's memories it writes, same: the names that are one};
  # nil of another expression
  defp called({:=, _, [_, e]}, ctx), do: called(e, ctx)

  defp called(e, ctx) do
    if instance?(e, ctx) do
      {call, theirs, {slots, given, more}} = call(e, ctx)
      if theirs.gives == :some, do: raise(ArgumentError, "definstance #{ctx.name}: #{Macro.to_string(e)}: some of its steps give nothing, and as a step itself it cannot leave them out")
      %{call: call, gives: theirs.gives, wrote: for(a <- theirs.writes, do: given[a]), same: for({a, mine} <- given, do: {slot(ctx.env.module, ctx.name, mine), slots[a], more[a]})}
    end
  end

  # the type of a stream's elements: what the last function's @spec gives
  defp type_of({:|>, _, [_, {f, _, [fun]}]}, _, ctx) when f in [:map, :zip_with], do: gives(fun, ctx)
  defp type_of({:|>, _, [_, {:zip_with, _, [_, fun]}]}, _, ctx), do: gives(fun, ctx)
  defp type_of({:map, _, [_, fun]}, _, ctx), do: gives(fun, ctx)
  defp type_of({:zip_with, _, [_, _, fun]}, _, ctx), do: gives(fun, ctx)

  defp type_of({v, _, c} = e, done, ctx) when is_atom(v) and is_atom(c) do
    case Enum.find(Enum.reverse(done), &match?({:=, _, [{^v, _, _}, _]}, &1)) do
      {:=, _, [_, e]} -> type_of(e, Enum.take_while(done, &(not match?({:=, _, [{^v, _, _}, ^e]}, &1))), ctx)
      nil -> gives(e, ctx)
    end
  end

  defp type_of(e, _, ctx), do: gives(e, ctx)

  defp gives({:&, _, [{:/, _, [f, n]}]}, ctx) do
    {name, defs} =
      case f do
        {{:., _, [al, name]}, _, _} -> {name, with(m = Macro.expand(al, ctx.env), {:module, _} <- Code.ensure_compiled(m), true <- function_exported?(m, :__ehls_sources__, 0), do: m.__ehls_sources__().defs, else: (_ -> []))}
        {name, _, _} -> {name, ctx.defs}
      end

    head = Enum.find_value(defs, fn {head, _, _} -> with({:"::", _, [{^name, _, args}, t]} when length(args) == n <- without_guard(head), do: t, else: (_ -> nil)) end)

    case head do
      nil -> no_type!(ctx)
      {:list, _, _} -> no_type!(ctx)
      [_] -> no_type!(ctx)
      t -> t
    end
  end

  defp gives(_, ctx), do: no_type!(ctx)

  defp without_guard({:when, _, [head, _]}), do: head
  defp without_guard(head), do: head

  defp no_type!(ctx),
    do: raise(ArgumentError, "definstance #{ctx.name}: a list after write(...): it ends in a function of a @spec that gives one value for each write, map(..., &f/1) or zip_with(..., ..., &f/2)")

  # what comes out beside the memory, once that is written: x of (x, how many were written)
  defp after_def({f, type}, env) do
    {x, n} = {Macro.var(:x, nil), Macro.var(:_n, nil)}
    head = {:"::", [ehls_def: %{module: env.module, attrs: %{}, specs: 1}], [{f, [], [{:"::", [], [x, type]}, {:"::", [], [n, {:u32, [], nil}]}]}, type]}
    {head, [do: x], env}
  end

  # the steps as the function has them, before the circuit: an argument, through functions of one element. {its place among the arguments, functions}
  defp given_steps({:|>, _, [xs, {:map, _, [f]}]}, ctx, fs), do: given_steps(xs, ctx, [f | fs])
  defp given_steps({:map, _, [xs, f]}, ctx, fs), do: given_steps(xs, ctx, [f | fs])

  defp given_steps(e, ctx, fs) do
    {head, _, _, _} = Enum.find(ctx.all, fn {head, _, _, _} -> elem(EHLS.Pipeline.head!(head), 0) == ctx.name end)

    with {v, _, c} when is_atom(v) and is_atom(c) <- e, i when i != nil <- head |> EHLS.Pipeline.head!() |> elem(1) |> Enum.find_index(&match?({^v, _, _}, &1)) do
      {i, fs}
    else
      _ -> raise ArgumentError, "definstance #{ctx.name}: flat_map where some steps give nothing, [], and others something: its steps are an argument, xs |> map(&f/1) |> flat_map(...), got #{Macro.to_string(e)}"
    end
  end

  defp instance?({{:., _, [{:__aliases__, _, _} = al, f]}, _, args}, ctx) when is_atom(f) and is_list(args), do: theirs(Macro.expand(al, ctx.env), f, ctx) != nil
  defp instance?({f, _, args}, ctx) when is_atom(f) and is_list(args), do: is_map_key(ctx.heads, f)
  defp instance?(_, _), do: false

  defp theirs(module, f, ctx) do
    cond do
      module == ctx.env.module -> ctx.heads[f]
      match?({:module, _}, Code.ensure_compiled(module)) and function_exported?(module, :__ehls_memories__, 0) -> module.__ehls_memories__()[f][:args]
      true -> nil
    end
  end

  # the call of an instance that takes memories, as one without them
  defp call(call, ctx) do
    {f, module, args, put} =
      case call do
        {{:., dm, [al, f]}, m, args} -> {f, Macro.expand(al, ctx.env), args, &{{:., dm, [al, f]}, m, &1}}
        {f, m, args} when is_atom(f) and is_list(args) -> {f, ctx.env.module, args, &{f, m, &1}}
      end

    theirs = theirs(module, f, ctx)
    if length(theirs) != length(args), do: raise(ArgumentError, "definstance #{ctx.name}: #{Macro.to_string(call)}: #{f} takes #{length(theirs)} arguments")
    given = for {{:memory, a}, e} <- Enum.zip(theirs, args), into: %{}, do: {a, memory!(e, ctx)}
    if given |> Map.values() |> Enum.uniq() |> length() != map_size(given), do: raise(ArgumentError, "definstance #{ctx.name}: #{Macro.to_string(call)}: one memory twice")
    slots = Map.new(given, fn {a, _} -> {a, slot(module, f, a)} end)
    # (those of this module: read/2)
    more = if module == ctx.env.module, do: Map.new(given, fn {a, _} -> {a, []} end), else: Map.new(module.__ehls_memories__()[f].slots, fn {a, _, more} -> {a, more} end)
    {put.(for({:stream, e} <- Enum.zip(theirs, args), do: plain(e, ctx))), result_of(module, f, theirs, ctx), {slots, given, more}}
  end

  defp memory!({v, _, c} = e, ctx) when is_atom(v) and is_atom(c), do: if(v in ctx.memories, do: v, else: no_memory!(e, ctx))
  defp memory!(e, ctx), do: no_memory!(e, ctx)
  defp no_memory!(e, ctx), do: raise(ArgumentError, "definstance #{ctx.name}: #{Macro.to_string(e)} is no memory the instance was given")

  # what one gives and writes: of this module's, its expressions say it (read here again)
  defp result_of(module, f, args, ctx) do
    if module == ctx.env.module do
      {_, _, chain, _} = Enum.find(ctx.all, fn {head, _, _, _} -> elem(EHLS.Pipeline.head!(head), 0) == f end)
      instance(f, args, chain, {ctx.heads, ctx.all, ctx.defs}, ctx.env, ctx.path) |> elem(1) |> Map.take([:gives, :writes])
    else
      Map.take(module.__ehls_memories__()[f], [:gives, :writes])
    end
  end

  # the functions that take the memories
  def wrapper(name, info) do
    vars = for {a, i} <- Enum.with_index(info.args), do: {a, Macro.var(:"hw_a#{i}", __MODULE__)}
    memories = for {{:memory, a}, v} <- vars, do: {a, v}
    streams = for {:stream, v} <- vars, do: v
    # (which steps give something: what the circuit answers to the others is left out)
    kept =
      with {{i, fs}, clauses} <- info.kept do
        xs = Enum.reduce(fs, quote(do: EHLS.MemoryArgs.__steps__(unquote(elem(Enum.at(vars, i), 1)), opts, unquote(name))), &quote(do: Enum.map(unquote(&2), unquote(&1))))
        no_warning = &Macro.prewalk(&1, fn {v, m, c} when is_atom(v) and is_atom(c) -> {v, [generated: true] ++ m, c}; n -> n end)
        clauses = for {pattern, k} <- clauses, do: {:->, [generated: true], [[no_warning.(pattern)], k]}
        quote(generated: true, do: Enum.map(unquote(xs), unquote({:fn, [generated: true], clauses})))
      end

    head = for {a, v} <- vars, do: if(a == :stream, do: v, else: quote(do: %EHLS.Memory{} = unquote(v)))

    after_it =
      with {f, _} <- info.after do
        quote do
          @doc false
          def unquote(f)(x, _), do: x
        end
      end

    quote do
      unquote(after_it)
      def unquote(name)(unquote_splicing(head)), do: unquote(name)(unquote_splicing(Enum.map(vars, &elem(&1, 1))), [])

      def unquote(name)(unquote_splicing(head), opts) when is_list(opts) do
        EHLS.MemoryArgs.__call__(unquote(memories), unquote(Macro.escape(Map.take(info, [:slots, :gives, :writes]))), fn -> unquote(name)(unquote_splicing(streams), opts) end, fn -> unquote(kept) end)
      end
    end
  end

  @doc false
  def __call__(memories, info, fun, kept) do
    EHLS.Memory.enter!(Keyword.values(memories))
    # (what cannot be told raises before anything is written)
    kept = if info.gives == :some, do: kept.()

    EHLS.Memory.__with__(for({arg, slot, more} <- info.slots, do: {memories[arg], [slot | more], arg in info.writes}), fn ->
      case ended(fun, info.slots, info.writes, memories) do
        # (its answer, :ok, is seldom looked at)
        {:error, :stopped} when info.writes != [] ->
          raise "#{info.slots |> hd() |> elem(1) |> instance_of()}: the instance is stopped, and nothing was written"

        out when is_list(out) or is_binary(out) -> given(info.gives, out, kept)
        other -> other
      end
    end)
  end

  @doc false
  # steps some of which give nothing: which, the call tells from the list itself
  def __steps__(steps, opts, name) do
    if not is_list(steps) or opts[:as] not in [nil, :list],
      do: raise(ArgumentError, "#{name}: some of its steps give nothing, []: it takes the steps as a list, and gives one (as: :list)")

    steps
  end

  # An instance on the CPU whose call ends in an error, a timeout, may still be at work, and would go on in the memory of the next call: it and those
  # it calls end here, and begin anew with the next call. A circuit goes on, and may write for some
  # time yet: its memory is no more to be used
  defp ended(fun, slots, writes, memories) do
    fun.()
  catch
    kind, reason ->
      for {arg, slot, more} <- slots do
        if EHLS.MemoryPlace.__cpu__?(memories[arg].place),
          do: for(name <- [slot | more], do: name |> instance_of() |> EHLS.CpuInstance.kill()),
          else: if(arg in writes, do: EHLS.Memory.__lost__(memories[arg]))
      end

      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # (<module>.<instance>.<argument>)
  defp instance_of(slot), do: slot |> Atom.to_string() |> String.split(".") |> Enum.drop(-1) |> Enum.join(".") |> String.to_atom()

  @doc false
  # the arguments of an instance's circuit, the memories among them under their names from now on (EHLS.SimCalls)
  def streams(module, f, args) do
    with {:module, _} <- Code.ensure_loaded(module), true <- function_exported?(module, :__ehls_memories__, 0), %{^f => info} <- module.__ehls_memories__() do
      {named, more} = args |> Enum.split(length(info.args))
      given = Enum.zip(info.args, named)
      for {{:memory, a}, %EHLS.Memory{} = m} <- given, {^a, slot, more} <- info.slots, do: EHLS.Memory.__attach__(m, [slot | more])
      for({:stream, x} <- given, do: x) ++ more
    else
      _ -> args
    end
  end

  @doc false
  # (a binary: the runtime's own check of the circuits, EHLS.__as_many__)
  def as_many!(name, a, xs, b, ys) when is_list(xs) and is_list(ys) and length(xs) != length(ys),
    do: raise(ArgumentError, "#{name}: as many of #{a} as of #{b}, got #{length(xs)} and #{length(ys)}")

  def as_many!(_, _, _, _, _), do: :ok

  # (what comes out of writes alone is only that they are done)
  defp given(:ok, _, _), do: :ok
  defp given(:list, out, _), do: out

  defp given(:some, out, kept) when is_list(out) do
    if length(kept) != length(out), do: raise(ArgumentError, "#{length(kept)} steps gave #{length(out)} results: where some steps give nothing, [], each other one gives one")
    for {x, true} <- Enum.zip(out, kept), do: x
  end
end
