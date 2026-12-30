# Lists out of a circuit (EHLS.Pipeline, "Lists and the board's memory"): a list for each list, against the same functions in Elixir. The circuit, and on
# the CPU in Elixir and as C.
#
#     mix ehls.build ... test/board/lists_out.ex
#     ListsOutBoard.run()      :ok, or it raises
#     ListsOutBoard.together(500)   four processes at the same instance: {wrong answers, errors} of each kind of call, zeros
#     ListsOutBoard.one(1000)  the microseconds of one small call
#     ListsOutBoard.nif()      the same of the C, where the runtime has NIFs (AtomVM)
defmodule ListsOutBoard do
  use EHLS

  @spec smaller(s16, s16) :: s16
  def smaller(x, least), do: min(x, least)
  @spec heights(list(s16, 256)) :: list(s17)
  def heights(xs) do
    least = Enum.reduce(xs, 32_767, &smaller/2)
    Enum.map(xs, fn x -> x - least end)
  end

  @spec wide(s16) :: {s16, s40}
  def wide(x), do: {x, x * 1_000_000}
  @spec pairs(list(s16)) :: list({s16, s40})
  def pairs(xs), do: Enum.map(xs, &wide/1)
  @spec up_to(u8) :: list(u9)
  def up_to(n), do: for(i <- 1..n//1, do: i + 1)
  @spec larger(s16, s16) :: s16
  def larger(x, most), do: max(x, most)
  @spec largest(list(s16)) :: list(s16)
  def largest(xs), do: xs |> Enum.chunk_every(2) |> Enum.map(fn part -> Enum.reduce(part, -32_768, &larger/2) end)
  @spec half(s16) :: s16
  def half(x), do: x >>> 1

  @spec lowered(stream(list(s16, 256))) :: stream(list(s17))
  definstance lowered(lists), on: :fpga, do: lists |> map(&heights/1)
  @spec wides(stream(list(s16))) :: stream(list({s16, s40}))
  definstance wides(lists), on: :fpga, do: lists |> map(&pairs/1)
  @spec made(stream(u8)) :: stream(list(u9))
  definstance made(ns), on: :fpga, do: ns |> map(&up_to/1)
  @spec twos(stream(list(s16))) :: stream(list(s16))
  definstance twos(lists), on: :fpga, do: lists |> map(&largest/1)
  @spec threes(stream(s16)) :: stream(list(s16, 3))
  definstance threes(xs), on: :fpga, do: xs |> map(&half/1) |> chunk_every(3)
  @spec sum(s16, s32) :: s32
  def sum(x, sum), do: x + sum
  @spec total(list(s16)) :: s32
  def total(xs), do: Enum.reduce(xs, 0, &sum/2)
  @spec cut(stream(s16)) :: stream(s32)
  definstance cut(xs), on: :fpga, do: xs |> chunk_every(3) |> map(&total/1)
  @spec flat(stream(list(s16, 256))) :: stream(s17)
  definstance flat(lists), on: :fpga, do: lists |> map(&heights/1) |> concat()
  @spec lowered_beam(stream(list(s16, 256))) :: stream(list(s17))
  definstance lowered_beam(lists), on: :beam, do: lists |> map(&heights/1)
  @spec lowered_nif(stream(list(s16, 256))) :: stream(list(s17))
  definstance lowered_nif(lists), on: :nif, do: lists |> map(&heights/1)

  def run do
    small = [[5, 3, 9], [20, 10]]
    same(:example, lowered(small), [[2, 0, 6], [10, 0]])
    some = [[], numbers(1), numbers(256), [], [], numbers(7), numbers(100), []]
    wanted = for xs <- some, do: heights(xs)
    for _ <- 1..20, do: same(:lowered, lowered(some), wanted)
    same(:beam, lowered_beam(some), wanted)
    same(:binary, lowered(some, as: :binary), for(ys <- wanted, do: EHLS.pack(ys, :s17)))
    same(:empty, lowered([[]]), [[]])
    same(:none, lowered([]), [])
    same(:wides, wides(some), for(xs <- some, do: pairs(xs)))
    # (written out: AtomVM counts 1..0//1 down, so up_to(0) is not [] there)
    same(:made, made([3, 0, 200, 0], out: 205), [[2, 3, 4], [], for(i <- 2..201, do: i), []])
    # (lengths the call does not know: it asks again until every list has ended)
    for _ <- 1..20, do: same(:asked, made([3, 0, 200, 0]), [[2, 3, 4], [], for(i <- 2..201, do: i), []])
    same(:asked_all, made(for(i <- 1..200, do: rem(i * 7, 23) + 1)), for(i <- 1..200, do: up_to(rem(i * 7, 23) + 1)))
    same(:asked_wide, twos(some), for(xs <- some, do: larger_of_two(xs)))
    same(:threes, threes([2, 4, 6, 8, 10, 12]), [[1, 2, 3], [4, 5, 6]])
    same(:flat, flat(small, out: 5), [2, 0, 6, 10, 0])
    # what is over at the end of a call goes on with the next one
    same(:over, for(xs <- [[2, 4], [6, 8], [10], [], [12, 14, 16, 18]], do: threes(xs)), [[], [[1, 2, 3]], [], [], [[4, 5, 6], [7, 8, 9]]])
    same(:cut, for(xs <- [[1, 2, 3, 4, 5], [10, 20, 30], [], [1]], do: cut(xs)), [[6], [19], [], [51]])
    # (calls of all sizes against one of the whole: 167 parts, nothing over for the next)
    xs = numbers(501)
    same(:in_parts, concat(for(part <- parts(xs, 1), do: cut(part))), for([a, b, c] <- whole_threes(xs), do: a + b + c))
    same(:whole, cut(xs), for([a, b, c] <- whole_threes(xs), do: a + b + c))
    same(:in_parts_lists, concat(for(part <- parts(xs, 1), do: threes(part))), whole_threes(for(x <- xs, do: half(x))))
    # without a call: two go in, and the call that brings the third gets the list
    :ok = cut(:stop)
    :ok = cut(:start)
    :ok = cut(:in, [1, 2])
    same(:in, cut([3, 4]), [6])
    :ok = cut(:send, :xs, 5)
    same(:pushed, cut([6]), [15])
    :ok = threes(:stop)
    :ok = threes(:start)
    [] = threes([2, 4])
    :ok = threes(:stop)
    :ok = threes(:start)
    same(:after, threes([2, 4, 6]), [[1, 2, 3]])
    :ok
  end

  def nif do
    some = [[], numbers(256), [], numbers(7), []]
    same(:nif, lowered_nif(some), for(xs <- some, do: heights(xs)))
  end

  # (AtomVM has no Enum.chunk_every)
  defp larger_of_two([x, y | rest]), do: [max(x, y) | larger_of_two(rest)]
  defp larger_of_two(rest), do: rest

  # the time of asking again and again against once: {ms, ms} of 20 calls each
  def times do
    ns = [3, 0, 200, 0]
    {ms(fn -> made(ns) end), ms(fn -> made(ns, out: 205) end)}
  end

  # one request a call, and as many as it takes
  def together(n), do: {together(n, fn k -> {lowered([[0, k]]), [[0, k]]} end, :lowered), together(n, fn k -> {made([k, 1]), [up_to(k), [2]]} end, :made)}

  defp together(n, f, what) do
    me = self()
    for k <- 1..4, do: spawn(fn -> send(me, {:told, tries(n, k, f, {0, 0})}) end)
    told = for _ <- 1..4, do: receive(do: ({:told, t} -> t))
    # (nothing of a mixed call left in the circuit)
    if what == :made, do: {made(:stop), made(:start)}, else: {lowered(:stop), lowered(:start)}
    {sum(for({w, _} <- told, do: w)), sum(for({_, e} <- told, do: e))}
  end

  defp tries(0, _k, _f, sums), do: sums

  defp tries(n, k, f, {wrong, errors}) do
    tries(n - 1, k, f, try do
      {got, wanted} = f.(k)
      if got == wanted, do: {wrong, errors}, else: {wrong + 1, errors}
    catch
      :error, _ -> {wrong, errors + 1}
    end)
  end

  defp sum([]), do: 0
  defp sum([x | xs]), do: x + sum(xs)

  def one(n) do
    t = :erlang.monotonic_time(:millisecond)
    for _ <- 1..n, do: lowered([[0, 1]])
    div((:erlang.monotonic_time(:millisecond) - t) * 1000, n)
  end

  defp ms(f) do
    t = :erlang.monotonic_time(:millisecond)
    for _ <- 1..20, do: f.()
    :erlang.monotonic_time(:millisecond) - t
  end

  defp whole_threes([a, b, c | rest]), do: [[a, b, c] | whole_threes(rest)]
  defp whole_threes(_), do: []

  # one, two, .. of them
  defp parts([], _), do: []
  defp parts(xs, n), do: with({part, rest} <- :lists.split(min(n, length(xs)), xs), do: [part | parts(rest, n + 1)])
  defp concat(lists), do: :lists.append(lists)

  defp numbers(n), do: for(i <- 1..n, do: rem(i * i * 7919, 65_521) - 32_768)

  defp same(_, a, a), do: :ok
  defp same(what, got, wanted), do: :erlang.error({:lists_out, what, got, wanted})
end
