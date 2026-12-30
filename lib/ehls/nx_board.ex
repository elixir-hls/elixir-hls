if Code.ensure_loaded?(Nx.Defn.Compiler) do
  defmodule EHLS.NxBoard.Backend do
    @moduledoc false
    # A tensor known to the board's memory (EHLS.NxBoard.Memory). What is calculated with it otherwise than by a circuit is Nx's on the CPU.
    defstruct [:ref]
    @behaviour Nx.Backend
    alias EHLS.NxBoard.Memory

    @impl true
    def init(opts), do: opts
    @impl true
    def from_binary(t, bin, _), do: %{t | data: %__MODULE__{ref: Memory.keep(IO.iodata_to_binary(bin))}}
    @doc false
    def size(t), do: Enum.reduce(t.vectorized_axes, Nx.size(t.shape), fn {_, n}, all -> n * all end)

    @impl true
    def to_binary(t, limit), do: Memory.fetch(t.data.ref, limit * div(elem(t.type, 1), 8))
    @impl true
    def backend_copy(t, Nx.Tensor, opts), do: backend_copy(t, Nx.BinaryBackend, opts)
    def backend_copy(t, backend, opts), do: backend.from_binary(t, to_binary(t, size(t)), opts)
    @impl true
    def backend_transfer(t, __MODULE__, _), do: t
    def backend_transfer(t, backend, opts) do
      there = backend_copy(t, backend, opts)
      backend_deallocate(t)
      there
    end
    @impl true
    def backend_deallocate(t), do: Memory.free(t.data.ref)
    @impl true
    def inspect(t, opts), do: Nx.BinaryBackend.inspect(backend_copy(t, Nx.BinaryBackend, []), opts)
    # (the same numbers in the same order)
    @impl true
    def reshape(out, t), do: %{out | data: t.data}
    @impl true
    def squeeze(out, t, _), do: %{out | data: t.data}

    mine = [init: 1, from_binary: 3, to_binary: 2, backend_copy: 3, backend_transfer: 3, backend_deallocate: 1, inspect: 2, reshape: 2, squeeze: 3]

    for {f, n} <- Nx.Backend.behaviour_info(:callbacks) -- (mine ++ Nx.Backend.behaviour_info(:optional_callbacks)) do
      args = Macro.generate_arguments(n, __MODULE__)
      @impl true
      def unquote(f)(unquote_splicing(args)), do: apply(Nx.BinaryBackend, unquote(f), Enum.map(unquote(args), &here/1))
    end

    defp here(%Nx.Tensor{data: %__MODULE__{}} = t), do: backend_copy(t, Nx.BinaryBackend, [])
    defp here(l) when is_list(l), do: Enum.map(l, &here/1)
    defp here(x), do: x
  end

  defmodule EHLS.NxBoard.Memory do
    @moduledoc false
    # The tensors in the board's memory, and the circuits' use by one call at a time. A tensor is bytes given by the CPU, which go there in the
    # order a circuit reads them once one does, or a part of a block that a circuit wrote. Blocks begin at a multiple of 64 bytes.
    use GenServer
    alias EHLS.MemoryPlace
    alias EHLS.NxBoard.Backend

    @name EHLS.NxCircuits.memory()
    @line 64
    @timeout 600_000

    def keep(bin), do: call({:keep, bin})
    def fetch(ref, n), do: call({:fetch, ref, n})
    # (no answer to wait for: what comes after it from the same process finds it done)
    def free(ref), do: GenServer.cast(__MODULE__, {:free, ref})

    # many vectors by one matrix, in one message: `kept` tensors that are here (their references and shapes), `many` {bytes, shape} for the others, `each`
    # of each. The results' bytes, one after the other: [exponents, vectors]. Their places are worked out once for a matrix
    def each(circuit, kept, many, each, rows), do: call({:each, circuit, kept, many, each, rows})

    # the circuit's result for these tensors; axes: those of Nx.vectorize/2, for each of which it is calculated once, in one call
    def run(tensors, mod, f, what, types, sizes) do
      given = for t <- tensors, do: if(match?(%Backend{}, t.data), do: {:there, t.data.ref}, else: {:bytes, t |> Nx.devectorize() |> Nx.to_binary()})
      axes = Enum.find_value(tensors, [], &(&1.vectorized_axes != [] && &1.vectorized_axes))
      n = if axes != [], do: axes |> Enum.map(&elem(&1, 1)) |> Enum.product()
      shapes = for t <- tensors, do: {t.shape, t.vectorized_axes != []}

      case call({:run, Enum.zip(what.leaves, Enum.zip(given, shapes)), mod, f, what.result, Map.put(sizes, :each, n)}) do
        {:values, vs} ->
          for({v, t} <- Enum.zip(vs, types), do: Nx.tensor(v, type: t, backend: Nx.BinaryBackend)) |> shaped(what.result)

        refs ->
          tensors = for {r, t, shape} <- Enum.zip([refs, types, if(length(refs) == 2, do: [{}, {sizes.rows}], else: [{sizes.rows}])]), do: %{Nx.template(shape, t) | data: %Backend{ref: r}, vectorized_axes: axes}
          if length(tensors) == 2, do: List.to_tuple(tensors), else: hd(tensors)
      end
    end

    # (values, as their type has them)
    defp shaped(vs, {:value, type}), do: vs |> shape(type) |> elem(0)
    defp shape(vs, {:tuple, ts}) do
      {l, vs} = Enum.map_reduce(ts, vs, fn t, vs -> shape(vs, t) end)
      {List.to_tuple(l), vs}
    end
    defp shape([v | vs], _), do: {v, vs}

    # how many elements the vectors have; raises what the circuit does not take
    def sizes!(tensors, name, %{leaves: leaves, by: by, again: again} = what) do
      if length(tensors) != length(leaves), do: raise(ArgumentError, "#{name}: #{length(tensors)} tensors, and its circuit takes #{length(leaves)}")

      each = tensors |> Enum.map(& &1.vectorized_axes) |> Enum.reject(&(&1 == [])) |> Enum.uniq()
      if length(each) > 1, do: raise(ArgumentError, "#{name}: tensors of different vectorized axes: #{inspect(each)}")
      if each != [] and (hd(tensors).vectorized_axes != [] or match?({:value, _}, what.result)), do: raise(ArgumentError, "#{name}: vectorized: one matrix for all, and a vector as the result")
      matrix = with {{:matrix, _, _, _, _}, t} <- Enum.find(Enum.zip(leaves, tensors), &match?({{:matrix, _, _, _, _}, _}, &1)), do: t.shape, else: (_ -> nil)
      rows = if matrix, do: elem(matrix, 0), else: Enum.find_value(Enum.zip(leaves, tensors), fn {l, t} -> match?({:vector, _, _, _}, l) && Nx.size(t) end)

      for {{leaf, t}, i} <- leaves |> Enum.zip(tensors) |> Enum.with_index() do
        no = fn why -> raise ArgumentError, "#{name}: its tensor #{i + 1}, #{inspect(t.type)} #{inspect(t.shape)}, #{why}" end
        {s, _} = type = elem(leaf, 1)
        if t.type != {s, 8 * bytes(type)}, do: no.("is to be of the type #{s}#{8 * bytes(type)}")

        case leaf do
          {:matrix, _, {r, c}, _, _} -> if tuple_size(t.shape) != 2 or elem(t.shape, 0) > r or elem(t.shape, 1) > c, do: no.("is larger than its circuit takes, #{r} x #{c}")
          {:vector, _, n, _, :across} -> if t.shape != {elem(matrix, 1)} or Nx.size(t) > n, do: no.("is to be as long as a row of the matrix, at most #{n}")
          {:vector, _, n, _} -> if t.shape != {rows} or (n && rows > n), do: no.("is to have #{rows} elements#{if n, do: ", at most #{n}"}")
          {:value, _} -> if t.shape != {}, do: no.("is to be one number")
        end
      end

      if rows && rem(rows, by) != 0 and not again, do: raise(ArgumentError, "#{name}: #{rows} rows, and its circuit adds up #{by} at a time: a multiple of #{by}")
      %{rows: rows}
    end

    def bytes({_, b}), do: Enum.find([1, 2, 4, 8], &(8 * &1 >= b))

    defp call(what) do
      if Process.whereis(__MODULE__) == nil, do: GenServer.start(__MODULE__, [], name: __MODULE__)

      case GenServer.call(__MODULE__, what, :infinity) do
        {:ok, x} -> x
        {:raise, e} -> raise e
      end
    end

    @impl true
    def init(_) do
      size = Application.get_env(:elixir_hls, :tensors, 64 * 1024 * 1024)
      place = MemoryPlace.__make__(size)
      # (for the circuits, and by the name for bytes_at and bytes_to here)
      :ok = MemoryPlace.__attach__([@name | MemoryPlace.__places__([@name], place, nil)], place, size, nil)
      {:ok, %{size: size, free: [{0, size}], tensors: %{}, blocks: %{}, plans: %{}, room: nil}}
    end

    @impl true
    def handle_call(what, _, s) do
      {x, new} = handle(what, s)
      {:reply, {:ok, x}, new}
    rescue
      # (what it had put there for the call is as if it had not been)
      e -> {:reply, {:raise, e}, s}
    end

    @impl true
    def handle_cast(what, s), do: {:noreply, elem(handle(what, s), 1)}

    # tensors: %{ref => %{bytes: binary | nil, there: {block, byte} | nil, copies: %{order => {at, next}}}}; blocks: %{at => {bytes, how many tensors have it}}
    defp handle({:keep, bin}, s) do
      ref = make_ref()
      {ref, put_in(s.tensors[ref], %{bytes: bin, there: nil, copies: %{}})}
    end

    defp handle({:fetch, ref, n}, s) do
      case tensor!(s, ref) do
        %{bytes: bin} when bin != nil -> {binary_part(bin, 0, n), s}
        %{there: {block, at}} -> {MemoryPlace.bytes_at(@name, block + at, n), s}
        # (one of many, each `next` after the one before)
        %{there: {block, at, next, size}} ->
          count = div(n, size)
          all = MemoryPlace.bytes_at(@name, block + at, next * (count - 1) + size)
          {for(i <- 0..(count - 1), into: <<>>, do: binary_part(all, i * next, size)), s}
      end
    end

    defp handle({:free, ref}, s) do
      case s.tensors[ref] do
        nil -> {:ok, s}
        t ->
          s = %{s | tensors: Map.delete(s.tensors, ref), plans: for({{_, kept, _, _, _} = key, plan} <- s.plans, not List.keymember?(kept, ref, 0), into: %{}, do: {key, plan})}
          blocks = for({_, {at, _}} <- t.copies, do: at) ++ if(t.there, do: [elem(t.there, 0)], else: [])
          {:ok, Enum.reduce(blocks, s, &release(&2, &1))}
      end
    end

    defp handle({:each, {_, mod, f, what} = circuit, kept, many, each, rows}, s) do
      {plan, s} = plan({circuit, kept, Enum.map(many, &elem(&1, 1)), each, rows}, what, s)
      for {{bin, _}, {at, n, group, b}} <- Enum.zip(many, plan.inputs), do: :ok = MemoryPlace.bytes_to(@name, at, whole(bin, n, group, b))
      # (a binary comes back for a binary: a u32 for each)
      ^each = div(byte_size(go(mod, f, plan.places)), 4)
      {at, next, head, size} = plan.result
      all = MemoryPlace.bytes_at(@name, at, next * each)
      {before, after_y, after_e} = {@line - head, next - @line - size, next - @line}
      ys = for <<_::binary-size(^before), _::binary-size(^head), y::binary-size(^size), _::binary-size(^after_y) <- all>>, into: <<>>, do: y
      es = if head > 0, do: [for(<<_::binary-size(^before), e::binary-size(^head), _::binary-size(^after_e) <- all>>, into: <<>>, do: e)], else: []
      {es ++ [ys], s}
    end

    defp handle({:run, arguments, mod, f, result, %{rows: rows, each: each}}, s) do
      # (tensors of the CPU are there for this call)
      {places, {s, own}} =
        Enum.map_reduce(arguments, {s, []}, fn {leaf, {from, {shape, many?}}}, {s, own} ->
          {ref, s, own} = case from do
            {:there, ref} -> {ref, s, own}
            {:bytes, bin} -> with({ref, s} <- handle({:keep, bin}, s), do: {ref, s, [ref | own]})
          end
          {place, s} = if many?, do: places(leaf, ref, shape, rows, each, s), else: place(leaf, ref, shape, rows, s)
          {place, {s, own}}
        end)

      {answer, s} =
        case result do
          {:vector, head?, t, group} when each != nil ->
            size = bytes(t) * group
            count = ceil_div(rows, group)
            next = @line + ceil_div(count * size, @line) * @line
            {at, s} = block(s, next * each, if(head?, do: 2, else: 1))
            all = for i <- 0..(each - 1) do
              into = {div(at + i * next + @line, size) - if(head?, do: 1, else: 0), count + if(head?, do: 1, else: 0)}
              List.to_tuple(for(p <- places, do: if(is_list(p), do: Enum.at(p, i), else: p)) ++ [into])
            end
            ^each = length(go(mod, f, all))
            parts = if head?, do: [{@line - bytes(t), bytes(t)}, {@line, rows * bytes(t)}], else: [{@line, rows * bytes(t)}]
            Enum.map_reduce(parts, s, fn {part, size}, s -> with(ref <- make_ref(), do: {ref, put_in(s.tensors[ref], %{bytes: nil, there: {at, part, next, size}, copies: %{}})}) end)

          {:vector, head?, t, group} ->
            size = bytes(t) * group
            count = ceil_div(rows, group)
            {at, s} = block(s, @line + count * size, if(head?, do: 2, else: 1))
            [_] = go(mod, f, [List.to_tuple(places ++ [{div(at + @line, size) - if(head?, do: 1, else: 0), count + if(head?, do: 1, else: 0)}])])
            parts = if head?, do: [@line - bytes(t), @line], else: [@line]
            Enum.map_reduce(parts, s, fn part, s -> with(ref <- make_ref(), do: {ref, put_in(s.tensors[ref], %{bytes: nil, there: {at, part}, copies: %{}})}) end)

          {:value, _} ->
            [x] = go(mod, f, [if(match?([_], places), do: hd(places), else: List.to_tuple(places))])
            {{:values, flat(x)}, s}
        end

      {answer, Enum.reduce(own, s, fn ref, s -> elem(handle({:free, ref}, s), 1) end)}
    end

    # where all is for such a call: the kept ones where they are, the others and the results in one room for all such calls, which come one at a time
    defp plan(key, what, s) do
      case s.plans do
        %{^key => plan} -> {plan, s}
        _ ->
          {_, kept, shapes, each, rows} = key
          {first, others} = Enum.split(what.leaves, length(kept))
          {there, s} = Enum.zip(first, kept) |> Enum.map_reduce(s, fn {leaf, {ref, shape}}, s -> place(leaf, ref, shape, rows, s) end)

          sizes = for {leaf, shape} <- Enum.zip(others, shapes) do
            case leaf do
              {:value, t} -> {1, 1, bytes(t)}
              {:vector, t, _, group, _} -> {elem(shape, 0), group, bytes(t)}
              {:vector, t, _, group} -> {rows, group, bytes(t)}
            end
          end

          {:vector, head?, t, group} = what.result
          next = @line + ceil_div(ceil_div(rows, group) * bytes(t) * group, @line) * @line
          {at, needed} = Enum.map_reduce(sizes, 0, fn {n, group, b}, at -> {at, at + ceil_div(each * ceil_div(n, group) * group * b, @line) * @line} end)
          s = room(s, needed + next * each)
          {room, _} = s.room
          inputs = for {{n, group, b}, at} <- Enum.zip(sizes, at), do: {room + at, n, group, b}
          out = room + needed
          count = ceil_div(rows, group)
          head = if head?, do: 1, else: 0

          # packed as the circuit takes them: a list would be at each call, which takes longer than the calculation of a small matrix
          places = for i <- 0..(each - 1), into: <<>> do
            vectors = for {at, n, group, b} <- inputs, count = ceil_div(n, group), do: {div(at, group * b) + i * count, count}
            place = there ++ vectors ++ [{div(out + i * next + @line, bytes(t) * group) - head, count + head}]
            for t <- place, x <- Tuple.to_list(t), into: <<>>, do: <<x::little-32>>
          end

          plan = %{places: places, inputs: inputs, result: {out, next, head * bytes(t), rows * bytes(t)}}
          {plan, put_in(s.plans[key], plan)}
      end
    end

    defp room(%{room: {_, there}} = s, bytes) when bytes <= there, do: s
    defp room(s, bytes) do
      s = if s.room, do: release(s, elem(s.room, 0)), else: s
      {at, s} = block(%{s | room: nil, plans: %{}}, bytes, 1)
      %{s | room: {at, bytes}}
    end

    # (each vector up to a whole group, the last one again)
    defp whole(bin, n, group, _) when rem(n, group) == 0, do: bin
    defp whole(bin, n, group, b), do: for(<<one::binary-size(^n * ^b) <- bin>>, into: <<>>, do: one <> String.duplicate(binary_part(one, (n - 1) * b, b), group - rem(n, group)))

    defp go(mod, f, places) do
      apply(mod, f, [places, [timeout: @timeout]])
    rescue
      e ->
        # (in the middle of a calculation it would give the rest as the next one's)
        apply(mod, f, [:stop])
        apply(mod, f, [:start])
        reraise e, __STACKTRACE__
    end

    defp flat(t) when is_tuple(t), do: t |> Tuple.to_list() |> Enum.flat_map(&flat/1)
    defp flat(x), do: [x]
    defp ceil_div(a, b), do: div(a + b - 1, b)

    # ---- where an argument is, in the elements of its read

    defp place({:matrix, t, _, together, lanes}, ref, {rows, columns}, _, s) do
      word = bytes(t) * lanes
      words = ceil_div(columns, lanes) * ceil_div(rows, together)
      {{at, next}, s} = copy(s, ref, {:rows, together, word, columns * bytes(t)}, fn bin -> {parts(bin, columns * bytes(t), rows, together, word), apart(words * word, together)} end)
      {{div(at, word), div(next, word), words}, s}
    end

    defp place({:value, t}, ref, _, _, s), do: element(s, ref, bytes(t), 1, bytes(t))
    defp place({:vector, t, _, group, _}, ref, {n}, _, s), do: element(s, ref, bytes(t) * group, ceil_div(n, group), n * bytes(t))
    defp place({:vector, t, _, group}, ref, _, n, s) do
      {{at, count}, s} = element(s, ref, bytes(t) * group, ceil_div(n, group), n * bytes(t))
      # (the last one again up to a whole group, as the matrix's rows; a block of the memory has room for it)
      over = count * group - n
      end_ = at * bytes(t) * group + n * bytes(t)
      if over > 0, do: :ok = MemoryPlace.bytes_to(@name, end_, String.duplicate(MemoryPlace.bytes_at(@name, end_ - bytes(t), bytes(t)), over))
      {{at, count}, s}
    end

    # of many, each: from a whole element on, the last one again up to a whole group
    defp places({:value, t}, ref, _, _, each, s), do: many(s, ref, bytes(t), 1, 1, bytes(t), each)
    defp places({:vector, t, _, group, _}, ref, {n}, _, each, s), do: many(s, ref, bytes(t), n, group, bytes(t) * group, each)
    defp places({:vector, t, _, group}, ref, _, n, each, s), do: many(s, ref, bytes(t), n, group, bytes(t) * group, each)

    defp many(s, ref, b, n, group, size, each) do
      count = ceil_div(n, group)
      {{at, _}, s} = copy(s, ref, {:many, n, group}, fn bin ->
        {[whole(binary_part(bin, 0, each * n * b), n, group, b)], 0}
      end)
      {for(i <- 0..(each - 1), do: {div(at, size) + i * count, count}), s}
    end

    # one after the other: where a circuit wrote it, if that is at a whole element
    defp element(s, ref, size, count, bytes) do
      case tensor!(s, ref) do
        %{there: {block, part}} when rem(part, size) == 0 -> {{div(block + part, size), count}, s}
        _ -> with({{at, _}, s} <- copy(s, ref, :plain, fn bin -> {[binary_part(bin, 0, bytes)], 0} end), do: {{div(at, size), count}, s})
      end
    end

    # its bytes there in an order: `parts`, each `next` after the one before
    defp copy(s, ref, order, fun) do
      t = tensor!(s, ref)

      case t.copies do
        %{^order => place} -> {place, s}
        _ ->
          bin = t.bytes || case t.there do
            {block, part} -> with({size, _} = s.blocks[block], do: MemoryPlace.bytes_at(@name, block + part, size - part))
            {block, _, next, size} -> with({whole, _} = s.blocks[block], do: elem(handle({:fetch, ref, div(whole, next) * size}, s), 0))
          end
          {parts, next} = fun.(bin)
          {at, s} = block(s, next * (length(parts) - 1) + byte_size(List.last(parts)), 1)
          for {p, i} <- Enum.with_index(parts), do: :ok = MemoryPlace.bytes_to(@name, at + i * next, p)
          {{at, next}, put_in(s.tensors[ref].copies[order], {at, next})}
      end
    end

    # every `together`-th row, from each of the first ones on, each filled up to whole words; the last one again up to a whole block
    defp parts(bin, row, rows, together, word) do
      fill = <<0::size(8 * (ceil_div(row, word) * word - row))>>
      for first <- 0..(together - 1) do
        for i <- first..(ceil_div(rows, together) * together - 1)//together, into: <<>>, do: <<binary_part(bin, min(i, rows - 1) * row, row)::binary, fill::binary>>
      end
    end

    # long parts 16 KB more than a multiple of 64 KB: nearer to one their words are rows of one bank of the DRAM, one after the other
    defp apart(bytes, 1), do: bytes
    defp apart(bytes, _) when bytes < 4096, do: ceil_div(bytes, @line) * @line
    defp apart(bytes, _), do: ceil_div(bytes - 16_384, 65_536) * 65_536 + 16_384

    # ---- the blocks

    defp block(s, bytes, users) do
      n = max(ceil_div(bytes, @line), 1) * @line
      {at, room} = Enum.find(s.free, fn {_, room} -> room >= n end) || raise("no room for #{n} bytes in the board's memory for tensors, #{s.size}: Nx.backend_deallocate/1, or config :elixir_hls, tensors: bytes")
      free = Enum.flat_map(s.free, fn {^at, ^room} -> if(room == n, do: [], else: [{at + n, room - n}]); other -> [other] end)
      {at, %{s | free: free, blocks: Map.put(s.blocks, at, {n, users})}}
    end

    defp release(s, at) do
      case s.blocks[at] do
        {n, 1} -> %{s | blocks: Map.delete(s.blocks, at), free: [{at, n} | s.free] |> Enum.sort() |> joined()}
        {n, users} -> put_in(s.blocks[at], {n, users - 1})
      end
    end

    defp joined([{a, n}, {b, m} | rest]) when a + n == b, do: joined([{a, n + m} | rest])
    defp joined([x | rest]), do: [x | joined(rest)]
    defp joined([]), do: []

    defp tensor!(s, ref), do: s.tensors[ref] || raise(ArgumentError, "a tensor that is no longer in the board's memory: it was deallocated")
  end

  defmodule EHLS.NxBoard do
    @moduledoc """
    Calls a `defn` that is a circuit with tensors, as any `defn`: the FPGA calculates it, and no `definstance` is written.

    > #### In development {: .info}
    >
    > A first version, whose names may change. It runs on the KR260 only. The computer you develop on needs EXLA, `iree-opt` and `mlir-opt`
    > (`EHLS.Nx`, "A matrix, through MLIR"); the board needs Nx in its firmware:
    > `{:nx, "~> 1.0"}, {:exla, "~> 1.1", runtime: false}` among the dependencies, or that computer's EXLA goes into the firmware too. What a `defn` can hold is in `EHLS.Nx`: integers only.

    ```elixir
    # config/config.exs
    config :nx, :default_defn_options, compiler: EHLS.NxBoard
    ```

    ```elixir
    weights = Nx.backend_transfer(weights, EHLS.NxBoard.Backend)     # to the board once, for many calls
    {exp, y} = Calc.project(weights, scales, x)                      # the circuit's, and stays in the board's memory
    Nx.to_flat_list(y)                                               # from there
    ```

    A circuit is made by an example of the arguments, Nx's own way, below the module with the `defn`, in the same file. Their sizes are the largest it
    takes, and nothing else is written, no `@spec` either:

    ```elixir
    Nx.Defn.compile(&Calc.add/2, [Nx.template({1024}, :s16), Nx.template({1024}, :s16)], compiler: EHLS.NxBoard)
    ```

    or by a `@spec` of tensors in a module of `use EHLS.Nx, circuits: true`. Where there are both the `@spec` says what the circuit takes: widths that
    are none of Nx's (`s12`), and the longest.

    Any other `defn` is calculated by Nx on the CPU, as before; one with a circuit always by it: with an argument it does not take (another type, more
    elements) it raises.

    Many vectors are one call of the circuit, Nx's own way: `Calc.project(weights, scales, Nx.vectorize(xs, :token))`, the same matrix for all.

    A tensor goes into the memory in the order in which the circuit reads it, once for each such order. What a circuit gave stays there for the
    next one, until `Nx.backend_deallocate/1`. `config :elixir_hls, tensors: bytes` says how large the memory for them is (64 MB).
    """
    @behaviour Nx.Defn.Compiler
    alias EHLS.NxBoard.{Backend, Memory}

    @impl true
    def __partitions_options__(opts), do: [opts]
    @impl true
    def __to_backend__(_), do: {Backend, []}
    @impl true
    def __jit__(key, vars, fun, args, opts), do: run(circuit(key), key, vars, fun, opts).(args)

    # Nx.Defn.compile/3 by an example of the arguments, Nx.template/2: the circuit, found, or made where EXLA is, on the PC. Its sizes are the
    # largest; the function takes smaller ones too when called as such
    @impl true
    def __compile__(key, vars, fun, opts) do
      run(there(key) || made(key, vars, fun, opts), key, vars, fun, opts)
    end

    # Where a file is compiled for its circuits (priv/elixirc.exs, of mix ehls.build), the application's own compile, with the same names, is on the code
    # path: a circuit by an example is made there again, once, not taken from it. (That of a @spec comes with its module)
    defp there(key) do
      if Application.get_env(:elixir_hls, :circuits_anew, false) and is_function(key) do
        {:module, m} = Function.info(key, :module)
        {f, _} = name = name(key)
        if of(m, name) || :persistent_term.get({__MODULE__, :made, EHLS.Nx.compiled(m, f)}, false), do: circuit(key)
      else
        circuit(key)
      end
    end

    defp made(key, vars, fun, opts) do
      {:module, m} = Function.info(key, :module)
      {:name, f} = Function.info(key, :name)
      {:type, type} = Function.info(key, :type)
      if type != :external, do: raise(ArgumentError, "Nx.Defn.compile(#{inspect(key)}, ...): a circuit is known by its function's name: &Calc.project/3, and no options among its arguments")
      # (or its MLIR is saved, with the source or in tests)
      saved = Code.ensure_loaded?(m) and function_exported?(m, :__ehls_nx__, 0) and File.dir?(m.__ehls_nx__()[:saved] || "")
      unless Code.ensure_loaded?(Module.concat([EXLA])) or saved or Application.get_env(:elixir_hls, :nx_mlir),
        do: raise(ArgumentError, "Nx.Defn.compile(#{inspect(key)}, ...): there is no circuit of it. It is made with the application: the same call in one of its files, below the module with the defn")

      {file, line} = place()
      compiled = EHLS.Nx.compile(m, plain(f), Enum.map(vars, &example/1), fun.(vars), Keyword.merge(opts, file: file, line: line))
      :persistent_term.put({__MODULE__, :made, compiled}, true)
      # (one found before, on the code path)
      :persistent_term.erase({__MODULE__, key})
      circuit(key)
    end

    @doc false
    # {rows, columns} at most, of a circuit with a matrix
    def largest(key) do
      case circuit(key) do
        {_, _, _, %{leaves: [{:matrix, _, sizes, _, _} | _]}} -> sizes
        _ -> raise(ArgumentError, "#{inspect(key)}: no circuit with a matrix: Nx.Defn.compile/3 in a file of the application")
      end
    end

    @doc false
    # many vectors by a circuit's matrix without Nx's way to it, which takes longer than the circuit where the matrix is small: tensors that are on the board,
    # then for each other argument the bytes of all, `n` of them. The bytes of the exponents, if the circuit gives any, and of the vectors
    def each(key, kept, many, n) do
      {name, _, _, what} = circuit = circuit(key) || raise(ArgumentError, "#{inspect(key)}: no circuit")
      sample = kept ++ for {bin, type, shape} <- many, do: (^n = div(byte_size(bin) * 8, elem(type, 1) * Tuple.product(shape)); %{Nx.template(shape, type) | vectorized_axes: [each: n]})
      %{rows: rows} = Memory.sizes!(sample, name, what)
      Memory.each(circuit, Enum.map(kept, &{&1.data.ref, &1.shape}), for({bin, _, shape} <- many, do: {bin, shape}), n, rows)
    end

    # (of the call that is outside of any function: the file being compiled)
    defp place do
      {:current_stacktrace, trace} = Process.info(self(), :current_stacktrace)
      Enum.find_value(trace, {"nofile", 1}, fn {_, f, _, at} -> f in [:__FILE__, :__MODULE__] && {Path.expand(to_string(at[:file])), at[:line] || 1} end)
    end

    defp example(t), do: t |> Nx.Defn.Composite.traverse(&Nx.template(&1.shape, &1.type))

    defp run(nil, key, vars, fun, opts) do
      run = Nx.Defn.Evaluator.__compile__(key, vars, fun, Keyword.drop(opts, [:compiler]))
      fn all -> run.(for args <- all, do: for(a <- args, do: fn -> here(a.()) end)) end
    end

    defp run({name, mod, f, what}, key, vars, fun, _) do
      sizes = vars |> Nx.Defn.Composite.flatten_list() |> Memory.sizes!(name, what)
      types = types({key, vars |> Nx.Defn.Composite.flatten_list() |> Enum.map(& &1.type)}, name, fun, vars, what)
      fn all -> for args <- all, do: args |> Enum.map(& &1.()) |> Memory.run(mod, f, what, types, sizes) end
    end

    defp here(%{data: %Backend{}} = t), do: Nx.backend_copy(t, Nx.BinaryBackend)
    defp here(t), do: t

    # {its name, the module with the instance, the instance, its places}; nil: no circuit. By a @spec, or by an example
    defp circuit(key) do
      with true <- is_function(key), true <- named?(key), nil <- :persistent_term.get({__MODULE__, key}, nil) do
        {:module, m} = Function.info(key, :module)
        {f, n} = name(key)

        with {mod, what} <- of(m, {f, n}) || of(EHLS.Nx.compiled(m, f), {f, n}) do
          found = {"#{inspect(m)}.#{f}/#{n}", mod, f, what}
          :persistent_term.put({__MODULE__, key}, found)
          found
        end
      else
        found when is_tuple(found) and tuple_size(found) == 4 -> found
        _ -> nil
      end
    end

    defp name(key) do
      {:name, f} = Function.info(key, :name)
      {:arity, n} = Function.info(key, :arity)
      {plain(f), n}
    end

    # &Calc.add/2, or what Nx makes of a call of it; no `fn`
    defp named?(key) do
      {:name, f} = Function.info(key, :name)
      Function.info(key, :type) == {:type, :external} or plain(f) != f
    end

    defp of(m, key) do
      with true <- Code.ensure_loaded?(m) and function_exported?(m, :__ehls_nx__, 0), %{circuits: true} <- m.__ehls_nx__() do
        mod = Module.concat(m, Circuits)
        with %{^key => what} <- mod.__ehls_nx_circuits__(), do: {mod, what}, else: (_ -> nil)
      else
        _ -> nil
      end
    end

    # (a call of the function itself comes under the name of what Nx makes of it)
    defp plain(f), do: with([_, f] <- Regex.run(~r/^__defn:(.+)__$/, Atom.to_string(f)), do: String.to_existing_atom(f), else: (_ -> f))

    # the result's types as the defn has them: read off it once
    defp types(key, name, fun, vars, what) do
      with nil <- :persistent_term.get({__MODULE__, key}, nil) do
        types = [fun.(vars)] |> Nx.Defn.Composite.flatten_list() |> Enum.map(& &1.type)
        widths = case what.result do
          {:vector, head?, t, _} -> List.duplicate(Memory.bytes(t), if(head?, do: 2, else: 1))
          {:value, _} -> Enum.map(types, fn {_, b} -> div(b, 8) end)
        end
        if Enum.map(types, fn {_, b} -> div(b, 8) end) != widths, do: raise(ArgumentError, "#{name} gives #{inspect(types)}, and its circuit another width: Nx.as_type")
        :persistent_term.put({__MODULE__, key}, types)
        types
      end
    end
  end
end
