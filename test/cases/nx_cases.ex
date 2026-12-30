# calculations with Nx (EHLS.Nx), and their circuits
defmodule NxCalc do
  use EHLS.Nx

  @curve for i <- 0..64, do: rem(i * i * 37, 1000) - 300
  deftransformp curve, do: Nx.tensor(@curve, type: :s16)

  defn wide(x), do: Nx.as_type(x, :s64)

  # elements calculated, then all shifted by what the largest needs: the elements are kept
  defn fit(w, exp) do
    by = Nx.max(49 - Nx.count_leading_zeros(Nx.reduce_max(Nx.abs(w))), 0)
    y = Nx.select(by == 0, w, (w >>> Nx.max(by - 1, 0)) + 1 >>> 1)
    {Nx.as_type(wide(exp) - by, :s16), y |> Nx.clip(-32768, 32767) |> Nx.as_type(:s16)}
  end

  @spec scale(tensor(s16, {64}), tensor(s16, {64}), s9) :: {s16, tensor(s16, {64})}
  defn scale(x, y, exp), do: fit(wide(x) * wide(y), exp)

  # three times through: a sum, then the elements with it, then their largest
  @spec norm(tensor(s16, {64}), tensor(s16, {64}), {s9, {u8, u4}}) :: {s16, tensor(s16, {64})}
  defn norm(x, gain, {exp, {m, e}}) do
    sum = Nx.dot(wide(x), wide(x)) + (wide(m) <<< e)
    k = (65 - Nx.count_leading_zeros(Nx.max(sum, 1))) >>> 1
    inv = Nx.clip((sum >>> k) + 1, 1, 4095)
    fit(wide(x) * inv * wide(gain), wide(exp) + k)
  end

  # no value besides, no element kept
  @spec above(tensor(s12)) :: tensor(s13)
  defn above(x), do: wide(x) - Nx.reduce_min(wide(x))

  # two reductions of one pass, a tuple as the result
  @spec ends(tensor(s12)) :: {s12, s12}
  defn ends(x), do: {Nx.reduce_min(x), Nx.reduce_max(x)}

  # a value in the elements of a reduction
  @spec mass(tensor(s16, {1000}), {s16, u7}) :: s32
  defn mass(x, {best, unit}) do
    d = Nx.clip((wide(best) - wide(x)) * wide(unit), 0, 64 * 1024 - 1)
    Nx.sum(wide(Nx.take(curve(), d >>> 10)) + (d &&& 7))
  end

  # one pass: every other operation
  @spec all(tensor(s8), tensor(s8), s8) :: {s8, tensor(s20)}
  defn all(x, y, z) do
    {a, b} = {wide(x), wide(y)}
    c = Nx.select((x > y and z != 0) or not (x <= z), a ||| b, Nx.bitwise_xor(a, b))
    d = Nx.min(Nx.negate(a), Nx.bitwise_not(b)) + Nx.count_leading_zeros(x) - Nx.count_leading_zeros(Nx.as_type(y, :u8))
    e = Nx.select(Nx.logical_xor(x == y, x < 3) or y >= 100, d &&& b, d - 5)
    {z, c + e + Nx.as_type(a * b, :s8)}
  end

  # the first value known only when the elements are, which are the result themselves; a third list goes along with the kept elements
  @spec both(tensor(s16, {64}), tensor(s16, {64})) :: {s17, tensor(s17, {64})}
  defn both(x, y) do
    w = wide(x) + wide(y)
    {Nx.reduce_max(w), w}
  end
end

# a vector's elements in rows
defmodule NxRows do
  use EHLS.Nx
  defnp wide(x), do: Nx.as_type(x, :s64)

  @spec strided(tensor(s16, {64}), tensor(s16, {64})) :: tensor(s34, {64})
  defn strided(xs, ys) do
    {a, b} = {wide(xs[0..-2//2]), wide(xs[1..-1//2])}
    {c, s} = {ys[0..-2//2], ys[1..-1//2]}
    Nx.concatenate([Nx.new_axis(a * c - b * s, 1), Nx.new_axis(a * s + b * c, 1)], axis: 1) |> Nx.reshape({:auto})
  end

  @spec swap(tensor(s16)) :: tensor(s16)
  defn swap(x), do: x |> Nx.reshape({:auto, 2}) |> Nx.reverse(axes: [1]) |> Nx.flatten()

  @spec signs(tensor(s16)) :: tensor(s17)
  defn signs(x), do: (Nx.reshape(Nx.as_type(x, :s32), {:auto, 4}) * Nx.tensor([1, -1, 1, -1], type: :s32)) |> Nx.flatten()

  @spec power(tensor(s16, {64})) :: {s64, s16, s32}
  defn power(x) do
    r = Nx.reshape(wide(x), {:auto, 2})
    e = Nx.sum(r * r, axes: [1])
    {Nx.reduce_max(e), Nx.reduce_min(x), Nx.as_type(Nx.sum(wide(x)), :s32)}
  end

  @spec columns(tensor(s16, {64})) :: {s22, s22}
  defn columns(x) do
    s = x |> wide() |> Nx.reshape({:auto, 2}) |> Nx.sum(axes: [0])
    {s[0], s[1]}
  end

  @spec norm(tensor(s16, {64}), s8) :: tensor(s32, {64})
  defn norm(x, m) do
    r = Nx.reshape(wide(x), {:auto, 2})
    mean = Nx.sum(r, axes: [1], keep_axes: true) >>> 1
    Nx.as_type(Nx.flatten((r - mean) * m), :s32)
  end

  @spec stacked(tensor(s16, {64})) :: tensor(s16, {64})
  defn stacked(x) do
    {a, b} = {x[0..-2//2], x[1..-1//2]}
    Nx.stack([b, a]) |> Nx.transpose() |> Nx.flatten()
  end

  @spec dots(tensor(s16, {64}), tensor(s16, {64})) :: tensor(s46, {64})
  defn dots(x, y) do
    d = Nx.dot(wide(x), wide(y)) >>> 30
    r = Nx.reshape(wide(x), {:auto, 2})
    Nx.flatten(Nx.stack([r[[.., 1]] * d, r[[.., 0]] + d], axis: 1))
  end

  @spec eight(tensor(s16, {64})) :: tensor(s16, {64})
  defn eight(x) do
    r = Nx.reshape(x, {:auto, 2, 4})
    r |> Nx.transpose(axes: [0, 2, 1]) |> Nx.flatten()
  end
end

defmodule NxCases do
  use EHLS
  @type s16x4 :: {s16, s16, s16, s16}
  @type s16x8 :: {s16, s16, s16, s16, s16, s16, s16, s16}
  @type s17x4 :: {s17, s17, s17, s17}

  @spec same({u32, u32}) :: {u32, u32}
  def same(place), do: place

  @spec scales(stream(list(s16, 64)), stream(list(s16, 64)), stream(s9)) :: stream(s16)
  definstance scales(xs, ys, exps), do: zip_with([xs, ys, exps], fn [x, y, exp] -> NxCalc.scale(x, y, exp) end) |> concat()
  @spec norms(memory, stream({u32, u32}), stream(list(s16, 64)), stream({s9, {u8, u4}})) :: stream(s16)
  definstance norms(xs, places, gains, values) do
    at = map(places, &same/1)
    zip_with([read(xs, at), gains, values], fn [x, gain, value] -> NxCalc.norm(x, gain, value) end) |> concat()
  end

  @spec aboves(memory, stream({u32, u32})) :: stream(s13)
  definstance aboves(xs, places) do
    at = map(places, &same/1)
    read(xs, at) |> map(&NxCalc.above/1) |> concat()
  end

  @spec range(stream(list(s12))) :: stream({s12, s12})
  definstance range(xs), do: xs |> map(&NxCalc.ends/1)
  @spec masses(stream(list(s16, 1000)), stream({s16, u7})) :: stream(s32)
  definstance masses(xs, scales), do: zip_with(xs, scales, &NxCalc.mass/2)
  @spec alls(stream(list(s8)), stream(list(s8)), stream(s8)) :: stream(s20)
  definstance alls(xs, ys, zs), do: zip_with([xs, ys, zs], fn [x, y, z] -> NxCalc.all(x, y, z) end) |> concat()
  @spec boths(stream(list(s16, 64)), stream(list(s16, 64))) :: stream(s17)
  definstance boths(xs, ys), do: xs |> zip_with(ys, &NxCalc.both/2) |> concat()
  # (their streams are of rows)
  @spec turns(stream(list({s16, s16}, 32)), stream(list({s16, s16}, 32))) :: stream({s34, s34})
  definstance turns(xs, angles), do: xs |> zip_with(angles, &NxRows.strided/2) |> concat()
  @spec powers(stream(list({s16, s16}, 32))) :: stream({s64, s16, s32})
  definstance powers(xs), do: xs |> map(&NxRows.power/1)
  @spec columns(stream(list({s16, s16}, 32))) :: stream({s22, s22})
  definstance columns(xs), do: xs |> map(&NxRows.columns/1)
  @spec signs(stream(list(s16x4))) :: stream(s17x4)
  definstance signs(xs), do: xs |> map(&NxRows.signs/1) |> concat()
  @spec eights(stream(list(s16x8, 8))) :: stream(s16x8)
  definstance eights(xs), do: xs |> map(&NxRows.eight/1) |> concat()
end
