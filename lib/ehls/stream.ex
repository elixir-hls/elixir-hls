defmodule EHLS.Stream do
  @moduledoc """
  The functions an instance joins with the pipe, named and taking their arguments as Elixir's `Stream` does.

  In a `definstance` (and in a stream function, a function taking `stream(t)`) they are written without the module,
  `x |> map(&f/1)`, or with it, `x |> EHLS.Stream.map(&f/1)`; there each places its function where the instance runs, as
  a circuit in the FPGA or on the CPU. Called as functions, on a list or any enumerable, they give what the instance
  gives: the same as `Stream`'s, lazily. So a pipe can be tried in `iex` or `mix test` as it is written:

  ```elixir
  [1, 2, 3] |> EHLS.Stream.map(&MyApp.twice/1) |> Enum.to_list()     # [2, 4, 6]
  ```

  The last argument, `opts`, says how the function is placed and is not `Stream`'s: `on: :cpu | :fpga` (where it runs,
  `EHLS.Pipeline`, "Placement"). Called as functions they are checked and do nothing else.

  What an instance joins besides these has no counterpart in `Stream`: the topics, `EHLS.PubSub.broadcast(topic)` and
  `EHLS.PubSub.subscribe(topic)` (`EHLS.PubSub`); one state for several lines (`EHLS.Agent`); `ticks`, `hold` and the
  devices (`EHLS.Pipeline`).
  """

  @placement [:on]

  @doc """
  Each element through `f`, as `Stream.map/2`.

  `f` is a function of the element, `&f/1`, or of several arguments with the element as one of them and each other an
  integer or a level, `&scale(&1, gain_hw(:value))` (`EHLS.Pipeline`, "Instances of levels").
  """
  def map(enum, f, opts \\ []) when is_function(f, 1) do
    check!(opts, @placement)
    Stream.map(enum, f)
  end

  @doc """
  The elements for which `f` is true, as `Stream.filter/2`.

  A function may give an integer: 0 is false, as `false` and `nil` are.
  """
  def filter(enum, f, opts \\ []) when is_function(f, 1) do
    check!(opts, @placement)
    Stream.filter(enum, &(f.(&1) not in [0, false, nil]))
  end

  @doc """
  Each element through `f` with a state, from `acc`, as `Stream.transform/3`.

  `f` is a function of the element and the state, `&f/2`, returning `{outputs, next_state}`, the outputs a list, as `Stream.transform/3`'s:
  `{[y], s}`, `{[], s}` for none, both of the type `{[t], state}`, and `{[a, b], s}` of `{list(t, n), state}`, up to n. Placed, the state is the circuit's, from `acc` (written with literals), and nothing outside `f` reads it: what the CPU
  reads is an output, `|> hold(:level)`. The compiler keeps a large tuple of it in block RAM, the rest in registers; `block_ram/1`
  and `registers/1` in `acc` say it by hand.

  A tuple in the state is read with `elem`, and the next state is what `put_elem` gives, or the tuple as it was; an `if` may choose between them:

  ```elixir
  @spec delay(s16, {u2, tuple(s16, 4)}) :: {[s16], {u2, tuple(s16, 4)}}
  def delay(x, {pos, hist}) do
    {[elem(hist, pos)], {pos + 1 &&& 3, put_elem(hist, pos, x)}}      # the value of four elements before
  end

  xs |> transform({0, {0, 0, 0, 0}}, &delay/2)                      # [1, 2, 3, 4, 5, 6] gives [0, 0, 0, 0, 1, 2]
  ```

  A block RAM is read and written one place a clock, which can make it slower than registers. To read and write several values at once, make the elements
  tuples: with `tuple(tuple(s16, 16), 256)`, 16 values move in a clock. When a large tuple cannot go into block RAM, `mix ehls.compile` says why; the
  conditions are in the documentation of `EHLS`. To give a function just the last n elements, no state is needed: `chunk_every(n, k, :discard) |> map(&f/1)`.
  """
  def transform(enum, acc, f, opts \\ []) when is_function(f, 2) do
    EHLS.Placement.gone!(opts, "transform(acc, f, ...)")
    check!(opts, @placement)

    Stream.transform(enum, acc, f)
  end

  @doc """
  A tuple of a `transform`'s initial state, kept in the FPGA's block RAM whatever its size: `transform({0, block_ram(Tuple.duplicate(0, 32))}, &f/2)`.

  The value itself, so on the CPU nothing changes. Where the compiler does not choose block RAM by itself: a small tuple, to save registers
  (a memory gives at most one element a clock, so an element of the stream may take more clocks).

      iex> EHLS.Stream.block_ram({0, 0})
      {0, 0}
  """
  def block_ram(tuple) when is_tuple(tuple), do: tuple

  @doc """
  A tuple of a `transform`'s initial state, kept in registers whatever its size, all its elements within reach in one clock.

      iex> EHLS.Stream.registers({0, 0})
      {0, 0}
  """
  def registers(tuple) when is_tuple(tuple), do: tuple

  @doc """
  One element of each, together, through `f`, as `Stream.zip_with/3`.

  `f` is a function of two arguments. In a pipe the first stream comes from the pipe, `a |> zip_with(b, &f/2)`. For more
  than two streams, `zip_with/2`.
  """
  def zip_with(a, b, f, opts \\ []) when is_function(f, 2) do
    check!(opts, @placement)
    Stream.zip_with(a, b, f)
  end

  @doc """
  One element of each of the streams, together, through `f`, as `Stream.zip_with/2`: `f` takes a list of them.

      iex> EHLS.Stream.zip_with([[1, 2], [3, 4], [5, 6]], fn [x, y, z] -> x * y + z end) |> Enum.to_list()
      [8, 14]

  Placed, `f` is the call of a function with those elements, each of them once, in any order:
  `zip_with([xs, bias, ys], fn [x, b, y] -> product(x, b, y) end)`.
  """
  def zip_with(enums, f) when is_list(enums) and is_function(f, 1), do: Stream.zip_with(enums, f)

  @doc """
  A stream of tuples as a tuple of lists, as `Enum.unzip/1`, of any size.

      iex> EHLS.Stream.unzip([{1, 2, 3}, {4, 5, 6}])
      {[1, 4], [2, 5], [3, 6]}

  Placed, it is written after a function of `EHLS.Nx` with several results, each then a stream:
  `{ys, last} = xs |> map(&Calc.f/1) |> unzip()`. Called as a function it takes every element at once; of none it gives
  `{[], []}`.
  """
  def unzip(enum) do
    case Enum.to_list(enum) do
      [] -> {[], []}
      [first | _] = all -> List.to_tuple(for i <- 0..(tuple_size(first) - 1)//1, do: Enum.map(all, &elem(&1, i)))
    end
  end

  @doc """
  Chunks of `count` elements, a new one every `step`, through the function that follows, as
  `Stream.chunk_every/4` with `:discard`, each chunk a tuple: a value of a fixed size, as a circuit has them (a circuit
  has no lists).

  Placed, it is followed by `map(&f/1)`, `f` a function of a chunk, `@spec f(tuple(t, count)) :: r`, reading
  `elem(w, i)` (0 the oldest): `x |> chunk_every(32, 4, :discard) |> map(&fir/1)` is an FIR filter computed for
  every fourth element, one kernel with a ring buffer of the last 32 and its arithmetic used in turn. The first chunk
  is out once `count` elements have come; a chunk shorter than `count` is never out, so `:discard` is written, as in
  Elixir it says the same. A step over the count leaves out the elements between the chunks.
  """
  def chunk_every(enum, count, step, :discard) when is_integer(count) and is_integer(step) and count >= 1 and step >= 1 do
    enum |> Stream.chunk_every(count, step, :discard) |> Stream.map(&List.to_tuple/1)
  end

  @doc """
  The stream in parts of `count` elements, each a list, as `Stream.chunk_every(enum, count, count, :discard)`: for a function of
  lists, or `write/3`, a list to each range.

      iex> [1, 2, 3, 4, 5] |> EHLS.Stream.chunk_every(2) |> Enum.to_list()
      [[1, 2], [3, 4]]

  A stream goes on, and only whole parts come out of it. Placed, in the FPGA or on the CPU, what is over at the end of a call begins
  the next call's first part:

      @spec cut(stream(u8)) :: stream(u16)
      definstance cut(xs), do: xs |> chunk_every(3) |> map(&total/1)

      cut([1, 2, 3, 4, 5])      # [6]
      cut([10, 20, 30])         # [19], 4 + 5 + 10

  The elements go on as they come, nothing keeps them. (Of a list, which has an end, `Enum.chunk_every/2` in a function of lists gives
  the shorter last part too.)
  """
  def chunk_every(enum, count) when is_integer(count) and count >= 1, do: Stream.chunk_every(enum, count, count, :discard)

  @doc """
  The elements of each list, one list after the other, as `Stream.concat/1`.

  Placed, it follows a function that gives a list, a `def` with `:: list(t)` in its `@spec` (`docs/syntax_and_rules.md`, "Lists"):
  `xs |> map(&f/1) |> concat()`.
  """
  def concat(enum), do: Stream.concat(enum)

  @doc """
  Takes every element and gives nothing on, as `Stream.run/1`: the end of a pipe kept for what its functions do, their
  events or an agent's state. Returns `:ok`.
  """
  def run(enum, opts \\ []) do
    check!(opts, [])
    Stream.run(enum)
  end

  defp check!(opts, keys) do
    unless is_list(opts) and Keyword.keyword?(opts), do: raise(ArgumentError, "options are a keyword list, got #{inspect(opts)}")

    case Keyword.keys(opts) -- keys do
      [] -> :ok
      other -> raise ArgumentError, "unknown option(s) #{inspect(other)}: #{inspect(keys)}"
    end
  end
end
