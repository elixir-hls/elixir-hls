defmodule FiniteListCases do
  # functions of finite lists (EHLS.FiniteList): mix ehls.compile checks each one's kernel, test/finite_list_test.exs the
  # functions made of them against these
  use EHLS

  @spec dot(tuple(s8, 4), tuple(s16, 4), s40) :: s40
  def dot(w, x, acc), do: Enum.reduce(0..3, acc, fn i, acc -> acc + elem(w, i) * elem(x, i) end)

  # a matrix, its rows one after the other, times a vector
  @spec product(list(tuple(s16, 4), 8), list(tuple(s8, 4))) :: list(s40)
  def product(x, weights) do
    weights
    |> Enum.chunk_every(length(x))
    |> Enum.map(fn row -> Enum.zip_reduce(row, x, 0, &dot/3) end)
  end

  @spec square(s16, u40) :: u40
  def square(x, acc), do: acc + x * x

  @spec energy(list(s16)) :: u40
  def energy(xs), do: Enum.reduce(xs, 0, &square/2)

  @spec twice(s16) :: s17
  def twice(x), do: x * 2

  @spec twices(list(s16)) :: list(s17)
  def twices(xs), do: Enum.map(xs, &twice/1)

  # parts of three, the last one shorter; the reduction within an expression, functions written in place
  @spec sums(list(u8)) :: list(u12)
  def sums(xs), do: xs |> Enum.chunk_every(3) |> Enum.map(fn part -> Enum.reduce(part, 1, &add/2) + 1 end)

  @spec add(u8, u12) :: u12
  def add(x, acc), do: x + acc

  # the shorter one ends it, the one kept not a power of two long
  @spec inner(list(s8), list(s8, 5)) :: s32
  def inner(a, b), do: Enum.zip_reduce(a, b, 7, fn x, y, acc -> acc + x * y end)

  # several values together
  @spec range(s16, {s16, s16}) :: {s16, s16}
  def range(x, {low, high}), do: {if(x < low, do: x, else: low), if(x > high, do: x, else: high)}

  @spec ranges(list(s16)) :: {s16, s16}
  def ranges(xs), do: Enum.reduce(xs, {0, 0}, &range/2)

  # the kept list's length in the calculation
  @spec scaled(list(u8, 4), list(u8)) :: list(u12)
  def scaled(gains, xs), do: Enum.map(xs, fn x -> x + length(gains) end)

  # and where the accumulator begins; the parts longer than the list kept
  @spec offsets(list(u8), list(u8, 3)) :: list(u20)
  def offsets(xs, k), do: xs |> Enum.chunk_every(5) |> Enum.map(fn part -> Enum.zip_reduce(part, k, length(k), fn x, y, acc -> acc + x * y end) end)

  # just as wide as four elements need
  @spec tight(u8, u10) :: u10
  def tight(x, acc), do: x + acc

  @spec short(list(u8, 4)) :: u10
  def short(xs), do: Enum.reduce(xs, 0, &tight/2)

  @spec matrix(stream(list(tuple(s16, 4), 8)), stream(list(tuple(s8, 4)))) :: stream(s40)
  definstance matrix(xs, weights), do: zip_with(xs, weights, &product/2) |> concat()
  @spec energies(stream(list(s16))) :: stream(u40)
  definstance energies(xs), do: xs |> map(&energy/1)
  @spec doubled(stream(list(s16))) :: stream(s17)
  definstance doubled(xs), do: xs |> map(&twices/1) |> concat()
  @spec doubled_energy(stream(list(s16))) :: stream(u40)
  definstance doubled_energy(xs), do: xs |> map(&twices/1) |> map(&wide_energy/1)
  @spec summed(stream(list(u8))) :: stream(u12)
  definstance summed(xs), do: xs |> map(&sums/1) |> concat()
  @spec inners(stream(list(s8)), stream(list(s8, 5))) :: stream(s32)
  definstance inners(a, b), do: zip_with(a, b, &inner/2)
  @spec all_ranges(stream(list(s16))) :: stream({s16, s16})
  definstance all_ranges(xs), do: xs |> map(&ranges/1)
  @spec scales(stream(list(u8, 4)), stream(list(u8))) :: stream(u12)
  definstance scales(gains, xs), do: gains |> zip_with(xs, &scaled/2) |> concat()

  @spec shorts(stream(list(u8, 4))) :: stream(u10)
  definstance shorts(xs), do: xs |> map(&short/1)
  @spec offset(stream(list(u8)), stream(list(u8, 3))) :: stream(u20)
  definstance offset(xs, k), do: zip_with(xs, k, &offsets/2) |> concat()

  @spec wide_square(s17, u40) :: u40
  def wide_square(x, acc), do: acc + x * x

  @spec wide_energy(list(s17)) :: u40
  def wide_energy(xs), do: Enum.reduce(xs, 0, &wide_square/2)
end
