defmodule EHLS.Table do
  @moduledoc false

  # Tables in the value circuits of the wiring: `Enum.at(@t, i)` (`table(@t, i)` once remembered) with @t a list of
  # integers of the module. They read as the CPU's table function does (EHLS.Compiler.table_funs): the index wraps to
  # the table's address bits and an index past the last entry reads 0.
  #
  # In logic (lut/2) a table is a tuple of its entries padded with zeros to a power of two, read with elem at the
  # index's low bits: a select per entry. Placed in block RAM (a large one, or one of `@ehls block_ram: :t`; place/7) a
  # table is read at a field of the clocked state: the read becomes an input of the step's circuit, which the backend
  # drives from a synchronous memory whose address register holds what that field holds (EHLS.Wiring, hls_wiring.py).

  @doc "`@t`'s entries, checked: a nonempty list of integers"
  def values!(module, t, who) do
    case Module.get_attribute(module, t) do
      [_ | _] = values ->
        if Enum.all?(values, &is_integer/1),
          do: values,
          else: raise(ArgumentError, "#{who}: @#{t} must be a list of integers")

      _ ->
        raise ArgumentError, "#{who}: @#{t} must be a list of integers"
    end
  end

  @doc "the address bits of a table of n entries (as the CPU's table function wraps the index)"
  def address_width(n), do: length(Integer.digits(max(n - 1, 1), 2))

  @doc "the type of a table's entries, as the circuit holds them: unsigned when none is negative"
  def type(values) do
    {lo, hi} = Enum.min_max(values)

    if lo < 0,
      do: {max(signed_bits(lo), signed_bits(hi)), true},
      else: {unsigned_bits(hi), false}
  end

  defp unsigned_bits(n), do: max(1, bit_len(n))
  # the two's complement bits of n: -1 one, -128 eight, 127 eight
  defp signed_bits(n) when n < 0, do: bit_len(-n - 1) + 1
  defp signed_bits(n), do: bit_len(n) + 1
  defp bit_len(0), do: 0
  defp bit_len(n), do: length(Integer.digits(n, 2))

  @doc "`body` with each table(@t, i) read in logic: of the entries' type (type/1), as the word in block RAM is"
  def lut(body, module, who, known \\ %{}) do
    Macro.prewalk(body, fn
      # a memory's word (EHLS.ClockedMemory), for EHLS.Range: any value of its type, read at the index as a table is
      # (entries outside the type's range, cast to it, range over the whole type; the index's address bits are read)
      {:hw__at, _, [{:@, _, [{t, _, _}]}, i]} when is_map_key(known, t) ->
        {w, signed} = known[t].type
        size = length(known[t].values)
        outside = if signed, do: Bitwise.bsl(1, w), else: -1
        word = {:elem, [], [{:{}, [], List.duplicate(outside, size)}, {:&&&, [], [i, size - 1]}]}
        {if(signed, do: :signed, else: :unsigned), [], [word, w]}

      {:hw__at, _, [{:@, _, [{t, _, _}]}, i]} ->
        values = values!(module, t, who)
        size = Bitwise.bsl(1, address_width(length(values)))
        {w, signed} = type(values)

        if is_integer(i) do
          # a constant index: the entry itself
          Enum.at(values, Bitwise.band(i, size - 1), 0)
        else
          padded = {:{}, [], values ++ List.duplicate(0, size - length(values))}
          {if(signed, do: :signed, else: :unsigned), [], [{:elem, [], [padded, {:&&&, [], [i, size - 1]}]}, w]}
        end

      node ->
        node
    end)
  end

  @doc """
  `body` with the reads of the tables `ts` (each read only at one field of the state, the variable `state` of type
  `state_type`) replaced by the variables of their words; with the placed tables:
  `%{table: t, var: v, type: entry type, field: the state's leaf, values: entries}`.
  """
  def place(body, ts, state, state_type, module, who, known \\ %{})
  def place(body, [], _state, _state_type, _module, _who, _known), do: {body, []}

  def place(body, ts, state, state_type, module, who, known) do
    # each word a variable no other can be: the step's own names are its business
    vars = Map.new(ts, &{&1, :"hw__rom#{System.unique_integer([:positive])}_#{&1}"})
    {body, {_env, placed}} = ev(body, {%{state => {:path, []}}, %{}}, %{ts: vars, stype: state_type, who: who, known: known})

    placed =
      for t <- ts do
        field = placed[t] || raise(ArgumentError, "#{who}: the step does not read #{shown(t, known)}")

        # a memory's (EHLS.ClockedMemory): its content at power-on and its declared type
        case known do
          %{^t => %{values: values, type: type}} -> %{table: t, var: vars[t], type: type, field: field, values: values}
          _ -> (values = values!(module, t, who); %{table: t, var: vars[t], type: type(values), field: field, values: values})
        end
      end

    {body, placed}
  end

  # The step in the order it is evaluated (as EHLS.MLIR evaluates it), knowing which variables hold a part of the
  # state (env) where each table is read. A call's arguments in order, a match binding for what follows (also inside an
  # expression, (pos = pos + 1) + 0); an if's condition binds for both branches and after, a branch's bindings are its
  # own; inside a fn or a for, no variable bound anywhere in it is known.
  defp ev({:__block__, m, es}, st, c) do
    {es, st} = Enum.map_reduce(es, st, &ev(&1, &2, c))
    {{:__block__, m, es}, st}
  end

  defp ev({:=, _, _} = match, st, c) do
    {match, st, _part} = valued(match, st, c)
    {match, st}
  end

  defp ev({:if, m, [condition, clauses]}, st, c) when is_list(clauses) do
    {condition, {env, placed}} = ev(condition, st, c)

    {clauses, placed} =
      Enum.map_reduce(clauses, placed, fn {k, branch}, placed ->
        {branch, {_branch_env, placed}} = ev(branch, {env, placed}, c)
        {{k, branch}, placed}
      end)

    {{:if, m, [condition, clauses]}, {env, placed}}
  end

  # a fn's clause, a reduce's: its parameters hide what they name, its body binds in order, nothing goes out
  defp ev({:->, m, [params, body]}, {env, placed}, c) do
    {body, {_inner, placed}} = ev(body, {Map.drop(env, bound(params)), placed}, c)
    {{:->, m, [params, body]}, {env, placed}}
  end

  # and / or: what the right side binds is not known after it (Elixir keeps it there)
  defp ev({op, m, [a, b]}, st, c) when op in [:and, :or, :&&, :||] do
    {a, {env, _} = st} = ev(a, st, c)
    {b, {_, placed}} = ev(b, st, c)
    {{op, m, [a, b]}, {Map.drop(env, binds(b)), placed}}
  end

  # a for: its generators hide what they name; nothing bound in it goes out
  defp ev({scope, m, args}, {env, placed}, c) when scope in [:fn, :for] do
    generated = for {:<-, _, [pattern, _]} <- args, do: pattern
    {args, {_inner, placed}} = Enum.map_reduce(args, {Map.drop(env, bound(generated)), placed}, &ev(&1, &2, c))
    {{scope, m, args}, {env, placed}}
  end

  defp ev({:hw__at, m, [{:@, _, [{t, _, _}]} = attr, i]}, st, c) do
    {i, {env, placed} = st, part} = valued(i, st, c)

    if Map.has_key?(c.ts, t) do
      # the read becomes the word: an index binding a variable would lose it
      if binds(i) != [],
        do: raise(ArgumentError, "#{c.who}: #{shown(t, c.known)} in block RAM takes an index that binds nothing (#{written(i)})")

      field = field!(i, part, t, c)

      case placed do
        %{^t => other} when other != field ->
          raise ArgumentError, "#{c.who}: #{shown(t, c.known)} in block RAM has one read port: read it at one field of the state"

        _ ->
          {{c.ts[t], [], nil}, {env, Map.put(placed, t, field)}}
      end
    else
      {{:hw__at, m, [attr, i]}, st}
    end
  end

  defp ev({v, _, ctx} = var, st, _c) when is_atom(v) and is_atom(ctx), do: {var, st}

  defp ev({op, m, args}, st, c) when is_list(args) do
    {op, st} = if is_atom(op), do: {op, st}, else: ev(op, st, c)
    {args, st} = Enum.map_reduce(args, st, &ev(&1, &2, c))
    {{op, m, args}, st}
  end

  defp ev({a, b}, st, c) do
    {a, st} = ev(a, st, c)
    {b, st} = ev(b, st, c)
    {{a, b}, st}
  end

  defp ev(list, st, c) when is_list(list), do: Enum.map_reduce(list, st, &ev(&1, &2, c))
  defp ev(other, st, _c), do: {other, st}

  # An expression evaluated as ev does, with what part of the state its value is, taken as each piece is evaluated
  # ({pos, (pos = n)} holds the state's pos first): {:path, indices} of the state's tuples, {:tuple, parts} or nil
  defp valued({v, _, ctx} = var, {env, _} = st, _c) when is_atom(v) and is_atom(ctx), do: {var, st, env[v]}

  defp valued({a, b}, st, c) do
    {{:{}, _, [a, b]}, st, part} = valued({:{}, [], [a, b]}, st, c)
    {{a, b}, st, part}
  end

  defp valued({:{}, m, es}, st, c) do
    {es, {st, parts}} =
      Enum.map_reduce(es, {st, []}, fn e, {st, parts} ->
        {e, st, p} = valued(e, st, c)
        {e, {st, [p | parts]}}
      end)

    {{:{}, m, es}, st, {:tuple, Enum.reverse(parts)}}
  end

  # a cast to the type a part of the state already has (a helper's argument, inlined): that part
  defp valued({f, m, [a, n]}, st, c) when f in [:signed, :unsigned] and is_integer(n) do
    {a, st, part} = valued(a, st, c)

    part =
      with {:path, path} <- part,
           {^n, signed} when signed == (f == :signed) <- type_at(c.stype, path) do
        part
      else
        _ -> nil
      end

    {{f, m, [a, n]}, st, part}
  end

  # elem(t, k) at a constant k of a part of the state: that part's k-th
  defp valued({:elem, m, [t, k]}, st, c) when is_integer(k) and k >= 0 do
    {t, st, part} = valued(t, st, c)

    part =
      case part do
        {:path, path} -> {:path, path ++ [k]}
        {:tuple, parts} -> Enum.at(parts, k)
        _ -> nil
      end

    {{:elem, m, [t, k]}, st, part}
  end

  defp valued({:=, m, [pattern, value]}, st, c) do
    {value, {env, placed}, part} = valued(value, st, c)
    {{:=, m, [pattern, value]}, {bind(pattern, part, env), placed}, part}
  end

  defp valued({:__block__, m, [_ | _] = es}, st, c) do
    {init, [last]} = Enum.split(es, -1)
    {init, st} = Enum.map_reduce(init, st, &ev(&1, &2, c))
    {last, st, part} = valued(last, st, c)
    {{:__block__, m, init ++ [last]}, st, part}
  end

  defp valued(ast, st, c) do
    {ast, st} = ev(ast, st, c)
    {ast, st, nil}
  end

  defp bind({v, _, c}, p, env) when is_atom(v) and is_atom(c), do: if(p, do: Map.put(env, v, p), else: Map.delete(env, v))
  defp bind({a, b}, p, env), do: bind({:{}, [], [a, b]}, p, env)

  defp bind({:{}, _, pats}, p, env) do
    parts =
      case p do
        {:path, path} -> for i <- 0..(length(pats) - 1), do: {:path, path ++ [i]}
        {:tuple, ps} when length(ps) == length(pats) -> ps
        _ -> List.duplicate(nil, length(pats))
      end

    Enum.zip(pats, parts) |> Enum.reduce(env, fn {pat, p}, env -> bind(pat, p, env) end)
  end

  defp bind(pattern, _p, env), do: Enum.reduce(bound(pattern), env, &Map.delete(&2, &1))

  defp bound(ast) do
    {_, vars} =
      Macro.prewalk(ast, [], fn
        {v, _, c} = n, acc when is_atom(v) and is_atom(c) -> {n, [v | acc]}
        n, acc -> {n, acc}
      end)

    vars
  end

  # the variables bound anywhere in an expression (a match, a clause's pattern, a generator)
  defp binds(ast) do
    {_, vars} =
      Macro.prewalk(ast, [], fn
        {:=, _, [pattern, _]} = n, acc -> {n, bound(pattern) ++ acc}
        {:->, _, [patterns, _]} = n, acc -> {n, bound(patterns) ++ acc}
        {:<-, _, [pattern, _]} = n, acc -> {n, bound(pattern) ++ acc}
        n, acc -> {n, acc}
      end)

    vars
  end

  defp field!(i, part, t, %{stype: stype, who: who, known: known}) do
    with {:path, path} <- part,
         {:ok, field} <- leaf(stype, path) do
      field
    else
      _ ->
        raise ArgumentError,
              "#{who}: #{shown(t, known)} in block RAM is read at a field of the state: " <>
                if(known[t], do: "elem(#{known[t].name}, field) ", else: "Enum.at(@#{t}, field) ") <>
                "with field a part of the state as the step receives it (#{written(i)} is not)"
    end
  end

  # a table, or a memory of the state (EHLS.ClockedMemory) by the step's name for it
  defp shown(t, known), do: if(known[t], do: "#{known[t].name}", else: "@#{t}")

  # an expression as written: without the prefixes inlining gives the variables
  defp written(ast), do: Regex.replace(~r/hw__c\d+_/, Macro.to_string(ast), "")

  defp type_at(type, []), do: type
  defp type_at({:tuple, fields}, [i | rest]) when i < length(fields), do: type_at(Enum.at(fields, i), rest)
  defp type_at(_, _), do: nil

  # the index of the scalar at path among the state's scalars (EHLS.Range.leaves order)
  defp leaf({w, _}, []) when is_integer(w), do: {:ok, 0}

  defp leaf({:tuple, fields}, [i | rest]) when i < length(fields) do
    before = fields |> Enum.take(i) |> Enum.map(&length(EHLS.Range.leaves(&1))) |> Enum.sum()

    case leaf(Enum.at(fields, i), rest) do
      {:ok, k} -> {:ok, before + k}
      error -> error
    end
  end

  defp leaf(_, _), do: :error
end
