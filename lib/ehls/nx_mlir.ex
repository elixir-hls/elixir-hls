if Code.ensure_loaded?(Nx.Defn.Expr) do
  defmodule EHLS.NxMLIR do
    @moduledoc false
    # A first version, `use EHLS.Nx, through: :mlir`: the calculation of a `defn` read from MLIR in place of Nx's expression.
    #
    #   the defn --(EXLA.to_mlir_module)--> StableHLO --(iree-opt)--> linalg on tensors --(mlir-opt: elementwise fusion)--> read here
    #
    # What comes out is the graph EHLS.Nx.read/5 makes: nodes with the range each value has, so EHLS.NxPasses makes the functions of either.
    # MLIR's integers have a width and no sign. A value here is the number; where an operation takes its bits otherwise than the number has
    # them (`signed/3`, `unsigned/3`) it is cut to the type. Vectors of one axis and single values only.
    #
    # EXLA is the application's dependency (nothing here needs it at compile time); iree-opt of IREE's Python package iree-base-compiler is
    # $IREE_OPT, or in the path; mlir-opt is CIRCT's, $CIRCT_BIN.

    alias EHLS.Nx, as: Front

    # {nodes, tables, out, by} as EHLS.Nx.read/5
    def read(name, fun, templates, params, n, longest) do
      text = mlir(name, fun, templates, nil)
      lines = lines(text)
      ops = parse(lines)
      %{name: "func.func", region: %{args: args, ops: body}} = Enum.find(ops, &(&1.name == "func.func")) || raise(ArgumentError, "defn #{name}: no function in its MLIR")
      g = %{name: name, nodes: %{}, seen: %{}, tables: %{}, maps: maps(lines), n: n, longest: longest}

      # (the first argument is EXLA's own; of a u16 the bits are its number's)
      {env, g} =
        args |> Enum.drop(1) |> Enum.zip(params) |> Enum.with_index() |> Enum.reduce({%{}, g}, fn {{{v, type}, t}, k}, {env, g} ->
          {i, g} = add(g, :parameter, [{:position, k}, {:lane, 0}], Front.range_of(t), vector?(g, type))
          {Map.put(env, v, i), g}
        end)

      {out, g} = run(body, env, g)
      {out, g} = as_results(out, g, result_types(fun, templates))
      graph(out, g)
    end

    # MLIR's integers have no sign, and a result may be of a wider type than Nx's: read as Nx's is
    defp as_results(out, g, types), do: out |> Enum.zip(types) |> Enum.map_reduce(g, fn {x, t}, g -> read_as(g, x, t) end)
    defp result_types(fun, templates), do: for(t <- Nx.Defn.Composite.flatten_list([Nx.Defn.debug_expr_apply(fun, templates)]), do: t.type)

    # the width of an argument without a sign whose bits the calculation takes as those of a number with one, or nil
    defp signed_anew(fun, templates) do
      given = fn given, t ->
        case t.data do
          %Nx.Defn.Expr{op: :parameter} -> true
          %Nx.Defn.Expr{op: op, args: [%Nx.Tensor{} = of | _]} when op in [:reshape, :transpose, :broadcast, :squeeze] -> given.(given, of)
          _ -> false
        end
      end

      look = fn look, %{data: %{id: id} = e} = t, {seen, found} ->
        if found != nil or is_map_key(seen, id) do
          {t, {seen, found}}
        else
          found = with(%{op: :as_type, args: [of]} <- e, {{:u, w}, {:s, w}} <- {of.type, t.type}, true <- given.(given, of), do: w, else: (_ -> nil))
          {_, acc} = Nx.Defn.Tree.apply_args(t, {Map.put(seen, id, true), found}, &look.(look, &1, &2))
          {t, acc}
        end
      end

      [Nx.Defn.debug_expr_apply(fun, templates)] |> Nx.Defn.Composite.flatten_list() |> Enum.reduce({%{}, nil}, fn t, acc -> look.(look, t, acc) |> elem(1) end) |> elem(1)
    end

    # as EHLS.Nx.read/5 gives it. (Besides its operations :place, which element of the vector it is)
    defp graph(out, g) do
      out = Enum.map(out, fn i -> if(vec?(g, i), do: {:vector, [i]}, else: i) end)
      out = if match?([_], out), do: hd(out), else: {:tuple, out}
      %{nodes: g.nodes, tables: Map.new(g.tables, fn {t, i} -> {i, t} end), out: out, by: 1}
    end

    # ---- a matrix by a vector
    #
    # MLIR's own transformations bring the product into the form of its circuit, by a schedule in the transform dialect: linalg.pack cuts the
    # matrix into blocks of rows x lanes, a word of the weights, and the loops into those over blocks and those within one:
    #
    #   for each `rows` rows: for each word of a row: for the rows of the block, for the lanes: sum of f(weight, x)
    #
    # The two inner ones are what a clock calculates. Read here is that form, checked, and written as functions of lists: the weights a word a
    # clock in the order of the blocks, the vector kept in the circuit.
    #
    # What is calculated from the sums is read as any calculation on vectors (`run/3`), the sums one of them, and then widened to the rows of a
    # block (`wider/2`), so that it is as fast as the product.

    # A matrix whose rows are cut into blocks, tensor(t, {rows, blocks, lanes}), each with a scale of its own (as weights of 4 bits are kept), is in
    # that form as it is written: the sum of a block, times its scale, added up over the row's blocks (`scaled/6`). A clock has a block of each row.

    # {the product's source, the sums' type, the graph of the rest or nil}. types: the arguments, flat, {:matrix, t, {rows, columns}} the first,
    # {:list, t, n} for vectors, {:scales, t, {rows, blocks}} for those of the blocks, the argument `scales`; x: which one the matrix is taken by.
    # result: the sums' type, where they are the result, nothing after them. vectors: how many of them the circuit takes at a time, the weights
    # read once; own: the arguments of the rest, as they are counted there, that each of them has one of (its exponent)
    def matrix(name, fun, templates, [{:matrix, w, {most, columns}} | _] = types, result, %{x: x, scales: scales, parallel: {rows, lanes}, vectors: vectors, own: own}) do
      {:list, xt, _} = Enum.at(types, x)
      # (two sizes: the form is none of their numbers)
      [{form, rest}, {other, again}] =
        for {r, c} <- [{1009, 1013}, {1013, 1019}] do
          if scales do
            given = templates.({r, c * lanes})
            scaled(name, mlir(name, fun, given, nil), {r, c, lanes}, types, {x, scales}, {most, result_types(fun, given)})
          else
            given = templates.({r * rows, c * lanes})
            blocks(name, mlir(name, fun, given, {rows, lanes}), {r, c, rows, lanes}, types, x, {most, result_types(fun, given)})
          end
        end

      by = scales && with({:scales, t, _} <- Enum.at(types, scales), do: t)
      made = {_, _, range} = product(name, form, {w, xt, by}, columns, nil, {rows, lanes, vectors})
      g = rest.(range)
      {source, type, _} = if g == nil and result, do: product(name, form, {w, xt, by}, columns, result, {rows, lanes, vectors}), else: made
      if form != other or g != again.(range), do: raise(ArgumentError, "defn #{name}: the calculation depends on the size of the matrix")
      # (MLIR has nothing for it, and IREE widens a u8 as one with a sign: the two look the same)
      if b = signed_anew(fun, templates.({1009 * rows, 1013 * lanes})), do: raise(ArgumentError, "defn #{name}: an argument of u#{b} taken as one of s#{b}: Nx.as_type to a wider one, or s#{b} in the @spec")
      {source, type, g && wider(g, rows, vectors, own)}
    end

    # (the sums of several vectors: {a's, b's, ..} as the result, and one after the other where the rest takes them)
    defp product(name, {{args, body, sum}, scaled}, {w, x, by}, columns, result, {rows, lanes, vectors}) do
      alone = result != nil
      # (what is added up n times, within the type it is added up in)
      times = fn {lo, hi}, n, width ->
        {lo, hi} = {min(lo, 0) * n, max(hi, 0) * n}
        {a, b} = Front.range_of({if(lo < 0, do: :s, else: :u), width})
        if lo < a or hi > b, do: raise(ArgumentError, "defn #{name}: a sum of #{n} may be #{lo} to #{hi}, outside #{if(lo < 0, do: :s, else: :u)}#{width}: Nx.as_type to a wider one")
        {lo, hi}
      end

      env = args |> Enum.zip([{"elem(ws, i)", Front.range_of(w)}, {"elem(xs, i)", Front.range_of(x)}]) |> Map.new()
      env = with({:in_it, scale} <- scaled, do: Map.put(env, scale, {"by", Front.range_of(by)}), else: (_ -> env))
      {term, range, width} = term(name, body, env, sum)
      added = "Enum.reduce(0..#{lanes - 1}, 0, fn i, acc -> acc + #{term} end)"

      {added, {lo, hi}} =
        case scaled do
          nil -> {added, times.(range, columns, width)}
          # (the scale out of the sum)
          {:in_it, _} ->
            products = fn {a0, a1}, {b0, b1} -> for(p <- [a0, a1], q <- [b0, b1], do: p * q) |> Enum.min_max() end
            times.(range, columns, width)
            of = products.(Front.range_of(w), Front.range_of(x)) |> times.(lanes, width)
            {"Enum.reduce(0..#{lanes - 1}, 0, fn i, acc -> acc + elem(ws, i) * elem(xs, i) end) * by", of |> products.(Front.range_of(by)) |> times.(div(columns, lanes), width)}
          {[of, scale], body, sum} ->
            env = %{of => {added, times.(range, lanes, width)}, scale => {"by", Front.range_of(by)}}
            {added, range, width} = term(name, body, env, sum)
            {added, times.(range, div(columns, lanes), width)}
        end

      result = result || {:s, Enum.find(1..64, 64, &(elem(Front.range_of({:s, &1}), 0) <= lo and elem(Front.range_of({:s, &1}), 1) >= hi))}
      {a, b} = Front.range_of(result)
      if lo < a or hi > b, do: raise(ArgumentError, "defn #{name}: a sum of #{columns} may be #{lo} to #{hi}, outside the result's type")

      t = fn {s, b} -> "#{s}#{b}" end
      tuple = fn [one] -> one; l -> "{#{Enum.join(l, ", ")}}" end
      of = fn t, n -> tuple.(List.duplicate(t, n)) end
      row = fn v, 1 -> v; v, n -> tuple.(for(i <- 0..(n - 1), do: "#{v}#{i}")) end
      # (of each row of each vector)
      each = fn f -> for(v <- 0..(vectors - 1), do: for(r <- 0..(rows - 1), do: f.(v, r))) |> then(&if(alone, do: Enum.map(&1, tuple), else: List.flatten(&1))) |> tuple.() end
      ws = fn r -> if(rows == 1, do: "ws", else: "ws#{r}") <> if(by == nil, do: "", else: ", by#{r}") end
      x_of = fn v -> if(vectors == 1, do: "xs", else: "xs#{v}") end
      s_of = fn v, r -> if(vectors * rows == 1, do: "s", else: "s#{v * rows + r}") end
      f = "#{name}_nx"
      word = of.("tuple(#{t.(w)}, #{lanes})", rows)
      # (each word of a block with its rows' scales)
      {word, beside} = if by == nil, do: {word, ""}, else: {"{#{word}, #{of.(t.(by), rows)}}", """
      @spec #{f}_scaled(list(#{word}), list(#{of.(t.(by), rows)})) :: list({#{word}, #{of.(t.(by), rows)}})
      def #{f}_scaled(weights, scales), do: Enum.zip_with(weights, scales, &#{f}_with_its/2)

      @spec #{f}_with_its(#{word}, #{of.(t.(by), rows)}) :: {#{word}, #{of.(t.(by), rows)}}
      def #{f}_with_its(ws, by), do: {ws, by}

      """}
      {xs, sums} = {of.("tuple(#{t.(x)}, #{lanes})", vectors), each.(fn _, _ -> t.(result) end)}
      dots = each.(fn v, r -> "#{f}_dot(#{ws.(r)}, #{x_of.(v)}, #{s_of.(v, r)})" end)

      source = beside <> """
      @spec #{f}_sums(list(#{word}), list(#{xs}, #{div(columns, lanes)})) :: list(#{sums})
      def #{f}_sums(weights, x) do
        weights
        |> Enum.chunk_every(length(x))
        |> Enum.map(fn block -> Enum.zip_reduce(block, x, #{each.(fn _, _ -> "0" end)}, &#{f}_block/3) end)
      end

      @spec #{f}_block(#{word}, #{xs}, #{sums}) :: #{sums}
      def #{f}_block(#{if by == nil, do: row.("ws", rows), else: "{#{row.("ws", rows)}, #{tuple.(for r <- 0..(rows - 1), do: "by#{r}")}}"}, #{row.("xs", vectors)}, #{each.(s_of)}), do: #{dots}

      @spec #{f}_dot(tuple(#{t.(w)}, #{lanes})#{if by, do: ", #{t.(by)}"}, tuple(#{t.(x)}, #{lanes}), #{t.(result)}) :: #{t.(result)}
      def #{f}_dot(ws#{if by, do: ", by"}, xs, sum), do: sum + #{added}
      """

      {source, result, {lo, hi}}
    end

    # `by` neighbours together: what is of an element once for each of them, the reductions over all. And that for each of the `vectors`: once
    # what is the same for all of them, the arguments but the sums and `own`, and what is calculated from these alone
    defp wider(g, 1, 1, _), do: g

    defp wider(g, by, vectors, own) do
      # of a node its copies, those of each vector one after the other: {of the vectors, of the neighbours or 1, them}
      at = fn {vs, ls, l}, v, i -> Enum.at(l, if(vs == 1, do: 0, else: v) * ls + if(ls == 1, do: 0, else: i)) end
      place = fn p -> p + (vectors - 1) * Enum.count(own, &(&1 != 0 and &1 < p)) end

      {of, new} =
        for {i, n} <- Enum.sort(g.nodes), reduce: {%{}, %{nodes: %{}, seen: %{}}} do
          {of, new} ->
            its = for a <- n.args, is_integer(a), do: of[a]
            args = fn v, i -> Enum.map(n.args, &if(is_integer(&1), do: at.(of[&1], v, i), else: &1)) end
            [first | _] = n.args
            p = with {:position, p} <- first, do: p, else: (_ -> nil)
            vs = if p in own or Enum.any?(its, &(elem(&1, 0) > 1)), do: vectors, else: 1
            ls = if n.vec, do: by, else: 1

            {refs, new} =
              for(v <- 0..(vs - 1), l <- 0..(ls - 1), do: {v, l})
              |> Enum.map_reduce(new, fn {v, l}, new ->
                cond do
                  n.op == :place -> add(new, :place, [{:lane, l}], n.range, true)
                  p == 0 -> add(new, :parameter, [{:position, 0}, {:lane, v * by + l}], n.range, true)
                  n.op == :parameter and n.vec -> add(new, :parameter, [{:position, place.(p)}, {:lane, l}], n.range, true)
                  n.op == :parameter -> add(new, :parameter, [{:position, place.(p) + v}, {:lane, 0}], n.range, false)
                  n.vec -> add(new, n.op, args.(v, l), n.range, true)
                  n.op in [:sum, :reduce_max, :reduce_min] ->
                    {all, new} = for(l <- 0..(by - 1), do: hd(args.(v, l))) |> together(%{sum: :add, reduce_max: :max, reduce_min: :min}[n.op], new)
                    add(new, n.op, [all], n.range)
                  true -> add(new, n.op, args.(v, 0), n.range, false)
                end
              end)

            {Map.put(of, i, {vs, ls, refs}), new}
        end

      ref = fn i, v -> if(is_integer(i), do: at.(of[i], v, 0), else: i) end
      all = fn i -> for(v <- 0..(vectors - 1), l <- 0..(by - 1), do: if(is_integer(i), do: at.(of[i], v, l), else: i)) end
      shaped = fn shaped, out, v -> with({:tuple, l} <- out, do: {:tuple, Enum.map(l, &shaped.(shaped, &1, v))}, else: (_ -> ref.(out, v))) end
      each = fn out -> for(v <- 0..(vectors - 1), do: shaped.(shaped, out, v)) end
      out = case g.out do
        {:vector, [i]} -> {:vector, all.(i)}
        out ->
          with {:tuple, l} <- out, true <- Enum.any?(l, &match?({:vector, _}, &1)) do
            {:tuple, Enum.map(l, &with({:vector, [i]} <- &1, do: {:vector, all.(i)}, else: (_ -> if(vectors == 1, do: ref.(&1, 0), else: {:each, each.(&1)}))))}
          else
            _ -> if(vectors == 1, do: hd(each.(out)), else: {:tuple, each.(out)})
          end
      end

      %{nodes: new.nodes, tables: g.tables, out: out, by: by}
    end

    # one of all, two by two
    defp together([x], _, g), do: {x, g}

    defp together(l, op, g) do
      {l, g} = l |> Enum.chunk_every(2) |> Enum.map_reduce(g, fn
        [x], g -> {x, g}
        [x, y], g -> add(g, op, [x, y], Front.result_range(op, [range(g, x), range(g, y)], [x, y], {:s, 64}, []), true)
      end)

      together(l, op, g)
    end

    # (the script is generated with its numbers: transform.structured.pack takes no parameter for them)
    defp packed({rows, lanes}) do
      """
      module attributes {transform.with_named_sequence} {
        transform.named_sequence @__transform_main(%root: !transform.any_op {transform.readonly}) {
          %g = transform.structured.match ops{["linalg.generic"]} attributes{iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>]} in %root : (!transform.any_op) -> !transform.any_op
          %p = transform.structured.pack %g packed_sizes = [#{rows}, #{lanes}] : (!transform.any_op) -> !transform.op<"linalg.generic">
          transform.yield
        }
      }
      """
    end

    # {the packed product's {arguments, operations, the sum so far}, the graph of what comes after it, of the range the sums have}, once the
    # product is as it has to be
    defp blocks(name, text, {r, c, rows, lanes}, types, x, longest) do
      no = fn why -> raise ArgumentError, "defn #{name}: a matrix is taken by a vector, Nx.dot(weights, x) of whole numbers: #{why}" end
      lines = lines(text)
      maps = maps(lines)
      %{region: %{args: [_ | params], ops: ops}} = lines |> parse() |> Enum.find(&(&1.name == "func.func"))
      by = for o <- ops, v <- o.results, into: %{}, do: {v, o}
      products = Enum.filter(ops, &(&1.name == "linalg.generic" and &1.attrs =~ "iterator_type<reduction>" and &1.attrs =~ "iterator_type<parallel>"))
      if length(products) != 1, do: no.("#{length(products)} products in it")
      [%{region: %{args: args, ops: body}} = g] = products
      over = Regex.scan(~r/iterator_type<(\w+)>/, g.attrs) |> Enum.map(&Enum.at(&1, 1))
      if over != ~w(parallel reduction parallel reduction) or indexing(g, maps) != ["d0, d1, d2, d3", "d1, d3", "d0, d2"], do: no.("its loops are others")

      # the weights and x as given, in blocks; the sums from 0, and nothing after them
      [ws, xs, start] = g.operands
      from = fn v -> match?(%{name: "linalg.pack"}, by[v]) && hd(by[v].operands) end
      flat = types |> Enum.with_index() |> Enum.flat_map(fn {t, k} -> t |> Front.flat() |> Enum.map(&{k, &1}) end)
      given = Enum.zip_with(params, flat, fn {v, type}, {k, t} -> {v, type, k, t} end)
      [p0, p1] = for k <- [0, x], do: Enum.find_value(given, fn {v, _, at, _} -> at == k && v end)
      if from.(ws) != p0 or from.(xs) != p1, do: no.("the weights are to be the first argument, x another one, both as they are")
      tiles = for v <- [ws, xs, start], do: Regex.run(~r/static_inner_tiles = array<i64: ([^>]*)>/, by[v].attrs) |> Enum.at(1)
      if tiles != ["#{rows}, #{lanes}", "#{lanes}", "#{rows}"], do: no.("its blocks are others")
      if elem(shape(by[ws].type), 0) != [r, c, rows, lanes], do: no.("its blocks are others")
      zero = by[from.(start)]
      filled = zero && zero.region && match?([%{name: "linalg.yield"}], zero.region.ops) && by[hd(hd(zero.region.ops).operands)]
      unless filled && filled.name == "arith.constant" && filled.attrs =~ "value = 0 ", do: no.("the sums are to begin with 0")
      back = Enum.find(ops, &(&1.name == "linalg.unpack"))
      if back == nil or hd(back.operands) != hd(g.results), do: no.("its sums are taken otherwise")

      apart = [g, zero, back]
      after_it = Enum.reject(ops, &(&1 in apart or &1.name == "linalg.pack"))
      {weight, w, sum} = args |> Enum.map(&elem(&1, 0)) |> List.to_tuple()
      {{{[weight, w], short(body), sum}, nil}, rest(name, after_it, hd(back.results), given, [0, x], {maps, r * rows, longest})}
    end

    # (what is compared of two sizes)
    defp short(body), do: for(o <- body, do: o |> Map.take([:results, :name, :operands, :type]) |> Map.put(:from, if(o.name in ["arith.extsi", "arith.extui"], do: from(o))))

    # what comes after: the sums the first vector, the other arguments but x (and the blocks' scales, `gone`) after it
    defp rest(name, ops, sums, given, gone, {maps, n, {longest, results}}) do
      fn range ->
        new = %{name: name, nodes: %{}, seen: %{}, tables: %{}, maps: maps, n: n, longest: longest}
        {i, new} = add(new, :parameter, [{:position, 0}, {:lane, 0}], range, true)

        {env, new} =
          given |> Enum.reject(fn {_, _, k, _} -> k in gone end) |> Enum.with_index(1)
          |> Enum.reduce({%{sums => i}, new}, fn {{v, type, _, t}, at}, {env, new} ->
            {i, new} = add(new, :parameter, [{:position, at}, {:lane, 0}], Front.range_of(t), vector?(new, type))
            {Map.put(env, v, i), new}
          end)

        {out, new} = run(ops, env, new)
        {out, new} = as_results(out, new, results)
        if out != [i], do: graph(out, new)
      end
    end

    # the same of a matrix in blocks with their scales: {how it is calculated, what comes after}
    defp scaled(name, text, {r, c, lanes}, types, {x, scales}, longest) do
      no = fn why -> raise ArgumentError, "defn #{name}: a matrix in blocks is taken by a vector as Nx.sum(Nx.sum(weights * Nx.reshape(x, {1, blocks, #{lanes}}), axes: [2]) * scales, axes: [1]), of whole numbers: #{why}" end
      lines = lines(text)
      maps = maps(lines)
      %{region: %{args: [_ | params], ops: ops}} = lines |> parse() |> Enum.find(&(&1.name == "func.func"))
      by = for o <- ops, v <- o.results, into: %{}, do: {v, o}
      flat = types |> Enum.with_index() |> Enum.flat_map(fn {t, k} -> t |> Front.flat() |> Enum.map(&{k, &1}) end)
      given = Enum.zip_with(params, flat, fn {v, type}, {k, t} -> {v, type, k, t} end)
      # (an argument as it is, or in more axes)
      argument = fn v ->
        v = with(%{name: "tensor.expand_shape", operands: [of | _]} <- by[v], do: of, else: (_ -> v))
        Enum.find_value(given, fn {p, _, k, _} -> p == v && k end)
      end
      loops = fn g -> Regex.scan(~r/iterator_type<(\w+)>/, g.attrs) |> Enum.map(&Enum.at(&1, 1)) end
      type = fn v -> Enum.find_value(given, fn {p, t, _, _} -> p == v && t end) || by[v].type end
      # the operands with what a step of the loops takes of each, along an axis of one element nothing
      taken = fn g -> Enum.zip_with(Enum.drop(g.operands, -1), indexing(g, maps), fn v, at ->
        {v, at |> String.split(", ") |> Enum.zip(v |> type.() |> shape() |> elem(0)) |> Enum.reject(&(elem(&1, 1) == 1)) |> Enum.map_join(", ", &elem(&1, 0))} end) end
      zero = fn g -> with([%{name: "linalg.yield", operands: [v]}] <- (by[List.last(g.operands)] || %{})[:region][:ops], %{name: "arith.constant", attrs: attrs} <- by[v], do: attrs =~ "value = 0 ", else: (_ -> false)) end
      products = Enum.filter(ops, &(&1.name == "linalg.generic" and "reduction" in loops.(&1) and "parallel" in loops.(&1)))
      if not Enum.all?(products, zero), do: no.("the sums are to begin with 0")
      names = fn g -> Enum.map(g.region.args, &elem(&1, 0)) end

      {form, made} =
        case Enum.map(products, &{loops.(&1), &1}) do
          [{~w(parallel parallel reduction), inner}, {~w(parallel reduction), outer}] ->
            [w, xs, sum] = names.(inner)
            with [{a, "d0, d1, d2"}, {b, "d1, d2"}] <- taken.(inner), 0 <- argument.(a), ^x <- argument.(b), do: :ok, else: (_ -> no.("the weights are to be the first argument, x another one, both as they are"))
            [p, q, so_far] = names.(outer)
            [s] = inner.results

            args = case taken.(outer) do
              [{^s, "d0, d1"}, {v, "d0, d1"}] -> argument.(v) == scales && [p, q]
              [{v, "d0, d1"}, {^s, "d0, d1"}] -> argument.(v) == scales && [q, p]
              _ -> nil
            end || no.("the sums of the blocks are taken by something else")

            {{{[w, xs], short(inner.region.ops), sum}, {args, short(outer.region.ops), so_far}}, products}

          # each weight times its scale: the same as the block's sum times it
          [{~w(parallel reduction reduction), g}] ->
            {vs, [sum]} = Enum.split(names.(g), -1)
            at = for {v, at} <- taken.(g), do: {argument.(v), at}
            if length(at) != 3, do: no.("something else is taken by it")
            [w, xs, scale] =
              for place <- [{0, "d0, d1, d2"}, {x, "d1, d2"}, {scales, "d0, d1"}],
                  do: Enum.at(vs, Enum.find_index(at, &(&1 == place)) || no.("the weights are to be the first argument, x another one, both as they are"))
            if Enum.sort(factors(g.region.ops, sum)) != Enum.sort([w, xs, scale]), do: no.("a sum of weights, each times its scale and an element of x")
            {{{[w, xs], short(g.region.ops), sum}, {:in_it, scale}}, products}

          _ ->
            no.("its loops are others")
        end

      apart = made ++ Enum.map(made, &by[List.last(&1.operands)])
      gone = for {v, _, k, _} <- given, k in [0, x, scales], do: v
      after_it = Enum.reject(ops, &(&1 in apart or (&1.name == "tensor.expand_shape" and hd(&1.operands) in gone)))
      if shape(hd(given) |> elem(1)) |> elem(0) != [r, c, lanes], do: no.("its blocks are others")
      {form, rest(name, after_it, hd(List.last(made).results), given, [0, x, scales], {maps, r, longest})}
    end

    # what is multiplied in what is added to the sum, nil where that is no product alone
    defp factors(body, sum) do
      Enum.reduce(body, %{}, fn
        %{name: "arith.ext" <> _, operands: [v], results: [r]}, env -> Map.put(env, r, env[v] || [v])
        %{name: "arith.muli", operands: [a, b], results: [r]}, env -> Map.put(env, r, (env[a] || [a]) ++ (env[b] || [b]))
        %{name: "arith.addi", operands: ops, results: [r]}, env -> with([v] <- List.delete(ops, sum), do: Map.put(env, r, env[v] || [v]), else: (_ -> env))
        %{name: "linalg.yield", operands: [v]}, env -> Map.put(env, :out, env[v])
        _, env -> env
      end)[:out] || []
    end

    # what is added to the sum, as Elixir, its range and the bits of the sum
    defp term(name, body, env, sum) do
      no = fn why -> raise ArgumentError, "defn #{name}: #{why} in the product of a matrix" end

      Enum.reduce(body, env, fn
        %{name: "arith." <> op, operands: [v], results: [r], from: from}, env when op in ["extsi", "extui"] ->
          {text, {lo, hi}} = env[v] || no.("the sum so far is widened")
          # (what is given is the number it is: IREE widens a u8 that goes right into Nx.dot as one with a sign)
          if op == "extsi" and text not in ["elem(ws, i)", "elem(xs, i)", "by"] and hi > elem(Front.range_of({:s, from}), 1), do: no.("a number up to #{hi} taken as one of s#{from}")
          if op == "extui" and lo < 0, do: no.("a number with a sign taken as one without")
          Map.put(env, r, env[v])

        %{name: "arith.muli", operands: [a, b], results: [r], type: t}, env ->
          {{a, {a0, a1}}, {b, {b0, b1}}} = {env[a] || no.("the sum so far is multiplied"), env[b] || no.("the sum so far is multiplied")}
          range = {lo, hi} = for(p <- [a0, a1], q <- [b0, b1], do: p * q) |> Enum.min_max()
          {least, most} = Front.range_of({if(lo < 0, do: :s, else: :u), width(t)})
          if lo < least or hi > most, do: no.("a product that may be outside #{t}: Nx.as_type to a wider one")
          Map.put(env, r, {"#{a} * #{b}", range})

        %{name: "arith.addi", operands: ops, results: [r], type: t}, env ->
          case List.delete(ops, sum) do
            [v] when is_map_key(env, v) -> Map.put(env, {:sum, r}, env[v] |> Tuple.insert_at(2, width(t)))
            _ -> no.("another sum")
          end

        %{name: "linalg.yield", operands: [v]}, env -> Map.put(env, :out, env[{:sum, v}] || no.("no sum"))
        %{name: op}, _ -> no.("#{op}")
      end).out
    end

    # ---- the tools

    @iree ~w(--iree-stablehlo-to-stablehlo-preprocessing --iree-stablehlo-to-iree-input --canonicalize --cse)
    # (EXLA makes a function of its own of some operations, Nx.logical_xor/2)
    @mlir ~w(--inline --symbol-dce --linalg-generalize-named-ops --linalg-inline-scalar-operands --linalg-fuse-elementwise-ops --canonicalize --cse
             --linalg-inline-scalar-operands --linalg-fuse-elementwise-ops --canonicalize --cse
             --mlir-print-op-generic --mlir-print-elementsattrs-with-hex-if-larger=-1)

    # the calculation as linalg on tensors, a matrix' product in blocks. (The tests give a function that has it saved, for where the tools are not)
    defp mlir(name, fun, templates, block) do
      make = fn -> name |> stablehlo(fun, templates) |> linalg(name, block) end

      cond do
        saved = Application.get_env(:elixir_hls, :nx_mlir) -> saved.({name, templates, block}, make)
        dir = Process.get(__MODULE__) -> kept_in(dir, name, fun, templates, block, make)
        true -> make.()
      end
    end

    @doc false
    # `calculate`, with what the tools make of `module`'s defns kept in the folder `dir` (use EHLS.Nx, saved: dir), nil: not kept
    def saving(dir, module, calculate) do
      Process.put(__MODULE__, dir && {dir, module})
      calculate.()
    after
      Process.put(__MODULE__, nil)
    end

    # A file for each defn and size, its first line what it was made of and the hash of the rest. The tools are asked where one is another now.
    defp kept_in({dir, module}, name, fun, templates, block, make) do
      by = if block, do: "_by_#{block |> Tuple.to_list() |> Enum.join("_")}"
      file = Path.join(dir, "#{inspect(module)}.#{name}_#{templates |> sizes() |> Enum.join("_")}#{by}.mlir")
      of = of(fun, templates, block)

      with {:ok, all} <- File.read(file),
           [first, text] <- all |> String.replace("\r\n", "\n") |> String.split("\n", parts: 2),
           true <- first == "// of #{of}, #{digest(text)}" do
        text
      else
        found ->
          text = try do
            make.()
          rescue
            # (no tool)
            e in EHLS.Error ->
              why = if match?({:error, _}, found), do: "there is no #{file}", else: "#{file} is of another calculation, or of another version of Nx"
              reraise %{e | message: "#{e.message} (saved: #{why})"}, __STACKTRACE__
          end

          # (whole, or not there)
          File.mkdir_p!(dir)
          File.write!("#{file}.#{:os.getpid()}", "// of #{of}, #{digest(text)}\n" <> text)
          File.rename!("#{file}.#{:os.getpid()}", file)
          text
      end
    end

    defp digest(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower) |> binary_part(0, 32)

    defp sizes(%Nx.Tensor{shape: shape, type: {s, w}}), do: [Enum.join(["#{s}#{w}" | Tuple.to_list(shape)], "x")]
    defp sizes(t) when is_tuple(t), do: t |> Tuple.to_list() |> sizes()
    defp sizes(l) when is_list(l), do: Enum.flat_map(l, &sizes/1)

    # the calculation as Nx has it, as a short text: the same in each compile. (How the tools are called is not in it: made in an earlier way it is no less
    # the calculation, and who has no tools can go on with a new version of EHLS)
    defp of(fun, templates, block) do
      {expr, _} = plain(Nx.Defn.debug_expr_apply(fun, templates), %{})
      # (as text: the binary form is another one by the version of OTP)
      {expr, block} |> inspect(limit: :infinity, printable_limit: :infinity, width: :infinity, structs: false, charlists: :as_lists, binaries: :as_binaries) |> digest()
    end

    # (a node once, then by its number: those of Nx are other ones each time)
    defp plain(%Nx.Tensor{data: %Nx.Defn.Expr{id: id} = e} = t, seen) do
      case seen do
        %{^id => n} -> {{:node, n}, seen}
        _ ->
          {args, seen} = plain(e.args, seen)
          {{e.op, t.type, t.shape, t.names, args}, Map.put(seen, id, map_size(seen))}
      end
    end

    defp plain(%Nx.Tensor{} = t, seen), do: {{t.type, t.shape, t.names, Nx.to_binary(t)}, seen}
    defp plain(l, seen) when is_list(l), do: Enum.map_reduce(l, seen, &plain/2)
    defp plain(t, seen) when is_tuple(t), do: t |> Tuple.to_list() |> plain(seen) |> then(fn {l, seen} -> {{:tuple, l}, seen} end)
    defp plain(%{} = m, seen), do: m |> Map.to_list() |> Enum.sort() |> plain(seen)
    defp plain(r, seen) when is_reference(r), do: Map.get_and_update(seen, r, &if(&1, do: {{:node, &1}, &1}, else: {{:node, map_size(seen)}, map_size(seen)}))
    defp plain(f, seen) when is_function(f), do: {:function, seen}
    defp plain(x, seen), do: {x, seen}

    defp stablehlo(name, fun, templates) do
      exla = Module.concat([EXLA])
      unless Code.ensure_loaded?(exla), do: no_tool("defn #{name}: through: :mlir takes EXLA, a dependency of the application")
      {:ok, _} = Application.ensure_all_started(:exla)
      # (another function each time: EXLA keeps what it made by the function's name, also when the module is compiled anew)
      this = {fun, make_ref()}
      %{mlir_module: text} = exla.to_mlir_module(fn all -> apply(elem(this, 0), Tuple.to_list(all)) end, [List.to_tuple(templates)])
      text
    end

    # (no fault of the calculation, which is an ArgumentError)
    defp no_tool(message), do: raise(%EHLS.Error{message: message})

    defp linalg(text, name, block) do
      iree = System.find_executable(System.get_env("IREE_OPT") || "iree-opt") || no_tool("defn #{name}: through: :mlir takes iree-opt (pip install iree-base-compiler), in the path or as IREE_OPT")
      mlir = System.find_executable(Path.join(System.get_env("CIRCT_BIN") || "", "mlir-opt")) || no_tool("defn #{name}: no mlir-opt, in the path or in CIRCT_BIN")
      # (IREE's own notes on the arguments are no attributes mlir-opt knows)
      text |> tool(iree, @iree, name) |> then(&Regex.replace(~r/ \{iree\.abi[^}]*\}/, &1, "")) |> tool(mlir, @mlir, name, block && packed(block))
    end

    defp tool(text, program, args, name, script \\ nil) do
      dir = Path.join(System.tmp_dir!(), "ehls_#{System.unique_integer([:positive])}_#{:os.getpid()}")
      File.mkdir_p!(dir)

      try do
        file = Path.join(dir, "in.mlir")
        out = Path.join(dir, "out.mlir")
        File.write!(file, text)
        schedule = Path.join(dir, "schedule.mlir")
        if script, do: File.write!(schedule, script)
        by_it = if script, do: ["--transform-preload-library=transform-library-paths=#{schedule}", "--transform-interpreter", "--canonicalize", "--cse"], else: []

        case System.cmd(program, args ++ by_it ++ [file, "-o", out], stderr_to_stdout: true) do
          {_, 0} -> File.read!(out)
          {said, _} ->
            # (the schedule takes the one product there is)
            with [_, n] <- script && Regex.run(~r/exactly 1 LinalgOp \(got (\d+)\)/, said), do: raise(ArgumentError, "defn #{name}: a matrix is taken by a vector, Nx.dot(weights, x), once: #{n} products in it")
            raise ArgumentError, "defn #{name}: #{Path.basename(program)}: #{String.slice(said, 0, 1000)}"
        end
      after
        File.rm_rf!(dir)
      end
    end

    # ---- MLIR's generic form: a line is an operation, one with a region goes on to its `})`

    defp lines(text), do: text |> String.split("\n") |> Enum.map(&String.trim/1)

    # which element of each operand a linalg.generic takes in a step of its loops: `#map1 = affine_map<(d0) -> (d0)>`
    defp maps(lines), do: for(l <- lines, [_, m, to] <- [Regex.run(~r/^(#map\d*) = affine_map<\(.*?\) -> \((.*)\)>$/, l)], into: %{}, do: {m, to})

    defp indexing(op, maps) do
      [_, used] = Regex.run(~r/indexing_maps = \[([^\]]*)\]/, op.attrs)
      used |> String.split(", ") |> Enum.map(&Map.fetch!(maps, &1))
    end

    defp parse(lines), do: lines |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#"))) |> operations([]) |> elem(0)

    defp operations([], acc), do: {Enum.reverse(acc), []}
    defp operations(["})" <> _ = close | rest], acc), do: {Enum.reverse(acc), [close | rest]}
    defp operations(["\"builtin.module\"" <> _ | rest], acc), do: operations(rest, acc)

    defp operations([line | rest], acc) do
      [_, results, name, operands, attrs] = Regex.run(~r/^(?:(%[\w#:, %]+) = )?"([\w.]+)"\(([^)]*)\)(.*)$/s, line) || raise(ArgumentError, "MLIR of another form than expected: #{String.slice(line, 0, 200)}")
      op = %{results: results(results), name: name, operands: names(operands), attrs: attrs, type: nil, region: nil}

      if String.ends_with?(line, "({") do
        ["^bb0" <> head | rest] = if(match?(["^bb0" <> _ | _], rest), do: rest, else: ["^bb0:" | rest])
        args = Regex.scan(~r/(%\w+): ([^,()]+(?:<[^>]*>)?)/, head) |> Enum.map(fn [_, v, t] -> {v, t} end)
        {body, [close | rest]} = operations(rest, [])
        operations(rest, [%{op | region: %{args: args, ops: body}, type: result_type(close)} | acc])
      else
        operations(rest, [%{op | type: result_type(line)} | acc])
      end
    end

    # (%3:2 is %3#0 and %3#1)
    defp results(s) do
      case Regex.run(~r/^(%\w+):(\d+)$/, s) do
        [_, v, n] -> for(k <- 0..(String.to_integer(n) - 1), do: "#{v}##{k}")
        nil -> names(s)
      end
    end

    defp names(s), do: Regex.scan(~r/%[\w#]+/, s) |> List.flatten()
    defp result_type(line), do: line |> String.split("-> ") |> List.last()

    # {the axes, the elements' type}
    defp shape("tensor<" <> rest) do
      parts = rest |> String.trim_trailing(">") |> String.split("x")
      {parts |> Enum.drop(-1) |> Enum.map(&String.to_integer/1), List.last(parts)}
    end

    defp shape(t), do: {[], t}

    defp vector?(g, type) do
      case shape(type) do
        {[], _} -> false
        {[n], _} when n == g.n -> true
        _ -> no!(g, "has #{type}: through: :mlir takes vectors and single values only")
      end
    end

    defp width("index"), do: 64
    defp width("i" <> w), do: String.to_integer(w)
    defp width(t), do: t |> shape() |> elem(1) |> width()

    # ---- the operations: env has for each name its node (or constant), `{:table, values}`, or {:empty} for a tensor without values

    defp run([op | rest], env, g) do
      case op do
        %{name: name} when name in ["func.return", "linalg.yield"] -> {Enum.map(op.operands, &env[&1]), g}
        _ ->
          {values, g} = result(op, env, g)
          run(rest, op.results |> Enum.zip(values) |> Enum.into(env), g)
      end
    end

    defp result(%{name: "tensor.empty"}, _, g), do: {[:empty], g}

    defp result(%{name: "arith.constant", attrs: attrs, type: type}, _, g) do
      if shape(type) |> elem(1) =~ ~r/^[bf]/, do: no!(g, "has a number of the type #{type}: integers only")
      [_, v] = Regex.run(~r/value = (.*?)(?: : [^:]*)?}>/, attrs)

      case Regex.run(~r/^dense<(.*)>$/, v) do
        [_, "[" <> _ = list] -> {[{:table, Regex.scan(~r/-?\d+/, list) |> Enum.map(fn [x] -> String.to_integer(x) end)}], g}
        [_, x] -> {[{:const, number(x)}], g}
        nil -> {[{:const, number(v)}], g}
      end
    end

    defp result(%{name: "linalg.generic", region: %{args: args, ops: body}} = op, env, g) do
      over = Regex.scan(~r/iterator_type<(\w+)>/, op.attrs) |> Enum.map(&Enum.at(&1, 1))
      outs = length(op.results)
      {ins, starts} = op.operands |> Enum.map(&env[&1]) |> Enum.split(-outs)
      {in_args, out_args} = Enum.split(args, -outs)
      inside = in_args |> Enum.map(&elem(&1, 0)) |> Enum.zip(ins) |> Enum.into(env)
      # (Nx.reverse(x) is x at -d0 + n - 1)
      if length(over) == 1 and Enum.any?(indexing(op, g.maps), &(&1 not in ["d0", ""])), do: no!(g, "takes the elements of a vector in another order than its own")

      case over do
        l when l == [] or l == ["parallel"] ->
          run(body, out_args |> Enum.map(&elem(&1, 0)) |> Enum.zip(starts) |> Enum.into(inside), g)

        ["reduction"] when outs == 2 ->
          case argmax(body, out_args, inside) do
            nil -> reductions(body, out_args, starts, inside, g)
            {x, tie, made} ->
              # (x may calculate with the places too)
              if starts != [{:const, elem(Front.range_of({:s, out_args |> hd() |> elem(1) |> width()}), 0)}, {:const, 0}], do: no!(g, "has an argmax of another kind than Nx.argmax/2")
              {[x], g} = run(Enum.reject(body, &(&1.name == "linalg.yield" or hd(&1.results) in made)) ++ [%{name: "linalg.yield", operands: [x]}], inside, g)
              {x, g} = placed(g, x)
              if not vec?(g, x), do: no!(g, "has the argmax of what is no vector")
              {x, g} = signed(g, x, out_args |> hd() |> elem(1) |> width())
              largest(g, x, tie)
          end

        ["reduction"] ->
          reductions(body, out_args, starts, inside, g)

        _ ->
          no!(g, "goes over more than one axis")
      end
    end

    defp result(%{name: "tensor.extract", operands: [t | at]}, env, g) do
      case {env[t], at} do
        {{:table, values}, [i]} ->
          {lo, hi} = range(g, env[i])
          if lo < 0 or hi >= length(values), do: no!(g, "takes from a table of #{length(values)} values the place #{lo} to #{hi}: Nx.clip(i, 0, #{length(values) - 1})")
          {k, g} = if k = g.tables[values], do: {k, g}, else: {map_size(g.tables), put_in(g.tables[values], map_size(g.tables))}
          one(add(g, :take, [{:table, k}, env[i]], Enum.min_max(values)))

        {x, []} ->
          {[x], g}

        # (an element by the loop's own index)
        {x, [i]} -> if(env[i] == :index, do: {[x], g}, else: no!(g, "takes an element of a vector by its place"))
      end
    end

    defp result(%{name: "linalg.index"}, _, g), do: {[:index], g}

    defp result(%{name: "arith." <> op} = o, env, g), do: one(arith(op, o, Enum.map(o.operands, &env[&1]), g))

    defp result(%{name: "math.ctlz"} = o, env, g) do
      w = width(o.type)
      {x, g} = signed(g, env[hd(o.operands)], w)
      extra = [{:bits, w}]
      one(add(g, :count_leading_zeros, [x | extra], Front.result_range(:count_leading_zeros, [range(g, x)], [x], nil, extra)))
    end

    defp result(%{name: name}, _, g), do: no!(g, "has #{name} in its MLIR, which cannot be a circuit through: :mlir")

    defp one({x, g}), do: {[x], g}

    defp reductions(body, out_args, starts, inside, g) do
      # what each so-far value is combined with, in the last operation on it
      %{operands: yielded} = List.last(body)

      Enum.zip([yielded, out_args, starts]) |> Enum.map_reduce(g, fn {y, {so_far, type}, start}, g ->
        last = Enum.find(body, &(y in &1.results))
        kind = last && %{"arith.addi" => :sum, "arith.maxsi" => :reduce_max, "arith.minsi" => :reduce_min}[last.name]
        others = last && List.delete(last.operands, so_far)
        if kind == nil or length(others) != 1, do: no!(g, "has a reduction that is no sum, max or min")
        {[x], g} = run(Enum.reject(body, &(&1 == last or &1.name == "linalg.yield")) ++ [%{name: "linalg.yield", operands: others}], inside, g)
        {x, g} = placed(g, x)
        range = range(g, x)
        if not vec?(g, x), do: no!(g, "reduces what is no vector")
        {a, b} = Front.range_of({:s, width(type)})
        unit = %{sum: 0, reduce_max: a, reduce_min: b}[kind]
        if start != {:const, unit}, do: no!(g, "has a reduction that begins with another value than its operation's own")
        if kind == :sum and g.longest == nil, do: no!(g, "has a sum, which needs to know how many at most: tensor(t, {n})")
        range = if kind == :sum, do: {min(elem(range, 0), 0) * g.longest, max(elem(range, 1), 0) * g.longest}, else: range
        if elem(range, 0) < a or elem(range, 1) > b, do: no!(g, "has a sum that may be outside #{type}: Nx.as_type its elements to a wider one")
        if most = kind == :reduce_max && g.seen[{:largest, x}], do: {most, g}, else: add(g, kind, [x], range)
      end)
    end

    # what Nx.argmax/2 is in MLIR: {what it goes over, :low or :high, the names of its own operations}, or nil
    defp argmax(body, [{most, _}, {at, _}], inside) do
      by = for o <- body, r <- o.results, into: %{}, do: {r, o}
      is = fn v, name, predicate -> with(%{name: ^name} = o <- by[v], true <- predicate == nil or o.attrs =~ "predicate = #{predicate} ", do: o.operands, else: (_ -> nil)) end

      with %{operands: [max, place]} <- List.last(body),
           [^most, x] <- is.(max, "arith.maxsi", nil),
           [first, ^at, i] <- is.(place, "arith.select", nil),
           # (the places calculated here, or before, for several)
           [] <- if(inside[i] == :index, do: [], else: with([index] <- is.(i, "arith.index_cast", nil), [] <- is.(index, "linalg.index", nil), do: [], else: (_ -> nil))),
           [more, same] <- is.(first, "arith.ori", nil),
           [^most, ^x] <- is.(more, "arith.cmpi", 4),
           [equal, before] <- is.(same, "arith.andi", nil),
           [^most, ^x] <- is.(equal, "arith.cmpi", 0),
           [^at, ^i] <- by[before].operands,
           tie when tie != nil <- %{true => :low, false => is.(before, "arith.cmpi", 4) && :high}[is.(before, "arith.cmpi", 2) != nil] do
        {x, tie, [max, place, first, more, same, equal, before]}
      else
        _ -> nil
      end
    end

    # {the largest, its place}: of all numbers with their places behind them, the first of equal ones the larger one, the largest
    defp largest(g, x, tie) do
      if g.longest == nil, do: no!(g, "has an argmax, which needs to know how many at most: tensor(t, {n})")
      bits = g.longest |> Kernel.-(1) |> EHLS.NxPasses.len()
      last = Bitwise.bsl(1, bits) - 1
      {lo, hi} = range(g, x)
      if max(hi, -lo - 1) >= Bitwise.bsl(1, 63 - bits), do: no!(g, "has the argmax of numbers from #{lo} to #{hi}: with the places of #{g.longest} they are more than 64 bits. Nx.clip what is known of them")
      {place, g} = read_as(g, :index, {:s, 64})
      {place, g} = if tie == :low, do: operation(g, :subtract, [{:const, last}, place]), else: {place, g}
      {all, g} = operation(g, :left_shift, [x, {:const, bits}])
      {all, g} = operation(g, :add, [all, place])
      {all, g} = add(g, :reduce_max, [all], range(g, all))
      {at, g} = add(g, :bitwise_and, [all, {:const, last}], {0, last})
      {at, g} = if tie == :low, do: operation(g, :subtract, [{:const, last}, at]), else: {at, g}
      {most, g} = add(g, :right_shift, [all, {:const, bits}], {lo, hi})
      # (Nx.reduce_max/1 of the same is no other reduction)
      {[most, at], %{g | seen: Map.put(g.seen, {:largest, x}, most)}}
    end

    defp arith("extsi", o, [x], g), do: signed(g, x, from(o))
    defp arith("extui", o, [x], g), do: unsigned(g, x, from(o))
    # (the place of an element: none of the graph until it is calculated with, which argmax does not. In a type too narrow for it it goes round)
    defp arith("index_cast", o, [:index], g) do
      if g.longest == nil or g.longest - 1 <= elem(Front.range_of({:s, width(o.type)}), 1) do
        {:index, g}
      else
        {place, g} = placed(g, :index)
        signed(g, place, width(o.type))
      end
    end

    defp arith("index_cast", _, [x], g), do: {x, g}
    defp arith("trunci", o, [:index], g), do: arith("index_cast", o, [:index], g)
    defp arith("trunci", o, [x], g), do: fits(g, x, width(o.type))

    @binary %{"addi" => :add, "subi" => :subtract, "muli" => :multiply, "maxsi" => :max, "minsi" => :min, "maxui" => :max, "minui" => :min,
              "andi" => :bitwise_and, "ori" => :bitwise_or, "xori" => :bitwise_xor, "shli" => :left_shift, "shrsi" => :right_shift, "shrui" => :right_shift}

    defp arith(op, o, [a, b], g) when is_map_key(@binary, op) do
      w = width(o.type)
      as = if op in ["maxui", "minui", "shrui"], do: &unsigned/3, else: &signed/3
      {a, g} = as.(g, a, w)
      # (how far is a number without a sign)
      {b, g} = if @binary[op] in [:left_shift, :right_shift], do: unsigned(g, b, w), else: as.(g, b, w)
      if @binary[op] in [:left_shift, :right_shift] and elem(range(g, b), 1) > 63, do: no!(g, "shifts by up to #{elem(range(g, b), 1)}: Nx.clip(by, 0, 63), or less")
      # (x &&& 127 is one of the bits: of either sign the same)
      {x, g} = operation(g, @binary[op], [a, b])
      if op in ["maxui", "minui", "shrui"], do: {x, g}, else: whole(g, x, w)
    end

    @predicates {:equal, :not_equal, :less, :less_equal, :greater, :greater_equal, :less, :less_equal, :greater, :greater_equal}

    defp arith("cmpi", o, [a, b], g) do
      [_, p] = Regex.run(~r/predicate = (\d+)/, o.attrs)
      p = String.to_integer(p)
      as = if p >= 6, do: &unsigned/3, else: &signed/3
      w = from(o)
      # (truths are 0 and 1, not 0 and -1)
      as = if w == 1, do: &unsigned/3, else: as
      {a, g} = as.(g, a, w)
      {b, g} = as.(g, b, w)
      op = elem(@predicates, p)

      case {op, range(g, a), b, decided(op, range(g, a), range(g, b))} do
        {_, _, _, x} when x != nil -> {{:const, x}, g}
        {:not_equal, {0, 1}, {:const, 0}, _} -> {a, g}
        _ -> add(g, op, [a, b], {0, 1})
      end
    end

    defp arith("select", o, [c, a, b], g) do
      w = width(o.type)

      cond do
        c == {:const, 0} -> {b, g}
        match?({:const, _}, c) -> {a, g}
        a == b -> {a, g}
        x = abs?(g, c, a, b) -> operation(g, :abs, [x])
        true ->
          {a, g} = if w == 1, do: unsigned(g, a, 1), else: signed(g, a, w)
          {b, g} = if w == 1, do: unsigned(g, b, 1), else: signed(g, b, w)
          operation(g, :select, [c, a, b])
      end
    end

    defp arith(op, _, _, g), do: no!(g, "has arith.#{op} in its MLIR, which cannot be a circuit through: :mlir")

    # x >= 0 ? x : 0 - x
    defp abs?(g, c, x, n) when is_integer(c) and is_integer(n) and is_integer(x) do
      if match?(%{op: :greater_equal, args: [^x, {:const, 0}]}, g.nodes[c]) and match?(%{op: :subtract, args: [{:const, 0}, ^x]}, g.nodes[n]), do: x
    end

    defp abs?(_, _, _, _), do: nil

    # what a comparison always is
    defp decided(op, {a, b}, {c, d}) do
      case op do
        :less -> if(b < c, do: 1, else: if(a >= d, do: 0))
        :less_equal -> if(b <= c, do: 1, else: if(a > d, do: 0))
        :greater -> decided(:less_equal, {a, b}, {c, d}) |> turned()
        :greater_equal -> decided(:less, {a, b}, {c, d}) |> turned()
        :equal -> if(a == b and c == d and a == c, do: 1, else: if(b < c or a > d, do: 0))
        :not_equal -> decided(:equal, {a, b}, {c, d}) |> turned()
      end
    end

    defp turned(nil), do: nil
    defp turned(x), do: 1 - x

    # ---- a value's number, as the bits of a type are read

    defp from(%{attrs: attrs}), do: Regex.run(~r/ : \((\w+)[,)]/, attrs) |> Enum.at(1) |> width()
    defp signed(g, x, w), do: read_as(g, x, {:s, w})
    defp unsigned(g, x, w), do: read_as(g, x, {:u, w})

    defp read_as(g, :index, _), do: placed(g, :index)

    defp read_as(g, x, {s, w} = t) do
      {lo, hi} = range(g, x)
      {a, b} = Front.range_of(t)

      cond do
        lo >= a and hi <= b -> {x, g}
        match?({:const, _}, x) -> {{:const, EHLS.wrap(lo, w, s == :s)}, g}
        true -> add(g, :as_type, [x], {a, b})
      end
    end

    # (Nx.iota/2 of all elements)
    defp placed(g, :index) do
      if g.longest == nil, do: no!(g, "calculates with the place of an element, which needs to know how many at most: tensor(t, {n})")
      add(g, :place, [{:lane, 0}], {0, g.longest - 1}, true)
    end

    defp placed(g, x), do: {x, g}

    # of the width w in one way or the other: left as it is
    defp fits(g, x, w) do
      {lo, hi} = range(g, x)
      {_, most} = Front.range_of({:u, w})
      {a, b} = Front.range_of({:s, w})
      if (lo >= 0 and hi <= most) or (lo >= a and hi <= b), do: {x, g}, else: signed(g, x, w)
    end

    # an operation's exact result in its type, which it may go round (as Nx's does)
    defp whole(g, x, w) do
      {lo, hi} = range(g, x)
      if max(hi, -lo - 1) >= Bitwise.bsl(1, 63), do: no!(g, "may calculate #{lo} to #{hi}, more than 64 bits: Nx.clip what is known of its operands")
      fits(g, x, w)
    end

    # ---- the graph (EHLS.Nx.add/5)

    # (one of the two in any case: a clip of what is within)
    defp operation(g, op, [a, b]) when op in [:max, :min] do
      {{a0, a1}, {b0, b1}} = {range(g, a), range(g, b)}

      cond do
        if(op == :max, do: a0 >= b1, else: a1 <= b0) and (vec?(g, a) or not vec?(g, b)) -> {a, g}
        if(op == :max, do: b0 >= a1, else: b1 <= a0) and (vec?(g, b) or not vec?(g, a)) -> {b, g}
        true -> add(g, op, [a, b], Front.result_range(op, [{a0, a1}, {b0, b1}], [a, b], {:s, 64}, []))
      end
    end

    defp operation(g, op, args), do: add(g, op, args, Front.result_range(op, Enum.map(args, &range(g, &1)), args, {:s, 64}, []))

    defp add(g, op, args, range), do: add(g, op, args, range, op not in [:sum, :reduce_max, :reduce_min] and Enum.any?(args, &vec?(g, &1)))

    defp add(g, op, args, {lo, hi} = r, vec) do
      key = {op, args, r}

      cond do
        lo == hi and not vec and op != :parameter -> {{:const, lo}, g}
        i = g.seen[key] -> {i, g}
        true ->
          i = map_size(g.nodes)
          {i, %{g | nodes: Map.put(g.nodes, i, %{op: op, args: args, vec: vec, range: r}), seen: Map.put(g.seen, key, i)}}
      end
    end

    defp vec?(g, i) when is_integer(i), do: g.nodes[i].vec
    defp vec?(_, _), do: false
    defp range(g, nil), do: no!(g, "takes the weights, or the vector they are taken by, a second time")
    defp range(_, {:const, x}), do: {x, x}
    defp range(g, i) when is_integer(i), do: g.nodes[i].range
    defp range(g, _), do: no!(g, "calculates with a tensor without values")

    defp number("true"), do: 1
    defp number("false"), do: 0
    defp number(x), do: String.to_integer(x)

    defp no!(g, why), do: raise(ArgumentError, "defn #{g.name}: #{why}")
  end
end
