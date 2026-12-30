defmodule EHLS.Range do
  @moduledoc false
  # Widths of a clocked transform's state registers, from what the step function can store in them.
  #
  # The step is the combinational function EHLS.Compiler emits (`case`/`cond` lowered, calls inlined, integer
  # attributes substituted): its values are exact integers, as in its CPU function, wrapped only where the step's
  # types say (a parameter, the result, signed/2, unsigned/2). Each scalar field (leaf) of the state gets the
  # smallest width of two analyses, never more than declared:
  #
  #   * value range: the intervals of the leaves from the initial state on, the input anything its type allows.
  #     The step is evaluated on intervals (a branch's condition narrows the variables it compares) until the
  #     intervals hold: they contain the initial state and the step maps them into themselves, so every state the
  #     registers can reach (reset, the step on any input, or holding) lies in them. A leaf that still grows after a
  #     number of rounds jumps to the next constant the step compares with (or its whole type), and the result is
  #     taken only when it holds. The leaf then needs the bits of its interval.
  #   * observed bits: the outputs and the next state are traced back to the low bits of each leaf they read.
  #     `+ - *`, the bitwise operations and the result's wrap read only the low bits of their operands; a comparison,
  #     a condition or a shift by a value reads all of them. A leaf whose higher bits nothing reads (an address only
  #     its low bits leave) keeps only the low bits read.
  #
  # Only the registers narrow: the step's circuit is the same, reading a narrowed leaf zero-extended to its type and
  # storing the low bits of its next value. So a leaf whose interval may be negative keeps its width (a signed leaf
  # narrows when it stays non-negative, or when only its low bits are read). Anything the analysis does not know
  # keeps the declared widths. Ports (input and output) are unchanged.

  import Bitwise

  # a demand of all bits
  @all 1 <<< 16
  # rounds before a growing interval jumps, and in all
  @patience 16
  @rounds 400

  @doc """
  `{narrowed_state_type, report}`: the report has one entry per leaf, `%{declared: {w, s}, width: w2, signed: s,
  range: {lo, hi}, observed: bits}`. `params`: the step's `[{input, type}, {state, type}]`, `init`: the state's
  initial leaves (integers, in field order). When it cannot analyse the step: `{state_type, {:kept, reason}}`.
  """
  # full: the leaves of the state whose next value is read whole outside the step (a memory's write {we, addr, data},
  # EHLS.ClockedMemory, drives a write port): kept at their declared widths, and what they are computed from with them
  def state(body, [{input, input_type}, {state, state_type}], out_type, init, full \\ []) do
    leaves = leaves(state_type)

    try do
      ranges = ranges(body, input, input_type, state, state_type, init)
      observed = observed(body, state, state_type, out_type, full)

      report =
        Enum.zip([leaves, ranges, observed])
        |> Enum.with_index()
        |> Enum.map(fn {{{w, s} = t, range, bits}, k} ->
          by_range = range_width(range, t)
          width = if k in full, do: w, else: Enum.min([w, by_range, max(1, bits)]) |> max(1)
          %{declared: t, width: width, signed: s, range: range, observed: min(bits, w)}
        end)

      {rebuild(state_type, Enum.map(report, &{&1.width, &1.signed})), report}
    catch
      {:unsupported, why} -> {state_type, {:kept, why}}
    end
  end

  ## types

  def leaves({:tuple, ts}), do: Enum.flat_map(ts, &leaves/1)
  def leaves({w, s}) when is_integer(w), do: [{w, s}]
  def leaves(t), do: throw({:unsupported, "state type #{inspect(t)}"})

  defp rebuild(type, leaves) do
    {t, []} = rebuild_(type, leaves)
    t
  end

  defp rebuild_({:tuple, ts}, leaves) do
    {ts, rest} = Enum.map_reduce(ts, leaves, &rebuild_/2)
    {{:tuple, ts}, rest}
  end

  defp rebuild_({_, _}, [leaf | rest]), do: {leaf, rest}

  defp type_range({w, false}), do: {0, (1 <<< w) - 1}
  defp type_range({w, true}), do: {-(1 <<< (w - 1)), (1 <<< (w - 1)) - 1}

  # the bits that hold the interval: a register is read zero-extended, so a negative value keeps its type's width
  defp range_width({lo, hi}, _t) when is_integer(lo) and is_integer(hi) and lo >= 0, do: max(1, bit_len(hi))
  defp range_width(_, {w, _}), do: w

  defp bit_len(0), do: 0
  defp bit_len(n) when n > 0, do: 1 + bit_len(n >>> 1)

  ## value ranges

  defp ranges(body, input, input_type, state, state_type, init) do
    leaves = leaves(state_type)
    start = Enum.zip_with(init, leaves, fn v, t -> wrap({v, v}, t) end)
    input_value = full(input_type)
    step = fn s -> next(body, input, input_value, state, state_type, s) end
    iterate(step, start, start, leaves, MapSet.new(), 0)
  end

  defp next(body, input, input_value, state, state_type, s) do
    env = %{vars: %{input => input_value, state => shape(state_type, s)}, conds: %{}, thr: MapSet.new()}
    {value, env} = eval(body, env)

    case value do
      {:tuple, [_out, next]} ->
        {Enum.zip_with(flat(next), leaves(state_type), &wrap/2), env.thr}

      _ ->
        throw({:unsupported, "the step does not return {output, next_state}"})
    end
  end

  # s: the intervals so far; a round joins the next state's
  defp iterate(step, start, s, leaves, thr, round) do
    if round > @rounds, do: throw({:unsupported, "the state's ranges did not settle"})
    {n, seen} = step.(s)
    thr = MapSet.union(thr, seen)
    joined = Enum.zip_with(s, n, &join/2)

    cond do
      joined == s ->
        narrow(step, start, s, 3)

      round >= @patience ->
        bounds = bounds(thr)
        widened = Enum.zip_with([s, joined, leaves], fn [old, new, t] -> widen(old, new, t, bounds) end)
        iterate(step, start, widened, leaves, thr, round + 1)

      true ->
        iterate(step, start, joined, leaves, thr, round + 1)
    end
  end

  # after a jump, the intervals may hold with less: the initial state and one step from them, while that still holds
  defp narrow(_step, _start, s, 0), do: s

  defp narrow(step, start, s, n) do
    {next, _} = step.(s)
    t = Enum.zip_with(start, next, &join/2)

    if t != s and holds?(step, start, t), do: narrow(step, start, t, n - 1), else: s
  end

  defp holds?(step, start, s) do
    {next, _} = step.(s)
    Enum.all?(Enum.zip([start, next, s]), fn {a, b, c} -> within?(a, c) and within?(b, c) end)
  end

  defp within?({lo, hi}, {a, b}), do: lo >= a and hi <= b

  defp widen({lo, hi}, {nlo, nhi}, t, bounds) do
    {tlo, thi} = type_range(t)
    up = if nhi > hi, do: Enum.min([thi | Enum.filter(bounds, &(&1 >= nhi and &1 <= thi))]), else: hi
    down = if nlo < lo, do: Enum.max([tlo | Enum.filter(bounds, &(&1 <= nlo and &1 >= tlo))]), else: lo
    {down, up}
  end

  # where a growing interval may stop: a constant compared with, or past it by a constant step (x < n -> x + k ends
  # at n + k - 1)
  defp bounds(thr) do
    steps = for {:step, d} <- thr, into: MapSet.new([0, 1]), do: d
    for {:compare, c} <- thr, d <- steps, b <- [c + d, c - d], into: MapSet.new(), do: b
  end

  defp join({a, b}, {c, d}) when is_integer(a) and is_integer(c), do: {min(a, c), max(b, d)}
  defp join({:tuple, as}, {:tuple, bs}) when length(as) == length(bs), do: {:tuple, Enum.zip_with(as, bs, &join/2)}
  defp join(a, b), do: throw({:unsupported, "branches of different shapes #{inspect(a)} / #{inspect(b)}"})

  # a value stored in a type: itself when it fits, else anything the type holds
  defp wrap({lo, hi} = v, t) when is_integer(lo) and is_integer(hi) do
    {a, b} = type_range(t)
    if lo >= a and hi <= b, do: v, else: {a, b}
  end

  defp wrap(v, _t), do: throw({:unsupported, "a tuple where a scalar is stored: #{inspect(v)}"})

  defp full({:tuple, ts}), do: {:tuple, Enum.map(ts, &full/1)}
  defp full({w, _} = t) when is_integer(w), do: type_range(t)
  defp full(t), do: throw({:unsupported, "input type #{inspect(t)}"})

  defp shape(type, leaves) do
    {v, []} = shape_(type, leaves)
    v
  end

  defp shape_({:tuple, ts}, leaves) do
    {vs, rest} = Enum.map_reduce(ts, leaves, &shape_/2)
    {{:tuple, vs}, rest}
  end

  defp shape_(_, [leaf | rest]), do: {leaf, rest}

  defp flat({:tuple, vs}), do: Enum.flat_map(vs, &flat/1)
  defp flat(v), do: [v]

  ## evaluation on intervals: {value, env}; env: vars (name => value), conds (a boolean variable => the comparison
  ## it holds, for narrowing where it is tested), thr (the constants compared with, {:compare, c}, and added or
  ## subtracted, {:step, d})

  defp eval({:__block__, _, exprs}, env), do: Enum.reduce(exprs, {nil, env}, fn e, {_, env} -> eval(e, env) end)

  defp eval({:=, _, [pattern, e]}, env) do
    {v, env} = eval(e, env)
    env = bind(pattern, v, env)
    env =
      case pattern do
        {name, _, c} when is_atom(name) and is_atom(c) ->
          if boolean?(e) and not mentions?(e, name) and not binds?(e), do: put_cond(env, pattern, e), else: env

        _ ->
          env
      end

    {v, env}
  end

  defp eval({var, _, ctx}, env) when is_atom(var) and is_atom(ctx) do
    case Map.fetch(env.vars, var) do
      {:ok, v} -> {v, env}
      :error -> throw({:unsupported, "unknown variable #{var}"})
    end
  end

  defp eval(c, env) when is_integer(c), do: {{c, c}, env}
  defp eval(true, env), do: {{1, 1}, env}
  defp eval(false, env), do: {{0, 0}, env}
  defp eval({a, b}, env), do: eval({:{}, [], [a, b]}, env)

  defp eval({:{}, _, elems}, env) do
    {vs, env} = Enum.map_reduce(elems, env, &eval/2)
    {{:tuple, vs}, env}
  end

  defp eval({:-, _, [a]}, env), do: eval({:-, [], [0, a]}, env)

  defp eval({op, _, [a, b]}, env) when op in [:+, :-, :*] do
    {{alo, ahi}, env} = scalar(a, env)
    {{blo, bhi}, env} = scalar(b, env)
    env = if op != :*, do: note(env, :step, [{alo, ahi}, {blo, bhi}], &abs/1), else: env

    v =
      case op do
        :+ -> {alo + blo, ahi + bhi}
        :- -> {alo - bhi, ahi - blo}
        :* -> corners([alo * blo, alo * bhi, ahi * blo, ahi * bhi])
      end

    {v, env}
  end

  @bitwise %{band: :&&&, bor: :|||, bxor: :^^^, bsl: :<<<, bsr: :>>>}

  defp eval({{:., _, [Bitwise, op]}, meta, [a, b]}, env) when is_map_key(@bitwise, op),
    do: eval({Map.fetch!(@bitwise, op), meta, [a, b]}, env)

  defp eval({{:., _, [Bitwise, :bnot]}, _, [a]}, env) do
    {{lo, hi}, env} = scalar(a, env)
    {{-hi - 1, -lo - 1}, env}
  end

  defp eval({op, _, [a, b]}, env) when op in [:&&&, :|||, :^^^] do
    {x, env} = scalar(a, env)
    {y, env} = scalar(b, env)
    {bitwise(op, x, y), env}
  end

  defp eval({op, _, [a, k]}, env) when op in [:<<<, :>>>] do
    {{lo, hi}, env} = scalar(a, env)
    {{klo, khi}, env} = scalar(k, env)

    cond do
      klo < 0 -> throw({:unsupported, "a shift by a negative amount"})
      op == :<<< and khi > 64 -> throw({:unsupported, "a shift left by more than 64"})
      op == :<<< -> {corners([lo <<< klo, lo <<< khi, hi <<< klo, hi <<< khi]), env}
      true -> {corners([lo >>> klo, lo >>> khi, hi >>> klo, hi >>> khi]), env}
    end
  end

  defp eval({op, _, [a, b]}, env) when op in [:<, :>, :<=, :>=, :==, :!=, :===, :!==] do
    {x, env} = scalar(a, env)
    {y, env} = scalar(b, env)
    env = note(env, :compare, [x, y], & &1)
    {compare(op, x, y), env}
  end

  defp eval({op, _, [a, b]}, env) when op in [:and, :or] do
    {x, env} = scalar(a, env)
    {y, env} = scalar(b, env)

    v =
      case {op, x, y} do
        {:and, {0, 0}, _} -> {0, 0}
        {:and, _, {0, 0}} -> {0, 0}
        {:and, {1, 1}, {1, 1}} -> {1, 1}
        {:or, {1, 1}, _} -> {1, 1}
        {:or, _, {1, 1}} -> {1, 1}
        {:or, {0, 0}, {0, 0}} -> {0, 0}
        _ -> {0, 1}
      end

    {v, env}
  end

  defp eval({:not, _, [a]}, env) do
    {x, env} = scalar(a, env)
    {compare(:==, x, {0, 0}), env}
  end

  defp eval({:if, _, [c, clauses]}, env) do
    {cv, env} = scalar(c, env)
    then_ast = Keyword.fetch!(clauses, :do)
    else_ast = Keyword.get(clauses, :else, 0)

    case cv do
      {1, 1} ->
        branch(then_ast, refine(c, true, env), env)

      {0, 0} ->
        branch(else_ast, refine(c, false, env), env)

      _ ->
        {t, env} = branch(then_ast, refine(c, true, env), env)
        {e, env} = branch(else_ast, refine(c, false, env), env)

        case {t, e} do
          {:none, :none} -> throw({:unsupported, "a condition neither true nor false"})
          {:none, e} -> {e, env}
          {t, :none} -> {t, env}
          {t, e} -> {join(t, e), env}
        end
    end
  end

  # Enum.reduce(a..b, init, fn k, acc -> body end), unrolled as the circuit is
  defp eval({{:., _, [{:__aliases__, _, [:Enum]}, :reduce]}, _, [{:.., _, [a, b]}, init, {:fn, _, [{:->, _, [[{k, _, kc}, pattern], body]}]}]}, env)
       when is_atom(k) and is_atom(kc) do
    # (the bounds are constants, `0..(@lanes - 1)` too: EHLS.MLIR's range!)
    {{a, _}, env} = constant!(a, env)
    {{b, _}, env} = constant!(b, env)
    if b < a, do: throw({:unsupported, "the range #{a}..#{b}"})
    {v0, env} = eval(init, env)

    Enum.reduce(a..b, {v0, env}, fn kk, {acc, env} ->
      inner = bind(pattern, acc, bind({k, [], kc}, {kk, kk}, env))
      {r, inner} = eval(body, inner)
      {r, %{env | thr: inner.thr}}
    end)
  end

  defp eval({:elem, _, [t, i]}, env) do
    {tv, env} = eval(t, env)
    {iv, env} = scalar(i, env)
    vs = tuple!(tv)

    case iv do
      {c, c} when c >= 0 and c < length(vs) -> {Enum.at(vs, c), env}
      _ -> {Enum.reduce(vs, &join/2), env}
    end
  end

  defp eval({:put_elem, _, [t, i, x]}, env) do
    {tv, env} = eval(t, env)
    {iv, env} = scalar(i, env)
    {xv, env} = eval(x, env)
    vs = tuple!(tv)

    case iv do
      {c, c} when c >= 0 and c < length(vs) -> {{:tuple, List.replace_at(vs, c, xv)}, env}
      _ -> {{:tuple, Enum.map(vs, &join(&1, xv))}, env}
    end
  end

  defp eval({f, _, [a, n]}, env) when f in [:signed, :unsigned] and is_integer(n) and n > 0 do
    {x, env} = scalar(a, env)
    {wrap(x, {n, f == :signed}), env}
  end

  defp eval(other, _env), do: throw({:unsupported, "expression #{Macro.to_string(other)}"})

  defp constant!(ast, env) do
    case scalar(ast, env) do
      {{c, c}, env} -> {{c, c}, env}
      _ -> throw({:unsupported, "a range from or to #{Macro.to_string(ast)}"})
    end
  end

  # a branch with the narrowed variables; its bindings stay in it, the constants it compares with do not
  defp branch(_ast, :none, env), do: {:none, env}

  defp branch(ast, refined, env) do
    {v, inner} = eval(ast, %{refined | thr: env.thr})
    {v, %{env | thr: inner.thr}}
  end

  # the constants among values, for bounds/1
  defp note(env, kind, values, f),
    do: Enum.reduce(values, env, fn {c, c}, env -> %{env | thr: MapSet.put(env.thr, {kind, f.(c)})}; _, env -> env end)

  defp scalar(ast, env) do
    case eval(ast, env) do
      {{lo, hi}, _} = r when is_integer(lo) and is_integer(hi) -> r
      _ -> throw({:unsupported, "a tuple where a number is used: #{Macro.to_string(ast)}"})
    end
  end

  defp tuple!({:tuple, vs}), do: vs
  defp tuple!(v), do: throw({:unsupported, "elem of a non-tuple #{inspect(v)}"})

  defp corners(xs), do: {Enum.min(xs), Enum.max(xs)}

  defp bind({a, b}, v, env), do: bind({:{}, [], [a, b]}, v, env)

  defp bind({:{}, _, pats}, {:tuple, vs}, env) when length(pats) == length(vs),
    do: Enum.zip(pats, vs) |> Enum.reduce(env, fn {p, v}, env -> bind(p, v, env) end)

  defp bind({:_, _, ctx}, _v, env) when is_atom(ctx), do: env

  defp bind({var, _, ctx}, v, env) when is_atom(var) and is_atom(ctx) do
    # a comparison through a variable bound again no longer narrows it
    conds = env.conds |> Map.delete(var) |> Map.reject(fn {_, ast} -> mentions?(ast, var) end)
    %{env | vars: Map.put(env.vars, var, v), conds: conds}
  end

  defp bind(p, _v, _env), do: throw({:unsupported, "pattern #{Macro.to_string(p)}"})

  defp put_cond(env, {var, _, _}, ast), do: %{env | conds: Map.put(env.conds, var, ast)}

  defp boolean?({op, _, [_, _]}) when op in [:<, :>, :<=, :>=, :==, :!=, :===, :!==, :and, :or], do: true
  defp boolean?({:not, _, [_]}), do: true
  defp boolean?(_), do: false

  defp binds?(ast) do
    {_, found} = Macro.prewalk(ast, false, fn
      {:=, _, [_, _]} = n, _ -> {n, true}
      n, acc -> {n, acc}
    end)

    found
  end

  defp mentions?(ast, var) do
    {_, found} = Macro.prewalk(ast, false, fn
      {^var, _, c} = n, _ when is_atom(c) -> {n, true}
      n, acc -> {n, acc}
    end)

    found
  end

  defp bitwise(:&&&, {lo, hi} = x, {c, c}) when c >= 0, do: mask(x, lo, hi, c)
  defp bitwise(:&&&, {c, c}, {lo, hi} = x) when c >= 0, do: mask(x, lo, hi, c)
  # with a non-negative operand: between 0 and it
  defp bitwise(:&&&, {alo, ahi}, {blo, bhi}) when alo >= 0 and blo >= 0, do: {0, min(ahi, bhi)}
  defp bitwise(:&&&, {alo, ahi}, _) when alo >= 0, do: {0, ahi}
  defp bitwise(:&&&, _, {blo, bhi}) when blo >= 0, do: {0, bhi}
  defp bitwise(:|||, {alo, ahi}, {blo, bhi}) when alo >= 0 and blo >= 0, do: {max(alo, blo), ones(max(ahi, bhi))}
  defp bitwise(:^^^, {alo, ahi}, {blo, bhi}) when alo >= 0 and blo >= 0, do: {0, ones(max(ahi, bhi))}
  defp bitwise(_, {alo, ahi}, {blo, bhi}), do: signed_span([alo, ahi, blo, bhi])

  # x &&& c (c >= 0): x itself when c keeps all of its bits
  defp mask(x, lo, hi, c) do
    if lo >= 0 and hi <= c and c == (1 <<< bit_len(c)) - 1, do: x, else: {0, if(lo >= 0, do: min(hi, c), else: c)}
  end

  # all ones as wide as a non-negative bound
  defp ones(a), do: (1 <<< bit_len(a)) - 1

  # any value as wide as the bounds, signed: a bitwise operation of two such values stays one
  defp signed_span(xs) do
    n = xs |> Enum.map(fn x -> if x < 0, do: bit_len(-x - 1), else: bit_len(x) end) |> Enum.max()
    {-(1 <<< n), (1 <<< n) - 1}
  end

  defp compare(op, {alo, ahi}, {blo, bhi}) do
    {yes, no} =
      case op do
        :< -> {ahi < blo, alo >= bhi}
        :> -> {alo > bhi, ahi <= blo}
        :<= -> {ahi <= blo, alo > bhi}
        :>= -> {alo >= bhi, ahi < blo}
        o when o in [:==, :===] -> {alo == ahi and blo == bhi and alo == blo, ahi < blo or bhi < alo}
        o when o in [:!=, :!==] -> {ahi < blo or bhi < alo, alo == ahi and blo == bhi and alo == blo}
      end

    cond do
      yes -> {1, 1}
      no -> {0, 0}
      true -> {0, 1}
    end
  end

  ## narrowing by a condition: the env where `c` is `truth`, or :none when it cannot be

  # (a condition that binds a variable is evaluated with it bound: not narrowed, as which value it compared is lost)
  defp refine(c, truth, env) do
    if binds?(c), do: env, else: refine_(c, truth, env)
  end

  defp refine_(_c, _truth, :none), do: :none

  defp refine_({:not, _, [a]}, truth, env), do: refine_(a, not truth, env)

  defp refine_({:and, _, [a, b]}, true, env), do: refine_(b, true, refine_(a, true, env))
  defp refine_({:or, _, [a, b]}, false, env), do: refine_(b, false, refine_(a, false, env))
  defp refine_({:and, _, [a, b]}, false, env), do: either(refine_(a, false, env), refine_(b, false, refine_(a, true, env)))
  defp refine_({:or, _, [a, b]}, true, env), do: either(refine_(a, true, env), refine_(b, true, refine_(a, false, env)))

  defp refine_({op, _, [a, b]}, truth, env) when op in [:<, :>, :<=, :>=, :==, :!=, :===, :!==] do
    op = if truth, do: op, else: negate(op)
    env = refine_side(a, op, b, env)
    refine_side(b, flip(op), a, env)
  end

  defp refine_({var, _, ctx} = v, truth, env) when is_atom(var) and is_atom(ctx) do
    case Map.fetch(env.conds, var) do
      {:ok, ast} -> refine_(ast, truth, env)
      :error -> refine_side(v, if(truth, do: :!=, else: :==), 0, env)
    end
  end

  defp refine_(_c, _truth, env), do: env

  defp either(:none, b), do: b
  defp either(a, :none), do: a
  defp either(a, b), do: %{a | vars: Map.new(a.vars, fn {k, v} -> {k, join_var(v, Map.get(b.vars, k, v))} end)}

  defp join_var(a, b) do
    join(a, b)
  catch
    _ -> a
  end

  defp refine_side(_, _, _, :none), do: :none

  defp refine_side({var, _, ctx}, op, other, env) when is_atom(var) and is_atom(ctx) do
    with {:ok, {lo, hi}} when is_integer(lo) <- Map.fetch(env.vars, var),
         {{olo, ohi}, _} when is_integer(olo) <- safe_eval(other, env) do
      {nlo, nhi} =
        case op do
          o when o in [:==, :===] -> {max(lo, olo), min(hi, ohi)}
          # a value other than one constant: an end of the interval moves past it
          o when o in [:!=, :!==] and olo == ohi -> {if(lo == olo, do: lo + 1, else: lo), if(hi == olo, do: hi - 1, else: hi)}
          o when o in [:!=, :!==] -> {lo, hi}
          :< -> {lo, min(hi, ohi - 1)}
          :<= -> {lo, min(hi, ohi)}
          :> -> {max(lo, olo + 1), hi}
          :>= -> {max(lo, olo), hi}
          _ -> {lo, hi}
        end

      if nlo > nhi, do: :none, else: %{env | vars: Map.put(env.vars, var, {nlo, nhi})}
    else
      _ -> env
    end
  end

  defp refine_side(_, _, _, env), do: env

  defp safe_eval(ast, env) do
    eval(ast, env)
  catch
    _ -> :error
  end

  defp negate(op),
    do: %{:< => :>=, :>= => :<, :> => :<=, :<= => :>, :== => :!=, :!= => :==, :=== => :!==, :!== => :===}[op]

  defp flip(op),
    do: %{:< => :>, :> => :<, :<= => :>=, :>= => :<=, :== => :==, :!= => :!=, :=== => :===, :!== => :!==}[op]

  ## observed bits: how many low bits of each state leaf the outputs and the next state read

  defp observed(body, state, state_type, out_type, full) do
    leaves = leaves(state_type)
    outs = Enum.map(leaves(out_type), fn {w, _} -> w end)
    go(body, state, state_type, out_type, outs, Enum.with_index(leaves, fn {w, _}, k -> if k in full, do: w, else: 0 end))
  end

  defp go(body, state, state_type, out_type, outs, d) do
    declared = Enum.map(leaves(state_type), fn {w, _} -> w end)
    demand = {:tuple, [shape(out_type, outs), shape(state_type, Enum.zip_with(d, declared, &min/2))]}
    need = demand(body, demand, %{})

    read =
      case Map.get(need, state) do
        nil -> Enum.map(declared, fn _ -> 0 end)
        k -> spread(k, state_type)
      end

    d2 = Enum.zip_with([d, read, declared], fn [a, b, w] -> min(max(a, b), w) end)
    if d2 == d, do: d, else: go(body, state, state_type, out_type, outs, d2)
  end

  # a demand on a value of a type as one per leaf
  defp spread({:tuple, ks}, {:tuple, ts}) when length(ks) == length(ts), do: Enum.zip_with(ks, ts, &spread/2) |> List.flatten()
  defp spread({:all_elements, k}, t), do: spread(k, t)
  defp spread({:tuple, _}, t), do: throw({:unsupported, "a tuple read as #{inspect(t)}"})
  defp spread(k, t) when is_integer(k), do: Enum.map(leaves(t), fn _ -> k end)

  # demand(ast, k, need): what is read of the variables before `ast` is evaluated (name => how many low bits; a
  # tuple's: per element), given `need`, what is read of them after it, when k of its value's low bits are read
  # (k: an integer, {:tuple, ks} or {:all_elements, k}). Backwards in the order of evaluation: a binding takes its
  # variables' demand from `need` and gives it to its value, so a variable bound anywhere (in a condition, an operand,
  # a block) and read later is traced to what it was bound to.
  defp demand({:__block__, _, exprs}, k, need) do
    case Enum.reverse(exprs) do
      [] -> need
      [last | before] -> Enum.reduce(before, demand(last, k, need), &demand(&1, 0, &2))
    end
  end

  defp demand({:=, _, [pattern, e]}, k, need) do
    {kp, need} = taken(pattern, need)
    demand(e, merge_k(kp, k), need)
  end

  defp demand({var, _, ctx}, k, need) when is_atom(var) and is_atom(ctx),
    do: if(zero?(k), do: need, else: merge(need, %{var => k}))

  defp demand(c, _k, need) when is_integer(c) or is_boolean(c), do: need
  defp demand({a, b}, k, need), do: demand({:{}, [], [a, b]}, k, need)

  defp demand({:{}, _, elems}, k, need) do
    ks =
      case k do
        {:tuple, ks} when length(ks) == length(elems) -> ks
        k when is_integer(k) -> List.duplicate(k, length(elems))
        {:all_elements, _} -> List.duplicate(k, length(elems))
        _ -> throw({:unsupported, "a tuple read as #{inspect(k)}"})
      end

    sequence(Enum.zip(elems, ks), need)
  end

  defp demand({:-, _, [a]}, k, need), do: demand(a, low(k), need)
  defp demand({op, _, [a, b]}, k, need) when op in [:+, :-, :*, :|||, :^^^], do: sequence([{a, low(k)}, {b, low(k)}], need)

  defp demand({{:., _, [Bitwise, op]}, meta, [a, b]}, k, need) when is_map_key(@bitwise, op),
    do: demand({Map.fetch!(@bitwise, op), meta, [a, b]}, k, need)

  defp demand({{:., _, [Bitwise, :bnot]}, _, [a]}, k, need), do: demand(a, low(k), need)

  defp demand({:&&&, _, [a, b]}, k, need) do
    case {constant(a), constant(b)} do
      {_, c} when is_integer(c) and c >= 0 -> demand(a, min(low(k), bit_len(c)), need)
      {c, _} when is_integer(c) and c >= 0 -> demand(b, min(low(k), bit_len(c)), need)
      _ -> sequence([{a, low(k)}, {b, low(k)}], need)
    end
  end

  defp demand({:<<<, _, [a, s]}, k, need) do
    case constant(s) do
      s when is_integer(s) and s >= 0 -> demand(a, max(low(k) - s, 0), need)
      # (by a value: the low bits of the result come from the low bits of a, at most as many)
      _ -> sequence([{a, low(k)}, {s, @all}], need)
    end
  end

  defp demand({:>>>, _, [a, s]}, k, need) do
    case constant(s) do
      s when is_integer(s) and s >= 0 -> demand(a, if(low(k) == 0, do: 0, else: min(low(k) + s, @all)), need)
      _ -> sequence([{a, @all}, {s, @all}], need)
    end
  end

  # the condition first, then a branch; a branch's bindings stay in it, so what is read after the `if` of a variable
  # it binds again is read of the outer one
  defp demand({:if, _, [c, clauses]}, k, need) do
    branches =
      for b <- [Keyword.fetch!(clauses, :do), Keyword.get(clauses, :else, 0)] do
        inner = bound(b)
        need |> Map.drop(inner) |> then(&demand(b, k, &1)) |> merge(Map.take(need, inner))
      end

    demand(c, @all, Enum.reduce(branches, &merge/2))
  end

  # (unrolled loops: every variable in them read in full)
  defp demand({{:., _, [{:__aliases__, _, [:Enum]}, :reduce]}, _, [_, _, _]} = ast, _k, need), do: merge(need, all_of(ast))

  defp demand({:elem, _, [t, i]}, k, need), do: sequence([{t, {:all_elements, low(k)}}, {i, @all}], need)
  defp demand({:put_elem, _, [t, i, x]}, k, need), do: sequence([{t, k}, {i, @all}, {x, low(k)}], need)

  defp demand({f, _, [a, n]}, k, need) when f in [:signed, :unsigned] and is_integer(n), do: demand(a, min(low(k), n), need)

  # comparisons, and, or, not: every bit of the operands (when the result is read)
  defp demand({op, _, args}, k, need) when op in [:<, :>, :<=, :>=, :==, :!=, :===, :!==, :and, :or, :not] and is_list(args),
    do: sequence(Enum.map(args, &{&1, if(zero?(k), do: 0, else: @all)}), need)

  defp demand(other, _k, _need), do: throw({:unsupported, "expression #{Macro.to_string(other)}"})

  # operands evaluated in order: the last one first, backwards
  defp sequence(operands, need), do: operands |> Enum.reverse() |> Enum.reduce(need, fn {e, k}, need -> demand(e, k, need) end)

  # every variable read in full
  defp all_of(ast) do
    {_, vars} = Macro.prewalk(ast, %{}, fn
      {var, _, ctx} = n, acc when is_atom(var) and is_atom(ctx) -> {n, Map.put(acc, var, @all)}
      n, acc -> {n, acc}
    end)

    vars
  end

  # the variables bound anywhere in `ast`
  defp bound(ast) do
    {_, vars} = Macro.prewalk(ast, [], fn
      {:=, _, [pattern, _]} = n, acc -> {n, pattern_vars(pattern) ++ acc}
      n, acc -> {n, acc}
    end)

    vars
  end

  defp pattern_vars(pattern) do
    {_, vars} = Macro.prewalk(pattern, [], fn
      {v, _, c} = n, acc when is_atom(v) and is_atom(c) -> {n, [v | acc]}
      n, acc -> {n, acc}
    end)

    vars
  end

  # a pattern's variables taken from what is read after it: the demand on the bound value
  defp taken({a, b}, need), do: taken({:{}, [], [a, b]}, need)

  defp taken({:{}, _, pats}, need) do
    {ks, need} = Enum.map_reduce(pats, need, &taken/2)
    {{:tuple, ks}, need}
  end

  defp taken({:_, _, ctx}, need) when is_atom(ctx), do: {0, need}
  defp taken({var, _, ctx}, need) when is_atom(var) and is_atom(ctx), do: {Map.get(need, var, 0), Map.delete(need, var)}
  defp taken(p, _need), do: throw({:unsupported, "pattern #{Macro.to_string(p)}"})

  defp constant(c) when is_integer(c), do: c
  defp constant(_), do: nil

  # the low bits of a scalar read; of a tuple read as a number (not in a circuit), all
  defp low(k) when is_integer(k), do: k
  defp low({:all_elements, k}), do: k
  defp low({:tuple, ks}), do: ks |> Enum.map(&low/1) |> Enum.max(fn -> 0 end)

  defp zero?(0), do: true
  defp zero?({:tuple, ks}), do: Enum.all?(ks, &zero?/1)
  defp zero?({:all_elements, k}), do: k == 0
  defp zero?(_), do: false

  defp merge(a, b), do: Map.merge(a, b, fn _, x, y -> merge_k(x, y) end)

  defp merge_k(a, b) when is_integer(a) and is_integer(b), do: max(a, b)
  defp merge_k({:tuple, as}, {:tuple, bs}) when length(as) == length(bs), do: {:tuple, Enum.zip_with(as, bs, &merge_k/2)}
  defp merge_k({:all_elements, a}, {:all_elements, b}), do: {:all_elements, max(a, b)}
  defp merge_k({:all_elements, a}, {:tuple, bs}), do: {:tuple, Enum.map(bs, &merge_k(&1, {:all_elements, a}))}
  defp merge_k({:tuple, _} = t, {:all_elements, _} = e), do: merge_k(e, t)
  defp merge_k(0, b), do: b
  defp merge_k(a, 0), do: a
  defp merge_k({:all_elements, a}, b) when is_integer(b), do: {:all_elements, max(a, b)}
  defp merge_k(a, {:all_elements, b}) when is_integer(a), do: {:all_elements, max(a, b)}
  defp merge_k({:tuple, as}, b) when is_integer(b), do: {:tuple, Enum.map(as, &merge_k(&1, b))}
  defp merge_k(a, {:tuple, bs}) when is_integer(a), do: {:tuple, Enum.map(bs, &merge_k(a, &1))}
end
