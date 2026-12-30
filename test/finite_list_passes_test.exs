defmodule EHLS.FiniteListPassesTest do
  use ExUnit.Case, async: true

  Code.require_file("cases/finite_list_passes.ex", __DIR__)
  alias FiniteListPasses, as: P

  # the same instances on the CPU
  Code.compile_string(
    File.read!(Path.join(__DIR__, "cases/finite_list_passes.ex"))
    |> String.replace("defmodule FiniteListPasses", "defmodule FiniteListPassesCpu")
    |> String.replace(~r/(definstance \w+\([^)]*\)), do: (.*)/, "\\1, on: :cpu do\n\\2\nend")
    |> String.replace(~r/(definstance \w+\([^)]*\)) do\n/, "\\1, on: :cpu do\n")
  )

  defp random(n, bits), do: for(_ <- 1..n//1, do: :rand.uniform(2 ** bits) - 1 - 2 ** (bits - 1))
  # of any size: a list of small values now and then
  defp lists(most, bits), do: for(_ <- 1..200, do: random(:rand.uniform(most + 1) - 1, :rand.uniform(bits)))

  setup do
    :rand.seed(:exsss, {1, 2, 3})
    :ok
  end

  test "each instance gives what the functions give, empty lists and those of the full length too" do
    m = FiniteListPassesCpu
    ws = lists(9, 32)
    assert Enum.any?(ws, &(&1 == [])) and Enum.any?(ws, &(length(&1) == 9))
    assert P.narrow([70_000, -5]) == [2, 17_500, -2]
    assert apply(m, :narrows, [ws]) == Enum.flat_map(ws, &P.narrow/1)

    xs = lists(8, 16)
    assert apply(m, :aboves, [xs]) == Enum.flat_map(xs, &P.above/1)
    assert apply(m, :arounds, [xs]) == Enum.map(xs, &P.around/1)
    assert apply(m, :all_parts, [xs]) == Enum.flat_map(xs, &P.parts/1)
    assert apply(m, :marks, [xs]) == Enum.flat_map(xs, &P.marked/1)

    # a list may end with the first of a part, for which there is no element
    assert P.by_first([2, 3, 4, 5, 6, 7], 1) == [8, 10, 12, 44] and P.by_first([2], 1) == []
    assert apply(m, :by_firsts, [xs, Enum.map(xs, &length/1)]) == Enum.concat(Enum.zip_with(xs, Enum.map(xs, &length/1), &P.by_first/2))
    pairs = for l <- xs, do: Enum.map(l, &{Bitwise.bsr(&1, 8), Bitwise.band(&1, 255)})
    assert Enum.any?(pairs, &(rem(length(&1), 3) == 1)) and P.with_first([{2, 0}, {3, 1}, {4, 6}, {5, 5}]) == [{2, 2}, {2, -2}]
    assert apply(m, :with_firsts, [pairs]) == Enum.map(pairs, &(&1 |> P.with_first() |> P.total_of()))

    bytes = for l <- xs, do: Enum.map(l, &{Bitwise.bsr(&1, 8), Bitwise.band(&1, 127)})
    assert P.by_place([{1, 2}, {3, 1}, {4, 6}, {5, 7}, {6, 1}]) == [{1, 0, 2}, {2, 1, -2}, {5, 0, 5}]
    assert apply(m, :by_places, [bytes]) == Enum.flat_map(bytes, &P.by_place/1)

    # what follows takes the last element before such an end as the last one
    assert apply(m, :firsts_in_fours, [xs, Enum.map(xs, &length/1)]) == Enum.concat(Enum.zip_with(xs, Enum.map(xs, &length/1), &P.fours(P.by_first(&1, &2))))
    assert apply(m, :firsts_after_one, [xs, Enum.map(xs, &length/1)]) == Enum.concat(Enum.zip_with(xs, Enum.map(xs, &length/1), &P.after_one(P.by_first(&1, &2))))
    assert apply(m, :pairs_in_fours, [pairs]) == Enum.flat_map(pairs, &(&1 |> P.with_first() |> P.in_fours()))
    whole = Enum.filter(xs, &(length(&1) > 1))
    ys = for l <- whole, do: l |> P.by_first(0) |> Enum.chunk_every(4) |> Enum.map(&(length(&1) + 1))
    assert Enum.any?(whole, &(length(&1) == 5))
    assert apply(m, :firsts_gathered, [whole, Enum.map(whole, fn _ -> 3 end), ys]) == Enum.concat(Enum.zip_with(whole, ys, &P.gathered(P.by_first(&1, 3), &2)))

    # two of different lengths
    by = for l <- lists(9, 16), do: Enum.map(l, &abs/1)
    assert Enum.any?(Enum.zip(ws, by), fn {a, b} -> length(a) > length(b) end)
    assert apply(m, :scales, [ws, by]) == Enum.concat(Enum.zip_with(ws, by, &P.scaled/2))
    ys = for l <- lists(9, 8), do: Enum.map(l, &{&1, abs(&1)})
    assert apply(m, :inners, [xs, ys]) == Enum.zip_with(xs, ys, &P.inner/2)

    short = Enum.map(xs, &Enum.take(&1, 8))
    assert apply(m, :shadows, [short]) == Enum.map(short, &P.shadow/1)
    assert apply(m, :branches, [short]) ==
             Enum.map(short, &(P.around(&1) - P.shadow(&1) + (&1 |> P.narrow8() |> P.total()) - P.around(&1)))

    assert apply(m, :outers, [short]) == Enum.flat_map(short, &P.outer/1)
    kept = Enum.map(ys, &Enum.take(&1, 8))
    assert apply(m, :nameds, [xs, kept]) == Enum.concat(Enum.zip_with(xs, kept, &P.named/2))
    assert apply(m, :swaps, [xs, ys]) == Enum.concat(Enum.zip_with(xs, ys, &P.swapped/2))
    assert apply(m, :rennis, [xs, ys]) == Enum.zip_with(xs, ys, &P.renni/2)

    whole = fn w, b -> w |> P.scaled(b) |> P.cut() |> P.narrow() |> P.marked() |> P.parts9() end
    assert apply(m, :finished, [ws, by]) == Enum.concat(Enum.zip_with(ws, by, whole))
    # one call after the other
    for {w, b} <- Enum.zip(Enum.take(ws, 20), by), do: assert(apply(m, :finished, [[w], [b]]) == whole.(w, b))
  end

  test "a list in two pieces to a CPU's part" do
    alias EHLS.CpuInstance, as: C
    assert C.again([], [{5, 1, 0}]) == {[], [{5, 1, 0}]}
    assert C.again([{5, 1, 0}], [{6, 1, 1}, {0, 0, 1}, {7, 1, 0}]) == {[{0, 5, 1, 0}, {0, 6, 1, 1}, {1, 5, 1, 0}, {1, 6, 1, 1}, {0, 0, 0, 1}, {1, 0, 0, 1}], [{7, 1, 0}]}
    # the first list goes on: what is left of it is dropped, in the next call too
    assert {[{{1, 2}, 1, 1}], 1, [], [{3, 1, 1}]} = C.pairs(0, [{1, 1, 0}, {9, 1, 0}], [{2, 1, 1}, {3, 1, 1}])
    assert {[{{4, 3}, 1, 1}], 0, [], []} = C.pairs(1, [{9, 1, 1}, {4, 1, 1}], [{3, 1, 1}])
    assert {[{{0, 3}, 0, 1}], 2, [], []} = C.pairs(0, [{0, 0, 1}], [{3, 1, 0}, {4, 1, 0}])
  end

  test "the check's random elements: each list twice, as the circuit's part gives it" do
    legal = EHLS.FiniteList.legal(for(i <- 1..3000, do: [5, i, 5, 5]), [0, nil, -4])
    assert length(legal) == 3000
    lists = legal |> Enum.chunk_while([], fn e, l -> if(List.last(e) == 1, do: {:cont, Enum.reverse([e | l]), []}, else: {:cont, [e | l]}) end, &{:cont, &1})
    for [a, b] <- Enum.chunk_every(lists, 2, 2, :discard), do: assert(Enum.map(a, &[1 | tl(&1)]) == b and hd(hd(a)) == 0)
    sizes = lists |> Enum.map(fn l -> l |> Enum.map(&Enum.at(&1, 2)) |> Enum.sum() end) |> Enum.uniq() |> Enum.sort()
    assert sizes == [0, 1, 2, 3, 4]
  end

  defp message(code) do
    assert_raise(CompileError, fn -> Code.compile_string("defmodule FiniteListPassesError#{System.unique_integer([:positive])} do\nuse EHLS\n@spec add(u8, u16) :: u16\ndef add(x, acc), do: x + acc\n#{code}\nend") end).description
  end

  test "what a circuit cannot do says why" do
    one = "\n@spec i(stream(list(u8))) :: stream(u16)\ndefinstance i(a), do: a |> map(&f/1) |> concat()"
    two = "\n@spec i(stream(list(u8)), stream(list(u8))) :: stream(u16)\ndefinstance i(a, b), do: zip_with(a, b, &f/2) |> concat()"

    for {code, text} <- [
          {"@spec f(list(u8)) :: list(u16)\ndef f(xs) do\ns = Enum.reduce(xs, 0, &add/2)\nEnum.map(xs, fn x -> x + s end)\nend" <> one, "xs is gone through twice, so the circuit keeps it: write its longest length, list(u8, n)"},
          {"@spec f(list(u8, 4)) :: list(u16)\ndef f(xs) do\ns = Enum.reduce(xs, 0, fn x, a -> x + a end)\nEnum.map(xs, fn x -> x + s end)\nend" <> one, "how wide the accumulator"},
          {"@spec f(list(u8, 4)) :: u16\ndef f(xs), do: [1 | Enum.map(xs, fn x -> x end)]\n@spec i(stream(list(u8, 4))) :: stream(u16)\ndefinstance i(a), do: a |> map(&f/1)", "[value | list] is a list"},
          {"@spec f(list(u8), list(u8)) :: u16\ndef f(a, b), do: Enum.zip_with(a, b, fn x, y -> x + y end)\n@spec i(stream(list(u8)), stream(list(u8))) :: stream(u16)\ndefinstance i(a, b), do: zip_with(a, b, &f/2)", "Enum.zip_with gives a list"},
          {"@spec f(list(u8), list(u8)) :: list(u16)\ndef f(a, _b), do: Enum.zip_with(a, a, fn x, y -> x + y end)" <> two, "one list twice"},
          {"@spec f(list(u8), list(u8)) :: list(u16)\ndef f(a, b) do\ns = Enum.reduce(a, 0, &add/2)\nEnum.zip_with(a, b, fn x, y -> x + y + s end)\nend" <> two, "not there yet"},
          {"@spec f(list(u8, 4)) :: list(u8)\ndef f(xs) do\ns = Enum.reduce(xs, 0, &add/2)\nEnum.map(xs, fn x -> if(s > 9, do: x, else: 0) end)\nend\n" <>
             "@spec same(list(u8)) :: list(u8)\ndef same(xs), do: Enum.map(xs, fn x -> x end)\n@spec g(list(u8), list(u8)) :: list(u9)\ndef g(a, b), do: Enum.zip_with(a, b, fn x, y -> x + y end)\n" <>
             "@spec i(stream(list(u8))) :: stream(u9)\ndefinstance i(a) do\ny = a |> map(&same/1)\nzip_with(y, map(y, &f/1), &g/2) |> concat()\nend", "the other cannot wait that long"},
          {"@spec f(list(u8)) :: list(u16)\ndef f(xs), do: xs |> Enum.chunk_every(16) |> Enum.map(fn p -> Enum.reduce(p, 0, &add/2) end)\n" <>
             "@spec same(list(u8)) :: list(u8)\ndef same(xs), do: Enum.map(xs, fn x -> x end)\n@spec g(list(u8), list(u16)) :: list(u17)\ndef g(a, b), do: Enum.zip_with(a, b, fn x, y -> x + y end)\n" <>
             "@spec i(stream(list(u8))) :: stream(u17)\ndefinstance i(a) do\ny = a |> map(&same/1)\nzip_with(y, map(y, &f/1), &g/2) |> concat()\nend", "does not give an element for each it takes"},
          {"@spec f(list(u8, 4)) :: list(u8)\ndef f(xs) do\ns = Enum.reduce(xs, 0, &add/2)\nEnum.map(xs, fn x -> if(s > 9, do: x, else: 0) end)\nend\n" <>
             "@spec same(list(u8)) :: list(u8)\ndef same(xs), do: Enum.map(xs, fn x -> x end)\n@spec g(u8, u8) :: u9\ndef g(a, b), do: a + b\n" <>
             "@spec i(stream(list(u8))) :: stream(u9)\ndefinstance i(a) do\ny = a |> map(&same/1)\nzip_with(y |> map(&same/1) |> concat(), y |> map(&f/1) |> concat(), &g/2)\nend", "takes its whole list before"},
          {"@spec f(list(u8), list(u8, 4)) :: u16\ndef f(xs, ws) do\na = Enum.reduce(ws, 0, &add/2)\nb = Enum.reduce(xs, 0, &add/2)\nEnum.zip_reduce(xs, ws, length(ws), fn x, y, acc -> acc + x * a + y * b end)\nend\n@spec i(stream(list(u8)), stream(list(u8, 4))) :: stream(u16)\ndefinstance i(a, b), do: zip_with(a, b, &f/2)", "xs is gone through twice, and ws kept"},
          {"@spec f(list(u8)) :: list(u16)\ndef f(xs), do: xs |> Enum.chunk_every(3) |> Enum.flat_map(fn [a | r] -> Enum.map(r, fn x -> x + a + length(r) end) end)\n@spec i(stream(list(u8))) :: stream(u16)\ndefinstance i(a), do: a |> map(&f/1) |> concat()", "r is gone through once"},
          {"@spec f(list(u8)) :: list(u16)\ndef f(xs), do: xs |> Enum.chunk_every(1) |> Enum.flat_map(fn [a | r] -> Enum.map(r, &(&1 + a)) end)\n@spec i(stream(list(u8))) :: stream(u16)\ndefinstance i(a), do: a |> map(&f/1) |> concat()", "an integer from 2 on"},
          {"@spec f(list(u8)) :: list(u16)\ndef f(xs), do: [1 | xs |> Enum.chunk_every(3) |> Enum.flat_map(fn [a | r] -> Enum.map(r, &(&1 + a)) end)]\n@spec i(stream(list(u8))) :: stream(u16)\ndefinstance i(a), do: a |> map(&f/1) |> concat()", "is not there yet"},
          {"@spec f(list(u8)) :: list(u8)\ndef f(xs), do: xs |> Enum.chunk_every(3) |> Enum.flat_map(fn [a | r] -> Enum.map(r, &(&1 + a &&& 255)) end)\n" <>
             "@spec g(list(u8), list(u8)) :: list(u17)\ndef g(a, b), do: Enum.zip_with(a, b, fn x, y -> x + y end)\n" <>
             "@spec i(stream(list(u8))) :: stream(u17)\ndefinstance i(a) do\ny = a |> map(&f/1)\nzip_with(y, map(y, &f/1), &g/2) |> concat()\nend", "does not give an element for each it takes"}
        ] do
      assert message(code) =~ text
    end
  end

  test "nothing is computed for a part's first element" do
    [{m, _}] =
      Code.compile_string("""
      defmodule FiniteListByScale do
        use EHLS
        @spec by_scale(list(u8)) :: list(u8)
        def by_scale(xs), do: xs |> Enum.chunk_every(3) |> Enum.flat_map(fn [scale | rest] -> Enum.map(rest, fn x -> div(x, scale) end) end)
        @spec scaled(stream(list(u8))) :: stream(u8)
        definstance scaled(xs), on: :cpu do
          xs |> map(&by_scale/1) |> concat()
        end
        @spec by_scale_kept(list(u8)) :: u16
        def by_scale_kept(xs), do: Enum.reduce(xs, 0, &sum/2)
        @spec sum(u8, u16) :: u16
        def sum(x, acc), do: unsigned(x + acc, 16)
        @spec sums(stream(list(u8))) :: stream(u16)
        definstance sums(xs), on: :cpu do
          xs |> map(&by_scale/1) |> map(&by_scale_kept/1)
        end
      end
      """)

    assert apply(m, :scaled, [[[2, 9, 6, 5], [7], [], [3, 9]]]) == [4, 3, 3]
    assert apply(m, :sums, [[[2, 9, 6, 5], [7], [], [3, 9]]]) == [7, 0, 0, 3]
  end

  @tag :circt
  @tag :tmp_dir
  @tag timeout: 120_000
  test "the circuits give what the functions give, an element a clock", %{tmp_dir: dir} do
    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Sim.run(["--out", dir, "--vectors", "400", Path.join(__DIR__, "cases/finite_list_passes.ex")]) end)
    assert out =~ "of 21 instance(s) in simulation", out
    refute out =~ ~r/MISMATCH|TIMEOUT|errors=[1-9]/, out
    log = File.read!(Path.join(dir, "hw/finite_list_passes_narrow__list_concat.static.log"))
    assert log =~ "a pipeline of", log
  end
end
