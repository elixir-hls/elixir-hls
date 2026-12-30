defmodule FiniteListBeside do
  use EHLS

  # two lists in step and a value for them; the result has no other bounds than its type
  @spec gated(s16, s16, s8) :: s40
  def gated(g, u, by), do: Bitwise.bsl(g * u, Bitwise.band(by, 7)) + by
  @spec gates(list(s16), list(s16), s8) :: list(s40)
  def gates(gs, us, by), do: Enum.zip_with(gs, us, &gated(&1, &2, by))

  # one list, the value first; a list for a list
  @spec shifted(u4, list(s16)) :: list(s17)
  def shifted(by, xs), do: Enum.map(xs, fn x -> Bitwise.bsr(x, by) + 1 end)

  # a reduction that begins with the value, and one that ends with it
  @spec add(s16, s32) :: s32
  def add(x, acc), do: x + acc
  @spec total(list(s16), {s16, u1}) :: s33
  def total(xs, start) do
    {from, twice} = start
    Enum.reduce(xs, from * 2, &add/2) + twice
  end

  # its parts: each begins with it
  @spec parts(list(s16), s16) :: list(s32)
  def parts(xs, from), do: xs |> Enum.chunk_every(4) |> Enum.map(fn part -> Enum.reduce(part, from, &add/2) end)

  # with a list gone through twice: for the first pass and the second, by a name of its own
  @spec most(s16, s17) :: s17
  def most(x, acc), do: max(x, acc)
  @spec leveled(list(s16, 8), s8, u2) :: list(s20)
  def leveled(xs, floor, by) do
    low = floor - 1
    top = Enum.reduce(xs, low, &most/2)
    [top + by | Enum.map(xs, fn x -> top - x + floor end)]
  end

  # with a list kept
  @spec dot(s16, {s8, u8}, s32) :: s32
  def dot(x, {a, b}, acc), do: acc + x * a - b
  @spec product(list(s16), s8, list({s8, u8}, 8)) :: list(s34)
  def product(xs, bias, ys), do: xs |> Enum.chunk_every(length(ys)) |> Enum.map(fn part -> Enum.zip_reduce(part, ys, bias, &dot/3) + bias end)

  @spec gate(stream(list(s16)), stream(list(s16)), stream(s8)) :: stream(s40)
  definstance gate(gs, us, by), do: zip_with([gs, us, by], fn [a, b, c] -> gates(a, b, c) end) |> concat()
  @spec shift(stream(u4), stream(list(s16))) :: stream(s17)
  definstance shift(by, xs), do: zip_with(by, xs, &shifted/2) |> concat()
  @spec totals(stream(list(s16)), stream({s16, u1})) :: stream(s33)
  definstance totals(xs, from), do: xs |> zip_with(from, &total/2)
  @spec all_parts(stream(list(s16)), stream(s16)) :: stream(s32)
  definstance all_parts(xs, from), do: zip_with(xs, from, &parts/2) |> concat()
  @spec levels(stream(list(s16, 8)), stream(s8), stream(u2)) :: stream(s20)
  definstance levels(xs, floor, by), do: zip_with([xs, floor, by], fn [x, floor, by] -> leveled(x, floor, by) end) |> concat()
  @spec products(stream(list(s16)), stream(s8), stream(list({s8, u8}, 8))) :: stream(s34)
  definstance products(xs, bias, ys), do: zip_with([xs, bias, ys], fn [x, b, y] -> product(x, b, y) end) |> concat()
end
