defmodule FiniteListPasses do
  # functions of finite lists that go through one twice, give a value before the list, or take two in step (EHLS.FiniteList)
  use EHLS

  @spec larger(s32, u33) :: u33
  def larger(x, most), do: max(abs(x), most)

  # how far down the largest has to go to fit 16 bits
  @spec excess(u33) :: u5
  def excess(most), do: Enum.reduce(0..16, 0, fn i, by -> if(most >>> (15 + i) != 0, do: i + 1, else: by) end)

  @spec shifted(s32, u5) :: s16
  def shifted(x, by), do: signed(x >>> by, 16)

  # the largest first, then each element by it; how far, before them
  @spec narrow(list(s32, 9)) :: list(s16)
  def narrow(wide) do
    by = excess(Enum.reduce(wide, 0, &larger/2))
    [by | Enum.map(wide, &shifted(&1, by))]
  end

  @spec add(s16, s24) :: s24
  def add(x, acc), do: x + acc
  @spec count(s16, u8) :: u8
  def count(_x, n), do: n + 1

  # two reductions before, one within the function; no value before the list
  @spec above(list(s16, 8)) :: list(u1)
  def above(xs) do
    n = Enum.reduce(xs, 0, &count/2)
    Enum.map(xs, fn x -> if(x * n > Enum.reduce(xs, 0, &add/2), do: 1, else: 0) end)
  end

  # the second time a reduction, which begins with the first one's value; or one for each part
  @spec around(list(s16, 8)) :: s32
  def around(xs) do
    sum = Enum.reduce(xs, 0, &add/2)
    Enum.reduce(xs, sum, fn x, acc -> acc + if(x > sum, do: 1, else: 2) end)
  end

  @spec parts(list(s16, 8)) :: list(s32)
  def parts(xs) do
    sum = Enum.reduce(xs, 0, &add/2)
    [7 | xs |> Enum.chunk_every(3) |> Enum.map(fn part -> Enum.reduce(part, 0, &add/2) - sum end)]
  end

  # a value before a list gone through once
  @spec marked(list(s16)) :: list(s17)
  def marked(xs), do: [-1 | Enum.map(xs, &(&1 * 2))]

  # the first of each part put to those after it; another argument, and what the first is made of, in the calculation
  @spec by_first(list(s16), s8) :: list(s34)
  def by_first(xs, more) do
    twice = more * 2
    xs |> Enum.chunk_every(4) |> Enum.flat_map(fn [first | rest] -> Enum.map(rest, fn x -> x * first + twice end) end)
  end

  @spec with_first(list({s8, u8})) :: list({s8, s16})
  def with_first(xs), do: xs |> Enum.chunk_every(3) |> Enum.flat_map(fn [{a, _} | rest] -> rest |> Enum.map(&{a, elem(&1, 0) - elem(&1, 1)}) end)

  # and the place of each after it: the first has a value for each
  @spec by_place(list({s8, s8})) :: list({s8, u1, s16})
  def by_place(xs), do: xs |> Enum.chunk_every(3) |> Enum.flat_map(fn [first | rest] -> rest |> Enum.with_index() |> Enum.map(fn {{a, b}, i} -> {elem(first, i), i, a - b} end) end)

  @spec last_of({s8, s16}, s32) :: s32
  def last_of({a, b}, acc), do: signed(acc * 3 + a * b + 1, 32)
  @spec total_of(list({s8, s16})) :: s32
  def total_of(xs), do: Enum.reduce(xs, 0, &last_of/2)

  # what takes a list whose last part was one alone
  @spec fours(list(s34)) :: list(s34)
  def fours(xs), do: xs |> Enum.chunk_every(4) |> Enum.map(fn part -> Enum.reduce(part, 0, &wider/2) end)
  @spec wider(s34, s34) :: s34
  def wider(x, acc), do: signed(x + acc, 34)
  @spec after_one(list(s34)) :: list(s34)
  def after_one(xs), do: [-1 | Enum.map(xs, &signed(&1 + 1, 34))]
  @spec gathered(list(s34), list(s8)) :: list(s34)
  def gathered(xs, ys), do: xs |> Enum.chunk_every(4) |> Enum.zip_reduce(ys, List.duplicate(0, 4), fn part, y, sums -> Enum.zip_with(part, sums, &signed(&1 * y + &2, 34)) end)

  @spec firsts_in_fours(stream(list(s16)), stream(s8)) :: stream(s34)
  definstance firsts_in_fours(xs, more), do: xs |> zip_with(more, &by_first/2) |> map(&fours/1) |> concat()
  @spec firsts_after_one(stream(list(s16)), stream(s8)) :: stream(s34)
  definstance firsts_after_one(xs, more), do: xs |> zip_with(more, &by_first/2) |> map(&after_one/1) |> concat()
  @spec in_fours(list({s8, s16})) :: list(s32)
  def in_fours(xs), do: xs |> Enum.chunk_every(4) |> Enum.map(fn part -> Enum.reduce(part, 0, &last_of/2) end)

  # (of one argument)
  @spec pairs_in_fours(stream(list({s8, u8}))) :: stream(s32)
  definstance pairs_in_fours(xs), do: xs |> map(&with_first/1) |> map(&in_fours/1) |> concat()
  @spec firsts_gathered(stream(list(s16)), stream(s8), stream(list(s8))) :: stream(s34)
  definstance firsts_gathered(xs, more, ys), do: xs |> zip_with(more, &by_first/2) |> zip_with(ys, &gathered/2) |> concat()

  @spec by_firsts(stream(list(s16)), stream(s8)) :: stream(s34)
  definstance by_firsts(xs, more), do: xs |> zip_with(more, &by_first/2) |> concat()
  @spec by_places(stream(list({s8, s8}))) :: stream({s8, u1, s16})
  definstance by_places(xs), do: xs |> map(&by_place/1) |> concat()
  @spec with_firsts(stream(list({s8, u8}))) :: stream(s32)
  definstance with_firsts(xs), do: xs |> map(&with_first/1) |> map(&total_of/1)

  @spec scale(s32, u16) :: s48
  def scale(x, by), do: x * by

  # two in step, to the end of the shorter one
  @spec scaled(list(s32), list(u16)) :: list(s48)
  def scaled(xs, by), do: Enum.zip_with(xs, by, &scale/2)

  # in another order than the arguments
  @spec swapped(list(s16), list({s8, u8})) :: list(s18)
  def swapped(xs, ys), do: Enum.zip_with(ys, xs, fn {a, b}, x -> a * 2 + b - x end)
  @spec tod({s8, u8}, s16, s32) :: s32
  def tod({a, b}, x, acc), do: acc + x * a - b
  @spec renni(list(s16), list({s8, u8})) :: s32
  def renni(xs, ys), do: Enum.zip_reduce(ys, xs, 3, &tod/3)

  @spec sum(s16, s32) :: s32
  def sum(x, acc), do: x + acc
  @spec least(s16, s16) :: s16
  def least(x, acc), do: min(x, acc)
  @spec dot(s16, {s8, u8}, s32) :: s32
  def dot(x, {a, b}, acc), do: acc + x * a + b
  @spec inner(list(s16), list({s8, u8})) :: s32
  def inner(xs, ys), do: Enum.zip_reduce(xs, ys, 3, &dot/3) + 1

  @spec narrows(stream(list(s32, 9))) :: stream(s16)
  definstance narrows(xs), do: xs |> map(&narrow/1) |> concat()
  @spec aboves(stream(list(s16, 8))) :: stream(u1)
  definstance aboves(xs), do: xs |> map(&above/1) |> concat()
  @spec arounds(stream(list(s16, 8))) :: stream(s32)
  definstance arounds(xs), do: xs |> map(&around/1)
  @spec all_parts(stream(list(s16, 8))) :: stream(s32)
  definstance all_parts(xs), do: xs |> map(&parts/1) |> concat()
  @spec marks(stream(list(s16))) :: stream(s17)
  definstance marks(xs), do: xs |> map(&marked/1) |> concat()
  @spec scales(stream(list(s32)), stream(list(u16))) :: stream(s48)
  definstance scales(xs, by), do: zip_with(xs, by, &scaled/2) |> concat()
  # names of the functions written in place that the function around them has too
  @spec shadow(list(s16, 8)) :: s32
  def shadow(xs) do
    acc = Enum.reduce(xs, 0, &sum/2)
    Enum.reduce(xs, acc, fn x, acc ->
      acc = acc + x
      x = x * 2
      acc - x
    end)
  end

  @spec outer(list(s16, 8)) :: list(s18)
  def outer(xs) do
    x = Enum.reduce(xs, 5, &least/2)
    [x | Enum.map(xs, fn x -> x + 1 end)]
  end

  # the kept list's length, named first
  @spec named(list(s16), list({s8, u8}, 8)) :: list(s32)
  def named(xs, ys) do
    n = length(ys) * 100
    xs |> Enum.chunk_every(4) |> Enum.map(fn part -> Enum.zip_reduce(part, ys, n, &dot/3) end)
  end

  @spec shadows(stream(list(s16, 8))) :: stream(s32)
  definstance shadows(xs), do: xs |> map(&shadow/1)

  @spec same(list(s16, 8)) :: list(s16)
  def same(xs), do: Enum.map(xs, & &1)
  @spec both(s32, s32) :: s33
  def both(a, b), do: a - b
  @spec all(s33, s33) :: s34
  def all(a, b), do: a + b

  # one stream of lists into several functions, each of which takes a whole list and gives a value: a branch that is done waits for the others
  @spec branches(stream(list(s16, 8))) :: stream(s34)
  definstance branches(xs) do
    y = xs |> map(&same/1)
    first = zip_with(y |> map(&around/1), y |> map(&shadow/1), &both/2)
    second = zip_with(y |> map(&narrow8/1) |> map(&total/1), y |> map(&around/1), &both/2)
    zip_with(first, second, &all/2)
  end

  @spec narrow8(list(s16, 8)) :: list(s17)
  def narrow8(xs) do
    n = Enum.reduce(xs, 0, &count/2)
    [n | Enum.map(xs, &(&1 - n))]
  end

  @spec total(list(s17)) :: s32
  def total(xs), do: Enum.reduce(xs, 0, fn x, acc -> acc + x end)
  @spec outers(stream(list(s16, 8))) :: stream(s18)
  definstance outers(xs), do: xs |> map(&outer/1) |> concat()
  @spec nameds(stream(list(s16)), stream(list({s8, u8}, 8))) :: stream(s32)
  definstance nameds(xs, ys), do: zip_with(xs, ys, &named/2) |> concat()
  @spec swaps(stream(list(s16)), stream(list({s8, u8}))) :: stream(s18)
  definstance swaps(xs, ys), do: zip_with(xs, ys, &swapped/2) |> concat()
  @spec rennis(stream(list(s16)), stream(list({s8, u8}))) :: stream(s32)
  definstance rennis(xs, ys), do: zip_with(xs, ys, &renni/2)
  @spec inners(stream(list(s16)), stream(list({s8, u8}))) :: stream(s32)
  definstance inners(xs, ys), do: zip_with(xs, ys, &inner/2)
  # lists out of one function into the next: with their ends, the value before them too
  @spec finished(stream(list(s32)), stream(list(u16))) :: stream(s32)
  definstance finished(xs, by), do: zip_with(xs, by, &scaled/2) |> map(&cut/1) |> map(&narrow/1) |> map(&marked/1) |> map(&parts9/1) |> concat()

  @spec cut(list(s48)) :: list(s32)
  def cut(xs), do: Enum.map(xs, &signed(&1 >>> 16, 32))
  @spec parts9(list(s17, 12)) :: list(s32)
  def parts9(xs) do
    sum = Enum.reduce(xs, 0, &wide/2)
    [sum | Enum.map(xs, fn x -> x - sum end)]
  end

  @spec wide(s17, s24) :: s24
  def wide(x, acc), do: x + acc
end
