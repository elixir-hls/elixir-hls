if Code.ensure_loaded?(Nx.Defn.Compiler) do
  defmodule EHLS.NxMixed do
    @enough 2_000_000
    @moduledoc """
    A model of floats, its matrices by the circuit and all else on the CPU: a compiler for Nx, to be named where one is, as for any other.

    > #### In development {: .info}
    >
    > A first version, whose names may change. It runs on the KR260 only. Adding the dependency is not enough: the application needs a circuit for the
    > matrices (`matrix:`), made as `EHLS.NxBoard` says, and an EXLA built for the board, without which Nx's own evaluator calculates the rest, slowly.

    ```elixir
    {:ok, model} = Bumblebee.load_model({:hf, "philschmid/tiny-bert-sst2-distilled"})
    Bumblebee.Text.text_classification(model, tokenizer, compile: [batch_size: 1, sequence_length: 64], defn_options: [compiler: EHLS.NxMixed])
    ```

    The model stays as it is. Each `Nx.dot/2` of vectors by a matrix that is an argument, its weights, is a candidate. The weights are made whole, 8 bits with
    a scale for each row, once for a tensor, and stay in the board's memory; the vectors go there with 16 bits and a power of two each, and the result comes back
    as floats. The bias, the softmax, ... are the CPU's, by the compiler `cpu:`.

    Options, beside `:compiler`:

      * `:matrix`: the circuit, a function EHLS.NxBoard knows, `project(weights, {scale_exp, scales}, {exp, xs})`; else `config :elixir_hls, matrix: &Calc.project/3`
      * `:cpu`: the compiler of the rest: `EXLA` where it is, else Nx's own
      * `:on`: where the matrices are: `:auto`, `:fpga` or `:cpu`, for all or by the layer's kind, `[dense: :cpu]`
      * `:from`: with `:auto`, from how many products on a matrix is on the FPGA (those of the same vectors together), #{div(@enough, 1_000_000)} million: measured on a
        KR260 with 4 x 32 products a clock, below which its four cores are done about as soon
    """
    @behaviour Nx.Defn.Compiler
    alias Nx.Defn.{Composite, Expr, Tree}
    alias Nx.Tensor, as: T

    @ours [:matrix, :cpu, :on, :from]

    @impl true
    def __partitions_options__(opts), do: cpu(opts).__partitions_options__(Keyword.drop(opts, @ours))
    @impl true
    def __to_backend__(opts), do: cpu(opts).__to_backend__(Keyword.drop(opts, @ours))
    @impl true
    def __jit__(key, vars, fun, args, opts), do: __compile__(key, vars, fun, opts).(args)

    @impl true
    def __compile__(key, vars, fun, opts) do
      matrix = opts[:matrix] || Application.get_env(:elixir_hls, :matrix) || raise(ArgumentError, "EHLS.NxMixed: no circuit for the matrices: matrix: &Calc.project/3")
      # (one for a model compiled once: its weights are there by it)
      id = short({__MODULE__, key, Enum.map(Composite.flatten_list(vars), &{&1.shape, &1.type}), Keyword.take(opts, @ours)})
      plan = %{id: id, matrix: matrix, largest: EHLS.NxBoard.largest(matrix), on: opts[:on] || :auto, from: opts[:from] || @enough}
      run = cpu(opts).__compile__(id, vars, fn vars -> vars |> fun.() |> placed(plan) end, Keyword.drop(opts, @ours))

      fn all ->
        for args <- all, do: weights(id, args)
        run.(all)
      end
    end

    # (the key of a model is a function with all of the model in it, half a millisecond to look up: a name for it, once)
    defp short(key) do
      with nil <- :persistent_term.get(key, nil) do
        name = {__MODULE__, make_ref()}
        :persistent_term.put(key, name)
        name
      end
    end

    @doc "Where the matrices of a function are: `[%{weights: {rows, columns}, vectors: n, layer: :dense, on: :fpga | :cpu}]`."
    def where(fun, args, opts \\ []) do
      matrix = opts[:matrix] || Application.get_env(:elixir_hls, :matrix)
      _ = Nx.Defn.debug_expr(fun, []) |> apply(args) |> placed(%{id: {__MODULE__, :where}, matrix: matrix, largest: EHLS.NxBoard.largest(matrix), on: opts[:on] || :auto, from: opts[:from] || @enough})
      Process.get({__MODULE__, :where})
    end

    defp cpu(opts), do: opts[:cpu] || if(Code.ensure_loaded?(Module.concat([EXLA])), do: Module.concat([EXLA]), else: Nx.Defn.Evaluator)

    # ---- the calculation, with calls of the circuit in place of its matrices

    defp placed(out, plan) do
      dots = dots(out)
      products = Enum.reduce(dots, %{}, fn d, all -> Map.update(all, d.x.data.id, d.rows * d.columns * d.vectors, &(&1 + d.rows * d.columns * d.vectors)) end)
      dots = for d <- dots, do: Map.put(d, :on, on(d, products[d.x.data.id], plan))
      Process.put({__MODULE__, :where}, for(d <- dots, do: %{weights: {d.rows, d.columns}, vectors: d.vectors, layer: d.layer, on: d.on}))
      ours = Enum.filter(dots, &(&1.on == :fpga))
      # those of the same vectors are one matrix, as far as the circuit takes their rows
      groups = for {_, ds} <- Enum.group_by(ours, & &1.x.data.id), group <- together(ds, elem(plan.largest, 0)), do: group
      :persistent_term.put({plan.id, :placed}, groups |> Enum.map(&of/1) |> Enum.uniq())
      by = for ds <- groups, d <- ds, into: %{}, do: {d.id, ds}

      before = Process.put(Nx.Shared.backend_pdict_key(), {Expr, []})

      try do
        {out, _} = Composite.traverse(out, %{}, &new(&1, &2, by, plan))
        out
      after
        if before, do: Process.put(Nx.Shared.backend_pdict_key(), before), else: Process.delete(Nx.Shared.backend_pdict_key())
      end
    end

    defp together(dots, most) do
      Enum.chunk_while(dots, {[], 0}, fn d, {ds, n} -> if(ds != [] and n + d.rows > most, do: {:cont, Enum.reverse(ds), {[d], d.rows}}, else: {:cont, {[d | ds], n + d.rows}}) end, fn {ds, _} -> {:cont, Enum.reverse(ds), nil} end)
    end

    defp on(d, products, plan) do
      asked = if is_list(plan.on), do: Keyword.get(plan.on, d.layer, :auto), else: plan.on
      {rows, columns} = plan.largest

      cond do
        asked not in [:auto, :fpga, :cpu] -> raise(ArgumentError, "EHLS.NxMixed: on: #{inspect(plan.on)}: :auto, :fpga or :cpu")
        d.rows > rows or d.columns > columns -> if(asked == :fpga, do: raise(ArgumentError, "EHLS.NxMixed: a matrix of #{d.rows} x #{d.columns}, and the circuit takes #{rows} x #{columns}"), else: :cpu)
        asked != :auto -> asked
        products >= plan.from -> :fpga
        true -> :cpu
      end
    end

    # vectors by a matrix of weights: [%{id, x, param, axis (which of the matrix' is a row's), rows, columns, vectors, layer}], each once, the first first
    defp dots(out) do
      {_, {_, found}} = Composite.traverse(out, {MapSet.new(), []}, fn t, acc -> {t, dots(t, acc, nil)} end)
      Enum.reverse(found)
    end

    defp dots(%T{data: %Expr{id: id, op: op, args: args}} = t, {seen, found}, layer) do
      if MapSet.member?(seen, id) do
        {seen, found}
      else
        layer = if op == :metadata, do: Map.get(List.last(args), :axon_layer, layer), else: layer
        {_, {seen, found}} = Tree.apply_args(t, :scope, {MapSet.put(seen, id), found}, fn a, acc -> {a, dots(a, acc, layer)} end)
        {seen, with(%{} = d <- dot(t), do: [Map.put(d, :layer, layer) | found], else: (_ -> found))}
      end
    end

    defp dot(%T{type: {f, _}, data: %Expr{id: id, op: :dot, args: [x, [cx], [], w, [cw], []]}}) when f in [:f, :bf] do
      with true <- cx == tuple_size(x.shape) - 1, {_, _} = shape <- w.shape, param when param != nil <- param(w) do
        columns = elem(shape, cw)
        %{id: id, x: x, param: param, axis: cw, rows: elem(shape, 1 - cw), columns: columns, vectors: div(Tuple.product(x.shape), columns)}
      else
        _ -> nil
      end
    end

    defp dot(_), do: nil

    defp param(%T{data: %Expr{op: :parameter, args: [i]}}), do: i
    defp param(%T{data: %Expr{op: :metadata, args: [x, _]}}), do: param(x)
    defp param(_), do: nil

    defp new(%T{data: %Expr{id: id}} = t, done, by, plan) do
      case done do
        %{^id => new} -> {new, done}
        _ ->
          case by do
            %{^id => group} ->
              {x, done} = new(hd(group).x, done, by, plan)
              done = Enum.zip(group, call(x, group, plan)) |> Enum.reduce(done, fn {d, y}, done -> Map.put(done, d.id, y) end)
              {%{done[id] | names: t.names}, done}

            _ ->
              {args, done} = Tree.apply_args(t, :scope, done, &new(&1, &2, by, plan))
              new = if args == t.data.args, do: t, else: Tree.put_args(t, args)
              {new, Map.put(done, id, new)}
          end
      end
    end

    # {n, columns} floats -> {n} exponents and {n, columns} of 16 bits -> the circuit, one matrix of all rows -> {n} and {n, rows} -> floats.
    # (powers of two by a float's own bits: a compiler that calculates them for each element would take longer for a pow than the circuit for all)
    defp call(x, group, plan) do
      %{vectors: n, columns: columns} = hd(group)
      v = x |> Nx.reshape({n, columns}, names: [nil, nil]) |> Nx.as_type(:f32)
      top = v |> Nx.abs() |> Nx.reduce_max(axes: [1], keep_axes: true) |> Nx.max(1.0e-30)
      exp = Nx.subtract(14 + 127, top |> Nx.bitcast(:s32) |> Nx.right_shift(23)) |> Nx.min(127)
      ints = v |> Nx.multiply(two_to(exp)) |> Nx.round() |> Nx.clip(-32_768, 32_767) |> Nx.as_type(:s16)
      rows = group |> Enum.map(& &1.rows) |> Enum.sum()
      out = {Nx.template({n}, :s16), Nx.template({n, rows}, :s16)}
      {e, y} = Nx.runtime_call(out, {Nx.as_type(Nx.squeeze(exp, axes: [1]), :s16), ints}, [id: plan.id, matrix: plan.matrix, of: of(group)], &__MODULE__.matrices/2)
      y = Nx.multiply(y, e |> Nx.as_type(:s32) |> Nx.new_axis(1) |> then(&two_to(Nx.subtract(8, &1))))

      {all, _} = Enum.map_reduce(group, 0, fn d, first ->
        shape = x.shape |> Tuple.delete_at(tuple_size(x.shape) - 1) |> Tuple.insert_at(tuple_size(x.shape) - 1, d.rows)
        {y |> Nx.slice_along_axis(first, d.rows, axis: 1) |> Nx.as_type(x.type) |> Nx.reshape(shape), first + d.rows}
      end)
      all
    end

    defp two_to(exp), do: exp |> Nx.add(127) |> Nx.max(0) |> Nx.min(254) |> Nx.as_type(:s32) |> Nx.left_shift(23) |> Nx.bitcast(:f32)
    defp of(group), do: Enum.map(group, &{&1.param, &1.axis})

    @doc false
    # in the middle of the CPU's calculation: the vectors by the matrix
    def matrices({exps, ints}, opts) do
      {w, se, s} = :persistent_term.get({opts[:id], :there}) |> Map.fetch!(opts[:of]) |> Map.fetch!(:weights)
      {n, columns} = ints.shape
      [e, y] = EHLS.NxBoard.each(opts[:matrix], [w, se, s], [{Nx.to_binary(exps), exps.type, {}}, {Nx.to_binary(ints), ints.type, {columns}}], n)
      {bytes(e, exps.type, {n}), bytes(y, :s16, {n, div(byte_size(y), 2 * n)})}
    end

    defp bytes(bin, type, shape), do: bin |> Nx.from_binary(type, backend: Nx.BinaryBackend) |> Nx.reshape(shape)

    # ---- the weights, there once for a tensor

    defp weights(id, args) do
      there = :persistent_term.get({id, :there}, %{})

      new = for key <- :persistent_term.get({id, :placed}), into: %{} do
        ts = for {param, axis} <- key, do: {Enum.at(args, param).(), axis}
        of = for {t, _} <- ts, do: t.data
        case there do
          %{^key => %{of: ^of} = known} -> {key, known}
          _ ->
            with %{^key => old} <- there, do: Nx.backend_deallocate(old.weights)
            {key, %{of: of, weights: whole(ts)}}
        end
      end

      if new != there, do: :persistent_term.put({id, :there}, new)
    end

    @doc false
    # {rows of 8 bits, the scales' power of two, a scale of 16 bits for each row}: the weight w * s * 2^-se
    def whole(ts) do
      rows = Enum.flat_map(ts, fn {t, axis} ->
        t = Nx.backend_copy(t, Nx.BinaryBackend)
        all = t |> Nx.as_type(:f64) |> Nx.to_flat_list() |> Enum.chunk_every(elem(t.shape, 1))
        if axis == 1, do: all, else: Enum.zip_with(all, & &1)
      end)
      scales = for r <- rows, do: max(Enum.reduce(r, 0.0, &max(abs(&1), &2)), 1.0e-30) / 127
      se = 15 - ceil(:math.log2(Enum.max(scales)))
      w = for {r, s} <- Enum.zip(rows, scales), x <- r, into: <<>>, do: <<round(x / s)::signed-8>>
      s = for s <- scales, into: <<>>, do: <<min(round(s * :math.pow(2, se)), 65_535)::little-16>>
      on = &Nx.backend_transfer(&1, EHLS.NxBoard.Backend)
      bin = &Nx.from_binary(&1, &2, backend: Nx.BinaryBackend)
      {w |> bin.(:s8) |> Nx.reshape({length(rows), length(hd(rows))}) |> on.(), on.(Nx.tensor(se, type: :s16, backend: Nx.BinaryBackend)), s |> bin.(:u16) |> on.()}
    end
  end
end
