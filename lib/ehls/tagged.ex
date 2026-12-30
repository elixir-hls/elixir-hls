defmodule EHLS.Tagged do
  @moduledoc false
  # Types of several shapes: `{:add, u32, u32} | {:keep, u32} | :none`, in a @spec wherever a type stands. In a circuit such a value is a tuple of
  # integers, {the member's number, its values}; the members share the places of their values: of those of one sign and packed size the k-th of each on the k-th
  # place, as wide as the widest there (0 where a member has none).
  #
  # The functions as Elixir compiled them keep the atoms. Before the rest of the compiler sees the definitions, circuits/3 turns each into one of
  # plain tuples: a function whose @spec has such a type becomes `f__t`, which on the CPU is f itself between two conversions (wrappers/1), so
  # that what is checked against a circuit is the function as written. The instances' ends on the CPU convert too (layout/2).
  #
  # A type here: {n, signed?} | {:tuple, types} | {:chunk, type, n} (tuple(t, n)) | {:tagged, [{atom, nil or types}]} | {:list | :stream, type} | {:list, type, n} |
  # {:other, ast}, one that has no such type in it.

  # ---- the types

  # (true and false are EHLS's 1 and 0)
  defp atom?(a), do: is_atom(a) and a not in [true, false, nil]

  # A union's members, [{atom, nil | types' ASTs}]; nil when it is no such type. Two of one atom and size: nothing tells them apart
  def members({:|, _, _} = t) do
    ms = member(t)
    shapes = for {a, ts} <- ms, do: {a, ts && length(ts)}
    if :none not in ms and shapes == Enum.uniq(shapes), do: ms
  end

  def members(_), do: nil

  defp member({:|, _, [a, b]}), do: member(a) ++ member(b)
  defp member({a, t}), do: [if(atom?(a), do: {a, [t]}, else: :none)]
  defp member({:{}, _, [a | ts]}), do: [if(atom?(a), do: {a, ts}, else: :none)]
  defp member(a), do: [if(atom?(a), do: {a, nil}, else: :none)]

  def parse(ast) do
    case ast do
      {:list, _, [t, n]} -> wrap(parse(t), &{:list, &1, n}, ast)
      {:list, _, [t]} -> wrap(parse(t), &{:list, &1}, ast)
      {:stream, _, [t]} -> wrap(parse(t), &{:stream, &1}, ast)
      {:tuple, _, [t, n]} -> wrap(parse(t), &{:chunk, &1, n}, ast)
      [t] -> wrap(parse(t), &{:list, &1, 1}, ast)
      {t, _, c} when is_atom(t) and (is_atom(c) or c == []) -> scalar(t) || {:other, ast}
      _ ->
        case members(ast) do
          nil ->
            case ast do
              {a, b} -> tuple([a, b], ast)
              {:{}, _, ts} -> tuple(ts, ast)
              _ -> {:other, ast}
            end

          ms ->
            {:tagged, for({a, ts} <- ms, do: {a, ts && Enum.map(ts, &parse/1)})}
        end
    end
  end

  # (one without atoms goes on as it was written: a tuple(t, n) of a state is a memory)
  defp wrap(t, make, ast), do: if(tagged?(t), do: make.(t), else: {:other, ast})
  defp tuple(ts, _ast), do: {:tuple, Enum.map(ts, &parse/1)}

  defp scalar(t) do
    case Atom.to_string(t) do
      <<s, bits::binary>> when s in [?u, ?s] -> with({n, ""} when n in 1..64 <- Integer.parse(bits), do: {n, s == ?s}, else: (_ -> nil))
      _ -> nil
    end
  end

  # (:lost, made of such a value, and of which type is not known: it goes where nothing looks into it)
  def tagged?(nil), do: false
  def tagged?(:lost), do: true
  def tagged?({:tagged, _}), do: true
  def tagged?({:tuple, ts}), do: Enum.any?(ts, &tagged?/1)
  def tagged?({:chunk, t, _}), do: tagged?(t)
  def tagged?({k, t}) when k in [:list, :stream], do: tagged?(t)
  def tagged?({:list, t, _}), do: tagged?(t)
  def tagged?(_), do: false

  # a tuple(t, n) as the tuple it is
  defp open({:chunk, t, n}), do: {:tuple, List.duplicate(t, n)}
  defp open({:other, {:tuple, _, [t, n]}}) when is_integer(n), do: {:tuple, List.duplicate(parse(t), n)}
  defp open(t), do: t

  # what is in the circuit: {tag bits, places [{bits, signed?}], members [{atom, nil | types, the places of its values}]}
  def shape({:tagged, ms}, wider) do
    {members, places} =
      Enum.map_reduce(ms, [], fn {a, ts}, places ->
        leaves = Enum.flat_map(ts || [], &leaves/1)

        {at, {places, _}} =
          Enum.map_reduce(leaves, {places, MapSet.new()}, fn {n, s}, {places, taken} ->
            case Enum.find_index(Enum.with_index(places), fn {place, i} -> kind(place) == kind({n, s}) and i not in taken end) do
              nil -> {length(places), {places ++ [{n, s}], MapSet.put(taken, length(places))}}
              i -> {i, {List.update_at(places, i, fn {m, s} -> {max(m, n), s} end), MapSet.put(taken, i)}}
            end
          end)

        {{a, ts, at}, places}
      end)

    {max(length(Integer.digits(length(ms) - 1, 2)), 1) + wider, places, members}
  end

  # what shares a place: values of a sign and of as many bytes when packed
  defp kind({n, s}), do: {s, EHLS.packed_size({n, s})}

  # a type's values one after the other, those of a type like this its number and places
  defp leaves({n, s}) when is_integer(n) and is_boolean(s), do: [{n, s}]
  defp leaves({:tuple, ts}), do: Enum.flat_map(ts, &leaves/1)

  defp leaves({:tagged, _} = t) do
    {bits, places, _} = shape(t, 0)
    [{bits, false} | places]
  end

  defp leaves({:chunk, _, _} = t), do: t |> open() |> leaves()
  defp leaves({:other, {:tuple, _, [_, n]}} = t) when is_integer(n), do: t |> open() |> leaves()
  defp leaves(t), do: raise(ArgumentError, "a tuple {:atom, ...} holds integers and tuples of them, not #{Macro.to_string(ast(t, 0))}")

  # the type of the circuit, as it is written
  def ast({n, s}, _) when is_integer(n), do: {:"#{if s, do: "s", else: "u"}#{n}", [], nil}
  def ast({:tuple, ts}, w), do: tup(Enum.map(ts, &ast(&1, w)))
  def ast({:chunk, t, n}, w), do: {:tuple, [], [ast(t, w), n]}
  def ast({:list, t}, w), do: {:list, [], [ast(t, w)]}
  def ast({:stream, t}, w), do: {:stream, [], [ast(t, w)]}
  def ast({:list, t, 1}, w), do: [ast(t, w)]
  def ast({:list, t, n}, w), do: {:list, [], [ast(t, w), n]}
  def ast({:other, ast}, _), do: ast

  def ast({:tagged, _} = t, w) do
    {bits, places, _} = shape(t, wide(w, t))
    tup(Enum.map([{bits, false} | places], &ast(&1, w)))
  end

  # (of two values as Elixir has it)
  defp tup([a, b]), do: {a, b}
  defp tup(es), do: {:{}, [], es}

  # its type as EHLS.Compiler has it
  def spec({:tuple, ts}, w), do: {:tuple, Enum.map(ts, &spec(&1, w))}
  def spec({:chunk, _, _} = t, w), do: t |> open() |> spec(w)
  def spec({:other, {:tuple, _, [_, _]}} = t, w), do: t |> open() |> spec(w)
  def spec({:other, _}, _), do: nil
  def spec({k, t}, w) when k in [:list, :stream], do: spec(t, w)
  def spec({:list, t, _}, w), do: spec(t, w)
  def spec({:tagged, _} = t, w), do: with({bits, places, _} = shape(t, wide(w, t)), do: {:tuple, [{bits, false} | places]})
  def spec(t, _), do: t

  # (bits more for the number: two types of one module never look the same in the circuit)
  defp wide(w, t) when is_map(w), do: Map.get(w, t, 0)
  defp wide(w, _), do: w

  # ---- values

  # (generated: Elixir does not warn of a member the function never gives)
  # An expression that turns `x`, an expression, into the circuit's tuple (:flat) or back (:tagged): a clause for each member
  def convert(x, t, dir) do
    case with({:chunk, _, _} <- t, do: open(t)) do
      {:tagged, _} ->
        {_, places, members} = shape(t, 0)

        arms =
          for {{a, ts, at}, n} <- Enum.with_index(members) do
            {pattern, binds, words} = opened(ts || [], dir)
            got = Map.new(Enum.zip(at, words))
            value = tup([a | pattern])
            value = if ts, do: value, else: a

            case dir do
              :flat -> {:->, [generated: true], [[value], block(binds ++ [tup([n | for(i <- 0..(length(places) - 1)//1, do: Map.get(got, i, 0))])])]}
              :tagged -> {:->, [generated: true], [[tup([n | for(i <- 0..(length(places) - 1)//1, do: Map.get(got, i, {:_, [], nil}))])], value]}
            end
          end

        {:case, [generated: true], [x, [do: arms]]}

      {:tuple, ts} ->
        vars = for _ <- ts, do: fresh()
        {:case, [generated: true], [x, [do: [{:->, [generated: true], [[tup(vars)], tup(Enum.zip_with(vars, ts, &convert(&1, &2, dir)))]}]]]}

      {k, e} when k in [:list, :stream] -> if tagged?(e), do: each(x, e, dir), else: x
      {:list, e, _} -> if tagged?(e), do: each(x, e, dir), else: x
      _ -> x
    end
  end

  defp each(x, t, dir), do: with(v = fresh(), do: quote(do: :lists.map(fn unquote(v) -> unquote(convert(v, t, dir)) end, unquote(x))))

  # a member's values: {what stands in it, what is bound for its words (:flat), its words}
  defp opened(ts, dir) do
    parts =
      for t <- ts do
        case open(t) do
          {:tuple, ts} -> with({p, b, ws} <- opened(ts, dir), do: {tup(p), b, ws})
          {:tagged, _} ->
            ws = for _ <- leaves(t), do: fresh()
            v = fresh()
            if dir == :flat, do: {v, [{:=, [], [tup(ws), convert(v, t, :flat)]}], ws}, else: {convert(tup(ws), t, :tagged), [], ws}
          _ -> with(v = fresh(), do: {v, [], [v]})
        end
      end

    {Enum.map(parts, &elem(&1, 0)), Enum.flat_map(parts, &elem(&1, 1)), Enum.flat_map(parts, &elem(&1, 2))}
  end

  # At an instance's ends on the CPU: elements of the type `spec` (EHLS.Compiler's), a list of them or a binary (which stays), with the atoms;
  # `types` the module's (circuits/4). Nothing is added where a type has none
  def given(x, spec, types), do: at_end(x, spec, types, :flat)
  def back(x, spec, types), do: at_end(x, spec, types, :tagged)
  def given_one(x, spec, types), do: with(t when t != nil <- of(spec, types), do: convert(x, t, :flat), else: (_ -> x))

  # one value (or :ok, of a call that does not wait)
  def back_one(x, spec, types) do
    case of(spec, types) do
      nil -> x
      t -> with(v = fresh(), do: quote(do: case(unquote(x), do: (:ok -> :ok; unquote(v) -> unquote(convert(whole(v, t), t, :tagged))))))
    end
  end

  defp at_end(x, spec, types, dir) do
    case of(spec, types) do
      nil -> x
      t -> with(v = fresh(), do: quote(do: case(unquote(x), do: (unquote(v) when is_list(unquote(v)) -> unquote(each(v, t, dir)); unquote(v) -> unquote(v)))))
    end
  end

  # what a type of the compiler's is, nil without atoms in it
  def of(spec, types) when spec != nil and is_map(types) and types != %{}, do: with(t = known(spec, types), do: if(tagged?(t), do: t))
  def of(_, _), do: nil

  # the compiler's type of one as it is written, `types` the module's; nil without atoms in it
  def of_ast(ast, types) do
    bare = fn t -> Macro.prewalk(t, &Macro.update_meta(&1, fn _ -> [] end)) end
    t = parse(bare.(ast))

    if tagged?(t) do
      types = Map.new(types, fn {s, u} -> {s, bared(u, bare)} end)
      for u <- within(t), u not in Map.values(types), do: raise(ArgumentError, "#{text(u)}: no function of the module takes or gives this type")
      # (how many bits more its number has here)
      more = for {{:tuple, [{bits, _} | _]}, u} <- types, into: %{}, do: {u, bits - elem(shape(u, 0), 0)}
      spec(t, more)
    end
  end

  defp bared({:other, ast}, bare), do: {:other, bare.(ast)}
  defp bared(t, bare) when is_tuple(t), do: t |> Tuple.to_list() |> bared(bare) |> List.to_tuple()
  defp bared(ts, bare) when is_list(ts), do: Enum.map(ts, &bared(&1, bare))
  defp bared(t, _), do: t

  # a type of the compiler's with what is known of it
  def known_of(spec, types), do: if(spec in [nil, :any], do: nil, else: known(spec, types))

  # whether two types of the compiler's (of one module) are the same where one has atoms: the numbers of the members are a type's own
  def alike?(a, b, types), do: types == %{} or fits?(known(a, types), known(b, types))

  # how a type is written, nil without atoms in it
  def written(spec, types), do: with(t when t != nil <- of(spec, types), do: text(t))

  # where in a type there are atoms, and how that is written; nil in the other places
  def shapes(spec, types), do: if(of(spec, types), do: spec |> known(types) |> marked())

  defp marked({:tagged, _} = t), do: text(t)
  defp marked({:tuple, ts}), do: Enum.map(ts, &marked/1)
  defp marked(_), do: nil

  # a type of another module's circuits as this one's (the number of a type may be of more bits there)
  def here(spec, theirs, mine) do
    case spec do
      {:tuple, _} when is_map_key(theirs, spec) -> Enum.find_value(mine, spec, fn {s, t} -> if(t == theirs[spec], do: s) end)
      {:tuple, ts} -> {:tuple, Enum.map(ts, &here(&1, theirs, mine))}
      _ -> spec
    end
  end

  defp known({:list, n, t}, types), do: {:list, known(t, types), n}
  defp known({:tuple, ts} = spec, types), do: with(%{^spec => t} <- types, do: t, else: (_ -> {:tuple, Enum.map(ts, &known(&1, types))}))
  defp known(spec, _), do: spec

  # random words as those of a value of such a type, for the checks: a member's number, each value cut to its type, 0 in the places it does not use
  def legal(words, type, module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :__ehls_tagged__, 0),
      do: with({ws, rest} <- legal(type |> from_names(), words, module.__ehls_tagged__(), :walk), do: ws ++ rest), else: words
  end

  defp legal({:tuple, specs} = spec, words, types, :walk) do
    case types do
      %{^spec => t} ->
        {[n | places], rest} = Enum.split(words, length(leaves(t)))
        {_, _, members} = shape(t, 0)
        n = Integer.mod(n, length(members))
        {_, ts, at} = Enum.at(members, n)
        cut = fn {{bits, s}, i} -> {i, EHLS.wrap(Enum.at(places, i), bits, s)} end
        got = (ts || []) |> Enum.flat_map(&leaves/1) |> Enum.zip(at) |> Map.new(cut)
        got = nested(ts || [], at, got)
        {[n | for(i <- 0..(length(places) - 1)//1, do: Map.get(got, i, 0))], rest}

      _ ->
        Enum.reduce(specs, {[], words}, fn s, {done, words} -> with({ws, rest} <- legal(s, words, types, :walk), do: {done ++ ws, rest}) end)
    end
  end

  defp legal(_, [w | rest], _, :walk), do: {[w], rest}

  # (a value of such a type within one: legal too)
  defp nested(ts, at, got) do
    {got, []} =
      Enum.reduce(ts, {got, at}, fn t, {got, at} ->
        {mine, rest} = Enum.split(at, length(leaves(t)))

        got =
          case open(t) do
            {:tuple, ts} -> nested(ts, mine, got)
            {:tagged, _} = t ->
              {ws, []} = legal(spec(t, 0), Enum.map(mine, &got[&1]), %{spec(t, 0) => t}, :walk)
              Map.merge(got, Map.new(Enum.zip(mine, ws)))
            _ -> got
          end

        {got, rest}
      end)

    got
  end

  # "u8", a tuple a list of them (.sig)
  defp from_names(ts) when is_list(ts), do: {:tuple, Enum.map(ts, &from_names/1)}
  defp from_names(<<s, n::binary>>), do: {String.to_integer(n), s == ?s}

  defp text({:tagged, ms}), do: Enum.map_join(ms, " | ", fn {a, ts} -> if ts, do: "{#{Enum.join([inspect(a) | Enum.map(ts, &text/1)], ", ")}}", else: inspect(a) end)
  defp text({:tuple, ts}), do: "{#{Enum.map_join(ts, ", ", &text/1)}}"
  defp text(t) when t in [nil, :lost], do: "_"
  defp text({:chunk, t, n}), do: "tuple(#{text(t)}, #{n})"
  defp text(t), do: t |> ast(0) |> Macro.to_string()

  # ---- the definitions

  @doc """
  The definitions `[{head, body, line}]` and the instances without atoms: `{defs, instances, types, reads}`, `types` the circuit's type of
  each (`spec/2`) with what it is, none when the module has none, `reads` of an instance what `f(:get, n)`, an agent's state, and `f(:value, h)` read of such a type. `each.(name, line, fun)` runs what turns one function (EHLS.Compiler.circuit).
  """
  def circuits(defs, instances, module, each) do
    fns = Map.new(defs, fn {head, _, _} -> with({name, params, ret} <- signature(head), do: {name, {params, ret}}) end)
    types = for({ps, r} <- Map.values(fns), t <- ps ++ [r], u <- within(t), uniq: true, do: u)

    if types == [] do
      {defs, instances, %{}, %{}}
    else
      # apart from each other and from every tuple of the module
      plain = for {ps, r} <- Map.values(fns), t <- ps ++ [r], s <- tuples(t), into: MapSet.new(), do: s

      {w, _} =
        Enum.reduce(types, {%{}, plain}, fn t, {w, seen} ->
          more = Enum.find(0..32, &(spec(t, &1) not in seen))
          {Map.put(w, t, more), MapSet.put(seen, spec(t, more))}
        end)

      env = %{fns: fns, w: w, vars: %{}, module: module, targets: %{}, agents: %{}, chain: false, given: []}
      by_name = Enum.group_by(defs, fn {head, _, _} -> head_name(head) end)

      defs =
        defs
        |> Enum.uniq_by(fn {head, _, _} -> head_name(head) end)
        |> Enum.flat_map(fn {head, _, line} -> each.(head_name(head), line, fn -> clauses(by_name[head_name(head)], env) end) end)

      reads = for {head, _, chain, _} <- instances, into: %{}, do: {elem(EHLS.Pipeline.head!(head), 0), reads(chain, fns)}
      instances =
        for {head, opts, chain, line} <- instances do
          EHLS.Error.at(line, fn ->
            env = %{env | agents: agents(chain, fns), chain: true}
            {chain, t} = ex(chain, nil, env)
            # (initial: of an instance of values is one its function gives)
            opts = with(true <- Keyword.keyword?(opts) and tagged?(t), {:ok, v} <- Keyword.fetch(opts, :initial), do: Keyword.put(opts, :initial, elem(ex(v, t, env), 0)), else: (_ -> opts))
            {head, opts, chain, line}
          end)
        end
      {defs, instances, Map.new(types, fn t -> {spec(t, w[t]), t} end), reads}
    end
  end

  # the types of the instance's agents, by the names of its variables: those of the functions they are used with
  defp agents(chain, fns) do
    chain
    |> Macro.prewalk(%{}, fn
      {f, _, [{n, _, c}, {:&, _, [{:/, _, [{g, _, _}, 2]}]}]} = e, acc when f in [:ehls_get_and_update, :ehls_update] and is_atom(c) ->
        {e, with(%{^g => {[_, t], _}} <- fns, do: Map.put_new(acc, n, t), else: (_ -> acc))}

      e, acc ->
        {e, acc}
    end)
    |> elem(1)
  end

  # {:state | :value, name, type}: an agent's state, and hold(h) after such a function
  defp reads(chain, fns) do
    of = fn args -> Enum.find_value(args, fn {:&, _, [{:/, _, [{f, _, c}, _]}]} when is_atom(f) and is_atom(c) -> fns[f]; _ -> nil end) end

    gives = fn
      {:|>, _, [_, {f, _, args}]} when f in [:map, :transform, :ehls_get_and_update] -> {f, of.(args)}
      {f, _, args} when f in [:map, :transform] -> {f, of.(args)}
      _ -> nil
    end

    held = fn before, h ->
      case gives.(before) do
        {:map, {_, t}} -> [{:value, h, t}]
        {f, {_, {:tuple, [t, _]}}} when f != :map -> [{:value, h, with({:list, t, 1} <- t, do: t)}]
        _ -> []
      end
    end

    chain
    |> Macro.prewalk([], fn
      {:|>, _, [before, {:hold, _, [h]}]} = n, acc -> {n, held.(before, h) ++ acc}
      {:hold, _, [before, h]} = n, acc -> {n, held.(before, h) ++ acc}
      n, acc -> {n, acc}
    end)
    |> elem(1)
    |> Kernel.++(for {n, t} <- agents(chain, fns), do: {:state, n, t})
    |> Enum.filter(fn {_, _, t} -> tagged?(t) end)
  end

  # `x`, what the instance's `what` (:state, :value) named by the variable `n` gives, with the atoms
  def read_back(x, reads, what, n) do
    case for({^what, h, t} <- reads || [], do: {:->, [], [[h], convert(whole(x, t), t, :tagged)]}) do
      [] -> x
      arms -> {:case, [], [n, [do: arms ++ [{:->, [], [[{:_, [], nil}], x]}]]]}
    end
  end

  # (a value of one word is read as that)
  # (or as its words one after the other)
  defp whole(x, t) do
    vars = for _ <- 1..count(spec(t, 0)), do: fresh()
    {value, []} = nest(spec(t, 0), vars)

    case vars do
      [n] -> quote(do: case(unquote(x), do: (unquote(n) when is_integer(unquote(n)) -> unquote(value); t -> t)))
      [v | _] ->
        words = Enum.reduce(tl(vars), quote(do: is_integer(unquote(v))), fn v, g -> quote(do: unquote(g) and is_integer(unquote(v))) end)
        quote(do: case(unquote(x), do: (unquote(tup(vars)) when unquote(words) -> unquote(value); t -> t)))
    end
  end

  defp count({:tuple, ts}), do: Enum.sum_by(ts, &count/1)
  defp count(_), do: 1

  defp nest({:tuple, ts}, vs), do: with({es, vs} <- Enum.map_reduce(ts, vs, &nest/2), do: {tup(es), vs})
  defp nest(_, [v | vs]), do: {v, vs}

  # the types with atoms in one, outermost
  defp within({:tagged, _} = t), do: [t]
  defp within({:tuple, ts}), do: Enum.flat_map(ts, &within/1)
  defp within({:chunk, t, _}), do: within(t)
  defp within({k, t}) when k in [:list, :stream], do: within(t)
  defp within({:list, t, _}), do: within(t)
  defp within(_), do: []

  defp tuples({:tuple, ts} = t), do: if(tagged?(t), do: [], else: [spec(t, 0)]) ++ Enum.flat_map(ts, &tuples/1)
  defp tuples({:chunk, _, _} = t), do: t |> open() |> tuples()
  defp tuples({:other, {k, _, [t | _]} = ast}) when k in [:list, :stream, :tuple], do: tuples(parse(t)) ++ if(k == :tuple, do: [spec({:other, ast}, 0)], else: [])
  defp tuples({k, t}) when k in [:list, :stream], do: tuples(t)
  defp tuples({:list, t, _}), do: tuples(t)
  defp tuples(_), do: []

  defp head_name({:when, _, [h, _]}), do: head_name(h)
  defp head_name({:"::", _, [{name, _, _}, _]}), do: name

  defp signature({:when, _, [h, _]}), do: signature(h)
  defp signature({:"::", _, [{name, _, params}, ret]}), do: {name, Enum.map(params || [], &(param(&1) |> elem(1) |> parse())), parse(ret)}

  defp param({:\\, _, [p, _]}), do: param(p)
  defp param({:"::", _, [p, t]}), do: {p, t}
  defp param(p), do: {p, {:_, [], nil}}

  defp tagged_fn?({ps, r}), do: Enum.any?([r | ps], &tagged?/1)

  # the name in the circuits
  def name(f), do: :"#{f}__t"
  defp name(f, env), do: if(tagged_fn?(env.fns[f]), do: name(f), else: f)

  # a function's clauses. Where they have a pattern for every value, the last one takes what is left: a circuit has a value for every input
  defp clauses(cs, env) do
    parts =
      for {head, body, line} <- cs do
        {guard, {:"::", hm, [{f, m, params}, _]}} = with({:when, _, [h, g]} <- head, do: {g, h}, else: (h -> {nil, h}))
        {f, hm, m, params, guard, body, line}
      end

    {f, _, _, params, _, _, line} = hd(parts)
    {types, ret} = env.fns[f]
    # (a function of streams is a part of an instance)
    env = %{env | chain: Enum.any?([ret | types], &match?({k, _} when k == :stream, &1)) or Enum.any?([ret | types], &match?({:other, {:stream, _, _}}, &1))}
    if tagged_fn?(env.fns[f]) or Enum.any?(parts, fn {_, _, _, ps, _, _, _} -> length(ps) != length(params) end), do: EHLS.Error.at(line, fn -> EHLS.Definition.one_arity!(f, Enum.map(cs, &elem(&1, 0))) end)
    rows = for {_, _, _, params, guard, _, _} <- parts, do: {Enum.map(params, &elem(param(&1), 0)), guard}

    if not Enum.any?([ret | types], &tagged?/1) and not Enum.any?(parts, fn {_, _, _, _, _, body, _} -> atoms?(body, env) end) do
      cs
    else
      EHLS.Error.at(line, fn ->
        all? = length(params) == length(types) and Enum.any?(types, &tagged?/1) and exhaustive?(rows, types)
        last = length(parts) - 1

        for {{f, hm, m, params, guard, body, line}, i} <- Enum.with_index(parts) do
          open? = all? and i == last and guard == nil

          {params, {binds, env}} =
            Enum.zip(params, types)
            |> Enum.map_reduce({[], env}, fn {p, t}, {binds, env} ->
              {pattern, _} = param(p)
              {pattern, more, env} = pat(pattern, t, env, open?)
              {put_param(p, pattern, ast(t, env.w)), {binds ++ more, env}}
            end)

          guard = guard && put_in_guard(elem(ex(guard, nil, env), 0), binds)
          {e, wrap} = with([do: e] <- body, do: {e, &[do: &1]}, else: (e -> {e, & &1}))
          {e, _} = ex(e, ret, env)
          mark = with(%{} = d <- hm[:ehls_def], true <- tagged_fn?(env.fns[f]), do: [ehls_def: Map.merge(d, %{made: true, module: env.module})], else: (_ -> []))
          head = {:"::", Keyword.merge(hm, mark), [{name(f, env), m, params}, ast(ret, env.w)]}
          {if(guard, do: {:when, [], [head, guard]}, else: head), wrap.(block(binds ++ [e])), line}
        end
      end)
    end
  end

  # whether something in it is of a function with such types, or an atom that may be a value
  defp atoms?(body, env) do
    {_, found} =
      Macro.prewalk(body, false, fn
        {:=, _, [_, e]} = n, acc -> {n, acc or Enum.any?(values(e), &(atom?(&1) or atom?(hd(tuple_items(&1) || [0]))))}
        {:/, _, [{f, _, c}, _]} = n, acc when is_atom(f) and is_atom(c) -> {n, acc or (is_map_key(env.fns, f) and tagged_fn?(env.fns[f]))}
        {f, _, args} = n, acc when is_atom(f) and is_list(args) -> {n, acc or (is_map_key(env.fns, f) and tagged_fn?(env.fns[f]))}
        n, acc -> {n, acc}
      end)

    found
  end

  defp put_param({:\\, m, [p, d]}, pattern, t), do: {:\\, m, [put_param(p, pattern, t), d]}
  defp put_param({:"::", m, _}, pattern, t), do: {:"::", m, [pattern, t]}
  defp put_param(_, pattern, _), do: pattern

  defp block([one]), do: one
  defp block(es), do: {:__block__, [], Enum.flat_map(es, fn {:__block__, _, inner} -> inner; e -> [e] end)}

  # ---- patterns: {the circuit's, what binds the variables a value is taken out for (first things of the body), env}. `open?`: whatever is not a
  # variable matches anything, the clauses before have the rest

  defp pat(p, {:chunk, _, _} = t, env, open?), do: pat(p, open(t), env, open?)
  defp pat({:_, _, c} = p, _, env, _) when is_atom(c), do: {p, [], env}
  defp pat({v, _, c} = p, t, env, _) when is_atom(v) and is_atom(c), do: {p, [], put_var(env, v, t)}

  # `{:a, _} = x`: x the value put together again
  defp pat({:=, _, [a, b]}, t, env, open?) when t != nil do
    {{v, _, _} = var, p} = named(a, b)
    {p, binds, env} = pat(p, t, env, open?)
    {p, value} = whole_of(p)
    {p, [{:=, [], [var, value]} | binds], put_var(env, v, t)}
  end

  # a value may be looked into only where its type is known
  defp pat(p, :lost, env, _) do
    if tuple_items(p) != nil or atom?(p),
      do: raise(ArgumentError, "the pattern #{Macro.to_string(p)}: which type the value is of is not known here; a function with a @spec gives it one"),
      else: with({p, binds, env} <- pat(p, nil, env, false), do: {p, binds, %{env | vars: Map.new(env.vars, fn {v, t} -> {v, if(v in names(p), do: :lost, else: t)} end)}})
  end

  defp pat(p, {:tagged, _} = t, env, open?) do
    {_, places, members} = shape(t, wide(env.w, t))
    {n, {_, ts, at}, ps} = member!(p, t, members)
    {got, binds, env} = fields(ps, ts || [], env, open?)
    got = Map.new(Enum.zip(at, got))
    # (a value narrower than its place)
    {got, casts} =
      Enum.map_reduce(got, [], fn {i, {q, leaf}}, casts ->
        case q do
          {v, m, c} when is_atom(v) and is_atom(c) and v != :_ ->
            if Enum.at(places, i) == leaf, do: {{i, q}, casts}, else: with(r = fresh(), do: {{i, r}, [{:=, [], [{v, m, c}, cast(r, leaf)]} | casts]})

          _ ->
            {{i, q}, casts}
        end
      end)

    got = Map.new(got)
    number = if open? or length(members) == 1, do: {:_, [], nil}, else: n
    {tup([number | for(i <- 0..(length(places) - 1)//1, do: Map.get(got, i, {:_, [], nil}))]), casts ++ binds, env}
  end

  defp pat(p, nil, env, _), do: {p, [], hide(env, p)}

  defp pat(p, {:tuple, ts}, env, open?) do
    case tuple_items(p) do
      ps when is_list(ps) and length(ps) == length(ts) ->
        {ps, {binds, env}} = Enum.zip(ps, ts) |> Enum.map_reduce({[], env}, fn {p, t}, {b, env} -> with({p, more, env} <- pat(p, t, env, open?), do: {p, {b ++ more, env}}) end)
        {tup(ps), binds, env}

      _ ->
        {p, [], hide(env, p)}
    end
  end

  defp pat(p, _, env, open?), do: {if(open? and literal?(p), do: {:_, [], nil}, else: p), [], hide(env, p)}

  # a pattern's variables are new ones, whatever was called so before
  defp hide(env, p), do: %{env | vars: Map.merge(env.vars, Map.new(names(p), &{&1, nil}))}

  defp names(p), do: Macro.prewalk(p, [], fn {v, _, c} = n, acc when is_atom(v) and is_atom(c) -> {n, [v | acc]}; n, acc -> {n, acc} end) |> elem(1)

  defp named(a, b) do
    cond do
      any?(a) -> {a, b}
      any?(b) -> {b, a}
      true -> raise ArgumentError, "#{Macro.to_string({:=, [], [a, b]})}: = in a pattern gives its value a name"
    end
  end

  defp any?({v, _, c}) when is_atom(v) and is_atom(c), do: true
  defp any?(_), do: false

  # a pattern with a name wherever it has none, and the value it matches
  defp whole_of({:_, _, c}) when is_atom(c), do: with(v = fresh(), do: {v, v})

  defp whole_of(p) do
    case tuple_items(p) do
      nil -> {p, p}
      ps -> with({ps, vs} <- ps |> Enum.map(&whole_of/1) |> Enum.unzip(), do: {tup(ps), tup(vs)})
    end
  end

  defp literal?(p), do: is_integer(p) or is_boolean(p) or match?({:-, _, [n]} when is_integer(n), p) or match?({:@, _, _}, p)

  # a member's values: [{pattern, type}] of its leaves, one after the other
  defp fields(ps, ts, env, open?) do
    {got, {binds, env}} =
      Enum.zip(ps, ts)
      |> Enum.flat_map_reduce({[], env}, fn {p, t}, {binds, env} ->
        t = if(tuple_items(p) != nil or match?({:chunk, _, _}, t), do: open(t), else: t)

        case {p, t} do
          {{:_, _, c}, t} when is_atom(c) ->
            {for(l <- leaves(t), do: {p, l}), {binds, env}}

          {{v, _, c}, t} when is_atom(v) and is_atom(c) ->
            if leaf?(t) do
              {[{p, t}], {binds, put_var(env, v, t)}}
            else
              vars = for l <- leaves(t), do: {fresh(), l}
              {value, []} = regroup(t, Enum.map(vars, &elem(&1, 0)))
              {vars, {binds ++ [{:=, [], [p, value]}], put_var(env, v, t)}}
            end

          # `{:a, _} = x`
          {{:=, _, [a, b]}, t} ->
            {{v, _, _} = var, p} = named(a, b)
            {got, more, env} = fields([p], [t], env, open?)
            got = for {q, l} <- got, do: {elem(whole_of(q), 0), l}
            {value, []} = regroup(t, Enum.map(got, &elem(&1, 0)))
            {got, {binds ++ [{:=, [], [var, value]} | more], put_var(env, v, t)}}

          {p, {:tagged, _} = t} ->
            {q, more, env} = pat(p, t, env, open?)
            {Enum.zip(tuple_items(q), leaves(t)), {binds ++ more, env}}

          {p, {:tuple, ts}} ->
            qs = tuple_items(p)
            if not is_list(qs) or length(qs) != length(ts), do: raise(ArgumentError, "the pattern #{Macro.to_string(p)} is none of a #{text(t)}")
            {got, more, env} = fields(qs, ts, env, open?)
            {got, {binds ++ more, env}}

          {p, t} ->
            {[{if(open? and literal?(p), do: {:_, [], nil}, else: p), hd(leaves(t))}], {binds, env}}
        end
      end)

    {got, binds, env}
  end

  defp leaf?({n, s}), do: is_integer(n) and is_boolean(s)
  defp leaf?(_), do: false

  # the leaves as the value they are: within a member a type with atoms is as elsewhere, a tuple of its own
  defp regroup({:tuple, ts}, ls), do: with({vs, ls} <- Enum.map_reduce(ts, ls, &regroup/2), do: {tup(vs), ls})
  defp regroup({:chunk, _, _} = t, ls), do: t |> open() |> regroup(ls)
  defp regroup({:other, {:tuple, _, _}} = t, ls), do: t |> open() |> regroup(ls)
  defp regroup({:tagged, _} = t, ls), do: with({mine, ls} <- Enum.split(ls, length(leaves(t))), do: {tup(mine), ls})
  defp regroup(_, [l | ls]), do: {l, ls}

  defp member!(p, t, members) do
    {a, ps} =
      case p do
        a when is_atom(a) -> {a, nil}
        _ -> with([a | ps] when is_atom(a) <- tuple_items(p), do: {a, ps}, else: (_ -> {:none, Macro.to_string(p)}))
      end

    case is_binary(ps) || Enum.find_index(members, fn {b, ts, _} -> a == b and (ts && length(ts)) == (ps && length(ps)) end) do
      n when is_integer(n) -> {n, Enum.at(members, n), ps || []}
      _ -> raise ArgumentError, "#{Macro.to_string(p)} is no member of #{text(t)}"
    end
  end

  defp tuple_items({a, b}), do: [a, b]
  defp tuple_items({:{}, _, es}), do: es
  defp tuple_items(_), do: nil

  defp put_var(env, v, t), do: %{env | vars: Map.put(env.vars, v, t && if(tagged?(t), do: open(t), else: t))}
  defp fresh, do: {:"hw__t#{System.unique_integer([:positive])}", [], nil}
  defp cast(e, {n, s}), do: {if(s, do: :signed, else: :unsigned), [], [e, n]}

  # a guard sees the pattern's own variables: what a value is taken out for is written in it
  defp put_in_guard(guard, binds) do
    names = for {:=, _, [{v, _, _}, e]} <- binds, into: %{}, do: {v, e}
    Macro.prewalk(guard, fn
      {v, _, c} = n when is_atom(v) and is_atom(c) -> Map.get(names, v, n)
      n -> n
    end)
  end

  # whether these rows of patterns, [{patterns, guard}], have one for every value
  defp exhaustive?(rows, types), do: rows |> Enum.filter(&(elem(&1, 1) == nil)) |> Enum.map(&elem(&1, 0)) |> covers?(types)

  defp covers?([], _), do: false
  defp covers?(_, []), do: true

  defp covers?(rows, [t | ts]) do
    blank = {:_, [], nil}
    rows = for [p | ps] <- rows, do: [unnamed(p) | ps]
    any? = &any?/1

    case open(t) do
      {:tuple, inner} ->
        rows = for([p | ps] <- rows, items = if(any?.(p), do: List.duplicate(blank, length(inner)), else: tuple_items(p)), do: items ++ ps)
        covers?(rows, inner ++ ts)

      {:tagged, ms} ->
        Enum.all?(ms, fn {a, inner} ->
          inner = inner || []

          rows =
            for [p | ps] <- rows, items = (if any?.(p), do: List.duplicate(blank, length(inner)), else: of_member(p, a, length(inner))), do: items ++ ps

          covers?(rows, inner ++ ts)
        end)

      _ ->
        covers?(for([p | ps] <- rows, any?.(p), do: ps), ts)
    end
  end

  defp unnamed({:=, _, [a, b]}), do: if(any?(a), do: unnamed(b), else: unnamed(a))
  defp unnamed(p), do: p

  defp of_member(p, a, n) do
    case {p, tuple_items(p)} do
      {^a, _} when n == 0 -> []
      {_, [^a | ps]} when length(ps) == n and n > 0 -> ps
      _ -> nil
    end
  end

  # ---- expressions: {the circuit's, its type or nil}, `want` the type of the place it stands in or nil

  defp ex(e, want, env) do
    want = if(want == :lost, do: nil, else: want && open_if_tagged(want))
    {made, t} = rewritten(e, want, env)
    t = t && open_if_tagged(t)
    # (between the stages of an instance EHLS.Pipeline compares the types)
    if fits?(t, want) or (env.chain and t == nil), do: {made, t}, else: {as(made, t, want, env, e), want}
  end

  defp open_if_tagged({:chunk, _, _} = t), do: open(t)
  defp open_if_tagged(t), do: t

  # whether a value of the type `t` goes where one of `want` is expected as it is: the numbers of the members are a type's own
  # (a value whose type is not known goes nowhere such a type is expected: what it is would be a guess)
  defp fits?(_, :lost), do: true
  defp fits?(t, want) when t in [nil, :lost], do: not tagged?(want)
  defp fits?(_, nil), do: true
  defp fits?({:tuple, ts}, {:tuple, wants}) when length(ts) == length(wants), do: Enum.zip(ts, wants) |> Enum.all?(fn {t, w} -> fits?(t && open_if_tagged(t), w && open_if_tagged(w)) end)
  defp fits?({:fn, _, _}, _), do: true
  defp fits?(_, {:fn, _, _}), do: true
  defp fits?(t, want), do: t == want or not (tagged?(t) or tagged?(want))

  # a value of one type as one of another: each member as that of its name there
  defp as(made, {:tagged, ms} = t, {:tagged, _} = want, env, e) do
    arms =
      for {a, ts} <- ms do
        value = if ts, do: tup([a | Enum.map(ts, fn _ -> fresh() end)]), else: a
        {:->, [], [[value], value]}
      end

    {arms, _} = arms(arms, [t], want, env)
    {:case, [], [made, [do: arms]]}
  rescue
    ArgumentError -> no_way!(e, t, want)
  end

  defp as(made, {:tuple, ts}, {:tuple, wants}, env, e) when length(ts) == length(wants) do
    vars = for _ <- ts, do: fresh()
    parts = for {v, t, w} <- Enum.zip([vars, ts, wants]), do: if(fits?(t && open_if_tagged(t), w && open_if_tagged(w)), do: v, else: as(v, t && open_if_tagged(t), open_if_tagged(w), env, e))
    {:case, [], [made, [do: [{:->, [], [[tup(vars)], tup(parts)]}]]]}
  end

  defp as(_, t, want, _, e), do: no_way!(e, t, want)

  defp no_way!(e, t, want) when t in [nil, :lost], do: raise(ArgumentError, "#{Macro.to_string(e)}: its type is not known here, and what is expected is #{text(want)}: a function with a @spec gives it one")
  defp no_way!(e, t, want), do: raise(ArgumentError, "#{Macro.to_string(e)} is of the type #{text(t)}, and what is expected there is #{text(want)}")

  # the type of branches; without a type expected there, they are of one
  defp same!(ts, want, e) do
    case Enum.reject(ts, &(&1 in [nil, :lost])) do
      _ when want != nil ->
        want

      [] ->
        if(:lost in ts, do: :lost)

      [t | ts] ->
        o = Enum.find(ts, &(not fits?(&1, t)))
        if o, do: raise(ArgumentError, "#{Macro.to_string(e)}: values of the types #{text(t)} and #{text(o)}")
        t
    end
  end

  # two values of one type are the same: word by word, a place a shape does not use is 0
  defp alike(x, y, spec) do
    if any?(x) and any?(y) do
      spec |> words([]) |> Enum.map(fn at -> with(w <- &Enum.reduce(at, &1, fn i, e -> {:elem, [], [e, i]} end), do: {:==, [], [w.(x), w.(y)]}) end) |> Enum.reduce(fn e, all -> {:and, [], [all, e]} end)
    else
      [v, w] = [fresh(), fresh()]
      {:case, [], [x, [do: [{:->, [], [[v], {:case, [], [y, [do: [{:->, [], [[w], alike(v, w, spec)]}]]]}]}]]]}
    end
  end

  # where the words of a type are, each the indexes from the outside in
  defp words({:tuple, ts}, at), do: ts |> Enum.with_index() |> Enum.flat_map(fn {t, i} -> words(t, at ++ [i]) end)
  defp words(_, at), do: [at]

  # one branch says of which type they are, and another does not: that one of this type too
  defp half?(ts, nil), do: first_tagged(ts) != nil and Enum.any?(ts, &(&1 == nil or lossy?(&1)))
  defp half?(_, _), do: false
  defp first_tagged(ts), do: Enum.find(ts, &(tagged?(&1) and not lossy?(&1)))

  defp lossy?(:lost), do: true
  defp lossy?({:tuple, ts}), do: Enum.any?(ts, &lossy?/1)
  defp lossy?({:list, t}), do: lossy?(t)
  defp lossy?(_), do: false

  defp lost(env), do: if(not env.chain, do: :lost)

  defp rewritten({:__block__, m, es}, want, env) do
    {init, [last]} = Enum.split(es, -1)

    {init, {env, _}} =
      Enum.map_reduce(init, {env, tl(es)}, fn e, {env, rest} ->
        {e, env} = statement(e, rest, want, env)
        {e, {env, Enum.drop(rest, 1)}}
      end)

    # (a name for what is given out is used by nothing)
    last = with({:=, _, [{v, _, c}, x]} when is_atom(v) and is_atom(c) <- last, do: x)
    {last, t} = ex(last, want, env)
    {block_of(m, init ++ [last]), t}
  end

  # (within an expression: what follows would not see of which type its names are)
  defp rewritten({:=, _, [_, x]} = e, want, env) do
    if tagged?(type_of(x, want, env)), do: raise(ArgumentError, "#{Macro.to_string(e)}: a value with atoms gets its name in a statement of its own")
    {elem(statement(e, [], want, env), 0), nil}
  end

  defp rewritten({:if, m, [c, branches]} = e, want, env) do
    {c, _} = ex(c, nil, env)
    done = for {k, b} <- branches, do: {k, ex(b, want, env)}
    ts = for {_, {_, t}} <- done, do: t
    if half?(ts, want), do: rewritten(e, first_tagged(ts), env), else: {{:if, m, [c, for({k, {b, _}} <- done, do: {k, b})]}, same!(ts, want, e)}
  end

  defp rewritten({:cond, m, [[do: arms]]} = e, want, env) do
    done = for {:->, am, [[c], b]} <- arms, do: {am, elem(ex(c, nil, env), 0), ex(b, want, env)}
    ts = for {_, _, {_, t}} <- done, do: t
    if half?(ts, want), do: rewritten(e, first_tagged(ts), env), else: {{:cond, m, [[do: for({am, c, {b, _}} <- done, do: {:->, am, [[c], b]})]]}, same!(ts, want, e)}
  end

  defp rewritten({:case, m, [e, [do: arms]]}, want, env) do
    {e, t} = ex(e, nil, env)
    {arms, type} = arms(arms, [t], want, env)
    {{:case, m, [e, [do: arms]]}, type}
  end

  defp rewritten({:fn, m, arms}, want, env) do
    {types, ret} = with({:fn, types, ret} <- want, do: {types, ret}, else: (_ -> {[], nil}))
    known? = Enum.any?(types, &(&1 != nil and tagged?(&1)))

    if known? and length(arms) > 1 do
      # (a function of lists has one clause: a case in it)
      vars = for _ <- types, do: fresh()
      arms = for {:->, am, [heads, b]} <- arms, do: {:->, am, [with([{:when, wm, ps_and_g}] <- heads, do: [{:when, wm, [one(Enum.drop(ps_and_g, -1)), List.last(ps_and_g)]}], else: (ps -> [one(ps)])), b]}
      {arms, ret} = arms(arms, [with([t] <- types, do: t, else: (_ -> {:tuple, types}))], ret, env)
      {{:fn, m, [{:->, m, [vars, {:case, m, [one(vars), [do: arms]]}]}]}, ret}
    else
      {arms, ret} = arms(arms, types, ret, env)
      {{:fn, m, arms}, ret}
    end
  end

  # flat_map's clauses: the step's type is known when the instance is built (clauses/2)
  defp rewritten({:hw__calls, m, [steps, clauses]}, _, env), do: {{:hw__calls, m, [elem(ex(steps, nil, env), 0), clauses]}, nil}

  # (what looks into its first argument)
  defp rewritten({:|>, _, [x, {f, fm, args}]}, want, env) when f in [:case, :elem, :put_elem] and is_list(args), do: ex({f, fm, [x | args]}, want, env)

  defp rewritten({:|>, _, [x, {f, fm, args}]}, want, %{chain: false} = env) when is_list(args), do: ex({f, fm, [x | args]}, want, env)

  defp rewritten({:|>, m, [x, {f, fm, args}]}, want, env) when is_list(args) do
    if is_map_key(env.fns, f) or match?({:., _, [{:__aliases__, _, _}, _]}, f) do
      with({{f, _, [x | args]}, t} <- ex({f, fm, [x | args]}, want, env), do: {{:|>, m, [x, {f, fm, args}]}, t})
    else
      {x, _} = ex(x, nil, env)
      {args, t} = call_args(f, args, env)
      {{:|>, m, [x, {f, fm, args}]}, t}
    end
  end

  # a function taken by its name: of the types wanted, or `fn x -> f(x) end`, where they are made so
  defp rewritten({:&, m, [{:/, sm, [{f, fm, c}, k]}]} = e, want, env) when is_atom(f) and is_atom(c) and is_integer(k) do
    case env.fns do
      %{^f => {params, ret}} ->
        {types, wants} = with({:fn, types, r} <- want, do: {types, r}, else: (_ -> {nil, nil}))

        cond do
          not tagged_fn?({params, ret}) and not Enum.any?([wants | types || []], &tagged?/1) ->
            {e, ret}

          # (placed in an instance: EHLS.Pipeline compares what follows each other)
          types == nil and env.chain ->
            {{:&, m, [{:/, sm, [{name(f, env), fm, c}, k]}]}, nil}

          types == nil ->
            raise ArgumentError, "#{Macro.to_string(e)}: the types of what it is given are not known here: Enum.map, reduce, zip_with and zip_reduce take a function of such values"

          length(types) == length(params) and Enum.all?(Enum.zip(types, params), fn {t, p} -> fits?(t && open_if_tagged(t), open_if_tagged(p)) end) and fits?(open_if_tagged(ret), wants && open_if_tagged(wants)) ->
            {{:&, m, [{:/, sm, [{name(f, env), fm, c}, k]}]}, ret}

          true ->
            vars = for _ <- 1..k, do: fresh()
            ex({:fn, m, [{:->, m, [vars, {f, fm, vars}]}]}, want, env)
        end

      _ ->
        {e, nil}
    end
  end

  # &f(&1, 3): &1 of the types wanted
  defp rewritten({:&, _, [n]} = e, _, env) when is_integer(n), do: {e, Enum.at(env.given, n - 1)}

  defp rewritten({:&, m, [body]}, want, env) do
    {types, ret} = with({:fn, types, ret} <- want, do: {types, ret}, else: (_ -> {[], nil}))
    {body, t} = ex(body, ret, %{env | given: types})
    {{:&, m, [body]}, t}
  end

  # for i <- a..b, reduce: x do acc -> ... end: acc, and what comes out, of the type x is of
  defp rewritten({:for, m, args}, want, env) when is_list(args) do
    {gens, opts} = Enum.split_with(args, &(not is_list(&1)))

    {gens, env} =
      Enum.map_reduce(gens, env, fn
        {:<-, gm, [p, from]}, env ->
          {from, t} = ex(from, nil, env)
          t = if(tagged?(t), do: item(t) || :lost)
          if t != nil and not any?(p), do: raise(ArgumentError, "for #{Macro.to_string(p)} <- #{Macro.to_string(from)}: a name for each value; a case or a function takes it apart")
          {{:<-, gm, [p, from]}, if(t, do: put_var(env, elem(p, 0), t), else: hide(env, p))}

        e, env -> {elem(ex(e, nil, env), 0), env}
      end)

    all = Enum.concat(opts)

    case Keyword.fetch(all, :reduce) do
      {:ok, init} ->
        {init, t} = ex(init, want, env)
        {arms, t} = arms(all[:do], [t], t || want, env)
        put = fn {:reduce, _} -> {:reduce, init}; {:do, _} -> {:do, arms}; {k, e} -> {k, elem(ex(e, nil, env), 0)} end
        {{:for, m, gens ++ Enum.map(opts, &Enum.map(&1, put))}, t}

      :error ->
        t = type_of(all[:do], item(want), env)
        {{:for, m, gens ++ for(kw <- opts, do: for({k, e} <- kw, do: {k, elem(ex(e, if(k == :do, do: item(want)), env), 0)}))}, if(tagged?(t), do: {:list, t})}
    end
  end

  defp rewritten({op, m, [a, b]} = e, want, env) when op in [:===, :!==] do
    if tagged?(type_of(a, nil, env)) or tagged?(type_of(b, nil, env)), do: rewritten({if(op == :===, do: :==, else: :!=), m, [a, b]}, want, env), else: {e, nil}
  end

  defp rewritten({op, m, [a, b]} = e, _, env) when op in [:<, :>, :<=, :>=, :max, :min] do
    {[a, b], [t, u]} = [a, b] |> Enum.map(&ex(&1, nil, env)) |> Enum.unzip()
    if tagged?(t) or tagged?(u), do: raise(ArgumentError, "#{Macro.to_string(e)}: which of two values with atoms is the greater is for a function that says so")
    {{op, m, [a, b]}, nil}
  end

  defp rewritten({op, m, [a, b]}, _, env) when op in [:==, :!=] do
    {x, y, atom} = if atom?(a), do: {b, nil, a}, else: {a, b, if(atom?(b), do: b)}
    {x, t} = ex(x, nil, env)

    case t do
      {:tagged, _} when atom != nil ->
        {_, _, members} = shape(t, wide(env.w, t))
        {n, _, _} = member!(atom, t, members)
        {{op, m, [{:elem, [], [x, 0]}, n]}, nil}

      _ ->
        if tagged?(t) and atom != nil, do: raise(ArgumentError, "#{Macro.to_string({op, m, [a, b]})}: compared is a value of the type #{text(t)}")

        if atom != nil do
          {{op, m, [a, b]}, nil}
        else
          {y, u} = ex(y, t, env)
          if (t == :lost or (t == nil and not env.chain)) and tagged?(u), do: no_way!(a, t, u)
          same = if(tagged?(t) and t != :lost, do: alike(x, y, spec(t, env.w)), else: {:==, m, [x, y]})
          {if(op == :==, do: same, else: if(match?({:==, _, _}, same), do: {:!=, m, [x, y]}, else: {:not, [], [same]})), nil}
        end
    end
  end

  defp rewritten({f, _, [x, _ | _]} = e, _, env) when f in [:elem, :put_elem] do
    {x, t} = ex(x, nil, env)
    {_, m, [_ | args]} = e
    if match?({:tagged, _}, t), do: raise(ArgumentError, "#{Macro.to_string(e)}: a value of #{text(t)} is taken apart by a pattern, case or a function's clause")
    # (at an index known here, or all alike)
    at = if(is_integer(hd(args)), do: hd(args))
    unknown = if(tagged?(t), do: lost(env))
    item = with({:tuple, ts} <- t, do: if(at, do: Enum.at(ts, at), else: with([t] <- Enum.uniq(ts), do: t, else: (_ -> unknown))), else: (_ -> unknown))

    case args do
      [i] -> {{f, m, [x, elem(ex(i, nil, env), 0)]}, item}
      [i, v] ->
        {v, u} = ex(v, item, env)
        if item == :lost and at == nil, do: raise(ArgumentError, "#{Macro.to_string(e)}: which type the value is to be of there is not known: the places are of different types")

        t =
          cond do
            not tagged?(u) -> t
            match?({:tuple, _}, t) and at != nil -> {:tuple, List.replace_at(elem(t, 1), at, item || u)}
            match?({:tuple, _}, t) and u == item -> t
            true -> lost(env)
          end

        {{f, m, [x, elem(ex(i, nil, env), 0), v]}, t}
    end
  end

  defp rewritten({v, _, c} = e, _, env) when is_atom(v) and is_atom(c), do: {e, Map.get_lazy(env.vars, v, fn -> lost(env) end)}

  defp rewritten(e, {:tagged, _} = t, env) when is_atom(e) or (is_tuple(e) and (tuple_size(e) == 2 or elem(e, 0) == :{})) do
    if is_atom(e) and not atom?(e), do: raise(ArgumentError, "#{inspect(e)} is no member of #{text(t)}")
    {_, places, members} = shape(t, wide(env.w, t))
    {n, {_, ts, at}, es} = member!(e, t, members)
    {binds, words} = Enum.zip(es, ts || []) |> Enum.map_reduce([], fn {e, t}, words -> with({b, ws} <- taken(e, t, env), do: {b, words ++ ws}) end)
    # (a value is cut to its type, and its place may be wider)
    got = for {i, {e, leaf}} <- Enum.zip(at, words), into: %{}, do: {i, if(Enum.at(places, i) == leaf or is_integer(e), do: e, else: cast(e, leaf))}
    {block(Enum.concat(binds) ++ [tup([n | for(i <- 0..(length(places) - 1)//1, do: Map.get(got, i, 0))])]), t}
  end

  defp rewritten(e, want, env) when is_tuple(e) and (tuple_size(e) == 2 or (elem(e, 0) == :{} and is_list(elem(e, 2)))) do
    es = tuple_items(e)
    wants = with({:tuple, ts} when length(ts) == length(es) <- want, do: ts, else: (_ -> List.duplicate(nil, length(es))))
    parts = Enum.zip_with(es, wants, &ex(&1, &2, env))
    t = Enum.map(parts, &elem(&1, 1))
    # ({:a, x} where no type is wanted: a member, of which type is not known)
    {tup(Enum.map(parts, &elem(&1, 0))), if(atom?(hd(es)) and not tagged?(hd(wants)), do: lost(env), else: if(Enum.any?(t, & &1), do: {:tuple, t}))}
  end

  # a list a function gives out
  defp rewritten(es, want, env) when is_list(es) do
    t = with({:list, t, _} <- want, do: t, else: ({:list, t} -> t; _ -> nil))
    {Enum.map(es, fn {k, e} when is_atom(k) and t == nil -> {k, elem(ex(e, nil, env), 0)}; e -> elem(ex(e, t, env), 0) end), want}
  end

  defp rewritten({:hw__call, m, args}, _, env) do
    types = Map.get(env.targets, m[:target], [])
    {{:hw__call, m, for({a, i} <- Enum.with_index(args), do: elem(ex(a, Enum.at(types, i), env), 0))}, nil}
  end

  defp rewritten({f, m, args} = e, _, env) when is_atom(f) and is_list(args) do
    case env.fns do
      %{^f => {types, ret}} when length(types) == length(args) and f != :@ ->
        {{name(f, env), m, Enum.zip_with(args, types, &elem(ex(&1, &2, env), 0))}, ret}

      _ ->
        if f in [:@, :__aliases__, :quote], do: {e, nil}, else: with({args, t} <- call_args(f, args, env), do: {{f, m, args}, t})
    end
  end

  # Enum's functions of lists: what their function takes and gives
  defp rewritten({{:., _, [{:__aliases__, _, _}, f]} = d, m, [xs | rest]}, want, env) when f in [:map, :reduce, :zip_with, :zip_reduce] do
    {lists, others} = if f in [:map, :reduce], do: {[xs], rest}, else: {[xs, hd(rest)], tl(rest)}
    {lists, types} = lists |> Enum.map(&ex(&1, nil, env)) |> Enum.unzip()
    types = for t <- types, do: item(t) || if(tagged?(t), do: lost(env))
    {init, [fun]} = Enum.split(others, -1)

    if f in [:map, :zip_with] do
      {fun, t} = ex(fun, {:fn, types, item(want)}, env)
      {{d, m, lists ++ [fun]}, if(tagged?(want), do: want, else: if(tagged?(t), do: {:list, t}, else: want))}
    else
      # (what is kept: of the type wanted, or of that of the first one)
      {init, t} = case(init, do: ([e] -> with({e, t} <- ex(e, want, env), do: {[e], t}); [] -> {[], hd(types)}))
      {fun, given} = ex(fun, {:fn, types ++ [want || t], want || t}, env)
      {{d, m, lists ++ init ++ [fun]}, want || t || if(tagged?(given), do: lost(env))}
    end
  end

  defp rewritten({f, m, args}, _, env) when is_list(args), do: with({args, t} <- call_args(f, args, env), do: {{f, m, args}, t})
  defp rewritten(e, _, env), do: {e, if(atom?(e), do: lost(env))}

  # A call of something else: beside a function captured or written there, `reduce(xs, init, &f/2)`, `transform(init, &f/2)`, a value that stands
  # just before it is of the type of its second argument; what comes out is of what it gives. Of a value of a type with atoms something else
  # makes what is known only of these
  @integers [:!=, :==, :<, :>, :<=, :>=, :+, :-, :*, :/, :and, :or, :not, :!, :&&, :||, :&&&, :|||, :^^^, :~~~, :<<<, :>>>, :bxor, :band, :bor, :bsl, :bsr, :div, :rem, :unsigned, :signed, :length, :tuple_size, :.., :"..//"]
  @enum_integers [:count, :sum, :any?, :all?, :find_index]
  @enum_same [:filter, :reject, :take, :drop, :reverse, :slice]
  @enum_one [:at, :fetch!]
  defp call_args(f, args, env) do
    captured = Enum.find_value(args, fn
      {:&, _, [{:/, _, [{f, _, c}, _]}]} when is_atom(f) and is_atom(c) -> env.fns[f]
      _ -> nil
    end)

    {types, ret} = captured || {[], nil}
    state = Enum.at(types, 1)
    made = for a <- args, do: if(function?(a) and not env.chain, do: nil, else: ex(a, if(value?(a), do: state), env))
    of = for {a, {_, t}} <- Enum.zip(args, made), not value?(a), tagged?(t), do: t
    one = with([t | _] <- of, do: item(t))
    enum = with({:., _, [{:__aliases__, _, [:Enum]}, g]} <- f, do: g, else: (_ -> nil))

    args =
      for {a, x} <- Enum.zip(args, made) do
        case x do
          {a, _} -> a
          nil -> elem(ex(a, if(of != [], do: {:fn, List.duplicate(if(enum && arity(a) == 1, do: one) || :lost, arity(a)), nil}), env), 0)
        end
      end

    t =
      cond do
        length(types) == 2 and state == ret -> ret
        of == [] or f in @integers or enum in @enum_integers -> nil
        enum in @enum_same -> hd(of)
        (enum in @enum_one or f == :hd) and one != nil -> one
        true -> lost(env)
      end

    {args, t}
  end

  defp function?({k, _, _}), do: k in [:fn, :&]
  defp function?(_), do: false

  defp arity({:fn, _, [{:->, _, [ps, _]} | _]}), do: with([{:when, _, ps}] <- ps, do: length(ps) - 1, else: (_ -> length(ps)))
  defp arity({:&, _, [{:/, _, [{_, _, c}, k]}]}) when is_atom(c) and is_integer(k), do: k
  defp arity(e), do: Macro.prewalk(e, 1, fn {:&, _, [n]} = e, k when is_integer(n) -> {e, max(n, k)}; e, k -> {e, k} end) |> elem(1)

  defp item({:list, t}), do: t
  defp item({:list, t, _}), do: t
  defp item({:stream, t}), do: t
  defp item({:other, ast}), do: with({:list, _, [t | _]} <- ast, do: parse(t), else: (_ -> nil))
  defp item(:lost), do: :lost
  defp item(_), do: nil

  defp value?(a), do: atom?(a) or (is_list(tuple_items(a)))

  defp one([p]), do: p
  defp one(ps), do: tup(ps)

  defp block_of(m, es), do: {:__block__, m, Enum.flat_map(es, fn {:__block__, _, inner} -> inner; e -> [e] end)}

  # `x = e` and what follows
  defp statement({:=, m, [{:ok, {n, _, _}} = p, {:ehls_agent, am, [init | opts]}]}, _, _, env),
    do: {{:=, m, [p, {:ehls_agent, am, [elem(ex(init, env.agents[n], env), 0) | opts]}]}, env}

  # `y = z = x`
  defp statement({:=, m, [p, {:=, _, [q, e]}]}, rest, want, env) do
    v = fresh()
    {first, env} = statement({:=, m, [v, e]}, [{:=, m, [q, v]}, {:=, m, [p, v]} | rest], want, env)
    {second, env} = statement({:=, m, [q, v]}, rest, want, env)
    {third, env} = statement({:=, m, [p, v]}, rest, want, env)
    {block([first, second, third]), env}
  end

  defp statement({:=, m, [p, e]}, rest, want, env) do
    t0 = if made?(e) and match?({v, _, c} when is_atom(v) and is_atom(c), p), do: wanted(elem(p, 0), rest, want, env)
    # (else as another branch of it says)
    t0 = t0 || if(made?(e), do: said(e, env) || one_with(e, p, env))
    {e, t} = ex(e, t0, env)

    case p do
      {v, _, c} when is_atom(v) and is_atom(c) -> {{:=, m, [p, e]}, put_var(env, v, t)}
      _ ->
        if t != nil and tagged?(t) do
          {p, binds, env} = pat(p, t, env, true)
          {block([{:=, m, [p, e]} | binds]), env}
        else
          {{:=, m, [p, e]}, hide(env, p)}
        end
    end
  end

  defp statement(e, _, _, env), do: {elem(ex(e, nil, env), 0), env}

  # the type a branch says that is no atom and no tuple written out
  defp said(e, env) do
    with(t <- elem(ex(e, nil, env), 1), do: if(tagged?(t) and not lossy?(t), do: t))
  rescue
    ArgumentError -> nil
  end

  # an expression's type alone
  defp type_of(e, want, env), do: elem(ex(e, want, env), 1)

  # the module's type that has all the members given here
  defp one_with(e, p, env) do
    case for(v <- values(e), {a, n} <- [case tuple_items(v) do nil -> {v, nil}; [a | es] -> {a, length(es)}; _ -> nil end], atom?(a), uniq: true, do: {a, n}) do
      [] ->
        nil

      wanted ->
        types = for {ps, r} <- Map.values(env.fns), t <- ps ++ [r], {:tagged, ms} = u <- within(t), wanted -- for({a, ts} <- ms, do: {a, ts && length(ts)}) == [], uniq: true, do: u
        # (several where these members are the same: any of them, a value goes from one to another by its atoms)
        alike? = match?([_], types |> Enum.map(fn {:tagged, ms} -> for({a, ts} <- ms, {a, ts && length(ts)} in wanted, do: {a, ts}) |> Enum.sort() end) |> Enum.uniq())

        case types do
          [_ | _] when alike? -> Enum.min_by(types, fn {:tagged, ms} -> length(ms) end)
          _ -> raise ArgumentError, "#{Macro.to_string(p)}: which type its values are of is not known (#{if types == [], do: "no @spec has one with them all", else: Enum.map_join(types, " or ", &text/1)}); a function with a @spec gives them one"
        end
    end
  end

  # what is written where a value comes from
  defp values({:__block__, _, es}), do: values(List.last(es))
  defp values({:if, _, [_, bs]}), do: Enum.flat_map(bs, fn {_, b} -> values(b) end)
  defp values({k, _, args}) when k in [:case, :cond], do: Enum.flat_map(List.last(args)[:do], fn {:->, _, [_, b]} -> values(b) end)
  defp values(e), do: if(value?(e), do: [e], else: [])

  # whether an atom or a tuple is written where its value comes from
  defp made?({:__block__, _, es}), do: made?(List.last(es))
  defp made?({:if, _, [_, bs]}), do: Enum.any?(bs, fn {_, b} -> made?(b) end)
  defp made?({k, _, args}) when k in [:case, :cond], do: Enum.any?(List.last(args)[:do], fn {:->, _, [_, b]} -> made?(b) end)
  defp made?(e), do: value?(e)

  # the type a variable is used as, further on: a function's argument, the result
  defp wanted(v, rest, want, env) do
    is? = &match?({^v, _, c} when is_atom(c), &1)

    in_call =
      rest
      |> Macro.prewalk(nil, fn
        {f, _, args} = n, nil when is_atom(f) and is_list(args) ->
          {n, with(%{^f => {types, _}} <- env.fns, do: Enum.zip(args, types) |> Enum.find_value(fn {a, t} -> if(is?.(a), do: t) end), else: (_ -> nil))}

        n, acc ->
          {n, acc}
      end)
      |> elem(1)

    in_call || if(rest != [], do: result(List.last(rest), want, is?))
  end

  defp result({:__block__, _, es}, want, is?), do: result(List.last(es), want, is?)
  defp result({:if, _, [_, bs]}, want, is?), do: Enum.find_value(bs, fn {_, b} -> result(b, want, is?) end)
  defp result({k, _, args}, want, is?) when k in [:case, :cond], do: Enum.find_value(List.last(args)[:do], fn {:->, _, [_, b]} -> result(b, want, is?) end)

  defp result(e, want, is?) do
    cond do
      is?.(e) -> want
      is_list(tuple_items(e)) and match?({:tagged, _}, want) and atom?(hd(tuple_items(e))) ->
        [a | es] = tuple_items(e)
        Enum.find_value(elem(want, 1), fn {b, ts} -> if(a == b and length(ts || []) == length(es), do: Enum.zip(es, ts) |> Enum.find_value(fn {e, t} -> result(e, t, is?) end)) end)

      is_list(tuple_items(e)) and match?({:tuple, _}, want) -> Enum.zip(tuple_items(e), elem(want, 1)) |> Enum.find_value(fn {e, t} -> result(e, t, is?) end)
      true -> nil
    end
  end

  # clauses of case or fn on values of `types`
  defp arms(arms, types, want, env) do
    given = arms
    types = for t <- types, do: t && open_if_tagged(t)
    split = for {:->, m, [heads, b]} <- arms, do: with([{:when, _, ps_and_g}] <- heads, do: {m, Enum.drop(ps_and_g, -1), List.last(ps_and_g), b}, else: (ps -> {m, ps, nil, b}))
    known? = Enum.any?(types, &(&1 != nil and tagged?(&1)))
    all? = known? and exhaustive?(for({_, ps, g, _} <- split, do: {ps, g}), types)
    last = length(split) - 1

    {arms, ts} =
      split
      |> Enum.with_index()
      |> Enum.map(fn {{m, ps, g, b}, i} ->
        EHLS.Error.at(m[:line], fn ->
          {ps, {binds, env}} =
            Enum.zip(ps, types ++ List.duplicate(nil, max(length(ps) - length(types), 0)))
            |> Enum.map_reduce({[], env}, fn {p, t}, {binds, env} ->
              {p, more, env} = pat(p, t, env, all? and i == last and g == nil)
              {p, {binds ++ more, env}}
            end)

          g = g && put_in_guard(elem(ex(g, nil, env), 0), binds)
          {b, t} = ex(b, want, env)
          {{:->, m, [if(g, do: [{:when, [], ps ++ [g]}], else: ps), block(binds ++ [b])]}, t}
        end)
      end)
      |> Enum.unzip()

    if half?(ts, want), do: arms(given, types, first_tagged(ts), env), else: {arms, same!(ts, want, {:case, [], [{:_, [], nil}, [do: for({:->, m, [ps, b]} <- given, do: {:->, m, [ps, b]})]]})}
  end

  # a value for a member's places: {what is bound before, its leaves}
  defp taken(e, t, env) do
    t = if(is_list(tuple_items(e)), do: open(t), else: t)

    cond do
      leaf?(t) ->
        {[], [{elem(ex(e, nil, env), 0), t}]}

      match?({:tuple, _}, t) and is_list(tuple_items(e)) ->
        parts = Enum.zip_with(tuple_items(e), elem(t, 1), &taken(&1, &2, env))
        {Enum.flat_map(parts, &elem(&1, 0)), Enum.flat_map(parts, &elem(&1, 1))}

      true ->
        {e, _} = ex(e, t, env)
        ls = leaves(t)
        vars = for _ <- ls, do: fresh()
        {value, []} = regroup(t, vars)
        {[{:=, [], [value, e]}], Enum.zip(vars, ls)}
    end
  end

  @doc """
  flat_map's clauses (EHLS.Calls) on steps of the compiler's type `spec`: on the circuit's tuples. `targets`: of the instances they call the
  types of their arguments (of/2).
  """
  def step_clauses(clauses, spec, types, targets, fns) do
    t = known_of(spec, types)
    if not tagged?(t) and not Enum.any?(Enum.concat(Map.values(targets)), &tagged?/1),
      do: clauses,
      else: clauses |> arms([t], nil, %{fns: fns, w: Map.new(types, fn {s, t} -> {t, hd(elem(s, 1)) |> elem(0) |> Kernel.-(elem(shape(t, 0), 0))} end), vars: %{}, targets: targets, agents: %{}, chain: false, given: []}) |> elem(0)
  end

  # the types with atoms of another module
  def types_of(module), do: if(Code.ensure_loaded?(module) and function_exported?(module, :__ehls_tagged__, 0), do: module.__ehls_tagged__(), else: %{})

  # ---- on the CPU

  @doc """
  What the module gets for its functions with such types: `f__t`, f on the circuit's tuples, `defs` as circuits/4 takes them; and
  `__ehls_tagged__/0`, the types.
  """
  # what a function of the module takes and gives, for the clauses of flat_map (step_clauses/5)
  def signatures(defs), do: Map.new(defs, fn {head, _, _} -> with({name, params, ret} <- signature(head), do: {name, {params, ret}}) end)

  def functions(_, types, _) when types == %{}, do: []

  def functions(defs, types, module) do
    fs =
      for {head, _, _} <- Enum.uniq_by(defs, fn {h, _, _} -> head_name(h) end), {f, args, ret} = signature(head), tagged_fn?({args, ret}),
          not Enum.any?([ret | args], &match?({:stream, _}, &1)), %{module: of} <- [EHLS.Definition.mark(head)] do
        vars = for _ <- args, do: fresh()
        given = Enum.zip_with(vars, args, &convert(&1, &2, :tagged))
        call = if of == module, do: {f, [], given}, else: {{:., [], [of, f]}, [], given}
        quote do
          @doc false
          def unquote(name(f))(unquote_splicing(vars)), do: unquote(convert(call, ret, :flat))
        end
      end

    fs ++ [quote do
             @doc false
             def __ehls_tagged__, do: unquote(Macro.escape(types))
           end]
  end
end
