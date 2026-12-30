defmodule PipelineCases do
  # Kernels with a state, as pipelines taking an element every clock (priv/pipeline_hw.py), and what stops one (#296)
  use EHLS
  @curve for i <- 0..255, do: rem(i * 7919, 65_536)

  # four products a clock, a row's sum out at its end; the sum is read where it is added to. The vector's word is
  # written where a condition says so
  @spec row(tuple(s8, 4), {u5, s32, tuple(u64, 32)}, u8) :: {list(s32, 1), {u5, s32, tuple(u64, 32)}}
  def row(ws, {pos, acc, xs}, last) do
    x = elem(xs, pos)
    total = signed(acc + Enum.reduce(0..3, 0, fn i, sum -> sum + elem(ws, i) * signed(x >>> (16 * i), 16) end), 32)

    if pos == last,
      do: {[total], {0, 0, put_elem(xs, pos, (elem(ws, 1) &&& 0xFF) * 0x8123_0471_0305)}},
      else: {[], {pos + 1 &&& 31, total, xs}}
  end

  # the vector loaded by some elements and read by the others, two sums
  @spec load_row({u1, tuple(s16, 3)}, {u4, s32, s32, tuple(u48, 16)}) :: {list(s32, 1), {u4, s32, s32, tuple(u48, 16)}}
  def load_row({load, {a, b, c}}, {pos, low, high, xs}) do
    next = pos + 1 &&& 15
    x = elem(xs, pos)
    sum = a * signed(x, 16) + b * signed(x >>> 16, 16) + c * signed(x >>> 32, 16)
    total = signed(low + sum, 32)
    word = (a &&& 0xFFFF) ||| (b &&& 0xFFFF) <<< 16 ||| (c &&& 0xFFFF) <<< 32

    if load == 1,
      do: {[], {next, 0, 0, put_elem(xs, pos, word)}},
      else: {if(pos == 15, do: [signed(total + high, 32)], else: []), {next, if(pos == 15, do: 0, else: total), signed(sum >>> 4, 32), xs}}
  end

  # a delay line: written every clock, read at two places
  @spec comb(s16, {u6, tuple(s16, 64)}) :: {[s32], {u6, tuple(s16, 64)}}
  def comb(x, {pos, line}) do
    y = x * 5 - elem(line, pos - 7 &&& 63) * 3 + elem(line, pos) * 11
    {[y], {pos + 1 &&& 63, put_elem(line, pos, x)}}
  end

  # a table, then a product, then a sum of all so far
  @spec shaped(u8, s32, s16) :: {[s32], s32}
  def shaped(x, sum, gain) do
    y = signed(Enum.at(@curve, x) * gain, 32)
    sum = signed(sum + y, 32)
    {[sum], sum}
  end

  # two values of the state, one made of the other a stage later
  @spec chained({s16, s16}, {s32, s32, u16}) :: {[{s32, s32}], {s32, s32, u16}}
  def chained({a, b}, {s, t, n}) do
    s2 = signed(s + a * b, 32)
    {[{s2, t}], {s2, signed(t + s * 3, 32), n + 1 &&& 0xFFFF}}
  end

  # no pipeline: the next state goes through a product of the state
  @spec feedback(s16, s32) :: {[s32], s32}
  def feedback(x, s) do
    s = signed(s * x + x * x + 1, 32)
    {[s], s}
  end

  # the word written is made of the word read: an element of the same place waits until it is there
  @spec histogram(u4, {u8, tuple(u16, 16)}) :: {[u16], {u8, tuple(u16, 16)}}
  def histogram(x, {total, counts}) do
    n = elem(counts, x) + 1 &&& 0xFFFF
    {[n], {total + 1 &&& 255, put_elem(counts, x, n)}}
  end

  # written at an index that is not the one read, though it is made of it (the word read, written elsewhere)
  @spec moved(s16, {u6, tuple(s16, 64)}) :: {[s16], {u6, tuple(s16, 64)}}
  def moved(x, {pos, m}) do
    y = elem(m, pos)
    {[y], {pos + 3 &&& 63, put_elem(m, pos ||| 1, if(x > 0, do: x, else: y))}}
  end

  # the same with products between the two, places that come again at once, and one of them only read
  @spec weighed({u2, s16, u16, u1}, {s40, tuple(s40, 4)}) :: {[s40], {s40, tuple(s40, 4)}}
  def weighed({i, x, p, w}, {all, m}) do
    y = signed(elem(m, i) + ((x * p * 7) >>> 3), 40)
    if w == 1, do: {[y], {signed(all + x, 40), put_elem(m, i, y)}}, else: {[all], {all, m}}
  end

  # read and written at places that take a sum to know
  @spec spread(s16, {u8, tuple(u16, 256)}) :: {[u16], {u8, tuple(u16, 256)}}
  def spread(x, {at, m}) do
    from = (x * 13 + (x >>> 3) * 7 + at) &&& 255
    to = (x * 13 + (x >>> 3) * 7 + at + ((x * 11) >>> 9) * 3) &&& 255
    y = elem(m, from) + 1 &&& 0xFFFF
    {[y], {at + 1 &&& 255, put_elem(m, to, y)}}
  end

  # a write on a condition, of elements narrower than the memory's word
  @spec keep({u1, s16}, {u4, tuple(s16, 16)}) :: {[s32], {u4, tuple(s16, 16)}}
  def keep({w, x}, {pos, m}) do
    y = elem(m, pos)
    z = y * x
    if w == 1, do: {[z], {pos + 1 &&& 15, put_elem(m, pos, x)}}, else: {[z], {pos + 1 &&& 15, m}}
  end

  # an element of several values, read and written whole: one memory of a wide word
  @spec whole({u1, s16, s8}, {u5, tuple({s16, s8, s16}, 32)}) :: {[s18], {u5, tuple({s16, s8, s16}, 32)}}
  def whole({w, x, y}, {pos, m}) do
    {a, b, c} = elem(m, pos)
    next = pos + 1 &&& 31
    if w == 1, do: {[a + b - c], {next, put_elem(m, pos, {x, y, signed(x + y, 16)})}}, else: {[a + b - c], {next, m}}
  end

  # two at the same place, each written on a condition of its own: two memories
  @spec two({u1, u1, s16}, {u5, tuple(s16, 32), tuple(s16, 32)}) :: {[s17], {u5, tuple(s16, 32), tuple(s16, 32)}}
  def two({v, w, x}, {pos, m, n}) do
    y = elem(m, pos) + elem(n, pos)
    {[y], {pos + 1 &&& 31, put_elem(m, pos, if(v == 1, do: x, else: elem(m, pos))), put_elem(n, pos, if(w == 1, do: x, else: elem(n, pos)))}}
  end

  # an element wider than Vivado makes a block RAM of: 640 bits
  @spec broad(tuple(s16, 40), {u5, tuple(tuple(s16, 40), 32)}) :: {[tuple(s16, 40)], {u5, tuple(tuple(s16, 40), 32)}}
  def broad(xs, {pos, m}), do: {[elem(m, pos)], {pos + 1 &&& 31, put_elem(m, pos, xs)}}

  @spec broads(stream(tuple(s16, 40))) :: stream(tuple(s16, 40))
  definstance broads(xs), do: xs |> transform({0, block_ram(Tuple.duplicate(Tuple.duplicate(0, 40), 32))}, &broad/2)
  # products of one row and one vector, and a sum so far: DSPs that add up where the device has them (priv/sums.py)
  @spec dot({u1, tuple(s8, 33), tuple(s16, 33)}, s40) :: {[s40], s40}
  def dot({first, ws, xs}, sum) do
    all = Enum.reduce(0..32, 0, fn i, acc -> acc + elem(ws, i) * elem(xs, i) end)
    sum = signed(if(first == 1, do: 0, else: sum) + all, 40)
    {[sum], sum}
  end

  # written out, one of them squared, and less one that is no product
  @spec few({s16, s16, u12}, s34) :: {[s34], s34}
  def few({a, b, c}, last), do: {[signed(a * a + b * c + a * c - c, 34)], signed(last + a * b, 34)}

  # the state in a product, and what is read from a memory beside products: a clock from an element to the next all the same
  @spec leaky({s16, s8, s8}, s16) :: {[s16], s16}
  def leaky({x, a, b}, s) do
    s = signed((s * a + x * b + x * a) >>> 7, 16)
    {[s], s}
  end

  @spec stored({s8, s16}, {u5, tuple({s16, s16, s16, s16, s16, s16}, 32), s40}) :: {[s40], {u5, tuple({s16, s16, s16, s16, s16, s16}, 32), s40}}
  def stored({w, x}, {at, m, sum}) do
    {a, b, c, d, e, f} = elem(m, at)
    sum = signed(sum + a * w + b * w + c + d + e + f, 40)
    {[sum], {at + 1 &&& 31, put_elem(m, at, {x, a, b, c, d, e}), sum}}
  end

  # the state twice in a sum, once in a product
  @spec twice({s16, s8, s8}, s16) :: {[s16], s16}
  def twice({x, a, b}, s) do
    s = signed(x * b + x * a + s + s * a, 16)
    {[s], s}
  end

  # nothing signed in it
  @spec pixels({tuple(u8, 9), tuple(u8, 9)}, u24) :: {[u24], u24}
  def pixels({ws, xs}, sum) do
    sum = sum + Enum.reduce(0..8, 0, fn i, acc -> acc + elem(ws, i) * elem(xs, i) end) &&& 0xFFFFFF
    {[sum], sum}
  end

  # unsigned products of what comes at different times
  @spec uneven({u8, u8, u8, u8}, u24) :: {[u24], u24}
  def uneven({a, b, c, d}, sum) do
    sum = sum + a * d + (a * b * c &&& 255) * d &&& 0xFFFFFF
    {[sum], sum}
  end

  # two rows of 4 bits by the same values, and one of 5 by some of them: two products in a DSP where the factors are narrow
  @spec sharing({tuple(u8, 9), tuple(s5, 9), tuple(s16, 9)}, {s32, s32, s32}) :: {[{s32, s32, s32}], {s32, s32, s32}}
  def sharing({rows, ws, xs}, {s, t, u}) do
    low = Enum.reduce(0..8, 0, fn i, acc -> acc + signed(elem(rows, i), 4) * elem(xs, i) end)
    high = Enum.reduce(0..8, 0, fn i, acc -> acc + signed(elem(rows, i) >>> 4, 4) * elem(xs, i) end)
    third = Enum.reduce(0..8, 0, fn i, acc -> acc + elem(ws, i) * elem(xs, i) end)
    sums = {signed(s + low, 32), signed(t + high, 32), signed(u + third, 32)}
    {[sums], sums}
  end

  @spec shares(stream({tuple(u8, 9), tuple(s5, 9), tuple(s16, 9)})) :: stream({s32, s32, s32})
  definstance shares(xs), do: xs |> transform({0, 0, 0}, &sharing/2)

  # a sum for each place: as many products as fill the clock before it is added to the word that was read
  @spec places({u5, tuple(s16, 8), tuple(s8, 8)}, tuple(s40, 32)) :: {[s40], tuple(s40, 32)}
  def places({k, xs, ws}, m) do
    sum = signed(elem(m, k) + Enum.reduce(0..7, 0, fn i, acc -> acc + elem(xs, i) * elem(ws, i) end), 40)
    {[sum], put_elem(m, k, sum)}
  end

  @spec unevens(stream({u8, u8, u8, u8})) :: stream(u24)
  definstance unevens(xs), do: xs |> transform(0, &uneven/2)
  @spec placed(stream({u5, tuple(s16, 8), tuple(s8, 8)})) :: stream(s40)
  definstance placed(xs), do: xs |> transform(block_ram(Tuple.duplicate(0, 32)), &places/2)
  @spec twices(stream({s16, s8, s8})) :: stream(s16)
  definstance twices(xs), do: xs |> transform(0, &twice/2)
  @spec images(stream({tuple(u8, 9), tuple(u8, 9)})) :: stream(u24)
  definstance images(xs), do: xs |> transform(0, &pixels/2)

  # two sums in turn: what is added comes back through the other one
  @spec turns({tuple(s8, 32), tuple(s16, 32)}, {s40, s40}) :: {[s40], {s40, s40}}
  def turns({ws, xs}, {s, t}) do
    sum = signed(t + Enum.reduce(0..31, 0, fn i, acc -> acc + elem(ws, i) * elem(xs, i) end), 40)
    {[sum], {sum, s}}
  end

  @spec turned(stream({tuple(s8, 32), tuple(s16, 32)})) :: stream(s40)
  definstance turned(xs), do: xs |> transform({0, 0}, &turns/2)
  @spec leaks(stream({s16, s8, s8})) :: stream(s16)
  definstance leaks(xs), do: xs |> transform(0, &leaky/2)
  @spec stores(stream({s8, s16})) :: stream(s40)
  definstance stores(xs), do: xs |> transform({0, block_ram(Tuple.duplicate({0, 0, 0, 0, 0, 0}, 32)), 0}, &stored/2)
  @spec dots(stream({u1, tuple(s8, 33), tuple(s16, 33)})) :: stream(s40)
  definstance dots(xs), do: xs |> transform(0, &dot/2)
  @spec fews(stream({s16, s16, u12})) :: stream(s34)
  definstance fews(xs), do: xs |> transform(0, &few/2)
  @spec wholes(stream({u1, s16, s8})) :: stream(s18)
  definstance wholes(xs), do: xs |> transform({0, block_ram(Tuple.duplicate({0, 0, 0}, 32))}, &whole/2)
  @spec twos(stream({u1, u1, s16})) :: stream(s17)
  definstance twos(xs), do: xs |> transform({0, block_ram(Tuple.duplicate(0, 32)), block_ram(Tuple.duplicate(0, 32))}, &two/2)

  # levels: a table and a product, more than a clock
  @spec curve_at(u8, s16) :: s32
  def curve_at(x, gain), do: signed(Enum.at(@curve, x) * gain, 32)
  @spec curve_level(u8, s16) :: s32
  definstance curve_level(x, gain), initial: 0 do
    curve_at(x, gain)
  end

  @spec moves(stream(s16)) :: stream(s16)
  definstance moves(xs), do: xs |> transform({0, Tuple.duplicate(0, 64)}, &moved/2)
  @spec weighs(stream({u2, s16, u16, u1})) :: stream(s40)
  definstance weighs(xs), do: xs |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &weighed/2)
  @spec spreads(stream(s16)) :: stream(u16)
  definstance spreads(xs), do: xs |> transform({0, Tuple.duplicate(0, 256)}, &spread/2)
  @spec keeps(stream({u1, s16})) :: stream(s32)
  definstance keeps(xs), do: xs |> transform({0, block_ram(Tuple.duplicate(0, 16))}, &keep/2)
  @spec rows(stream(tuple(s8, 4))) :: stream(s32)
  definstance rows(ws), do: ws |> transform({0, 0, block_ram(Tuple.duplicate(0, 32))}, &row(&1, &2, 19))
  @spec loaded(stream({u1, tuple(s16, 3)})) :: stream(s32)
  definstance loaded(ws), do: ws |> transform({0, 0, 0, block_ram(Tuple.duplicate(0, 16))}, &load_row/2)
  @spec combed(stream(s16)) :: stream(s32)
  definstance combed(xs), do: xs |> transform({0, Tuple.duplicate(0, 64)}, &comb/2)
  @spec curved(stream(u8)) :: stream(s32)
  definstance curved(xs), do: xs |> transform(-5, &shaped(&1, &2, -321))
  @spec chain(stream({s16, s16})) :: stream({s32, s32})
  definstance chain(xs), do: xs |> transform({-1, 70_000, 3}, &chained/2)
  @spec fed(stream(s16)) :: stream(s32)
  definstance fed(xs), do: xs |> transform(1, &feedback/2)
  @spec counted(stream(u4)) :: stream(u16)
  definstance counted(xs), do: xs |> transform({0, block_ram(Tuple.duplicate(0, 16))}, &histogram/2)
end
