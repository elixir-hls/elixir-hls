defmodule EHLS.ClockedMemory do
  @moduledoc false
  # A clocked transform of the FPGA wiring whose state holds a tuple(t, n) placed in block RAM, a large one or one marked
  # `transform({0, block_ram(Tuple.duplicate(0, 32))}, &step/2)` (EHLS.Placement; place/6): `{raddr, bank} :: {u10, tuple(u8, 1024)}`. On the CPU the step is
  # the Elixir function as written. For the circuit the tuple is no register: block RAM with one read port and one
  # write port in the transform's domain.
  #
  #   * `elem(bank, i)` reads it, i a field of the state as the step receives it: the read becomes a table read
  #     (`table(@attr, i)`) that EHLS.Table.place makes an input of the step's circuit, the backend driving it from
  #     the memory's read port whose address register holds what that field holds, as for a table there (hls_wiring.py).
  #   * `put_elem(bank, a, v)` writes it: in the circuit the tuple's place in the state is a write {we, addr, data}
  #     of the next edge. `bank` as the step receives it is {0, 0, 0} (no write: the backend ties it to zero) and
  #     put_elem(bank, a, v) is {1, a, v} (we 0 for an a past the tuple, which writes nothing in registers either);
  #     if / cond / case choose between them as between any values, so each path of the step writes at most once,
  #     and its next state's place drives the write port (never a register). A read's index is a field of an
  #     unsigned type no wider than the memory's addresses, never past the tuple.
  #   * Every read sees the tuple as it came in (a write takes effect at the edge, as a register's next value); a read
  #     at the address written at the last edge sees the word written (the read port reads at its registered address
  #     after the edge).
  #
  # The tuple is not cleared by the domain's reset, as registers with reset: false or in a domain without a reset: only such a
  # transform's tuples are placed. Its init (Tuple.duplicate(k, n), a tuple of integers, or an attribute holding one) is
  # its content at power-on.
  #
  # lower(function, places, init_ast, module, who) -> {function, init_ast, memories}
  #   places: those of the tuples in the state's tuple
  #   memories: [%{name, attr, type, depth, address_width, init, part}] (part: the place)

  @doc """
  The step with its large tuples, and those marked (`marks`, EHLS.Placement.marks/1), in block RAM: `{function, init, memories}`. `opts`:
  `kept`: no reset clears the state; `module` and `who`, for the errors; `check`: `fun.(function, memories)`, `:ok` or why a
  memory cannot be read as the step reads it.
  """
  def place(%{params: [_, {_, state}]} = function, init, marks, opts) do
    parts = with {:tuple, ts} <- state, do: ts, else: (_ -> [])
    who = opts.who

    # (a state that is one tuple is in registers anyway)
    for {k, mark} <- marks, {k, mark, match?({:tuple, _}, state)} != {:whole, :registers, true}, k == :whole or not match?({:tuple, _}, Enum.at(parts, k)) do
      raise ArgumentError, "#{who}: #{mark}(...) marks a tuple(t, n) among the parts of the state, {raddr, bank} :: {u10, tuple(u8, 1024)}"
    end

    asked = for {k, :block_ram} <- marks, do: k

    if asked != [] and not opts.kept,
      do: raise(ArgumentError, "#{who}: a reset does not clear block RAM, and it clears registers: block_ram(...) goes with reset: false, the state " <>
                                 "outside the reset (or a clock domain without one)")

    try_one = fn places ->
      try do
        {f, _, memories} = lower(function, places, init, opts.module, who)
        opts.check.(f, memories)
      rescue
        e in ArgumentError -> {:error, String.replace_prefix(Exception.message(e), "#{who}: ", "")}
      end
    end

    found =
      for {{:tuple, [{w, _} | _] = ts}, k} <- Enum.with_index(parts), is_integer(w), not is_map_key(marks, k), EHLS.Placement.large?(length(ts), w),
          reduce: [] do
        found ->
          case if(opts.kept, do: try_one.([k]), else: {:error, "a reset does not clear block RAM: reset: false, if the state may stay as it is"}) do
            :ok ->
              [k | found]

            {:error, why} ->
              EHLS.Placement.note(opts.module, "#{who}: part #{k} of the state, #{length(ts)} elements of #{w} bits, in registers: #{why}")
              found
          end
      end

    places = Enum.sort(asked ++ found)
    places = if found != [] and try_one.(places) != :ok, do: Enum.sort(asked), else: places
    if places == [], do: {function, init, []}, else: lower(function, places, init, opts.module, who)
  end

  def lower(%{params: [input, {sp, {:tuple, parts}}], ret: {:tuple, [out, {:tuple, parts}]}, body: body}, places, init, module, who) do
    {stmts, at, pattern} = destructuring!(body, sp, who)
    names = Enum.map(pattern, &var_name/1)

    memories =
      for k <- places do
        m = Enum.at(names, k)
        {etype, n} = one_type!(Enum.at(parts, k), m, who)
        # its table's name no attribute of the step's module can be
        attr = :"hw__mem#{System.unique_integer([:positive])}_#{m}"
        %{name: m, attr: attr, type: etype, depth: n, address_width: EHLS.Table.address_width(n), part: k, init: nil}
      end

    init_parts = init_parts!(init, length(parts), who)

    memories =
      for %{part: k} = mem <- memories,
          do: %{mem | init: contents!(Enum.at(init_parts, k), mem, module, who)}

    by_name = Map.new(memories, &{&1.name, &1})
    check_state!(stmts, at, sp, who)
    check_uses!(stmts, at, by_name, Map.new(memories, &{&1.part, &1.name}), length(parts), who)

    descriptor = fn %{type: t, address_width: aw} -> {:tuple, [{1, false}, {aw, false}, t]} end

    parts =
      Enum.with_index(parts, fn t, k ->
        case Enum.find(memories, &(&1.part == k)) do
          nil -> t
          mem -> descriptor.(mem)
        end
      end)

    init_parts = Enum.with_index(init_parts, fn v, k -> if Enum.any?(memories, &(&1.part == k)), do: 0, else: v end)
    # the memories' names are theirs from the state's match on (before it, a name may be the input's)
    {before, [destructuring | rest]} = Enum.split(stmts, at)
    body = {:__block__, [], before ++ [destructuring | rewrite(rest, by_name)]}

    for %{name: m, attr: a} <- memories, not reads?(body, a),
        do: raise(ArgumentError, "#{who}: #{m} in block RAM, but the step never reads it (elem(#{m}, field))")

    function = %{params: [input, {sp, {:tuple, parts}}], ret: {:tuple, [out, {:tuple, parts}]}, body: body}
    {function, {:{}, [], init_parts}, memories}
  end

  def lower(_function, _places, _init, _module, who),
    do: raise(ArgumentError, "#{who}: a tuple in block RAM takes a step whose state is written as its parts, {raddr, bank} :: {u10, tuple(u8, 1024)}")

  # the state itself only where its parts are named: another match of it would take a memory past the checks
  defp check_state!(stmts, at, sp, who) do
    for {s, k} <- Enum.with_index(stmts), k != at do
      Macro.prewalk(s, fn
        {:@, _, _} ->
          nil

        {^sp, _, c} when is_atom(c) ->
          shown = if String.starts_with?(Atom.to_string(sp), "hw__p"), do: "the state", else: "#{sp}"
          raise ArgumentError, "#{who}: with a tuple in block RAM, #{shown} is used only through its parts, matched once ({raddr, bank} = state)"

        n ->
          n
      end)
    end

    :ok
  end

  # the statements of the body and the state's parts as the first statement names them, {raddr, bank} = state
  defp destructuring!(body, sp, who) when is_atom(sp) do
    stmts = case body, do: ({:__block__, _, es} -> es; e -> [e])

    {pattern, at} =
      stmts
      |> Enum.with_index()
      |> Enum.find_value({nil, nil}, fn
        {{:=, _, [{:{}, _, ps}, {^sp, _, _}]}, k} -> {ps, k}
        {{:=, _, [{a, b}, {^sp, _, _}]}, k} -> {[a, b], k}
        _ -> nil
      end)

    unless pattern && Enum.all?(pattern, &match?({v, _, c} when is_atom(v) and is_atom(c), &1)),
      do: raise(ArgumentError, "#{who}: a tuple in block RAM takes a step whose state is written as its parts, " <>
                               "{raddr, bank} :: {u10, tuple(u8, 1024)}")

    {stmts, at, pattern}
  end

  defp var_name({v, _, _}), do: v

  defp one_type!({:tuple, [{w, s} | _] = ts}, m, who) when is_integer(w) do
    n = length(ts)

    unless Enum.all?(ts, &(&1 == {w, s})) and n >= 2 and Bitwise.band(n, n - 1) == 0,
      do: raise(ArgumentError, "#{who}: #{m} in block RAM is a tuple(t, n) of one integer type, n a power of two (2, 4, ... 1024)")

    {{w, s}, n}
  end

  defp one_type!(_, m, who),
    do: raise(ArgumentError, "#{who}: #{m} in block RAM is a tuple(t, n) of one integer type, n a power of two (2, 4, ... 1024)")

  defp init_parts!({:{}, _, ps}, n, _who) when length(ps) == n, do: ps
  defp init_parts!({a, b}, 2, _who), do: [a, b]

  defp init_parts!(init, _n, who),
    do: raise(ArgumentError, "#{who}: with a tuple in block RAM, the initial state is written as its parts, {0, Tuple.duplicate(0, 1024)} (got #{Macro.to_string(init)})")

  # the memory's content at power-on: n integers that fit its type
  defp contents!(ast, %{name: m, depth: n, type: {w, s}}, module, who) do
    values =
      case ast do
        {{:., _, [{:__aliases__, _, [:Tuple]}, :duplicate]}, _, [v, ^n]} -> List.duplicate(literal(v), n)
        {:{}, _, vs} -> Enum.map(vs, &literal/1)
        {a, b} -> [literal(a), literal(b)]
        {:@, _, [{a, _, _}]} -> (case Module.get_attribute(module, a), do: (t when is_tuple(t) -> Tuple.to_list(t); _ -> nil))
        _ -> nil
      end

    {lo, hi} = if s, do: {-Bitwise.bsl(1, w - 1), Bitwise.bsl(1, w - 1) - 1}, else: {0, Bitwise.bsl(1, w) - 1}

    unless is_list(values) and length(values) == n and Enum.all?(values, &(is_integer(&1) and &1 >= lo and &1 <= hi)),
      do: raise(ArgumentError, "#{who}: the initial #{m} is #{n} integers of its type: Tuple.duplicate(0, #{n}), a tuple, " <>
                               "or an attribute holding a tuple (got #{Macro.to_string(ast)})")

    Enum.map(values, &EHLS.unsigned(&1, w))
  end

  defp literal({:-, _, [n]}) when is_integer(n), do: -n
  defp literal(v), do: v

  # The memory and its versions (a variable bound to it, to put_elem of it, or to an if / cond / case one of whose
  # branches gives one) are values the circuit does not have: block RAM is read with elem(memory, i) and written with
  # put_elem(memory, i, v), the memory's own variable, as the step receives it. A version appears only as the value of
  # a binding, of a branch, or of the memory's own part of the next state; the memory's variable is not bound again.
  # The next state is a tuple of its parts where the memory's part is ({output, {raddr, bank2}}), written in the
  # last expression or in variables (and branches) that the last expression gives as the result or a part of it,
  # and such a variable is nothing else. A name bound to a version anywhere
  # in the step is taken as one everywhere (branches included).
  defp check_uses!(stmts, at, mems, slots, nparts, who) do
    {_before, [_destructuring | rest]} = Enum.split(stmts, at)
    holders = holders(rest, Map.new(mems, fn {m, _} -> {m, MapSet.new([m])} end), who)
    state = for k <- 0..(nparts - 1), do: (if m = slots[k], do: {:slot, m}, else: false)
    result = {:tuple, [false, {:tuple, state}]}

    case Enum.split(rest, -1) do
      {lead, [last]} ->
        env = %{holders: holders, names: Map.keys(mems), shaped: shapes(rest, last, result, who), who: who}
        for s <- lead, do: check(s, :discard, env)
        check(last, result, env)

      _ ->
        raise ArgumentError, "#{who}: with a tuple in block RAM, the step gives its result after matching the state's parts"
    end

    :ok
  end

  # the variables whose value is the next state or a tuple holding a part where a memory is (variable => its shape),
  # from the last expression back through the bindings
  defp shapes(stmts, last, result, who) do
    grow(stmts, demand(last, result, %{}))
  catch
    {:shapes, v} ->
      raise ArgumentError, "#{who}: #{v} is given as two different parts of the step's result: a variable holding " <>
                           "the next state (a memory in it) is one part of it"
  end

  defp grow(stmts, acc) do
    next =
      Macro.prewalk(stmts, acc, fn
        {:=, _, [{v, _, c}, rhs]} = n, a when is_atom(v) and is_atom(c) and is_map_key(a, v) -> {n, demand(rhs, a[v], a)}
        n, a -> {n, a}
      end)
      |> elem(1)

    if next == acc, do: acc, else: grow(stmts, next)
  end

  defp demand({v, _, c}, {:tuple, _} = shape, acc) when is_atom(v) and is_atom(c), do: shaped(acc, v, shape)

  # a match where such a value goes: its variable holds it too
  defp demand({:=, _, [{v, _, c}, rhs]}, {:tuple, _} = shape, acc) when is_atom(v) and is_atom(c),
    do: demand(rhs, shape, shaped(acc, v, shape))

  defp demand({:{}, _, es}, {:tuple, cs}, acc) when length(es) == length(cs),
    do: Enum.zip(es, cs) |> Enum.reduce(acc, fn {e, c}, a -> demand(e, c, a) end)

  defp demand({a, b}, {:tuple, [ca, cb]}, acc), do: demand(b, cb, demand(a, ca, acc))
  defp demand(ast, {:tuple, _} = shape, acc), do: Enum.reduce(values(ast), acc, &demand(&1, shape, &2))
  defp demand(_ast, _shape, acc), do: acc

  defp shaped(acc, v, shape) do
    case acc do
      %{^v => ^shape} -> acc
      %{^v => _} -> throw({:shapes, v})
      _ -> Map.put(acc, v, shape)
    end
  end

  # the expressions whose value an expression's value is: the last of a block, the branches, a match's value
  defp values({:__block__, _, [_ | _] = es}), do: [List.last(es)]
  defp values({:if, _, [_, kw]}) when is_list(kw), do: Keyword.values(kw)
  defp values({f, _, args}) when f in [:cond, :case] and is_list(args) do
    [kw | _] = Enum.reverse(args)
    for {:->, _, [_, e]} <- List.wrap(Keyword.get(kw, :do, [])), do: e
  end
  defp values({:=, _, [_, rhs]}), do: [rhs]
  defp values(_), do: []

  # check(ast, place, env): where the value of ast goes. false: no version of a memory may be its value; true: one
  # may (bound); :discard: a statement's, nowhere; {:slot, m}: the next state's part of m, a version of m;
  # {:tuple, places}: a tuple of those (the next state, the result)
  defp check({:@, _, _}, _place, _env), do: :ok

  defp check({v, _, c} = var, place, env) when is_atom(v) and is_atom(c) do
    cond do
      Map.has_key?(env.shaped, v) ->
        unless place == env.shaped[v],
          do: raise(ArgumentError, "#{env.who}: #{v} holds the next state, a memory in it: it is given as the step's " <>
                                   "result (or that part of it) and used for nothing else")

      Map.has_key?(env.holders, v) ->
        case place do
          p when p in [true, :discard] -> :ok
          {:slot, m} -> slot!(var, m, env)
          _ -> raise ArgumentError, memory_message(v, env.who)
        end

      true ->
        case place do
          {:slot, m} -> slot!(var, m, env)
          {:tuple, _} -> parts!(var, env)
          _ -> :ok
        end
    end
  end

  defp check(ast, false, env) when is_tuple(ast) and elem(ast, 0) in [:=, :__block__, :if, :cond, :case, :put_elem] do
    if held(ast, env.holders) != MapSet.new(),
      do: raise(ArgumentError, "#{env.who}: #{Macro.to_string(ast)} gives a memory (or a version of one): it is read with " <>
                               "elem, written with put_elem and passed on in the next state")

    check_(ast, false, env)
  end

  defp check(ast, place, env), do: check_(ast, place, env)

  defp check_({:=, _, [pattern, rhs]}, place, env) do
    for m <- env.names, binds?(pattern, m),
        do: raise(ArgumentError, "#{env.who}: #{m} is a memory: it is not bound again (#{m}2 = put_elem(#{m}, i, v))")

    case pattern do
      {v, _, c} when is_atom(v) and is_atom(c) ->
        # a variable holding the next state (its shape from shapes/4): matched as a statement or where that shape
        # goes, the match's value nowhere else
        case env.shaped do
          %{^v => shape} when place in [:discard, shape] ->
            check(rhs, shape, env)

          %{^v => _} ->
            raise ArgumentError, "#{env.who}: #{v} holds the next state, a memory in it: it is given as the step's " <>
                                 "result (or that part of it) and used for nothing else"

          _ ->
            if place in [true, false, :discard], do: check(rhs, true, env), else: check(rhs, place, env)
        end

      _ ->
        unless place in [true, false, :discard], do: parts!(rhs, env)
        check(rhs, false, env)
    end
  end

  defp check_({:__block__, _, es}, place, env) do
    {lead, last} = Enum.split(es, -1)
    for e <- lead, do: check(e, :discard, env)
    for e <- last, do: check(e, place, env)
    :ok
  end

  defp check_({:if, _, [c, clauses]}, place, env) when is_list(clauses) do
    check(c, false, env)
    for {_, e} <- clauses, do: check(e, place, env)
    :ok
  end

  defp check_({f, _, args}, place, env) when f in [:cond, :case] and is_list(args) do
    {subject, [kw]} = Enum.split(args, -1)
    for s <- subject, do: check(s, false, env)

    for {:->, _, [heads, e]} <- List.wrap(Keyword.get(kw, :do)) do
      for m <- env.names, binds?(heads, m) and f == :case,
          do: raise(ArgumentError, "#{env.who}: #{m} is a memory: it is not bound again (#{m}2 = put_elem(#{m}, i, v))")

      for h <- heads, do: check(h, false, env)
      check(e, place, env)
    end

    :ok
  end

  defp check_({f, _, [target | args]} = ast, place, env) when f in [:elem, :put_elem] do
    case target do
      {v, _, c} when is_atom(v) and is_atom(c) ->
        if Map.has_key?(env.holders, v) and v not in env.names,
          do: raise(ArgumentError, "#{env.who}: #{v} holds a version of a memory: read it with elem and write it with " <>
                                   "put_elem on the state's part as the step receives it, one write per step " <>
                                   "(put_elem(#{hd(env.names)}, i, v))")

        if Map.has_key?(env.shaped, v), do: check(target, false, env)

      _ ->
        if held(target, env.holders) != MapSet.new(),
          do: raise(ArgumentError, "#{env.who}: #{f} of #{Macro.to_string(target)}: a memory is read with elem and written " <>
                                   "with put_elem on its variable as the step receives it, one write per step")

        check(target, false, env)
    end

    for a <- args, do: check(a, false, env)

    case place do
      {:slot, m} -> slot!(ast, m, env)
      {:tuple, _} -> parts!(ast, env)
      _ -> :ok
    end
  end

  defp check_({:{}, _, es}, {:tuple, places}, env) when length(es) == length(places) do
    Enum.zip(es, places) |> Enum.each(fn {e, p} -> check(e, p, env) end)
  end

  defp check_({a, b}, {:tuple, [pa, pb]}, env) do
    check(a, pa, env)
    check(b, pb, env)
  end

  defp check_(ast, {:slot, m}, env), do: slot!(ast, m, env)
  defp check_(ast, {:tuple, _}, env), do: parts!(ast, env)

  defp check_({_, _, args}, _place, env) when is_list(args) do
    for a <- args, do: check(a, false, env)
    :ok
  end

  defp check_({a, b}, _place, env) do
    check(a, false, env)
    check(b, false, env)
  end

  defp check_(list, _place, env) when is_list(list) do
    for a <- list, do: check(a, false, env)
    :ok
  end

  defp check_(_, _place, _env), do: :ok

  defp slot!(ast, m, env) do
    unless held(ast, env.holders) == MapSet.new([m]),
      do: raise(ArgumentError, "#{env.who}: the next state's #{m} is #{m} as the step receives it or put_elem(#{m}, i, v) " <>
                               "(got #{Macro.to_string(ast)})")

    :ok
  end

  defp parts!(ast, env),
    do: raise(ArgumentError, "#{env.who}: with a tuple in block RAM, the next state is a tuple of its parts where a memory is in it " <>
                             "({output, {raddr, bank2}}), not #{Macro.to_string(ast)}")

  defp memory_message(v, who),
    do: "#{who}: #{v} is a memory (or a version of one): it is read with elem, written with put_elem and passed on in the " <>
          "next state (a name bound to a version of a memory anywhere in the step is one everywhere: give other values other names)"

  defp binds?(pattern, m) do
    Macro.prewalk(pattern, false, fn
      {:^, _, _}, acc -> {nil, acc}
      {^m, _, c} = n, _ when is_atom(c) -> {n, true}
      n, acc -> {n, acc}
    end)
    |> elem(1)
  end

  # the variables holding a memory or a version of one (variable => the memories it may hold), to a fixed point
  defp holders(stmts, known, who) do
    next =
      Macro.prewalk(stmts, known, fn
        {:=, _, [{v, _, c}, rhs]} = node, acc when is_atom(v) and is_atom(c) ->
          case held(rhs, acc) |> MapSet.union(Map.get(acc, v, MapSet.new())) do
            ms -> if MapSet.size(ms) == 0, do: {node, acc}, else: {node, Map.put(acc, v, ms)}
          end

        node, acc ->
          {node, acc}
      end)
      |> elem(1)

    for {v, ms} <- next, MapSet.size(ms) > 1,
        do: raise(ArgumentError, "#{who}: #{v} may hold #{ms |> Enum.sort() |> Enum.map_join(" or ", &to_string/1)}: each memory has its own versions")

    if next == known, do: known, else: holders(stmts, next, who)
  end

  # the memories an expression's value may be a version of
  defp held({v, _, c}, acc) when is_atom(v) and is_atom(c), do: Map.get(acc, v, MapSet.new())
  defp held({:put_elem, _, [t | _]}, acc), do: held(t, acc)
  defp held({:=, _, [_, rhs]}, acc), do: held(rhs, acc)
  defp held({:__block__, _, es}, acc), do: if(es == [], do: MapSet.new(), else: held(List.last(es), acc))
  defp held({:if, _, [_, clauses]}, acc) when is_list(clauses), do: union(for({_, e} <- clauses, do: held(e, acc)))
  defp held({f, _, args}, acc) when f in [:cond, :case] and is_list(args) do
    [kw | _] = Enum.reverse(args)
    union(for {:->, _, [_, e]} <- List.wrap(Keyword.get(kw, :do, [])), do: held(e, acc))
  end
  defp held(_, _acc), do: MapSet.new()

  defp union(sets), do: Enum.reduce(sets, MapSet.new(), &MapSet.union/2)

  # elem(m, i) a table read, put_elem(m, a, v) the write {1, a, v}; m itself stays (in the circuit {0, 0, 0})
  defp rewrite(body, mems) do
    Macro.prewalk(body, fn
      {:elem, meta, [{v, _, c}, i]} when is_atom(v) and is_atom(c) and is_map_key(mems, v) ->
        {:hw__at, meta, [{:@, [], [{mems[v].attr, [], nil}]}, i]}

      # a write at an index past the tuple writes nothing, as with the tuple in registers
      {:put_elem, meta, [{v, _, c}, a, x]} when is_atom(v) and is_atom(c) and is_map_key(mems, v) ->
        # the index evaluated once, as put_elem evaluates it, before the value
        at = {:"hw__at#{System.unique_integer([:positive])}", [], nil}
        inside = {:and, [], [{:>=, [], [at, 0]}, {:<, [], [at, mems[v].depth]}]}
        # (a constant one past the tuple is the error it is in registers: hw__index, checked where the circuit is made)
        index = {:hw__index, [], [a, mems[v].depth]}
        {:__block__, meta, [{:=, [], [at, index]}, {:{}, meta, [{:if, [], [inside, [do: 1, else: 0]]}, at, x]}]}

      node ->
        node
    end)
  end

  defp reads?(body, attr) do
    Macro.prewalk(body, false, fn
      {:hw__at, _, [{:@, _, [{^attr, _, _}]}, _]} = n, _ -> {n, true}
      n, acc -> {n, acc}
    end)
    |> elem(1)
  end
end
