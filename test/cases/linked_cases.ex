defmodule LinkedOther do
  use EHLS
  @spec sum(s16, s16) :: s17
  def sum(a, b), do: a + b
  @spec add(stream(s16), stream(s16)) :: stream(s17)
  definstance add(xs, ys), do: zip_with(xs, ys, &sum/2)

  @spec first({u16, u8}) :: {u32, u32}
  def first({at, n}), do: {at * 40, n}
  @spec sums(list(s8)) :: s17
  def sums(xs), do: signed(Enum.reduce(xs, 0, &more/2), 17)
  @spec more(s8, s20) :: s20
  def more(x, acc), do: x + acc
  @spec stored(memory, stream({u16, u8})) :: stream(s17)
  definstance stored(model, ranges), do: model |> read(ranges |> map(&first/1)) |> map(&sums/1)
end

# whole instances, for test/linked_test.exs: forks and joins, lists, memories read and written, instances chosen by a value
defmodule LinkedCases do
  use EHLS
  import EHLS.Stream

  @spec half(s16) :: s16
  def half(x), do: x >>> 1
  @spec up(s16) :: s17
  def up(x), do: x + 1
  @spec square(s16) :: s32
  def square(x), do: x * x
  @spec both(s17, s32) :: s34
  def both(a, b), do: a - b
  @spec acc(s34, s48) :: {[s48], s48}
  def acc(x, s), do: {[signed(s + x, 48)], signed(s + x, 48)}
  @spec forked(stream(s16)) :: stream(s48)
  definstance forked(xs) do
    ys = xs |> map(&half/1)
    zip_with(ys |> map(&up/1), ys |> map(&square/1), &both/2) |> transform(5, &acc/2)
  end

  @type four :: {s8, s8, s8, s8}
  @spec dot({s8, s8, s8, s8}, {s8, s8, s8, s8}, s32) :: s32
  def dot({a, b, c, d}, {e, f, g, h}, acc), do: acc + a * e + b * f + c * g + d * h
  @spec product(list({s8, s8, s8, s8}, 8), list({s8, s8, s8, s8})) :: list(s32)
  def product(x, rows), do: rows |> Enum.chunk_every(length(x)) |> Enum.map(fn row -> Enum.zip_reduce(row, x, 0, &dot/3) end)
  @spec matrix(memory, stream(list({s8, s8, s8, s8}, 8)), stream({u32, u32})) :: stream(s32)
  definstance matrix(weights, xs, ranges), do: zip_with(xs, read(weights, ranges), &product/2) |> concat()

  @spec sum1(s16, s16) :: s17
  def sum1(a, b), do: a + b
  @spec sum(list(s16), list(s16)) :: list(s17)
  def sum(xs, ys), do: Enum.zip_with(xs, ys, &sum1/2)
  @spec add(memory, memory, stream({u32, u32}), stream({u32, u32}), stream({u32, u32})) :: :ok
  definstance add(vectors, sums, xs, ys, to), do: write(sums, to, zip_with(read(vectors, xs), read(vectors, ys), &sum/2))

  # memories as arguments (EHLS.MemoryArgs)
  @spec add_in(memory, stream({u32, u32}), stream({u32, u32}), stream({u32, u32})) :: :ok
  definstance add_in(mem, xs, ys, to) do
    sums = zip_with(read(mem, xs), read(mem, ys), &middle/2)
    write(mem, to, sums)
  end

  # lists out: as they are, each gone through twice, of two in step, read, in parts, from a value, of a branch
  @spec doubled(list(s16)) :: list(s17)
  def doubled(xs), do: Enum.map(xs, &(&1 * 2))
  @spec smaller(s16, s16) :: s16
  def smaller(x, least), do: min(x, least)
  @spec heights(list(s16, 64)) :: list(s17)
  def heights(xs) do
    least = Enum.reduce(xs, 32_767, &smaller/2)
    Enum.map(xs, &(&1 - least))
  end
  @spec up_to(u4) :: list(u5)
  def up_to(n), do: for(i <- 1..n//1, do: i)
  @spec with_count(list({s16, s40})) :: list({s40, s16})
  def with_count(xs), do: Enum.map(xs, fn {a, b} -> {b, a} end)
  @spec lists_doubled(stream(list(s16))) :: stream(list(s17))
  definstance lists_doubled(lists), do: lists |> map(&doubled/1)
  @spec lists_heights(stream(list(s16, 64))) :: stream(list(s17))
  definstance lists_heights(lists), do: lists |> map(&heights/1)
  @spec lists_sums(stream(list(s16)), stream(list(s16))) :: stream(list(s17))
  definstance lists_sums(as, bs), do: zip_with(as, bs, &sum/2)
  @spec lists_read(memory, stream({u32, u32})) :: stream(list(s17))
  definstance lists_read(mem, ranges), do: mem |> read(ranges) |> map(&doubled/1)
  @spec lists_parts(stream(s16)) :: stream(list(s16, 3))
  definstance lists_parts(xs), do: xs |> map(&half/1) |> chunk_every(3)
  # (each whole part of the list, what is over at its end left out)
  @spec whole_sums(list(s17)) :: list(s40)
  def whole_sums(xs), do: xs |> Enum.chunk_every(3, 3, :discard) |> Enum.map(fn part -> Enum.reduce(part, 0, &add_in_part/2) end)
  @spec add_in_part(s17, s40) :: s40
  def add_in_part(x, sum), do: signed(sum + x, 40)
  @spec lists_whole(stream(list(s17))) :: stream(list(s40))
  definstance lists_whole(lists), do: lists |> map(&whole_sums/1)
  @spec lists_whole_in(stream(list(s17))) :: stream(s40)
  definstance lists_whole_in(lists), do: lists |> map(&whole_sums/1) |> concat()
  # functions of streams that make lists of them, of two, with a name in them
  @spec tops(stream(s17)) :: stream(s17)
  def tops(xs), do: xs |> chunk_every(4) |> map(&top_of/1)
  @spec top_of(list(s17)) :: s17
  def top_of(xs), do: Enum.reduce(xs, -65_536, &higher/2)
  @spec higher(s17, s17) :: s17
  def higher(x, y), do: max(x, y)
  @spec less_top(list(s17), s17) :: list(s18)
  def less_top(xs, top), do: Enum.map(xs, fn x -> x - top end)
  @spec under(stream(s17), stream(s17)) :: stream(s18)
  def under(xs, ys) do
    over = tops(ys)
    xs |> chunk_every(2) |> zip_with(over, &less_top/2) |> concat()
  end
  @spec streams_under(stream(s17), stream(s17)) :: stream(s18)
  definstance streams_under(xs, ys), do: under(xs, ys)
  @spec streams_tops(stream(s17)) :: stream(s17)
  definstance streams_tops(xs), do: tops(xs)
  @spec lists_made(stream(u4)) :: stream(list(u5))
  definstance lists_made(ns), do: ns |> map(&up_to/1)
  @spec lists_tuples(stream(list({s16, s40}))) :: stream(list({s40, s16}))
  definstance lists_tuples(lists), do: lists |> map(&with_count/1)
  @spec lists_products(stream(list({s8, s8, s8, s8}, 8)), stream(list({s8, s8, s8, s8}))) :: stream(list(s32))
  definstance lists_products(xs, rows), do: zip_with(xs, rows, &product/2)
  # called as the functions they place: one list in, one result out
  @spec lifted(list(s16), s16) :: list(s17)
  def lifted(xs, by), do: Enum.map(xs, fn x -> x + by end)
  @spec greatest(s17, s17) :: s17
  def greatest(x, most), do: max(x, most)
  @spec top(list(s17)) :: s17
  def top(xs), do: Enum.reduce(xs, -65_536, &greatest/2)
  @spec one_top(list(s17)) :: s17
  definstance one_top(xs), do: top(xs)
  @spec one_heights(list(s16, 64)) :: list(s17)
  definstance one_heights(xs), do: heights(xs)
  @spec one_made(u4) :: list(u5)
  definstance one_made(n), do: up_to(n)
  @spec one_lifted(list(s16), s16) :: list(s17)
  definstance one_lifted(xs, by), do: lifted(xs, by)
  @spec one_lifted_top(list(s16), s16) :: s17
  definstance one_lifted_top(xs, by) do
    ys = lifted(xs, by)
    top(ys)
  end

  # two memories, two writes: what comes out says that both are there
  @spec copied(memory, memory, stream({u32, u32}), stream({u32, u32}), stream({u32, u32})) :: :ok
  definstance copied(from, into, xs, to, sums_to) do
    ys = read(from, xs)
    write(into, to, map(ys, &as_they_are/1))
    write(into, sums_to, from |> read(xs) |> map(&sum_alone/1))
  end

  @spec as_they_are(list(s16)) :: list(s16)
  def as_they_are(xs), do: Enum.map(xs, & &1)
  @spec sum_alone(list(s16)) :: list(s32)
  def sum_alone(xs), do: [Enum.reduce(xs, 0, &(&1 + &2))]

  @spec middle(list(s16), list(s16)) :: list(s16)
  def middle(xs, ys), do: Enum.zip_with(xs, ys, &(&1 + &2 >>> 1))

  # one memory as elements of two types
  @spec as_two(memory, stream({u32, u32}), stream({u32, u32})) :: stream(s32)
  definstance as_two(mem, xs, ys), do: zip_with(read(mem, xs), read(mem, ys), &low/2)
  @spec low(list(s16), list({u8, u8})) :: s32
  def low(xs, ys), do: Enum.zip_reduce(xs, ys, 0, fn x, {a, _}, acc -> acc + x - a end)

  @spec total_in(memory, stream({u32, u32})) :: stream(s32)
  definstance total_in(mem, xs), do: mem |> read(xs) |> map(&total_16/1)
  @spec total_16(list(s16)) :: s32
  def total_16(xs), do: Enum.reduce(xs, 0, &(&1 + &2))

  @spec add_step({u32, u32, u32, u32}) :: {u32, u32, u32, u32}
  def add_step(s), do: s

  # a list beside the memory, from a step too, and steps that give nothing beside those that do
  @spec summed_in(memory, stream({u32, u32}), stream({u32, u32})) :: stream(s32)
  definstance summed_in(mem, xs, to) do
    ys = read(mem, xs)
    write(mem, to, ys |> map(&as_they_are/1))
    ys |> map(&total_16/1)
  end

  @spec mixed_in(memory, memory, stream({u32, u32, u32, u32})) :: stream(s32)
  definstance mixed_in(mem, others, steps) do
    steps
    |> map(&add_step/1)
    |> flat_map(fn
      {0, y, to, n} ->
        sent_to(mem, [{y, n}], [{to, n}])
        []
      {1, y, to, n} -> summed_to(mem, [{y, n}], [{to, n}])
      {_, y, _, n} -> total_from(others, [{y, n}])
    end)
  end

  @spec sent_to(memory, stream({u32, u32}), stream({u32, u32})) :: :ok
  definstance sent_to(mem, xs, to), do: write(mem, to, mem |> read(xs) |> map(&as_they_are/1))
  @spec summed_to(memory, stream({u32, u32}), stream({u32, u32})) :: stream(s32)
  definstance summed_to(mem, xs, to) do
    ys = read(mem, xs)
    write(mem, to, ys |> map(&as_they_are/1))
    ys |> map(&total_16/1)
  end
  @spec total_from(memory, stream({u32, u32})) :: stream(s32)
  definstance total_from(mem, xs), do: mem |> read(xs) |> map(&total_16/1)

  # one after the other: each reads what the one before wrote
  @spec adds_in(memory, stream({u32, u32, u32, u32})) :: :ok
  definstance adds_in(mem, steps) do
    steps |> map(&add_step/1) |> each(fn {x, y, to, n} -> add_to(mem, [{x, n}], [{y, n}], [{to, n}]) end)
  end

  @spec add_to(memory, stream({u32, u32}), stream({u32, u32}), stream({u32, u32})) :: :ok
  definstance add_to(memory_of_steps, xs, ys, to) do
    write(memory_of_steps, to, zip_with(read(memory_of_steps, xs), read(memory_of_steps, ys), &middle/2))
  end

  @spec total1(s17, s32) :: s32
  def total1(x, acc), do: x + acc
  @spec total(list(s17)) :: s32
  def total(xs), do: Enum.reduce(xs, 0, &total1/2)
  @spec twice1(s16) :: s17
  def twice1(x), do: x * 2
  @spec twice(list(s16)) :: list(s17)
  def twice(xs), do: Enum.map(xs, &twice1/1)
  # a list written and summed at once
  @spec kept(memory, stream(list(s16)), stream({u32, u32})) :: stream(s32)
  definstance kept(mem, xs, to) do
    ys = xs |> map(&twice/1)
    write(mem, to, ys)
    ys |> map(&total/1)
  end

  # a list that parts again before its first branches meet
  @spec sum34(s32, s32) :: s34
  def sum34(a, b), do: a + b
  @spec thrice(list(s17)) :: list(s16)
  def thrice(xs), do: Enum.map(xs, fn x -> signed(x * 3, 16) end)
  @spec nested(memory, stream(list(s16)), stream({u32, u32})) :: stream(s34)
  definstance nested(mem, xs, to) do
    ys = xs |> map(&twice/1)
    zs = ys |> map(&thrice/1)
    write(mem, to, zs)
    zip_with(ys |> map(&total/1), zs |> map(&twice/1) |> map(&total/1), &sum34/2)
  end

  # a list gone through twice beside a value of it
  @spec largest(s17, s18) :: s18
  def largest(x, acc), do: max(x, acc)
  @spec one_more(s17, u8) :: u8
  def one_more(_, acc), do: acc + 1
  @spec below(list(s17, 64)) :: u8
  def below(xs) do
    top = Enum.reduce(xs, -65_536, &largest/2)
    Enum.reduce(xs, 0, fn x, acc -> if(x < top, do: one_more(x, acc), else: acc) end)
  end
  @spec with_total(u8, s32) :: s33
  def with_total(a, b), do: a + b
  @spec twice_through(stream(list(s16))) :: stream(s33)
  definstance twice_through(xs) do
    ys = xs |> map(&twice/1)
    zip_with(ys |> map(&below/1), ys |> map(&total/1), &with_total/2)
  end

  @add 0
  @stored 1
  @spec step({u1, {s16, s16}, {u16, u8}}) :: {u1, {s16, s16}, {u16, u8}}
  def step(s), do: s
  @spec steps(memory, stream({u1, {s16, s16}, {u16, u8}})) :: stream(s17)
  definstance steps(model, xs) do
    xs |> map(&step/1) |> flat_map(fn
      {@add, {a, b}, _} -> LinkedOther.add([a], [b])
      {@stored, _, range} -> LinkedOther.stored(model, [range])
    end)
  end

  # an argument beside the stream, an integer
  @spec gain(s16, s32, u8) :: {[s32], s32}
  def gain(x, s, by), do: {[signed(s + x * by, 32)], signed(s + x * by, 32)}
  @spec gained(stream(s16)) :: stream(s32)
  definstance gained(xs), do: xs |> transform(1, &gain(&1, &2, 3))

  # what another instance wrote
  @spec summed1(s17, s40) :: s40
  def summed1(x, acc), do: x + acc
  @spec summed(list(s17)) :: s40
  def summed(xs), do: Enum.reduce(xs, 0, &summed1/2)
  @spec sums(memory, stream({u32, u32})) :: stream(s40)
  definstance sums(mem, ranges), do: mem |> read(ranges) |> map(&summed/1)

  @spec odd?(s16) :: u1
  def odd?(x), do: x &&& 1
  @spec odd(stream(s16)) :: stream(s16)
  definstance odd(xs), do: xs |> filter(&odd?/1)
  # a comparison is a filter's answer as it is
  @spec large?(s16) :: u1
  def large?(x), do: x > 100
  @spec large(stream(s16)) :: stream(s16)
  definstance large(xs), do: xs |> filter(&large?/1)
  # and may be a part of an element
  @spec with_large(s16) :: {u1, s16}
  def with_large(x), do: {x > 100, x}
  @spec marked(stream(s16)) :: stream({u1, s16})
  definstance marked(xs), do: xs |> map(&with_large/1)

  # one inside another: neither is called here
  @spec inside(stream(s16)) :: stream(s16)
  definstance inside(xs), do: xs |> map(&half/1)
  @spec around(stream(s16)) :: stream(s17)
  definstance around(xs), do: xs |> map(&half/1) |> inside() |> map(&up/1)

  @spec held(stream(s16)) :: :ok
  definstance held(xs), do: xs |> map(&up/1) |> hold(:linked)
  # one that depends on time chooses another: that one is not called here either
  @spec halves(stream(s16)) :: stream(s16)
  definstance halves(xs), do: xs |> map(&half/1)
  @spec pick(s16) :: {u1, s16}
  def pick(x), do: {0, x}
  @spec shown(stream(s16)) :: :ok
  definstance shown(xs), do: xs |> map(&pick/1) |> flat_map(fn {@add, x} -> halves([x]) end) |> hold(:shown)
end

# Enum.zip in a list function: alone, through Enum.map and Enum.reduce
defmodule LinkedZips do
  use EHLS
  @spec beside(list(s16), list(s8)) :: list({s16, s8})
  def beside(a, b), do: Enum.zip(a, b)
  @spec products(list(s16), list(s8)) :: list(s24)
  def products(a, b), do: a |> Enum.zip(b) |> Enum.map(fn {x, y} -> x * y end)
  @spec product({s16, s8}) :: s24
  def product({x, y}), do: x * y
  @spec named(list(s16), list(s8)) :: list(s24)
  def named(a, b), do: Enum.map(Enum.zip(a, b), &product/1)
  @spec whole(list(s16), list(s8)) :: list(s24)
  def whole(a, b), do: Enum.zip(a, b) |> Enum.map(fn pair -> product(pair) end)
  @spec dot(list(s16), list(s8)) :: s40
  def dot(a, b), do: Enum.zip(a, b) |> Enum.reduce(0, fn {x, y}, acc -> signed(acc + x * y, 40) end)
  @spec step({s16, s8}, s40) :: s40
  def step({x, y}, acc), do: signed(acc + x * y, 40)
  @spec dotted(list(s16), list(s8)) :: s40
  def dotted(a, b), do: Enum.zip(a, b) |> Enum.reduce(0, &step/2)
  # a part of one with a list kept
  @spec rows(list(s16), list(s8, 8)) :: list(s40)
  def rows(a, b), do: a |> Enum.chunk_every(length(b)) |> Enum.map(fn row -> row |> Enum.zip(b) |> Enum.reduce(0, fn {x, y}, acc -> signed(acc + x * y, 40) end) end)
  @spec scaled(list(s16), list(s8)) :: s32
  def scaled(a, b), do: signed((Enum.zip(a, b) |> Enum.reduce(0, &step/2)) >>> 1, 32)
  @spec scaleds(stream(list(s16)), stream(list(s8))) :: stream(s32)
  definstance scaleds(a, b), do: zip_with(a, b, &scaled/2)
  @spec besides(stream(list(s16)), stream(list(s8))) :: stream({s16, s8})
  definstance besides(a, b), do: zip_with(a, b, &beside/2) |> concat()
  @spec all_products(stream(list(s16)), stream(list(s8))) :: stream(s24)
  definstance all_products(a, b), do: zip_with(a, b, &products/2) |> concat()
  @spec nameds(stream(list(s16)), stream(list(s8))) :: stream(s24)
  definstance nameds(a, b), do: zip_with(a, b, &named/2) |> concat()
  @spec wholes(stream(list(s16)), stream(list(s8))) :: stream(s24)
  definstance wholes(a, b), do: zip_with(a, b, &whole/2) |> concat()
  @spec dots(stream(list(s16)), stream(list(s8))) :: stream(s40)
  definstance dots(a, b), do: zip_with(a, b, &dot/2)
  @spec dotteds(stream(list(s16)), stream(list(s8))) :: stream(s40)
  definstance dotteds(a, b), do: zip_with(a, b, &dotted/2)
  @spec all_rows(stream(list(s16)), stream(list(s8, 8))) :: stream(s40)
  definstance all_rows(a, b), do: zip_with(a, b, &rows/2) |> concat()
end

# an argument used twice, whole or through functions that take other types
defmodule LinkedTwice do
  use EHLS
  @spec f(u8) :: u8
  def f(x), do: x &&& 7
  @spec add(u8, u8) :: u9
  def add(a, b), do: a + b
  @spec wide(u16) :: u17
  def wide(x), do: x + 1
  @spec mix(u9, u17) :: u18
  def mix(a, b), do: a + b
  @spec i(stream(u8)) :: stream(u9)
  definstance i(xs), do: zip_with(map(xs, &f/1), map(xs, &f/1), &add/2)
  @spec same(stream(u8)) :: stream(u9)
  definstance same(xs), do: zip_with(xs, xs, &add/2)
  # u8 into u16 too
  @spec three(stream(u8)) :: stream(u18)
  definstance three(xs) do
    zip_with(zip_with(xs, xs |> map(&f/1), &add/2), xs |> map(&wide/1), &mix/2)
  end
  @spec total1(s16, s32) :: s32
  def total1(x, acc), do: signed(x + acc, 32)
  @spec total(list(s16)) :: s32
  def total(xs), do: Enum.reduce(xs, 0, &total1/2)
  @spec most1(s16, s32) :: s32
  def most1(x, acc), do: max(x, acc)
  @spec most(list(s16)) :: s32
  def most(xs), do: Enum.reduce(xs, 0, &most1/2)
  @spec sub(s32, s32) :: s33
  def sub(a, b), do: a - b
  @spec lists(stream(list(s16))) :: stream(s33)
  definstance lists(xs), do: zip_with(xs |> map(&total/1), xs |> map(&most/1), &sub/2)
  @spec a({u16, u16}) :: {u32, u32}
  def a({x, _}), do: {x, 4}
  @spec b({u16, u16}) :: {u32, u32}
  def b({_, x}), do: {x, 4}
  @spec dot(list(s16), list(s16)) :: s40
  def dot(a, b), do: Enum.zip(a, b) |> Enum.reduce(0, fn {x, y}, acc -> signed(acc + x * y, 40) end)
  @spec at(memory, stream({u16, u16})) :: stream(s40)
  definstance at(places, xs), do: zip_with(read(places, map(xs, &a/1)), read(places, map(xs, &b/1)), &dot/2)
end

# a memory in the state, written where an if says so
defmodule LinkedIfs do
  use EHLS
  @type st :: {u4, tuple(u8, 16)}
  @spec a({u8, u1}, {u4, tuple(u8, 16)}) :: {[u8], {u4, tuple(u8, 16)}}
  def a({x, w}, {pos, m}) do
    y = elem(m, pos)
    {[y], {pos + 1 &&& 15, if(w == 1, do: put_elem(m, pos, x), else: m)}}
  end
  # as a statement, read after it, and one more write
  @spec b({u8, u1}, {u4, tuple(u8, 16)}) :: {[u8], {u4, tuple(u8, 16)}}
  def b({x, w}, {pos, m}) do
    m = put_elem(m, x &&& 15, pos)
    m = if w == 1, do: put_elem(m, pos, x), else: put_elem(m, x &&& 3, 7)
    y = elem(m, x >>> 4)
    {[y], {pos + 1 &&& 15, m}}
  end
  # nested, and no calculation before
  @spec c({u8, u2}, {u4, tuple(u8, 16)}) :: {[u8], {u4, tuple(u8, 16)}}
  def c({x, w}, {pos, m}), do: {[elem(m, x &&& 15)], {pos + 1 &&& 15, if(w == 1, do: put_elem(m, pos, x), else: if(w == 2, do: m |> put_elem(pos, 1), else: m))}}
  # the whole body
  @spec d({u8, u1}, {u4, tuple(u8, 16)}) :: {[u8], {u4, tuple(u8, 16)}}
  def d({x, w}, {pos, m}), do: if(w == 1, do: {[elem(m, pos)], {pos + 1 &&& 15, put_elem(m, pos, x)}}, else: {[x], {pos, m}})
  # both: an if of results with an if in one
  @spec e({u8, u2}, {u4, tuple({u8, s4}, 16)}) :: {[u8], {u4, tuple({u8, s4}, 16)}}
  def e({x, w}, {pos, m}) do
    if w > 1 do
      {[elem(elem(m, pos), 0)], {pos + 1 &&& 15, if(w == 3, do: put_elem(m, pos, {x, -1}), else: m)}}
    else
      {[x], {pos, m}}
    end
  end
  # an index outside the tuple where its branch is not chosen
  @spec g({u8, u5}, {u4, tuple(u8, 16)}) :: {[u8], {u4, tuple(u8, 16)}}
  def g({x, i}, {pos, m}), do: {[elem(m, pos)], {pos + 1 &&& 15, if(i < 16, do: put_elem(m, i, x), else: put_elem(m, i - 16, x + 1 &&& 255))}}
  @spec h({u8, u5}, {u4, tuple(u8, 16)}) :: {[u8], {u4, tuple(u8, 16)}}
  def h({x, i}, {pos, m}) do
    if i < 16, do: {[elem(m, pos)], {pos + 1 &&& 15, put_elem(m, i, x)}}, else: {[elem(m, pos)], {pos + 1 &&& 15, put_elem(m, i - 16, x + 1 &&& 255)}}
  end
  # the state alone
  @spec f({u4, u8}, tuple(u8, 16)) :: {[u8], tuple(u8, 16)}
  def f({i, x}, m), do: {[elem(m, i)], if(x > 100, do: put_elem(m, i, x), else: m)}
  @spec ia(stream({u8, u1})) :: stream(u8)
  definstance ia(xs), do: transform(xs, {0, block_ram(Tuple.duplicate(0, 16))}, &a/2)
  @spec ib(stream({u8, u1})) :: stream(u8)
  definstance ib(xs), do: transform(xs, {0, block_ram(Tuple.duplicate(0, 16))}, &b/2)
  @spec ic(stream({u8, u2})) :: stream(u8)
  definstance ic(xs), do: transform(xs, {0, block_ram(Tuple.duplicate(0, 16))}, &c/2)
  @spec id(stream({u8, u1})) :: stream(u8)
  definstance id(xs), do: transform(xs, {0, block_ram(Tuple.duplicate(0, 16))}, &d/2)
  @spec ie(stream({u8, u2})) :: stream(u8)
  definstance ie(xs), do: transform(xs, {0, block_ram(Tuple.duplicate({0, 0}, 16))}, &e/2)
  @spec outside(stream({u8, u5})) :: stream(u8)
  definstance outside(xs), do: transform(xs, {0, block_ram(Tuple.duplicate(0, 16))}, &g/2)
  @spec outside2(stream({u8, u5})) :: stream(u8)
  definstance outside2(xs), do: transform(xs, {0, block_ram(Tuple.duplicate(0, 16))}, &h/2)
  @spec alone(stream({u4, u8})) :: stream(u8)
  definstance alone(xs), do: transform(xs, block_ram(Tuple.duplicate(0, 16)), &f/2)
end
