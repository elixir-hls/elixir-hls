# a matrix by a vector with Nx, read from MLIR (EHLS.NxMLIR), and the circuits.
# (from what is saved, also where mix ehls.sim compiles this file, in a process of its own)
EHLS.SavedMLIR.use!()

# (the same calculations twice: one vector at a time, and several by the same weights, as nx_tune.exs says)
for module <- [NxMatrix, NxMatrices] do
  defmodule module do
    use EHLS.Nx, through: :mlir, tune: Path.join(__DIR__, "nx_tune.exs")
    defnp wide(x), do: Nx.as_type(x, :s64)
    defnp bits(x), do: 64 - Nx.count_leading_zeros(wide(x))

    # the sums alone
    @spec product(tensor(s8, {64, 128}), tensor(s16, {128})) :: tensor(s40, {64})
    defn product(weights, x), do: Nx.dot(wide(weights), wide(x))

    # each row with its scale, all shifted by what the largest needs, exponents beside; x not the second argument
    @spec project(tensor(s8, {64, 32}), {s16, tensor(u16, {64})}, {s16, tensor(s16, {32})}) :: {s16, tensor(s16, {64})}
    defn project(weights, {scale_exp, scales}, {exp, xs}) do
      y = (Nx.dot(wide(weights), wide(xs)) * wide(scales)) >>> 8
      by = Nx.max(bits(Nx.reduce_max(Nx.abs(y))) - 15, 0)
      y = Nx.select(by == 0, y, ((y >>> Nx.max(by - 1, 0)) + 1) >>> 1)
      {Nx.as_type(wide(exp) + wide(scale_exp) - by, :s16), y |> Nx.clip(-32_768, 32_767) |> Nx.as_type(:s16)}
    end

    # as many rows as columns, nothing besides
    @spec step(tensor(s8, {32, 32}), tensor(s16, {32})) :: tensor(s16, {32})
    defn step(w, x), do: (Nx.dot(wide(w), wide(x)) >>> 7) |> Nx.clip(-32_768, 32_767) |> Nx.as_type(:s16)

    # a value of all the sums
    @spec total(tensor(s8, {32, 32}), tensor(s16, {32})) :: s64
    defn total(w, x), do: Nx.sum(Nx.dot(wide(w), wide(x)))
  end
end

# weights of 4 bits, each 8 of a row with a scale: as they are kept
defmodule NxBlocks do
  use EHLS.Nx, through: :mlir, tune: Path.join(__DIR__, "nx_tune.exs")
  defnp wide(x), do: Nx.as_type(x, :s64)
  defnp bits(x), do: 64 - Nx.count_leading_zeros(wide(x))

  # the sum of a block times its scale; an exponent beside the scales
  @spec blocks(tensor(s4, {32, 4, 8}), {s16, tensor(s16, {32, 4})}, {s16, tensor(s16, {32})}) :: {s16, tensor(s16, {32})}
  defn blocks(weights, {scale_exp, scales}, {exp, xs}) do
    {_, blocks, block} = Nx.shape(weights)
    y = Nx.sum(Nx.sum(wide(weights) * Nx.reshape(wide(xs), {1, blocks, block}), axes: [2]) * wide(scales), axes: [1])
    by = Nx.max(bits(Nx.reduce_max(Nx.abs(y))) - 15, 0)
    {Nx.as_type(wide(exp) + wide(scale_exp) + by, :s16), Nx.as_type(y >>> by, :s16)}
  end

  # each weight times its scale: the same circuit, the sums alone
  @spec weighed(tensor(s4, {32, 4, 8}), tensor(u16, {32, 4}), tensor(s16, {32})) :: tensor(s40, {32})
  defn weighed(weights, scales, xs) do
    {_, blocks, block} = Nx.shape(weights)
    Nx.sum(wide(weights) * Nx.new_axis(wide(scales), 2) * Nx.reshape(wide(xs), {blocks, block}), axes: [1, 2])
  end
end

# values after a vector, each a stream of its own; and the place of the largest element
defmodule NxPlaces do
  use EHLS.Nx, through: :mlir, tune: Path.join(__DIR__, "nx_tune.exs")
  defnp wide(x), do: Nx.as_type(x, :s64)
  defnp bits(x), do: 64 - Nx.count_leading_zeros(wide(x))

  @spec next(tensor(s8, {32, 32}), {s16, tensor(s16, {32})}) :: {s16, tensor(s16, {32}), u16, s40}
  defn next(weights, {exp, xs}) do
    y = Nx.dot(wide(weights), wide(xs))
    by = Nx.max(bits(Nx.reduce_max(Nx.abs(y))) - 15, 0)
    {Nx.as_type(exp + by, :s16), Nx.as_type(y >>> by, :s16), Nx.argmax(y), Nx.reduce_max(y)}
  end

  # one element a clock, the last one of equal ones; and with a number of its own
  @spec last(tensor(s16, {256})) :: {u8, s32}
  defn last(x), do: {Nx.argmax(x, tie_break: :high), Nx.sum(wide(x) * Nx.iota(Nx.shape(x)))}

  @spec up(tensor(s16, {256}), s16) :: {tensor(s17, {256}), u8}
  defn up(x, by), do: {wide(x) + by, Nx.argmax(x)}

  # places in types too narrow for them, and in what the largest is looked for
  @spec around(tensor(s16, {256})) :: {s40, s40, u8}
  defn around(x) do
    at = Nx.iota(Nx.shape(x), type: :s64)
    {Nx.sum(wide(x) * wide(Nx.iota(Nx.shape(x), type: :s8))), Nx.sum(wide(x) * wide(Nx.as_type(at + 100, :s8)) + Nx.as_type(at, :s32)), Nx.argmax(wide(x) * 4 + at)}
  end

  # past the largest number of its type, as Nx does; in one without a sign not
  @spec square(tensor(u16, {256})) :: {tensor(s40, {256}), u8}
  defn square(x) do
    y = Nx.as_type(x, :s32) * Nx.as_type(x, :s32)
    {y, Nx.argmax(y)}
  end

  @spec counted(tensor(u8, {32, 256}), {s16, tensor(u16, {256})}) :: tensor(u32, {32})
  defn counted(weights, {_exp, xs}), do: Nx.dot(Nx.as_type(weights, :u32), Nx.as_type(xs, :u32))
end

defmodule NxMatrixCases do
  use EHLS
  @type s16x16 :: {s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16}
  @type s16x32 :: {s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16}
  @type s16x4 :: {s16, s16, s16, s16}
  @type s16x8 :: {s16, s16, s16, s16, s16, s16, s16, s16}
  @type s8x16 :: {s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8}
  @type s8x32 :: {s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8}
  @type s8x8 :: {s8, s8, s8, s8, s8, s8, s8, s8}
  @type u16x4 :: {u16, u16, u16, u16}

  @spec products(stream(list(s8x32)), stream(list(s16x32, 4))) :: stream(s40)
  definstance products(weights, xs), do: zip_with(weights, xs, &NxMatrix.product/2) |> concat()
  @spec projects(stream(list({s8x8, s8x8, s8x8, s8x8})), stream(s16), stream(list(u16x4, 16)), stream(s16), stream(list(s16x8, 4))) :: stream(s16x4)
  definstance projects(weights, scale_exps, scales, exps, xs), do: zip_with([weights, scale_exps, scales, exps, xs], fn [weight, scale_exp, scale, exp, x] -> NxMatrix.project(weight, {scale_exp, scale}, {exp, x}) end) |> concat()
  @spec steps(stream(list({s8x8, s8x8})), stream(list(s16x8, 4))) :: stream({s16, s16})
  definstance steps(weights, xs), do: zip_with(weights, xs, &NxMatrix.step/2) |> concat()
  @spec totals(stream(list({s8x16, s8x16})), stream(list(s16x16, 2))) :: stream(s64)
  definstance totals(weights, xs), do: zip_with(weights, xs, &NxMatrix.total/2)
end

# several vectors x at a time, each with its exponent
defmodule NxMatricesCases do
  use EHLS
  @type s16x16 :: {s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16}
  @type s16x32 :: {s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16}
  @type s16x4 :: {s16, s16, s16, s16}
  @type s16x8 :: {s16, s16, s16, s16, s16, s16, s16, s16}
  @type s40x4 :: {s40, s40, s40, s40}
  @type s8x16 :: {s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8}
  @type s8x32 :: {s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8}
  @type s8x8 :: {s8, s8, s8, s8, s8, s8, s8, s8}
  @type u16x4 :: {u16, u16, u16, u16}

  @spec products_4(stream(list(s8x32)), stream(list({s16x32, s16x32, s16x32, s16x32}, 4))) :: stream(s40x4)
  definstance products_4(weights, xs), do: zip_with(weights, xs, &NxMatrices.product/2) |> concat()
  @spec projects_4(stream(list({s8x8, s8x8, s8x8, s8x8})), stream(s16), stream(list(u16x4, 16)), stream(s16x4), stream(list({s16x8, s16x8, s16x8, s16x8}, 4))) :: stream({s16x4, s16x4, s16x4, s16x4})
  definstance projects_4(weights, scale_exps, scales, exps, xs), do: zip_with([weights, scale_exps, scales, exps, xs], fn [weight, scale_exp, scale, exp, x] -> NxMatrices.project(weight, {scale_exp, scale}, {exp, x}) end) |> concat()
  @spec steps_3(stream(list({s8x8, s8x8})), stream(list({s16x8, s16x8, s16x8}, 4))) :: stream({{s16, s16}, {s16, s16}, {s16, s16}})
  definstance steps_3(weights, xs), do: zip_with(weights, xs, &NxMatrices.step/2) |> concat()
  @spec totals_2(stream(list({s8x16, s8x16})), stream(list({s16x16, s16x16}, 2))) :: stream({s64, s64})
  definstance totals_2(weights, xs), do: zip_with(weights, xs, &NxMatrices.total/2)
end

defmodule NxBlocksCases do
  use EHLS
  @type s16x4 :: {s16, s16, s16, s16}
  @type s16x8 :: {s16, s16, s16, s16, s16, s16, s16, s16}
  @type s4x8 :: {s4, s4, s4, s4, s4, s4, s4, s4}

  @spec blocks(stream(list({s4x8, s4x8, s4x8, s4x8})), stream(s16), stream(list(s16x4)), stream({s16, s16}), stream(list({s16x8, s16x8}, 4))) :: stream({s16x4, s16x4})
  definstance blocks(weights, scale_exps, scales, exps, xs), do: zip_with([weights, scale_exps, scales, exps, xs], fn [weight, scale_exp, scale, exp, x] -> NxBlocks.blocks(weight, {scale_exp, scale}, {exp, x}) end) |> concat()
  @spec weigheds(stream(list(s4x8)), stream(list(u16)), stream(list(s16x8, 4))) :: stream(s40)
  definstance weigheds(weights, scales, xs), do: zip_with([weights, scales, xs], fn [weight, scale, x] -> NxBlocks.weighed(weight, scale, x) end) |> concat()

  # (weights and scales of one stream, as a read gives them)
  @spec parted(stream(list(word)), stream(list(s16x8, 4))) :: stream(s40)
  definstance parted(both, xs) do
    words = both |> map(&words/1)
    zip_with([map(words, &weights/1), map(words, &scales/1), xs], fn [weight, scale, x] -> NxBlocks.weighed(weight, scale, x) end) |> concat()
  end

  @type word :: {{s4, s4, s4, s4, s4, s4, s4, s4}, u16}
  @spec words(list(word)) :: list(word)
  def words(words), do: Enum.map(words, & &1)
  @spec weights(list(word)) :: list({s4, s4, s4, s4, s4, s4, s4, s4})
  def weights(words), do: Enum.map(words, &elem(&1, 0))
  @spec scales(list(word)) :: list(u16)
  def scales(words), do: Enum.map(words, &elem(&1, 1))
end

defmodule NxPlacesCases do
  use EHLS
  @type s16x16 :: {s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16, s16}
  @type s8x16 :: {s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8, s8}

  @spec nexts(stream(list({s8x16, s8x16})), stream({s16, s16}), stream(list({s16x16, s16x16}, 2))) :: stream({pair, {{u16, u16}, {s40, s40}}})
  definstance nexts(weights, exps, xs) do
    {ys, at, most} = zip_with([weights, exps, xs], fn [weight, exp, x] -> NxPlaces.next(weight, {exp, x}) end) |> unzip()
    zip_with(ys |> map(&first/1), zip_with(at, most, &both/2), &all/2)
  end

  @type pair :: {{s16, s16}, {s16, s16}}
  @spec first(list(pair)) :: pair
  def first(ys), do: Enum.reduce(ys, {{0, 0}, {0, 0}}, &added/2)
  @spec added(pair, pair) :: pair
  def added({{a, b}, {c, d}}, {{e, f}, {g, h}}), do: {{signed(a + e, 16), signed(b + f, 16)}, {signed(c + g, 16), signed(d + h, 16)}}
  @spec both({u16, u16}, {s40, s40}) :: {{u16, u16}, {s40, s40}}
  def both(at, most), do: {at, most}
  @spec all(pair, {{u16, u16}, {s40, s40}}) :: {pair, {{u16, u16}, {s40, s40}}}
  def all(sums, largest), do: {sums, largest}

  @spec lasts(stream(list(s16, 256))) :: stream({u8, s32})
  definstance lasts(xs), do: xs |> map(&NxPlaces.last/1)
  @spec arounds(stream(list(s16, 256))) :: stream({s40, s40, u8})
  definstance arounds(xs), do: xs |> map(&NxPlaces.around/1)

  @spec squares(stream(list(u16, 256))) :: stream(s41)
  definstance squares(xs) do
    {ys, _at} = xs |> map(&NxPlaces.square/1) |> unzip()
    ys |> map(&negatives/1) |> concat()
  end

  @spec negatives(list(s40)) :: list(s41)
  def negatives(ys), do: Enum.map(ys, &(-&1))

  # (`_`: what is not used)
  @spec ups(stream(list(s16, 256)), stream(s16)) :: stream(s18)
  definstance ups(xs, bys) do
    {ys, _at} = zip_with(xs, bys, &NxPlaces.up/2) |> unzip()
    ys |> map(&negative/1) |> concat()
  end

  @spec negative(list(s17)) :: list(s18)
  def negative(ys), do: Enum.map(ys, &(-&1))
end
