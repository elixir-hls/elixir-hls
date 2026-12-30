defmodule FiniteListAccumulator do
  # functions of finite lists that reduce the parts of one into a list (EHLS.FiniteList)
  use EHLS

  @spec weigh(u8, s16, u3, s40) :: s40
  def weigh(p, x, down, acc), do: signed(acc + Bitwise.bsr(p * x, down), 40)
  @spec total({u8, u3}, u16) :: u16
  def total({p, _}, acc), do: unsigned(acc + p, 16)
  @spec share(s40, u16) :: s32
  def share(acc, all), do: signed(Bitwise.bsr(acc * all, 9), 32)

  # the parts' size a value; a reduction of the weights in the same pass, used after the sums
  @spec average(list(s16), list({u8, u3}), u4) :: list(s32)
  def average(values, weights, size) do
    all = Enum.reduce(weights, 1, &total/2)

    values
    |> Enum.chunk_every(size)
    |> Enum.zip_reduce(weights, List.duplicate(0, size), fn value, {p, down}, sums ->
      Enum.zip_with(value, sums, &weigh(p, &1, down, &2))
    end)
    |> Enum.map(&share(&1, all))
  end

  # the size a number, the arguments the other way round, no Enum.map after, an accumulator that does not begin with 0
  @spec mixed(list(s8), list({s16, s16})) :: list(s32)
  def mixed(signs, xs) do
    Enum.zip_reduce(signs, Enum.chunk_every(xs, 5), List.duplicate(-7, 5), fn sign, part, acc ->
      twice = sign * 2
      Enum.zip_with(acc, part, fn sum, {a, b} -> signed(sum + a * twice - b, 32) end)
    end)
  end

  # places of one bit's choice: each element finds its place still to be written
  @spec narrow(list(s16), list(s16), u1) :: list(s40)
  def narrow(xs, ys, size) do
    xs |> Enum.chunk_every(size) |> Enum.zip_reduce(ys, List.duplicate(3, size), fn x, y, acc -> Enum.zip_with(x, acc, &signed(&2 * 3 - &1 * y, 40)) end)
  end

  # with a value more, what the reductions and the accumulator begin with; a reduction of the list in parts, of its last part's
  # elements beyond the other list too
  @spec most(s16, s16) :: s16
  def most(x, acc), do: max(x, acc)
  @spec plus(s16, s24, s8) :: s24
  def plus(x, acc, y), do: signed(acc + x - y, 24)
  @spec from(s8, list(s16), u5, list(s8)) :: list(s26)
  def from(low, xs, size, ys) do
    floor = low - 1
    top = Enum.reduce(xs, floor, &most/2)
    xs
    |> Enum.chunk_every(size)
    |> Enum.zip_reduce(ys, List.duplicate(low, size), fn part, y, acc -> Enum.zip_with(part, acc, &plus(&1, &2, y)) end)
    |> Enum.map(fn sum -> sum + top + low end)
  end

  @spec averages(stream(list(s16)), stream(list({u8, u3})), stream(u4)) :: stream(s32)
  definstance averages(values, weights, sizes), do: zip_with([values, weights, sizes], fn [value, weight, size] -> average(value, weight, size) end) |> concat()
  @spec mixes(stream(list(s8)), stream(list({s16, s16}))) :: stream(s32)
  definstance mixes(signs, xs), do: zip_with(signs, xs, &mixed/2) |> concat()
  @spec narrows(stream(list(s16)), stream(list(s16)), stream(u1)) :: stream(s40)
  definstance narrows(xs, ys, sizes), do: zip_with([xs, ys, sizes], fn [x, y, size] -> narrow(x, y, size) end) |> concat()
  @spec froms(stream(s8), stream(list(s16)), stream(u5), stream(list(s8))) :: stream(s26)
  definstance froms(lows, xs, sizes, ys), do: zip_with([lows, xs, sizes, ys], fn [low, x, size, y] -> from(low, x, size, y) end) |> concat()
end
