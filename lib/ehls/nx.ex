if Code.ensure_loaded?(Nx.Defn.Expr) do
  defmodule EHLS.Nx do
    @moduledoc """
    A calculation written with Nx, `defn`, as a circuit: integers, on whole vectors.

    > #### In development {: .info}
    >
    > Only a part of Nx can become a circuit, and names and usage may change.
    >
    > | What works in 0.4.0 | With | Needs |
    > |---|---|---|
    > | vectors of integers | `use EHLS.Nx` | Nx where it is compiled |
    > | a matrix of integers by a vector | `use EHLS.Nx, through: :mlir` | also EXLA, `iree-opt` and `mlir-opt` there |
    > | a `defn` called as it is, with no `definstance` written | `EHLS.NxBoard` | the same, and the KR260 with Nx in its firmware |
    > | the matrix products of a model of floats | `EHLS.NxMixed` | the same |
    >
    > Not yet: floats in a circuit, a matrix by a matrix, division, sorting.

    ```elixir
    defmodule Calc do
      use EHLS.Nx

      # all shifted by what the largest needs to fit 16 bits, and the exponent they have then
      @spec scale(tensor(s16, {1024}), tensor(s16, {1024}), s16) :: {s16, tensor(s16, {1024})}
      defn scale(x, y, exp) do
        w = Nx.as_type(x, :s32) * Nx.as_type(y, :s32)
        by = Nx.max(32 - Nx.count_leading_zeros(Nx.reduce_max(Nx.abs(w))) - 15, 0)
        {Nx.as_type(exp - by, :s16), Nx.as_type(w >>> by, :s16)}
      end
    end

    defmodule Circuits do
      use EHLS

      @spec scaled(stream(list(s16)), stream(list(s16)), stream(s16)) :: stream(s16)
      definstance scaled(xs, ys, exps) do
        zip_with([xs, ys, exps], fn [x, y, exp] -> Calc.scale(x, y, exp) end) |> concat()
      end
    end
    ```

    The `defn` is Nx's own, `use EHLS.Nx` is `import Nx.Defn` and the types of the `@spec`: `Calc.scale(x, y, exp)` takes tensors and
    calculates as Nx does. The `@spec` makes it a calculation that a `definstance` of another module can place, with `zip_with` over a stream for each
    argument; it is then a function of lists (`docs/syntax_and_rules.md`, "Lists"). A `defn` without one, or without `tensor` in it, is Nx's only.

    The module with the `definstance` is another one: a `defn` can be read only once its module is compiled.

    ## What it takes and gives

      * a vector is a `tensor(t, {n})`, of up to `n` elements, in the circuit a list; at most two go through the circuit at a time, and all
        are of one length. `tensor(t)`: of any length, where the calculation need not know how many there are at most;
      * what is no vector is a value for the whole vectors, one argument, `s16` or a tuple, `{s16, {u16, s16}}`;
      * a value that belongs to a vector may stand with it, `{s16, tensor(s16, {n})}`, as in a result: an exponent, say. In a `definstance`
        such an argument is a pair of streams, `zip_with([exps, xs, ys], fn [exp, x, y] -> Calc.f({exp, x}, y) end)`;
      * the types may have any width, `s9`: the `defn` gets the next larger one of Nx, with values of that width;
      * the result is a vector; a value and a vector, `{s16, tensor(s16, {n})}`, in the circuit one list, the value first (of the wider type,
        where they are of two); or a value or a tuple of them.

    ## Rows

    A calculation may take the neighbours of a vector together, two, four, eight or 16 of them: as a tensor of rows, or every second element.

    ```elixir
    # each two elements turned by an angle, given as {cos, sin}
    @spec turn(tensor(s16, {1024}), tensor(s16, {1024})) :: tensor(s34, {1024})
    defn turn(x, angles) do
      x = x |> Nx.as_type(:s64) |> Nx.reshape({:auto, 2})
      {a, b} = {x[[.., 0]], x[[.., 1]]}
      {cos, sin} = {angles[0..-2//2], angles[1..-1//2]}
      Nx.stack([a * cos - b * sin, a * sin + b * cos], axis: 1) |> Nx.flatten()
    end
    ```

    The circuit then takes all its vectors a row at a time, up to so many elements a clock: in a `definstance` their streams are of rows, `{s16, s16}`,
    and so is the result, where a value before the vector is the last of a row of its own, `{0, value}`. `Calc.Lists.turn/2` takes and gives
    the elements, as the `defn`. The rows are the first axis, `{n / 2, 2}`: what puts elements into other rows (`Nx.reshape(x, {2, :auto})`) is
    a compile error, and so is a calculation in rows of two lengths. The vectors have whole rows.

    ## Without Nx

    The circuits are made of functions over Elixir's lists, and `Calc.Lists` has them: `Calc.Lists.scale([1, 2], [3, 4], 0)` is `[0, 3, 8]`,
    what the circuit gives, calculated where there is no Nx. Nx is an optional dependency, needed where a module with `use EHLS.Nx` is
    compiled, and where its `defn`s are called: `{:nx, "~> 0.12", runtime: false}` does for the circuits and `Calc.Lists`.

    ## The lengths

    Nx's shapes are fixed, a list's length is not. So the `defn` is read for two lengths, and must be the same calculation for both: one
    that uses its own length (`Nx.size/1`, `Nx.mean/1`) is a compile error. The circuit then takes lists of any length up to `n`, one
    circuit for all of them.

    ## The widths

    Each value in the circuit is as wide as it can become, found from the arguments' types on: `Nx.as_type(x, :s64)` costs nothing.
    A result that may not fit the type Nx gives it is a compile error, not an overflow: `Nx.as_type/2` before the calculation gives
    it room, and `Nx.clip/3` says what is known of a value. `Nx.as_type/2` to a narrower type keeps the low bits, as in Nx.

    ## What a `defn` can hold

    `+ - *`, `&&& |||`, `Nx.bitwise_xor/2`, `<<< >>>`, comparisons, `and or not`, `Nx.select/3`, `Nx.min/2`, `Nx.max/2`, `Nx.clip/3`, `Nx.abs/1`, `Nx.negate/1`,
    `Nx.count_leading_zeros/1`, `Nx.as_type/2`, `Nx.take/2` from a table (a tensor of one axis written in the `defn`), and of a whole vector
    `Nx.sum/1`, `Nx.reduce_max/1`, `Nx.reduce_min/1` and `Nx.dot/2` of two vectors. Within rows: `Nx.reshape/2`, `Nx.flatten/1`, `Nx.new_axis/2`,
    `Nx.squeeze/1`, columns and every k-th element (`x[[.., 0]]`, `x[0..-2//2]`), `Nx.stack/2`, `Nx.concatenate/2`, `Nx.transpose/2`, `Nx.reverse/2`, and sums,
    largest and smallest along an axis. `case` on a tuple's shape, a `while` with `unroll: true`,
    other `defn` and `defnp` functions and their options are gone before the circuit is made, and so can all be used.

    What cannot is a compile error that names it: floats, division (`Nx.quotient/2`, `Nx.remainder/2`), `if` and `cond` (`Nx.select/3` in their
    place), a `while` that ends by a value, matrices and other shapes, parts and single elements of a vector (`x[0]`), what orders or moves elements
    beyond a row (`Nx.sort/1`, `Nx.reverse/1`, `Nx.concatenate/1`), windows and cumulative sums, `Nx.product/1`, `Nx.argmax/1` (but see below), `Nx.any/1`, `Nx.reduce/3`, and
    several vectors as the result.

    A vector goes through the circuit again for each reduction whose value its elements are calculated with. Where the elements are results
    themselves, the circuit keeps them (`w` above, in a memory of `n` places): once, at the end. An argument that is gone through twice is
    taken twice: it is written where it is given as `read(mem, places)`, which the circuit then reads twice.

    ## A matrix, through MLIR

    `use EHLS.Nx, through: :mlir`, a first version to try, reads the `defn` from MLIR in place of Nx's expression: EXLA gives it as StableHLO, and
    `iree-opt` and `mlir-opt` bring it into the form of a circuit. The first argument may then be a matrix that a vector is multiplied by:

    ```elixir
    defmodule Layer do
      use EHLS.Nx, through: :mlir, tune: "tune.exs"

      @spec project(tensor(s8, {1024, 512}), tensor(s16, {512})) :: tensor(s16, {1024})
      defn project(weights, x) do
        (Nx.dot(Nx.as_type(weights, :s64), Nx.as_type(x, :s64)) >>> 14) |> Nx.clip(-32_768, 32_767) |> Nx.as_type(:s16)
      end
    end

    @type weight32 :: tuple(s8, 32)
    @type x32 :: tuple(s16, 32)

    @spec projected(stream(list(weight32)), stream(list(x32))) :: stream(tuple(s16, 4))
    definstance projected(weights, xs), do: zip_with(weights, xs, &Layer.project/2) |> concat()
    ```

    What is calculated from the sums takes vectors as long as the matrix has rows. The numbers in the `@spec` are the most there are, and one
    circuit takes smaller matrices.

    The circuit takes the weights in blocks, so many rows and so many elements of each in a clock: one row and 256 bits of it, unless the file
    `tune:` names says more, `%{{Layer, :project, 2} => [parallel: {4, 32}]}`. In the `definstance` an element of `weights` is such a block, a tuple of the
    rows (one row: not in a tuple), each a tuple of 32 weights, the blocks of the first rows first; `xs` are tuples of 32 as well, and the
    result comes four elements at a time. The matrix' sizes are multiples of the block's. `Calc.Lists` has none for the call as a whole, only its parts.

    Weights are read faster than from the memory they are in by using what was read for several vectors: `[parallel: {4, 32}, vectors: 4]`. The
    `defn` stays the calculation of one vector, and what it gives for each of the four is what it gives for that one alone. In the `definstance` an
    element of `xs` is then `{x0, x1, x2, x3}`, a word of each vector, a value that stands with `x` (`{exps, xs}`) one of each, `{e0, e1, e2, e3}`, and
    an element of the result has the rows of the first vector, those of the second, and so on. All other arguments are the same for the four.

    The rows of a matrix may be cut into blocks, each with a scale of its own, as weights of 4 bits are often kept:

    ```elixir
    @spec project(tensor(s4, {1024, 16, 32}), tensor(s16, {1024, 16}), tensor(s16, {512})) :: tensor(s48, {1024})
    defn project(weights, scales, x) do
      {_, blocks, block} = Nx.shape(weights)
      of_blocks = Nx.sum(Nx.as_type(weights, :s64) * Nx.reshape(Nx.as_type(x, :s64), {1, blocks, block}), axes: [2])
      Nx.sum(of_blocks * Nx.as_type(scales, :s64), axes: [1])
    end
    ```

    or each weight times its scale and one sum over both axes, which is the same circuit. A clock takes a whole block of each row, `parallel: {8, 32}`;
    the scales are a stream beside the weights, a tuple of the rows' for each of their elements.

    `Nx.argmax/2` of a vector works too, and `Nx.iota/2` in what is summed or reduced. And values may stand after the vector in the result, each of
    them a stream with a name in the `definstance`:

    ```elixir
    @spec next(tensor(s8, {1024, 512}), tensor(s16, {512})) :: {tensor(s40, {1024}), u16}
    defn next(weights, x) do
      y = Nx.dot(Nx.as_type(weights, :s64), Nx.as_type(x, :s64))
      {y, Nx.argmax(y)}
    end

    definstance nexts(weights, xs) do
      {ys, rows} = zip_with(weights, xs, &Layer.next/2) |> unzip()
      ...
    ```

    It needs EXLA in the application, `iree-opt` (Python's `iree-base-compiler`; the path, or `IREE_OPT`) and CIRCT's `mlir-opt` (`CIRCT_BIN`). Vectors in rows
    are read from Nx's expression only.

    Whoever compiles a finished application needs none of them, where what they made is kept with its source:

        use EHLS.Nx, through: :mlir, saved: "priv/nx"

    The first compile writes a file for each `defn` into this folder, to be checked in. Each later one takes them as long as the
    calculation is the one they were made of. A changed `defn` is made anew, and its file written; without the tools that is a compile error.

    With `circuits: true` the module has an instance for each `defn` with such a `@spec`, on data in the board's memory, and no `definstance` is written:
    `EHLS.NxBoard` calls it with tensors, and makes one by an example of the arguments too, without a `@spec`. These take one vector at a time, no
    matrix in blocks, and give no values after a vector.
    """

    import Bitwise
    alias Nx.Tensor, as: T
    alias Nx.Defn.Expr

    defmacro __using__(opts) do
      if opts != [] and (opts[:through] != :mlir or Keyword.keys(opts) -- [:through, :tune, :circuits, :saved] != []), do: raise(CompileError, file: __CALLER__.file, line: __CALLER__.line, description: "written use EHLS.Nx, or, to try it, use EHLS.Nx, through: :mlir")
      if Module.has_attribute?(__CALLER__.module, :hw_blocks), do: raise(CompileError, file: __CALLER__.file, line: __CALLER__.line, description: EHLS.NxPasses.apart())

      # (known to a `use EHLS` below it)
      Module.put_attribute(__CALLER__.module, :hw_nx, true)

      quote do
        import Nx.Defn
        @before_compile EHLS.Nx
        @after_compile {EHLS.Nx, :__lists__}
        @ehls_nx_through unquote(opts[:through])
        @ehls_nx_circuits unquote(opts[:circuits] == true)
        @ehls_nx_saved unquote(opts[:saved])
        @ehls_nx_tune EHLS.Nx.tune(unquote(opts[:tune]))
        if unquote(opts[:tune]), do: @external_resource(unquote(opts[:tune]))
      end
    end

    @doc false
    # the types the module's specs name, where it has none of the name
    defmacro __before_compile__(env) do
      specs = Module.get_attribute(env.module, :spec) || []
      has = for a <- [:type, :typep, :opaque], {_, {:"::", _, [{t, _, args}, _]}, _} <- Module.get_attribute(env.module, a) || [], do: {t, if(is_list(args), do: length(args), else: 0)}
      {_, named} = Macro.prewalk(Enum.map(specs, &elem(&1, 1)), [], fn
        {t, _, args} = n, acc when is_atom(t) and (is_list(args) or is_atom(args)) -> {n, [{t, if(is_list(args), do: length(args), else: 0)} | acc]}
        n, acc -> {n, acc}
      end)

      types =
        for {t, n} = named <- Enum.uniq(named), named not in has do
          cond do
            named == {:tensor, 1} -> quote(do: @type tensor(type) :: %Nx.Tensor{type: type})
            named == {:tensor, 2} -> quote(do: @type tensor(type, shape) :: %Nx.Tensor{type: type, shape: shape})
            # (floats, so that it is EHLS which says that they are none of its types)
            n == 0 and (scalar(t) != nil or t in [:f8, :bf16, :f16, :f32, :f64]) -> quote(do: @type unquote({t, [], nil}) :: Nx.Tensor.t() | integer)
            true -> nil
          end
        end

      # (read once the module is compiled, where its attributes are no more)
      mine = for {:spec, {:"::", _, [{f, m, args}, ret]}, _} <- Enum.reverse(specs), is_atom(f) and is_list(args), tensor?([ret | args]), do: {f, args, ret, m[:line] || env.line}

      quote do
        unquote_splicing(Enum.reject(types, &is_nil/1))
        @doc false
        def __ehls_nx__, do: unquote(Macro.escape(%{lists: Module.concat(env.module, Lists), specs: mine, through: Module.get_attribute(env.module, :ehls_nx_through), tune: Module.get_attribute(env.module, :ehls_nx_tune), saved: Module.get_attribute(env.module, :ehls_nx_saved), circuits: Module.get_attribute(env.module, :ehls_nx_circuits)}))
      end
    end

    @doc false
    # what is given for the circuits apart from their calculation, a file with a term: %{{Calc, :project, 2} => [parallel: {4, 32}]}
    def tune(nil), do: %{}
    def tune(file) do
      {all, _} = Code.eval_file(file)
      for {{m, f, n}, opts} <- all, {k, v} <- opts, not (k == :parallel and match?({r, l} when is_integer(r) and is_integer(l) and r > 0 and l > 0, v)), not (k == :vectors and is_integer(v) and v in 1..16),
          do: raise(ArgumentError, "#{file}: #{inspect(m)}.#{f}/#{n}: #{k}: #{inspect(v)}: parallel: {rows, products of a row}, vectors: how many at a time, 1 to 16")
      all
    end

    defp tensor?(ast), do: ast |> Macro.prewalk(false, fn n, found -> {n, found or match?({:tensor, _, [_ | _]}, n)} end) |> elem(1)

    @doc false
    # the calculations as functions of lists, a module of their own: <module>.Lists
    def __lists__(env, _bytecode) do
      %{specs: specs, circuits: circuits} = env.module.__ehls_nx__()
      lists(env, specs, env.module)
      if circuits, do: circuits(env, circuits?(env.module))
      :ok
    end

    defp circuits?(mod), do: mod.__ehls_nx__().lists.__ehls_nx_plans__()

    # of the calculations of `of`, by what env.module.__ehls_nx__ says of them
    defp lists(env, specs, of) do
      # (Nx reads its options there; the compile of the circuits is no application with it)
      Application.load(:nx)
      %{lists: lists, through: through, tune: tune} = its = env.module.__ehls_nx__()

      {sources, plans} =
        for {f, params, ret, line} <- specs, reduce: {[], %{}} do
          {sources, plans} ->
            key = {f, length(params)}
            {source, plan} = EHLS.Error.compile(env.file, line, fn ->
              if Enum.any?(plans, fn {{g, _}, _} -> g == f end), do: raise(ArgumentError, "defn #{f}: a circuit is known by its function's name: one @spec with tensor for a name")
              EHLS.NxMLIR.saving(its[:saved], of, fn -> source(f, params, ret, Function.capture(of, f, length(params)), through, tune[{of, f, length(params)}] || []) end)
            end)
            quoted = source |> Code.string_to_quoted!() |> Macro.prewalk(&Macro.update_meta(&1, fn m -> Keyword.merge(m, line: line, generated: true) end))
            {[quoted | sources], Map.put(plans, key, plan)}
        end

      if Module.open?(lists), do: raise(CompileError, file: env.file, line: env.line, description: "#{inspect(lists)} is the name of what EHLS.Nx makes of #{inspect(env.module)}")

      # (no circuit here: they are made where a definstance places them)
      EHLS.without_circuits(fn ->
        Module.create(lists, quote do
          @moduledoc false
          use EHLS
          unquote_splicing(Enum.reverse(sources))
          @doc false
          def __ehls_nx_plans__, do: unquote(Macro.escape(plans))
        end, Macro.Env.location(env))
      end)

      :ok
    end

    @doc false
    # the module with what is made of mod.f by an example of its arguments (Nx.Defn.compile/3), where that is made: its Circuits has the instance
    def compiled(mod, f), do: Module.concat([mod, Compiled, f |> Atom.to_string() |> String.trim_trailing("?") |> String.trim_trailing("!") |> Macro.camelize()])

    @doc false
    # makes it. A @spec of tensors, if the function has one, says more than the example: widths which are none of Nx's, longer vectors
    def compile(mod, f, templates, result, opts) do
      n = length(templates)
      specs = if function_exported?(mod, :__ehls_nx__, 0), do: mod.__ehls_nx__().specs, else: []
      saved = if function_exported?(mod, :__ehls_nx__, 0), do: mod.__ehls_nx__()[:saved]
      tuned = if function_exported?(mod, :__ehls_nx__, 0) and opts[:tune] == nil, do: mod.__ehls_nx__().tune, else: tune(opts[:tune])

      spec = Enum.find(specs, fn {g, params, _, _} -> g == f and length(params) == n end) || of_example(f, templates, result, tuned[{mod, f, n}][:parallel])
      name = compiled(mod, f)
      # (its place, for messages: of the call)
      env = %{__ENV__ | module: name, file: opts[:file] || "nofile", line: opts[:line] || 1, function: nil}
      spec = put_elem(spec, 3, env.line)

      Module.create(name, quote do
        @moduledoc false
        @doc false
        def __ehls_nx__, do: unquote(Macro.escape(%{lists: Module.concat(name, Lists), specs: [spec], through: :mlir, tune: tuned, saved: saved, circuits: true}))
      end, Macro.Env.location(env))

      lists(env, [spec], mod)
      circuits(env, circuits?(name))
      name
    end

    # the @spec an example says: its types, and its sizes the largest (a matrix' up to whole blocks)
    defp of_example(f, templates, result, parallel) do
      matrix = with [%T{shape: {_, _}, type: {_, b}} | _] <- templates, do: parallel || {1, div(256, b)}, else: (_ -> {1, 1})
      sizes = with [%T{shape: {r, c}} | _] <- templates, {together, lanes} = matrix, do: %{r => up(r, together), c => up(c, lanes)}, else: (_ -> %{})
      {f, Enum.map(templates, &type_of(&1, sizes)), type_of(result, sizes), 1}
    end

    defp up(n, by), do: div(n + by - 1, by) * by

    defp literal([a, b]), do: {a, b}
    defp literal(all), do: {:{}, [], all}

    defp type_of(%T{shape: {}, type: {s, b}}, _), do: {:"#{s}#{b}", [], []}
    defp type_of(%T{shape: shape} = t, sizes), do: {:tensor, [], [type_of(%{t | shape: {}}, sizes), shape |> Tuple.to_list() |> Enum.map(&Map.get(sizes, &1, &1)) |> literal()]}
    defp type_of(t, sizes) when is_tuple(t), do: t |> Tuple.to_list() |> Enum.map(&type_of(&1, sizes)) |> literal()
    defp type_of(t, _), do: raise(ArgumentError, "#{inspect(t)}: tensors, and tuples of them")

    # an instance for each, on data in the board's memory: <module>.Circuits, called with tensors by EHLS.NxBoard
    defp circuits(env, plans) do
      {source, what} = EHLS.Error.compile(env.file, env.line, fn -> EHLS.NxCircuits.source(env.module, plans) end)
      quoted = source |> Code.string_to_quoted!() |> Macro.prewalk(&Macro.update_meta(&1, fn m -> Keyword.merge(m, line: env.line, generated: true) end))

      Module.create(Module.concat(env.module, Circuits), quote do
        @moduledoc false
        use EHLS
        unquote(quoted)
        @doc false
        def __ehls_nx_circuits__, do: unquote(Macro.escape(what))
      end, Macro.Env.location(env))
    end

    @doc false
    # the functions as Elixir's source, and how a call of `name` is placed (EHLS.NxPasses.place/2)
    def source(name, params, ret, fun, through \\ nil, tuned \\ [])

    # (a matrix, the weights: Nx.dot(weights, x) of one of the vectors, as long as a row, and what is calculated from the sums, as long as there
    # are rows. The sums are a function of their own, the first vector of the rest)
    def source(name, [{:tensor, _, [w, {rows, columns}]} | others], ret, fun, :mlir, tuned) when is_integer(rows) and is_integer(columns),
      do: matrix_source(name, w, {rows, columns, nil}, others, ret, fun, tuned)

    # (each row in blocks of so many weights, each with a scale: weights of 4 bits as they are kept)
    def source(name, [{:tensor, _, [w, {:{}, _, [rows, blocks, block]}]} | others], ret, fun, :mlir, tuned) when is_integer(rows) and is_integer(blocks) and is_integer(block),
      do: matrix_source(name, w, {rows, blocks * block, block}, others, ret, fun, tuned)

    def source(name, params, ret, fun, through, tuned) do
      if tuned != [], do: raise(ArgumentError, "defn #{name}: tune: #{inspect(tuned)} is for a matrix taken by a vector, tensor(s8, {rows, columns}) the first argument")
      shape = Enum.map(params, &argument!(&1, name))
      # the vectors, and one value of all that is none. (With {value, vector} among the arguments the vectors first, then the value)
      {types, args, fun} = if Enum.any?(shape, &match?({:pair, _, _}, &1)), do: apart(shape, fun), else: {shape, Enum.with_index(shape, fn _, k -> {:arg, k} end), fun}
      lists = for {{:list, _, _}, i} <- Enum.with_index(types), do: i
      values = for {t, i} <- Enum.with_index(types), not match?({:list, _, _}, t), do: i
      if lists == [], do: raise(ArgumentError, "defn #{name}: none of its arguments is a vector, tensor(s16, {1024})")
      if length(values) > 1, do: raise(ArgumentError, "defn #{name}: one argument at most is no vector: make a tuple of the others, {s16, u16}")
      longest = for({:list, _, n} <- types, n != nil, do: n) |> Enum.min(fn -> nil end)
      {ret, tail} = tail!(ret, name)
      returns = returns!(ret, name, longest)

      # (two lengths that no number in a calculation is likely to be, 16 times a prime: of rows of up to 16)
      [g, other] = for n <- [16 * 1009, 16 * 1013], do: read(name, fun, types, n, longest, through)

      if g != other,
        do: raise(ArgumentError, "defn #{name}: the calculation depends on how long the vectors are, which is not known before they end: give the length as a value")

      by = g.by
      if longest != nil and rem(longest, by) != 0,
        do: raise(ArgumentError, "defn #{name}: it takes the elements #{by} at a time, and #{longest}, the most there are, is no multiple of that")

      result = result(name, returns, tail, g)
      types = for t <- types, do: with({:list, t, n} <- t, do: {:list, row(t, by), n && div(n, by)})
      result = if result[:list], do: Map.merge(result, %{of: result.list, list: result.list |> row(by) |> with_tail(tail, 1)}), else: result
      longest = longest && div(longest, by)
      {source, plan} = EHLS.NxPasses.source(name, g, types, lists, List.first(values), longest, result, args)
      # (shape, returns: what of it is where in the memory, EHLS.NxCircuits)
      {source, Map.merge(plan, %{shape: shape, returns: if(result[:list], do: {:vector, result.head != nil, result.of}, else: :value), type: result[:type]})}
    end

    # (block: the weights of one, where the rows are cut into blocks)
    defp matrix_source(name, w, {rows, columns, block}, others, ret, fun, tuned) do
      w = scalar!(w, name)
      # what one port of the memory reads in a clock, of one row
      {together, lanes} = tuned[:parallel] || {1, block || div(256, elem(w, 1))}
      # (the calculation is of one vector x. So many of them go through the circuit side by side, by the same weights, all else the same too)
      many = tuned[:vectors] || 1
      if rem(rows, together) != 0 or rem(columns, lanes) != 0, do: raise(ArgumentError, "defn #{name}: a matrix of #{rows} x #{columns} at most is no multiple of parallel: #{inspect({together, lanes})}")
      if block not in [nil, lanes], do: raise(ArgumentError, "defn #{name}: blocks of #{block} weights are taken whole, parallel: {rows, #{block}}, got #{inspect({together, lanes})}")

      shape = [{:matrix, w, {rows, columns}} | Enum.map(others, &argument!(&1, name, block && {rows, div(columns, block)}))]
      {types, args, fun} = apart(shape, fun)
      # the argument with the blocks' scales
      scales = Enum.find_index(types, &match?({:scales, _, _}, &1))
      if block && Enum.count(types, &match?({:scales, _, _}, &1)) != 1, do: raise(ArgumentError, "defn #{name}: a matrix in blocks, tensor(s4, {#{rows}, #{div(columns, block)}, #{block}}), goes with the scales of its blocks, one tensor(s16, {#{rows}, #{div(columns, block)}})")
      vectors = for {{:list, _, n}, k} <- Enum.with_index(types), do: {k, n}
      # (as many rows as columns, at most: x is any of the vectors, the one Nx.dot takes)
      whole = for {x, ^columns} <- vectors, Enum.all?(vectors, fn {k, n} -> k == x or n == rows end), do: x
      if whole == [], do: raise(ArgumentError, "defn #{name}: a matrix by a vector: tensor(s8, {rows, columns}), one tensor(s16, {columns}), and all others tensor(t, {rows})")

      # (its rows are the longest there are in what comes after)
      {ret, tail} = tail!(ret, name)
      returns = returns!(ret, name, rows)
      alone = with({:vector, nil, t} <- returns, do: t, else: (_ -> nil))
      templates = fn x -> fn {r, c} ->
        types |> Enum.with_index(fn {:matrix, t, _}, _ -> Nx.template(if(block, do: {r, div(c, block), block}, else: {r, c}), nx(t)); {:scales, t, _}, _ -> Nx.template({r, div(c, block)}, nx(t)); t, k -> template(t, if(k == x, do: c, else: r)) end)
      end end

      # what each x has of its own among the arguments of what comes after, which are counted single values and vectors: the sums, a value with x
      sizes = types |> tl() |> Enum.filter(&match?({:tuple, _}, &1)) |> Enum.flat_map(fn {:tuple, ts} -> Enum.map(ts, &(&1 |> flat() |> length())) end)
      own = fn x -> [0 | for({:pair, p, ^x} <- args, do: length(vectors) + (sizes |> Enum.take(p) |> Enum.sum()))] end
      {x, {product, sum, g}} = matrix(name, fun, templates, types, whole, alone, %{parallel: {together, lanes}, vectors: many, own: own, scales: scales})
      # (shape, across, returns: what of it is where in the memory, EHLS.NxCircuits. across: the argument with x)
      across = Enum.find_index(args, &(match?({:arg, ^x}, &1) or match?({:pair, _, ^x}, &1)))
      into = case returns do
        {:vector, head, t} -> {:vector, head != nil, if(head, do: both(name, head, t), else: t)}
        _ -> :value
      end
      plan = %{name: name, matrix: {together, lanes}, vectors: many, by: together, f: "#{name}_nx", args: args, x: x, scales: scales, across: across, shape: shape, returns: into, type: into == :value && returns, rest: nil,
        # (a block of rows may have the last one again and again: the largest and the smallest stay what they are)
        again: g == nil or not Enum.any?(g.nodes, fn {_, n} -> n.op in [:sum, :place] end)}

      if g == nil do
        if returns != {:vector, nil, sum}, do: raise(ArgumentError, "defn #{name}: the result is not what the @spec says, a vector of the sums, #{EHLS.NxPasses.type(sum)}")
        {product, plan}
      else
        result = result(name, if(match?({:vector, _, _}, returns), do: returns, else: row(returns, many)), tail, g)
        result = if result[:list], do: Map.merge(result, %{of: result.list, list: result.list |> row(together) |> row(many) |> with_tail(tail, many)}), else: result
        result = Map.merge(result, %{groups: many, once: true})
        [{:list, t, n} | rest] = [{:list, sum, rows} | List.delete_at(tl(types), x - 1)] |> Enum.reject(&match?({:scales, _, _}, &1)) |> Enum.map(&with({:list, t, n} <- &1, do: {:list, row(t, together), div(n, together)}))
        rest = [{:list, if(many == 1, do: t, else: row(sum, together * many)), n} | Enum.map(rest, &with({:tuple, ts} <- &1, do: {:tuple, ts |> Enum.with_index(fn t, p -> if({:pair, p, x} in args, do: row(t, many), else: t) end)}))]
        # (one value alone is no tuple)
        rest = if match?([{:pair, 0, ^x}], Enum.reject(args, &(elem(&1, 0) == :arg))), do: Enum.map(rest, &if(match?({:list, _, _}, &1), do: &1, else: row(&1, many))), else: rest
        lists = for {{:list, _, _}, k} <- Enum.with_index(rest), do: k
        value = Enum.find_index(rest, &(not match?({:list, _, _}, &1)))
        {source, after_it} = EHLS.NxPasses.source(:"#{name}_after", g, rest, lists, value, div(rows, together), result, EHLS.NxPasses.after_product(args, [x, scales]))
        {product <> source, %{plan | rest: Map.merge(after_it, %{name: name})}}
      end
    end

    defp matrix(name, {whole, _}, templates, types, [x | others], alone, sizes) do
      fun = fn all -> all |> Tuple.to_list() |> whole.() end
      {x, EHLS.NxMLIR.matrix(name, fun, &[List.to_tuple(templates.(x).(&1))], types, alone, Map.merge(sizes, %{x: x, own: sizes.own.(x)}))}
    rescue
      e in [ArgumentError, EHLS.Error] ->
        if others == [], do: reraise(e, __STACKTRACE__)
        at = __STACKTRACE__

        try do
          matrix(name, {whole, nil}, templates, types, others, alone, sizes)
        rescue
          # (with no tool to ask, that is what to say)
          other in [ArgumentError, EHLS.Error] -> if is_struct(e, EHLS.Error), do: reraise(e, at), else: reraise(other, __STACKTRACE__)
        end
    end

    # the elements that go through the circuit together
    defp row(t, 1), do: t
    defp row(t, by), do: {:tuple, List.duplicate(t, by)}

    # an element of the vector with the values after it, of each of the vectors
    defp with_tail(element, [], _), do: element
    defp with_tail(element, tail, many), do: {:tuple, [element | Enum.map(tail, &row(&1, many))]}

    # {value, vector} an argument: the calculation as one of the vectors and a tuple of the values. args: of each argument where its parts are,
    # {:arg, k} or {:pair, p, k}, a value the part p of the tuple, {:part, p}
    defp apart(shape, fun) do
      {args, {vectors, parts}} =
        Enum.map_reduce(shape, {[], []}, fn
          {:pair, v, l}, {ls, ps} -> {{:pair, length(ps), length(ls)}, {ls ++ [l], ps ++ [v]}}
          {k, _, _} = l, {ls, ps} when k in [:list, :matrix, :scales] -> {{:arg, length(ls)}, {ls ++ [l], ps}}
          v, {ls, ps} -> {{:part, length(ps)}, {ls, ps ++ [v]}}
        end)

      # (a matrix' may be none)
      value = if length(parts) == 1, do: hd(parts), else: {:tuple, parts}

      whole = fn given ->
        {vectors, value} = Enum.split(given, length(vectors))
        part = fn p -> if(length(parts) == 1, do: hd(value), else: elem(hd(value), p)) end
        apply(fun, Enum.map(args, fn
          {:arg, k} -> Enum.at(vectors, k)
          {:pair, p, k} -> {part.(p), Enum.at(vectors, k)}
          {:part, p} -> part.(p)
        end))
      end

      {vectors ++ if(parts == [], do: [], else: [value]), args, {whole, fun}}
    end

    # (a scale for each block of a matrix, `blocks` {rows, blocks}, an exponent beside them or not)
    defp argument!({:tensor, _, [t, blocks]}, name, {_, _} = blocks), do: {:scales, scalar!(t, name), blocks}
    defp argument!({v, {:tensor, _, [t, blocks]}}, name, {_, _} = blocks) when elem(v, 0) != :tensor, do: {:pair, scalar!(v, name), {:scales, scalar!(t, name), blocks}}
    defp argument!(t, name, _), do: argument!(t, name)

    defp argument!({v, {:tensor, _, _} = l}, name) when elem(v, 0) != :tensor, do: {:pair, scalar!(v, name), type!(l, name)}
    defp argument!(t, name), do: type!(t, name)

    # ---- the types

    defp type!({:tensor, _, [t]}, name), do: {:list, scalar!(t, name), nil}
    defp type!({:tensor, _, [t, {:{}, _, [n]}]}, name) when is_integer(n) and n > 0, do: {:list, scalar!(t, name), n}
    defp type!({:tensor, _, [_, _]} = ast, name), do: raise(ArgumentError, "defn #{name}: #{Macro.to_string(ast)}: vectors only, tensor(s16, {1024}), or tensor(s16) of any length")
    defp type!({:{}, _, ts}, name), do: {:tuple, Enum.map(ts, &value!(&1, name))}
    defp type!({a, b}, name), do: {:tuple, [value!(a, name), value!(b, name)]}
    defp type!(t, name), do: scalar!(t, name)

    defp value!(t, name) do
      case type!(t, name) do
        {:list, _, _} -> raise ArgumentError, "defn #{name}: a vector in a tuple: each vector is an argument of its own, or a value and it, {s16, tensor(s16, {1024})}"
        t -> t
      end
    end

    # {what is before them, the types of the values after a vector}
    defp tail!(ast, name) do
      parts = case ast do
        {:{}, _, l} -> l
        {a, b} -> [a, b]
        e -> [e]
      end

      case Enum.split_while(parts, &(not match?({:tensor, _, _}, &1))) do
        {_, []} -> {ast, []}
        {before, [vector | tail]} ->
          if Enum.any?(tail, &tensor?/1), do: raise(ArgumentError, "defn #{name}: a result with a vector is the vector, or a value and it, {s16, tensor(s16, {1024})}, and values after it, got #{Macro.to_string(ast)}")
          {if(before == [], do: vector, else: literal(before ++ [vector])), Enum.map(tail, &scalar!(&1, name))}
      end
    end

    # the result: a vector, {value, vector}, or values
    defp returns!({:tensor, _, _} = ast, name, longest), do: {:vector, nil, vector!(ast, name, longest)}
    defp returns!({head, {:tensor, _, _} = v}, name, longest) when elem(head, 0) != :tensor, do: {:vector, scalar!(head, name), vector!(v, name, longest)}

    defp returns!(ast, name, _) do
      if tensor?(ast), do: raise(ArgumentError, "defn #{name}: a result with a vector is the vector, or a value and it, {s16, tensor(s16, {1024})}, got #{Macro.to_string(ast)}")
      type!(ast, name)
    end

    defp vector!(ast, name, longest) do
      {:list, t, n} = type!(ast, name)
      if n != nil and n != longest, do: raise(ArgumentError, "defn #{name}: the result, #{Macro.to_string(ast)}, is as long as the arguments, #{if longest, do: "{#{longest}}", else: "tensor(t) without a length"}")
      t
    end

    defp scalar!({t, _, c} = ast, name) when is_atom(t) and (is_atom(c) or c == []), do: scalar(t) || no_type!(ast, name)
    defp scalar!(ast, name), do: no_type!(ast, name)
    defp no_type!(ast, name), do: raise(ArgumentError, "defn #{name}: #{Macro.to_string(ast)} is no type here: s1..s64, u1..u64, a tuple of them, tensor(t, {n}) or tensor(t)")

    defp scalar(t) do
      with <<s, digits::binary>> when s in [?s, ?u] <- Atom.to_string(t), {n, ""} when n in 1..64 <- Integer.parse(digits), do: {if(s == ?s, do: :s, else: :u), n}, else: (_ -> nil)
    end

    defp template({:list, t, _}, n), do: Nx.template({n}, nx(t))
    defp template({:tuple, ts}, n), do: ts |> Enum.map(&template(&1, n)) |> List.to_tuple()
    defp template(t, _), do: Nx.template({}, nx(t))
    defp nx({s, w}), do: {s, Enum.find([8, 16, 32, 64], &(&1 >= w))}

    @doc false
    def flat({:list, t, _}), do: [t]
    def flat({:scales, t, _}), do: [t]
    def flat({:tuple, ts}), do: Enum.flat_map(ts, &flat/1)
    def flat(t), do: [t]

    @doc false
    def range_of({:s, b}), do: {-(1 <<< (b - 1)), (1 <<< (b - 1)) - 1}
    def range_of({:u, b}), do: {0, (1 <<< b) - 1}

    # ---- the graph: `%{nodes: %{i => %{op, args, vec, range}}, out: ..}`, args `i`, `{:const, n}` or `{:table, i}`; the same calculation once
    #
    # by: how many neighbours go through the circuit together, a row. 1, unless the calculation makes rows of a vector, a tensor of the shape
    # {n / by, by}, or takes every by-th element. A tensor is then the list of its values in a row, in Nx's order (`lanes/3`), each a node.

    # (EHLS.NxMLIR makes the same graph, of vectors not in rows, from the calculation's MLIR)
    defp read(name, fun, types, n, longest, :mlir) do
      templates = Enum.map(types, &template(&1, n))
      {fun, templates} = case fun do
        {whole, _} -> {fn all -> all |> Tuple.to_list() |> whole.() end, [List.to_tuple(templates)]}
        fun -> {fun, templates}
      end
      EHLS.NxMLIR.read(name, fun, templates, Enum.flat_map(types, &flat/1), n, longest)
    end

    defp read(name, fun, types, n, longest, _) do
      out =
        try do
          templates = Enum.map(types, &template(&1, n))

          case fun do
            {whole, _} -> Nx.Defn.debug_expr(fn all -> all |> Tuple.to_list() |> whole.() end).(List.to_tuple(templates))
            fun -> apply(Nx.Defn.debug_expr(fun), templates)
          end
        rescue
          e in [ArgumentError, UndefinedFunctionError, FunctionClauseError] ->
            raise ArgumentError, "defn #{name}: #{inspect(with({_, f} <- fun, do: f))} with #{Enum.map_join(types, ", ", &inspect(template(&1, n)))} raises: #{Exception.message(e)}"
        end

      g = %{name: name, nodes: %{}, seen: %{}, known: %{}, tables: %{}, params: Enum.flat_map(types, &flat/1), n: n, longest: longest, by: 1}
      {out, g} = try(do: container(out, g), catch: ({:by, by} -> container(out, %{g | by: by})))
      %{nodes: g.nodes, tables: Map.new(g.tables, fn {t, i} -> {i, t} end), out: out, by: g.by}
    end

    # a value, or {:vector, its values in a row}
    defp container(%T{} = t, g) do
      {refs, g} = node(t, g)

      case {lanes(g, t), refs} do
        {[{:all, _}], _} -> {{:vector, refs}, g}
        {axes, [ref]} -> if(Enum.any?(axes, &(elem(&1, 0) != :in)), do: no_shape!(g, t), else: {ref, g})
        _ -> no_shape!(g, t)
      end
    end

    defp container(t, g) when is_tuple(t) do
      {l, g} = t |> Tuple.to_list() |> Enum.map_reduce(g, &container/2)
      {{:tuple, l}, g}
    end

    defp container(x, g), do: raise(ArgumentError, "defn #{g.name}: the result is a tensor or a tuple of them, got #{inspect(x)}")

    # What of each axis is in a row, {kind, how many}: of the axis of all the elements (:all) by, of the one of the rows (:rows) 1, of another (:in)
    # all of it.
    defp lanes(g, %T{shape: shape} = t) do
      axes =
        for d <- Tuple.to_list(shape) do
          cond do
            d == g.n -> {:all, g.by}
            g.by > 1 and d * g.by == g.n -> {:rows, 1}
            d <= 16 -> {:in, d}
            g.by == 1 and rem(g.n, d) == 0 and div(g.n, d) in [2, 4, 8, 16] -> throw({:by, div(g.n, d)})
            true -> no_shape!(g, t)
          end
        end

      if Enum.count(axes, &(elem(&1, 0) != :in)) > 1 or Enum.product_by(axes, &elem(&1, 1)) > 64, do: no_shape!(g, t)
      axes
    end

    defp no_shape!(g, t), do: no!(g, t, "gives a tensor of the shape #{shape(g, t)}: vectors and single values only, and a vector's elements in rows of 2, 4, 8 or 16, {n / 2, 2}")

    # (as the @spec's lengths, not those it is read for)
    defp shape(g, t) do
      l = for d <- Tuple.to_list(t.shape), do: if(d == g.n, do: "n", else: if(d > 16 and rem(g.n, d) == 0, do: "n / #{div(g.n, d)}", else: "#{d}"))
      "{#{Enum.join(l, ", ")}}"
    end

    # the places in a row, each a list with the index of every axis, in Nx's order
    defp places([]), do: [[]]
    defp places([{_, n} | rest]), do: for(i <- 0..(n - 1), l <- places(rest), do: [i | l])

    # a tensor's values, each from the place `f` gives for its own
    defp from(refs, axes, to, f), do: for(i <- places(to), do: Enum.at(refs, Enum.zip_reduce(f.(i), axes, 0, fn i, {_, n}, at -> at * n + i end)))

    # the values as an operation with a result of the axes `to` takes them: the axis `k` along `at[k]` of it, one of the size 1 for all along it
    defp spread(refs, axes, to, at), do: from(refs, axes, to, fn i -> Enum.zip_with(axes, at, fn {kind, n}, a -> if(kind == :in and n == 1, do: 0, else: Enum.at(i, a)) end) end)
    defp aligned(refs, axes, to), do: spread(refs, axes, to, if(axes == [], do: [], else: Enum.to_list((length(to) - length(axes))..(length(to) - 1))))

    @compare %{equal: "==", not_equal: "!=", less: "<", greater: ">", less_equal: "<=", greater_equal: ">="}
    @binary [:add, :subtract, :multiply, :left_shift, :right_shift, :bitwise_and, :bitwise_or, :bitwise_xor, :min, :max, :logical_and, :logical_or, :logical_xor] ++ Map.keys(@compare)
    @known @binary ++ [:abs, :negate, :bitwise_not, :count_leading_zeros, :clip, :select]

    @doc false
    def compare, do: @compare

    # {the values in a row, graph}
    defp node(%T{data: %Expr{id: id}} = t, g) do
      case g.known do
        %{^id => refs} ->
          {refs, g}

        _ ->
          {refs, g} = made(t, g)
          {refs, put_in(g.known[id], refs)}
      end
    end

    defp made(%T{type: {k, _}} = t, g) when k not in [:s, :u], do: no!(g, t, "is a #{Nx.Type.to_string(t.type)}: integers only")

    # (a few values: one for each place in a row)
    defp made(%T{data: %Expr{op: :tensor, args: [x]}, shape: shape} = t, g) do
      if Tuple.product(shape) <= 16, do: {for(x <- Nx.to_flat_list(x), do: {:const, x}), g}, else: no!(g, t, "is a table: its values are taken by Nx.take(table, i)")
    end

    defp made(t, g), do: made(t, lanes(g, t), g)

    defp made(%T{data: %Expr{op: :parameter, args: [pos]}} = t, axes, g),
      do: Enum.map_reduce(0..(length(places(axes)) - 1), g, &add(&2, t, :parameter, [{:position, pos}, {:lane, &1}], range_of(Enum.at(g.params, pos))))

    defp made(%T{data: %Expr{op: :constant, args: [x]}} = t, axes, g) do
      within!(g, t, {x, x})
      {for(_ <- places(axes), do: {:const, x}), g}
    end

    defp made(%T{data: %Expr{op: :metadata, args: [x, _]}}, _, g), do: node(x, g)

    defp made(%T{data: %Expr{op: :as_type, args: [x]}} = t, _, g) do
      {a, b} = range_of(t.type)

      each(x, g, fn ref, g ->
        {lo, hi} = range(g, ref)

        cond do
          lo >= a and hi <= b -> {ref, g}
          match?({:const, _}, ref) -> {{:const, EHLS.wrap(lo, elem(t.type, 1), elem(t.type, 0) == :s)}, g}
          true -> add(g, t, :as_type, [ref], {a, b})
        end
      end)
    end

    # ---- what only moves values

    defp made(%T{data: %Expr{op: :broadcast, args: [x, _, at]}}, axes, g) do
      {refs, g} = node(x, g)
      {spread(refs, lanes(g, x), axes, at), g}
    end

    defp made(%T{data: %Expr{op: op, args: [x | _]}} = t, axes, g) when op in [:reshape, :squeeze] do
      {refs, g} = node(x, g)
      # (the rows stay the first of its axes, those of the size 1 aside)
      first = fn axes -> match?({kind, _} when kind != :in, Enum.find(axes, fn {kind, n} -> kind != :in or n > 1 end)) end
      rows? = fn axes -> Enum.any?(axes, &(elem(&1, 0) != :in)) end
      from = lanes(g, x)
      if length(refs) != length(places(axes)) or rows?.(from) != rows?.(axes) or (rows?.(axes) and not (first.(from) and first.(axes))), do: no!(g, t, "moves elements to other rows: of #{shape(g, x)} it makes #{shape(g, t)}")
      {refs, g}
    end

    defp made(%T{data: %Expr{op: :transpose, args: [x, order]}}, axes, g) do
      {refs, g} = node(x, g)
      {from(refs, lanes(g, x), axes, fn i -> for(k <- 0..(length(order) - 1), do: Enum.at(i, Enum.find_index(order, &(&1 == k)))) end), g}
    end

    defp made(%T{data: %Expr{op: :stack, args: [xs, axis]}} = t, axes, g) do
      if elem(Enum.at(axes, axis), 0) != :in, do: no!(g, t, "puts vectors one after the other")
      {all, g} = Enum.map_reduce(xs, g, &node/2)
      from = lanes(g, hd(xs))
      {for(i <- places(axes), do: Enum.at(all, Enum.at(i, axis)) |> from(from, [], fn [] -> List.delete_at(i, axis) end) |> hd()), g}
    end

    defp made(%T{data: %Expr{op: :concatenate, args: [xs, axis]}} = t, axes, g) do
      if elem(Enum.at(axes, axis), 0) != :in, do: no!(g, t, "puts vectors one after the other")
      {all, g} = Enum.map_reduce(xs, g, &node/2)
      # {which one, where in it} along the axis
      parts = for {x, k} <- Enum.with_index(xs), i <- 0..(elem(x.shape, axis) - 1), do: {k, i}

      {for i <- places(axes) do
         {k, at} = Enum.at(parts, Enum.at(i, axis))
         Enum.at(all, k) |> from(lanes(g, Enum.at(xs, k)), [], fn [] -> List.replace_at(i, axis, at) end) |> hd()
       end, g}
    end

    defp made(%T{data: %Expr{op: :slice, args: [x, starts, _, strides]}} = t, axes, g) do
      {refs, g} = node(x, g)
      from = lanes(g, x)

      # of each axis where in it the place i is
      along =
        for {{kind, _}, {to, n}, start, by} <- Enum.zip([from, axes, starts, strides]) do
          cond do
            is_integer(start) and kind == :in and to == :in -> fn i -> start + i * by end
            kind == to and start == 0 and by == 1 -> fn i -> i end
            is_integer(start) and kind == :all and to == :rows and by == g.by and start < by and n == 1 -> fn _ -> start end
            true -> no!(g, t, "takes a part of a vector: of all its elements every second (x[0..-2//2]), or 4th, 8th, 16th, or of rows some columns (x[[.., 0]])")
          end
        end

      {from(refs, from, axes, fn i -> Enum.zip_with(along, i, fn f, i -> f.(i) end) end), g}
    end

    defp made(%T{data: %Expr{op: :reverse, args: [x, turned]}} = t, axes, g) do
      if Enum.any?(turned, &(elem(Enum.at(axes, &1), 0) != :in)), do: no!(g, t, "cannot be a circuit: it turns a whole vector round")
      {refs, g} = node(x, g)
      {from(refs, axes, axes, fn i -> for({{i, {_, n}}, k} <- i |> Enum.zip(axes) |> Enum.with_index(), do: if(k in turned, do: n - 1 - i, else: i)) end), g}
    end

    # ---- what calculates

    defp made(%T{data: %Expr{op: :block, args: [%Nx.Block.Take{axis: 0}, [%T{data: %Expr{op: :tensor, args: [x]}, shape: {size}} = table, i], _, _]}} = t, _, g) do
      if elem(table.type, 0) not in [:s, :u], do: no!(g, t, "is from a table of #{Nx.Type.to_string(table.type)}: integers only")
      values = Nx.to_flat_list(x)

      each(i, g, fn i, g ->
        {lo, hi} = range(g, i)
        if lo < 0 or hi >= size, do: no!(g, t, "takes from a table of #{size} values the place #{lo} to #{hi}: Nx.clip(i, 0, #{size - 1})")
        {k, g} = if k = g.tables[values], do: {k, g}, else: (fn k -> {k, put_in(g.tables[values], k)} end).(map_size(g.tables))
        add(g, t, :take, [{:table, k}, i], Enum.min_max(values))
      end)
    end

    defp made(%T{data: %Expr{op: :block, args: [%Nx.Block.Take{} | _]}} = t, _, g), do: no!(g, t, "takes from what is no table: a tensor of one axis, written in the defn")

    # (a block since Nx 0.12)
    defp made(%T{data: %Expr{op: :block, args: [%Nx.Block.LogicalNot{}, [x], _, _]}} = t, _, g), do: each(x, g, fn ref, g -> add(g, t, :logical_not, [ref], {0, 1}) end)

    defp made(%T{data: %Expr{op: :block, args: [%m{}, _, _, _]}} = t, _, g), do: no!(g, t, "(#{inspect(m)}) cannot be a circuit")

    defp made(%T{data: %Expr{op: op, args: [x, opts]}} = t, _, g) when op in [:sum, :reduce_max, :reduce_min] and is_list(opts) do
      {refs, g} = node(x, g)
      axes = lanes(g, x)
      over = opts[:axes] || Enum.to_list(0..(length(axes) - 1)//1)
      rows? = Enum.any?(over, &(elem(Enum.at(axes, &1), 0) != :in))
      # what goes into each value of the result
      parts = Enum.zip(places(axes), refs) |> Enum.group_by(fn {i, _} -> for({i, k} <- Enum.with_index(i), k not in over, do: i) end, &elem(&1, 1)) |> Enum.sort()
      Enum.map_reduce(parts, g, fn {_, refs}, g -> reduced(g, t, op, refs, rows?) end)
    end

    defp made(%T{data: %Expr{op: :dot, args: [x, _, [], y, _, []]}, shape: {}} = t, _, g) do
      {[xs, ys], g} = Enum.map_reduce([x, y], g, &node/2)
      if x.shape != y.shape or not Enum.any?(xs ++ ys, &vec?(g, &1)), do: no!(g, t, "is of two vectors")
      # the products and the sum of them
      {ps, g} = xs |> Enum.zip(ys) |> Enum.map_reduce(g, fn {a, b}, g -> add(g, %{t | shape: x.shape}, :multiply, [a, b], product(range(g, a), range(g, b), a == b)) end)
      reduced(g, t, :sum, ps, true) |> then(fn {ref, g} -> {[ref], g} end)
    end

    defp made(%T{data: %Expr{op: op, args: args}} = t, axes, g) when op in @known do
      args = Enum.filter(args, &is_struct(&1, T))
      {all, g} = Enum.map_reduce(args, g, &node/2)

      Enum.zip_with(args, all, fn x, refs -> aligned(refs, lanes(g, x), axes) end)
      |> Enum.zip_with(& &1)
      |> Enum.map_reduce(g, fn refs, g ->
        rs = Enum.map(refs, &range(g, &1))

        if op in [:left_shift, :right_shift] do
          {lo, hi} = Enum.at(rs, 1)
          if lo < 0 or hi > 63, do: no!(g, t, "shifts by #{lo} to #{hi}: Nx.clip(by, 0, 63), or less")
        end

        # (of the type it is counted in)
        extra = if op == :count_leading_zeros, do: [{:bits, elem(hd(args).type, 1)}], else: []
        r = result_range(op, rs, refs, t.type, extra)
        within!(g, t, r)
        add(g, t, op, refs ++ extra, r)
      end)
    end

    defp made(%T{data: %Expr{op: :cond}} = t, _, g), do: no!(g, t, "(if, cond) cannot be a circuit: Nx.select(condition, a, b), both calculated")

    defp made(%T{data: %Expr{op: op}} = t, _, g) when op in [:elem, :while],
      do: no!(g, t, "(a while, or another function of several results) cannot be a circuit: a while of a fixed number of rounds can with unroll: true")

    defp made(%T{} = t, _, g), do: no!(g, t, "cannot be a circuit: what can is in the documentation of EHLS.Nx")

    defp each(x, g, f) do
      {refs, g} = node(x, g)
      Enum.map_reduce(refs, g, f)
    end

    # the values of a row together, then, with rows?, all rows
    defp reduced(g, t, op, [first | rest], rows?) do
      with_one = Map.fetch!(%{sum: :add, reduce_max: :max, reduce_min: :min}, op)

      {ref, g} =
        Enum.reduce(rest, {first, g}, fn y, {x, g} ->
          r = result_range(with_one, [range(g, x), range(g, y)], [x, y], t.type, [])
          within!(g, t, r)
          add(g, t, with_one, [x, y], r)
        end)

      cond do
        not rows? -> {ref, g}
        not vec?(g, ref) -> no!(g, t, "is of no vector")
        op == :sum -> summed(g, t, :sum, [ref], range(g, ref))
        true -> add(g, t, op, [ref], range(g, ref))
      end
    end

    defp summed(g, t, op, refs, {lo, hi}) do
      if g.longest == nil, do: no!(g, t, "is a sum, which needs to know how many at most: tensor(t, {n})")
      rows = div(g.longest, g.by)
      r = {min(lo, 0) * rows, max(hi, 0) * rows}
      within!(g, t, r)
      add(g, t, op, refs, r)
    end

    defp add(g, t, op, args, {lo, hi} = r) do
      if lo == hi and op != :parameter and not Enum.any?(args, &vec?(g, &1)) do
        {{:const, lo}, g}
      else
        # (the same only with the same range: x to s8 and x to u32, of a u8 and of a u16 the bitwise not)
        key = {args, r}

        case g.seen do
          %{^op => %{^key => i}} ->
            {i, g}

          _ ->
            i = map_size(g.nodes)
            # (of values alone it is a value, whatever its shape)
            vec = if op == :parameter, do: t.shape != {}, else: op not in [:sum, :reduce_max, :reduce_min] and Enum.any?(args, &vec?(g, &1))
            g = %{g | nodes: Map.put(g.nodes, i, %{op: op, args: args, vec: vec, range: r}), seen: Map.update(g.seen, op, %{key => i}, &Map.put(&1, key, i))}
            {i, g}
        end
      end
    end

    defp vec?(g, i) when is_integer(i), do: g.nodes[i].vec
    defp vec?(_, _), do: false
    defp range(_, {:const, x}), do: {x, x}
    defp range(g, i) when is_integer(i), do: g.nodes[i].range

    defp within!(g, t, {lo, hi}) do
      {a, b} = range_of(t.type)

      if lo < a or hi > b do
        why = if t.data.op == :constant, do: "the number #{lo} is outside #{Nx.Type.to_string(t.type)}, the type Nx takes a number for: Nx.s64(#{lo})",
          else: "may be #{lo} to #{hi}, outside #{Nx.Type.to_string(t.type)}, the type Nx gives it: Nx.as_type its operands to a wider one, or Nx.clip what is known of them"
        no!(g, t, why)
      end
    end

    defp no!(g, t, why), do: raise(ArgumentError, "defn #{g.name}: #{called(t.data)} #{why}")
    defp called(%{op: :constant}), do: "a number:"
    defp called(%{op: :block, args: [%Nx.Block.Take{} | _]}), do: "Nx.take"
    defp called(%{op: :block}), do: "a function"
    defp called(%{op: op}), do: "Nx.#{op}"

    @doc false
    def result_range(op, rs, refs, type, extra) do
      ends = fn f -> (for {a, b} <- [hd(rs)], x <- [a, b], {c, d} <- [Enum.at(rs, 1)], y <- [c, d], do: f.(x, y)) |> Enum.min_max() end

      case {op, rs} do
        {:add, [{a, b}, {c, d}]} -> {a + c, b + d}
        {:subtract, [{a, b}, {c, d}]} -> {a - d, b - c}
        {:multiply, [a, b]} -> product(a, b, hd(refs) == List.last(refs))
        {:left_shift, _} -> ends.(&<<</2)
        {:right_shift, _} -> ends.(&>>>/2)
        {:max, [{a, b}, {c, d}]} -> {max(a, c), max(b, d)}
        {:min, [{a, b}, {c, d}]} -> {min(a, c), min(b, d)}
        {:clip, [{a, b}, {l, _}, {_, h}]} -> {a |> max(l) |> min(h), b |> max(l) |> min(h)}
        {:abs, [{a, b}]} when a >= 0 -> {a, b}
        {:abs, [{a, b}]} -> {if(b >= 0, do: 0, else: -b), max(-a, b)}
        {:negate, [{a, b}]} -> {-b, -a}
        {:select, [_, {a, b}, {c, d}]} -> {min(a, c), max(b, d)}
        {:count_leading_zeros, [{a, b}]} -> (fn [{:bits, w}] -> {if(a < 0, do: 0, else: w - len(b)), w - len(max(a, 0))} end).(extra)
        {:bitwise_and, [{a, b}, {c, d}]} when a >= 0 and c >= 0 -> {0, min(b, d)}
        {:bitwise_and, [{a, b}, _]} when a >= 0 -> {0, b}
        {:bitwise_and, [_, {c, d}]} when c >= 0 -> {0, d}
        {o, [{a, b}, {c, d}]} when o in [:bitwise_or, :bitwise_xor] and a >= 0 and c >= 0 -> {0, (1 <<< len(max(b, d))) - 1}
        {o, [r, s]} when o in [:bitwise_and, :bitwise_or, :bitwise_xor] -> range_of({:s, max(signed_bits(r), signed_bits(s))})
        {:bitwise_not, [{a, b}]} when elem(type, 0) == :s -> {-b - 1, -a - 1}
        {:bitwise_not, _} -> range_of(type)
        _ -> {0, 1}
      end
    end

    defp product({a, b}, _, true), do: {if(a <= 0 and b >= 0, do: 0, else: min(a * a, b * b)), max(a * a, b * b)}
    defp product({a, b}, {c, d}, false), do: Enum.min_max([a * c, a * d, b * c, b * d])

    @doc false
    def len(0), do: 0
    def len(x), do: length(Integer.digits(x, 2))
    @doc false
    def signed_bits({lo, hi}), do: max(len(max(hi, 0)), if(lo < 0, do: len(-lo - 1), else: 0)) + 1

    # ---- the result: {head: i | nil, vector: the values in a row} or {:value, shape}

    defp result(name, {:vector, head_type, t}, tail, g) do
      # (of several vectors at a time each value is several, {:each, them})
      {before, rest} = with({:tuple, l} <- g.out, do: l, else: (one -> [one])) |> Enum.split_while(&(not match?({:vector, _}, &1)))
      its = &with({:each, l} <- &1, do: l, else: (one -> [one]))

      {head, vector, tails} =
        case {before, rest} do
          {[head], [{:vector, v} | after_it]} when head_type != nil and length(after_it) == length(tail) -> {its.(head), v, Enum.map(after_it, its)}
          {[], [{:vector, v} | after_it]} when head_type == nil and length(after_it) == length(tail) -> {nil, v, Enum.map(after_it, its)}
          _ -> {nil, [], []}
        end

      vec? = fn i -> is_integer(i) and g.nodes[i].vec end

      # (a value for a place of all rows is none of a vector)
      if not Enum.any?(vector, vec?) or not Enum.all?(vector, &(vec?.(&1) or match?({:const, _}, &1))) or Enum.any?(List.wrap(head) ++ Enum.concat(tails), &(match?({k, _} when k in [:tuple, :vector], &1) or vec?.(&1))),
        do: raise(ArgumentError, "defn #{name}: the result is not what the @spec says, #{if head_type, do: "a value and a vector", else: "a vector"}#{if tail != [], do: " and #{length(tail)} value(s)"}")

      for v <- vector, do: fits!(name, g, v, t)
      for h <- List.wrap(head), do: fits!(name, g, h, head_type)
      for {l, t} <- Enum.zip(tails, tail), v <- l, do: fits!(name, g, v, t)
      %{list: if(head, do: both(name, head_type, t), else: t), head: head, vector: vector, tail: tails}
    end

    defp result(name, t, _, g), do: %{value: shaped(name, t, g.out, g), type: t}

    defp shaped(name, {:tuple, ts}, {:tuple, l}, g) when length(ts) == length(l), do: {:tuple, Enum.zip_with(ts, l, &shaped(name, &1, &2, g))}

    defp shaped(name, {s, _}, {:vector, _}, _) when s in [:s, :u], do: raise(ArgumentError, "defn #{name}: gives a vector, and its @spec a value")

    defp shaped(name, {s, _} = t, ref, g) when s in [:s, :u] and not (is_tuple(ref) and elem(ref, 0) == :tuple) do
      fits!(name, g, ref, t)
      ref
    end

    defp shaped(name, _, _, _), do: raise(ArgumentError, "defn #{name}: the result's type has another shape than what the defn gives")

    # the type that has room for either: they come out as one list
    defp both(_, {s, a}, {s, b}), do: {s, max(a, b)}
    defp both(name, {:u, a}, {:s, b}), do: both(name, {:s, b}, {:u, a})
    defp both(_, {:s, a}, {:u, b}) when b < 64, do: {:s, max(a, b + 1)}
    defp both(name, _, _), do: raise(ArgumentError, "defn #{name}: the value and the vector come out as one list, and no type has room for both")

    defp fits!(name, g, ref, {s, w} = t) do
      {lo, hi} = range(g, ref)
      {a, b} = range_of(t)
      if lo < a or hi > b, do: raise(ArgumentError, "defn #{name}: a result may be #{lo} to #{hi}, outside #{s}#{w}: Nx.as_type or Nx.clip it, or give it a wider type")
    end
  end
end
