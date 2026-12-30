defmodule WideStateCases do
  # A memory of tuples and values of the state over 32 bits (#296): a matrix's row times a vector, as it is written
  use EHLS

  # eight products a clock; the vector's words come first, then the matrix's
  @spec row({u1, tuple(s16, 8)}, {u5, s40, tuple(tuple(s16, 8), 32)}, u5) :: {list(s40, 1), {u5, s40, tuple(tuple(s16, 8), 32)}}
  def row({load, ws}, {pos, acc, xs}, last) do
    x = elem(xs, pos)
    total = signed(acc + Enum.reduce(0..7, 0, fn i, sum -> sum + elem(ws, i) * elem(x, i) end), 40)
    next = pos + 1 &&& 31

    if load == 1,
      do: {[], {next, 0, put_elem(xs, pos, ws)}},
      else: {if(pos == last, do: [total], else: []), {if(pos == last, do: 0, else: next), if(pos == last, do: 0, else: total), xs}}
  end

  # an element of tuples in a tuple, of several types; the state the memory alone but for a wide count
  @spec nested({u4, {s8, {u12, s33}}}, {u60, tuple({s8, {u12, s33}}, 16)}) :: {[{s8, u12, s33, u60}], {u60, tuple({s8, {u12, s33}}, 16)}}
  def nested({i, new}, {count, kept}) do
    {a, {b, c}} = elem(kept, i)
    {[{a, b, c, count}], {unsigned(count + 0x1_0000_0001, 60), put_elem(kept, i, new)}}
  end

  # no memory: two sums over 32 bits, one from a value that is not zero
  @spec sums(s32, {s48, u40}) :: {[s48], {s48, u40}}
  def sums(x, {s, n}) do
    s = signed(s + x * 3, 48)
    {[s], {s, n + 5 &&& 0xFF_FFFF_FFFF}}
  end

  # read by its name on the CPU: the values up to 32 bits
  @spec pairs({u3, s16, s16}, {u16, tuple({s16, s16}, 8)}) :: {[s17], {u16, tuple({s16, s16}, 8)}}
  def pairs({i, a, b}, {n, last}) do
    {c, d} = elem(last, i)
    {[c + d], {n + 1 &&& 0xFFFF, put_elem(last, i, {a, b})}}
  end

  # the state a tuple of a memory alone (#297), and functions of the names a memory's own accesses once had (#306)
  @spec counted(u4, {tuple(u16, 16)}) :: {[u16], {tuple(u16, 16)}}
  def counted(x, {counts}) do
    n = write(read(elem(counts, x), 1), x, 0)
    {[n], {put_elem(counts, x, n)}}
  end

  @spec read(u16, u2) :: u16
  def read(n, by), do: n + by &&& 0xFFFF
  @spec write(u16, u4, u1) :: u16
  def write(n, x, more), do: Bitwise.bxor(n, x) + more &&& 0xFFFF

  @spec counts(stream(u4)) :: stream(u16)
  definstance counts(xs), do: xs |> transform({block_ram(Tuple.duplicate(0, 16))}, &counted/2)
  @spec rows(stream({u1, tuple(s16, 8)})) :: stream(s40)
  definstance rows(xs), do: xs |> transform({0, 0, block_ram(Tuple.duplicate(Tuple.duplicate(0, 8), 32))}, &row(&1, &2, 19))
  @spec nest(stream({u4, {s8, {u12, s33}}})) :: stream({s8, u12, s33, u60})
  definstance nest(xs), do: xs |> transform({7, block_ram(Tuple.duplicate({0, {0, 0}}, 16))}, &nested/2)
  @spec summed(stream(s32)) :: stream(s48)
  definstance summed(xs), do: xs |> transform({-3_000_000_000, 0xFF_0000_0000}, &sums/2)
  @spec paired(stream({u3, s16, s16})) :: stream(s17)
  definstance paired(xs), do: xs |> transform({0, block_ram(Tuple.duplicate({0, 0}, 8))}, &pairs/2)
end
