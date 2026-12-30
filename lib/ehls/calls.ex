defmodule EHLS.Calls do
  @moduledoc false
  # `steps |> flat_map(fn {@add, x, y} -> Mod.add([{x, y}]); ... end)` in a definstance: each step calls an instance, chosen by its value, and
  # what it gives comes out, as Enum.flat_map's. The next step is taken once all of it is there (the instance may have written what the next
  # one reads).
  #
  # The clauses become one function of the step, `<instance>__calls`, which gives the instance's number and its arguments; the block hw__choose
  # offers these to it and counts what comes back. The arguments of all of them share the outputs of one type (slots/1), each value
  # in the type the instance takes: one that does not fit it is found in the simulation.

  # A node of its own, before anything looks for functions in the instance: {:hw__calls, meta, [steps, clauses]}, the calls in it
  # {:hw__call, [target: {module, name}], arguments}, so that no call of an instance is taken for one of a function
  def read({head, opts, chain, line}, env) do
    {iname, _} = EHLS.Pipeline.head!(head)

    chain =
      Macro.prewalk(chain, fn
        {:|>, _, [steps, {:flat_map, m, [fun]}]} -> node(m, steps, fun, iname, env)
        {:flat_map, m, [steps, fun]} -> node(m, steps, fun, iname, env)
        n -> n
      end)

    {head, opts, chain, line}
  end

  defp node(m, steps, {:fn, _, clauses}, iname, env) do
    EHLS.Error.at(m[:line], fn ->
      clauses =
        for {:->, cm, [[pattern], body]} <- clauses do
          {stmts, last} =
            case body do
              {:__block__, _, es} -> Enum.split(es, -1) |> then(fn {init, [last]} -> {init, last} end)
              e -> {[], e}
            end

          {:->, cm, [[pattern], {:__block__, [], stmts ++ [call(last, iname, env)]}]}
        end

      {:hw__calls, m, [steps, clauses]}
    end)
  end

  defp node(_, _, fun, iname, _),
    do: raise(ArgumentError, "definstance #{iname}: flat_map(steps, fn step -> instance([...]) end): a fn whose clauses each call an instance, got #{Macro.to_string(fun)}")

  defp call([], _, _), do: []
  defp call({{:., _, [{:__aliases__, _, _} = al, f]}, m, args}, iname, env), do: target(Macro.expand(al, env), f, m, args, iname)
  defp call({f, m, [_ | _] = args}, iname, env) when is_atom(f) and f not in [:|>, :<-, :%{}, :{}], do: target(env.module, f, m, args, iname)

  defp call(other, iname, _),
    do: raise(ArgumentError, "definstance #{iname}: a clause of flat_map ends in the call of an instance, instance([...]), or in [], got #{Macro.to_string(other)}")

  defp target(mod, f, m, args, iname) do
    args =
      for a <- args do
        case a do
          [{:|, _, _}] -> not_one!(a, f, iname)
          [e] -> e
          _ -> not_one!(a, f, iname)
        end
      end

    {:hw__call, Keyword.put(m, :target, {mod, f}), args}
  end

  defp not_one!(a, f, iname),
    do: raise(ArgumentError, "definstance #{iname}: a step gives each argument of #{f} one element, #{f}([x], [y]), got #{Macro.to_string(a)}: more are a step each")

  # the instances its steps call, in order
  def targets(clauses), do: for({:->, _, [_, body]} <- clauses, t = target_of(body), uniq: true, do: t)
  def target_of({:__block__, _, es}), do: with({:hw__call, m, _} <- List.last(es), do: m[:target], else: (_ -> nil))

  # the instances whose answers only say that they are done (EHLS.MemoryArgs)
  def unread(clauses) do
    {no, yes} = for({:->, _, [_, body]} <- clauses, {:hw__call, m, _} <- [last(body)], do: {m[:unread] == true, m[:target]}) |> Enum.split_with(&elem(&1, 0))
    Enum.map(no, &elem(&1, 1)) -- Enum.map(yes, &elem(&1, 1))
  end

  defp last({:__block__, _, es}), do: List.last(es)
  defp last(e), do: e

  # those a body calls, for the order the instances are compiled in
  def called(chain) do
    chain
    |> Macro.prewalk([], fn
      {:hw__call, m, _} = n, acc -> {n, [m[:target] | acc]}
      n, acc -> {n, acc}
    end)
    |> elem(1)
    |> Enum.uniq()
  end

  # instances after those of the module they call
  def in_order(instances, module) do
    names = Map.new(instances, fn {head, _, _, _} = i -> {elem(EHLS.Pipeline.head!(head), 0), i} end)

    visit = fn visit, {head, _, chain, line} = i, path, done ->
      name = elem(EHLS.Pipeline.head!(head), 0)

      cond do
        Enum.any?(done, &(&1 == i)) ->
          done

        name in path ->
          EHLS.Error.at(line, fn -> raise ArgumentError, "definstance #{name}: it calls itself: a loop of streams" end)

        true ->
          called = for {^module, f} <- called(chain), is_map_key(names, f), do: names[f]
          Enum.reduce(called, done, &visit.(visit, &1, [name | path], &2)) ++ [i]
      end
    end

    Enum.reduce(instances, [], &visit.(visit, &1, [], &2))
  end

  # what is known of an instance: %{inputs: [{name, type}] in the order of its arguments, output: type or nil, gives: how many come out for one
  # element of each argument, nil where that depends on more}
  def info!({mod, f}, module, iname) do
    infos =
      cond do
        mod == module -> Module.get_attribute(module, :hw_instance_info) || %{}
        match?({:module, _}, Code.ensure_compiled(mod)) and function_exported?(mod, :__ehls_instances__, 0) -> mod.__ehls_instances__()
        true -> raise ArgumentError, "definstance #{iname}: #{inspect(mod)} has no instances (use EHLS)"
      end

    case infos do
      %{^f => info} -> info
      _ -> raise ArgumentError, "definstance #{iname}: #{inspect(mod)}.#{f} is no instance of streams"
    end
  end

  def check!({mod, f}, info, args, iname) do
    name = "#{inspect(mod)}.#{f}"
    if length(args) != length(info.inputs), do: raise(ArgumentError, "definstance #{iname}: #{name} takes #{length(info.inputs)} argument(s), got #{length(args)}")
    if info.output == nil, do: raise(ArgumentError, "definstance #{iname}: #{name} ends in a sink: nothing says when a step is done")
    if info[:called_as_function], do: raise(ArgumentError, "definstance #{iname}: #{name} is called as a function, from the CPU: flat_map takes instances of streams")
    if info[:lists], do: raise(ArgumentError, "definstance #{iname}: #{name} takes lists of the CPU: a step gives it no list")
    if info[:gives_lists], do: raise(ArgumentError, "definstance #{iname}: #{name} gives lists, which flat_map does not take: end #{f} in concat(), which gives their elements")
  end

  # the type all the instances' outputs keep their values in
  def output!(types, iname) do
    Enum.find(types, fn t -> Enum.all?(types, &EHLS.Pipeline.widens?(&1, t)) end) ||
      raise(ArgumentError, "definstance #{iname}: the instances called in flat_map give streams of different types, and none of them keeps the values of all")
  end

  # The outputs the instances' arguments (each a list of types) share: {the types, [the places of each one's values]}
  def slots(uses) do
    slots = Enum.reduce(uses, [], fn types, slots -> slots ++ ((types -- slots) |> Enum.sort_by(fn t -> Enum.find_index(types, &(&1 == t)) end)) end)

    places =
      for types <- uses do
        {places, _} =
          Enum.map_reduce(types, Enum.with_index(slots), fn t, free ->
            {_, i} = slot = Enum.find(free, &(elem(&1, 0) == t))
            {i, List.delete(free, slot)}
          end)

        places
      end

    {slots, places}
  end
end
