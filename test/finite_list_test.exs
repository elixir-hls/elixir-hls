defmodule EHLS.FiniteListTest do
  use ExUnit.Case, async: true

  Code.require_file("cases/finite_list_cases.ex", __DIR__)
  alias FiniteListCases, as: C

  # a list as a circuit takes it: its elements, each with whether there is one and whether it is the last
  defp tokens([], zero), do: [{zero, 0, 1}]
  defp tokens(list, _zero), do: Enum.with_index(list, 1) |> Enum.map(fn {x, i} -> {x, 1, if(i == length(list), do: 1, else: 0)} end)

  # two lists in turns, the kept one first
  defp turns(kept, flow, zk, zf) do
    for({x, some, last} <- tokens(kept, zk), do: {0, x, zf, some, last}) ++ for {x, some, last} <- tokens(flow, zf), do: {1, zk, x, some, last}
  end

  defp lists([]), do: []

  defp lists(tokens) do
    {list, [last | rest]} = Enum.split_while(tokens, &(elem(&1, 2) == 0))
    [for({x, 1, _} <- list ++ [last], do: x) | lists(rest)]
  end

  defp run(f, tokens, init), do: elem(EHLS.run_cpu(f, tokens, init), 0)
  defp random(n, bits), do: for(_ <- 1..n//1, do: :rand.uniform(2 ** bits) - 1 - 2 ** (bits - 1))
  defp words(n, bits), do: for(_ <- 1..n//1, do: List.to_tuple(random(4, bits)))
  defp repeat(f), do: for(_ <- 1..300, do: f.())

  setup do
    :rand.seed(:exsss, {1, 2, 3})
    :ok
  end

  test "a matrix times a vector: what the function gives, list after list, the parts as long as the vector, the last one shorter" do
    z = {0, 0, 0, 0}
    cases = repeat(fn -> {words(:rand.uniform(8), 16), words(:rand.uniform(30) - 1, 8)} end)
    wanted = Enum.flat_map(cases, fn {x, w} -> C.product(x, w) end)
    tokens = Enum.flat_map(cases, fn {x, w} -> turns(x, w, z, z) end)
    assert run(&C.product__list_concat/2, tokens, {0, 0, 0, Tuple.duplicate(z, 8)}) == wanted
  end

  test "reductions, of one list and of two whose shorter one ends it, the empty ones too" do
    cases = repeat(fn -> {random(:rand.uniform(12) - 1, 8), random(:rand.uniform(6) - 1, 8)} end)
    wanted = for {a, b} <- cases, do: C.inner(a, b)
    tokens = Enum.flat_map(cases, fn {a, b} -> elem(EHLS.CpuInstance.pairs(0, tokens(a, 0), tokens(b, 0)), 0) end)
    assert run(&C.inner__list/2, tokens, 7) == wanted

    xs = repeat(fn -> random(:rand.uniform(9) - 1, 16) end)
    assert run(&C.energy__list/2, Enum.flat_map(xs, &tokens(&1, 0)), 0) == Enum.map(xs, &C.energy/1)
    assert run(&C.ranges__list/2, Enum.flat_map(xs, &tokens(&1, 0)), {0, 0}) == Enum.map(xs, &C.ranges/1)
  end

  test "parts of a number of elements" do
    xs = repeat(fn -> Enum.map(random(:rand.uniform(12) - 1, 8), &(&1 + 128)) end)
    assert run(&C.sums__list_concat/2, Enum.flat_map(xs, &tokens(&1, 0)), {0, 1}) == Enum.flat_map(xs, &C.sums/1)
  end

  test "a list out: its end goes with it" do
    xs = repeat(fn -> random(:rand.uniform(5) - 1, 16) end)
    assert xs |> Enum.flat_map(&tokens(&1, 0)) |> Enum.map(&C.twices__list/1) |> lists() == Enum.map(xs, &C.twices/1)
    assert run(&C.twices__list_concat/2, Enum.flat_map(xs, &tokens(&1, 0)), 0) == Enum.flat_map(xs, &C.twices/1)
  end

  test "the kept list's length in the calculation" do
    cases = repeat(fn -> {List.duplicate(9, :rand.uniform(5) - 1), Enum.map(random(:rand.uniform(6) - 1, 8), &(&1 + 128))} end)
    tokens = Enum.flat_map(cases, fn {g, x} -> turns(g, x, 0, 0) end)
    assert run(&C.scaled__list_concat/2, tokens, {0, 0, {0, 0, 0, 0}}) == Enum.flat_map(cases, fn {g, x} -> C.scaled(g, x) end)

    xs = Enum.map(cases, &elem(&1, 1))
    ks = repeat(fn -> Enum.map(random(:rand.uniform(4) - 1, 8), &(&1 + 128)) end)
    assert apply(FiniteListCpu, :offset, [xs, ks]) == Enum.concat(Enum.zip_with(xs, ks, &C.offsets/2))
  end

  test "the check's random elements are lists as they follow each other" do
    es = for _ <- 1..3000, do: [7, 1, 2, 5, 5]
    legal = EHLS.FiniteList.legal(es, [1, 4, nil])
    assert length(legal) == 3000
    lengths = fn w -> legal |> Enum.chunk_by(&hd/1) |> Enum.drop(-1) |> Enum.filter(&(hd(hd(&1)) == w)) |> Enum.map(fn l -> Enum.sum(Enum.map(l, &Enum.at(&1, 3))) end) end
    assert lengths.(0) |> Enum.uniq() |> Enum.sort() == [1, 2, 3, 4]
    assert 0 in lengths.(1) and Enum.max(lengths.(1)) > 8
    # no list longer than its type says, the flowing one either
    longest = fn legal -> legal |> Enum.chunk_while(0, fn e, n -> n = n + Enum.at(e, -2); if(List.last(e) == 1, do: {:cont, n, 0}, else: {:cont, n}) end, &{:cont, &1}) |> Enum.max() end
    assert longest.(EHLS.FiniteList.legal(es, [0, nil, 4])) == 4
    assert longest.(EHLS.FiniteList.legal(es, [1, 2, 3])) == 3
  end

  test "a function of lists of another module, with the functions and the attributes it uses" do
    Code.compile_string("""
    defmodule FiniteListThere do
      use EHLS
      @k 3
      @spec mac(s8, s16, s40) :: s40
      def mac(w, x, acc), do: acc + part(w, x) * @k
      def part(w, x), do: w * x
      @spec product(list(s16, 8), list(s8)) :: list(s40)
      def product(x, ws), do: ws |> Enum.chunk_every(length(x)) |> Enum.map(fn row -> Enum.zip_reduce(row, x, 0, &mac/3) end)
    end
    defmodule FiniteListHere do
      use EHLS
      @spec one(stream(list(s16, 8)), stream(list(s8))) :: stream(s40)
      definstance one(x, ws), on: :cpu do
        zip_with(x, ws, &FiniteListThere.product/2) |> concat()
      end
      @spec circuit(stream(list(s16, 8)), stream(list(s8))) :: stream(s40)
      definstance circuit(x, ws), on: :fpga do
        zip_with(x, ws, &FiniteListThere.product/2) |> concat()
      end
    end
    """)

    assert apply(FiniteListHere, :one, [[[1, 2]], [[3, 4, 5]]]) == [33, 15]
  end

  defp message(code) do
    assert_raise(CompileError, fn -> Code.compile_string("defmodule FiniteListError#{System.unique_integer([:positive])} do\nuse EHLS\n#{code}\nend") end).description
  end

  test "what a circuit cannot do says why" do
    add = "@spec add(u8, u16) :: u16\ndef add(x, acc), do: x + acc\n"
    sum = add <> "@spec sum(list(u8)) :: u16\ndef sum(xs), do: Enum.reduce(xs, 0, &add/2)\n"
    list = "@spec same(list(u8)) :: list(u8)\ndef same(xs), do: Enum.map(xs, fn x -> x end)\n"

    for {code, text} <- [
          {"@spec f(list(u8), list(u8)) :: u16\ndef f(a, b), do: Enum.zip_reduce(a, b, length(b), fn x, y, acc -> acc + x * y end)\n@spec i(stream(list(u8)), stream(list(u8))) :: stream(u16)\ndefinstance i(a, b), do: zip_with(a, b, &f/2)", "write its longest length, list(u8, n)"},
          {add <> "@spec f(list(u8)) :: list(u16)\ndef f(xs), do: Enum.map(xs, fn x -> x + Enum.reduce(xs, 0, &add/2) end)\n@spec i(stream(list(u8))) :: stream(u16)\ndefinstance i(a), do: a |> map(&f/1) |> concat()", "xs is gone through twice, so the circuit keeps it"},
          {"@spec f(list(u8)) :: list(u8)\ndef f(xs), do: Enum.sort(xs)\n@spec i(stream(list(u8))) :: stream(u8)\ndefinstance i(a), do: a |> map(&f/1) |> concat()", "of lists a circuit can compute"},
          {list <> "@spec one(u8) :: u8\ndef one(x), do: x\n@spec i(stream(list(u8))) :: stream(u8)\ndefinstance i(a), do: a |> map(&same/1) |> map(&one/1)", "gives lists: concat()"},
          {sum <> "@spec one(u8) :: u8\ndef one(x), do: x\n@spec i(stream(u8)) :: stream(u16)\ndefinstance i(a), do: a |> map(&one/1) |> map(&sum/1)", "sum takes a list, and what comes before it gives single values"},
          {sum <> "@spec i(stream(list(u8))) :: stream(u16)\ndefinstance i(a), do: a |> map(&sum/1) |> concat()", "sum gives a single value"},
          {sum <> "@spec i(stream(list(u8)), stream(list(u8))) :: stream(u16)\ndefinstance i(a, b), do: zip_with(a, b, &sum/2)", "sum takes 1 argument"},
          {list <> "@spec p(list(u8, 4), list(u8)) :: u16\ndef p(a, b), do: Enum.zip_reduce(a, b, length(a), fn x, y, acc -> acc + x * y end)\n" <>
             "@spec i(stream(list(u8))) :: stream(u16)\ndefinstance i(a) do\ny = a |> map(&same/1)\nzip_with(y, y, &p/2)\nend", "come from one stream"},
          {list <> "@spec one(u8) :: u8\ndef one(x), do: x\n@spec i(stream(list(u8))) :: stream(u8)\ndefinstance i(a), do: a |> map(&same/1) |> concat() |> map(&one/1, on: :cpu)", "runs in one place"},
          {sum <> "@spec i(stream(list(u8))) :: stream(u16)\ndefinstance i(a), do: a |> map(&sum/1, on: :cpu)", "runs in one place"},
          {sum <> "@spec i(u8) :: u16\ndefinstance i(x), do: sum(x)", "x is u8 in its @spec, and sum takes list(u8)"},
          {"@spec f(list(u8, 4), u8) :: u16\ndef f(xs, k), do: length(xs) + k\n@spec i(stream(list(u8, 4)), stream(u8)) :: stream(u16)\ndefinstance i(a, b), do: zip_with(a, b, &f/2)", "of lists a circuit can compute"},
          {"@spec f(list(u8)) :: u16\ndef f([x | _]), do: x\n@spec i(stream(list(u8))) :: stream(u16)\ndefinstance i(a), do: a |> map(&f/1)", "a list is taken by a name"},
          {"@spec f(list(u8)) :: list(u16)\ndef f(xs), do: xs |> Enum.chunk_every(length(xs)) |> Enum.map(fn p -> Enum.sum(p) end)\n@spec i(stream(list(u8))) :: stream(u16)\ndefinstance i(a), do: a |> map(&f/1) |> concat()", "f: "},
          {"@spec f(list(u8)) :: u16\ndef f(xs), do: Enum.reduce(xs, 0, fn x, acc -> x + acc end) + 1\n@spec i(stream(list(u8))) :: stream(u16)\ndefinstance i(a), do: a |> map(&f/1)", "how wide the accumulator"}
        ] do
      assert message(code) =~ text
    end
  end

  test "EHLS.Stream.concat/1, as Stream's: a pipe as it is written, on the PC" do
    import EHLS.Stream
    xs = [[{1, 2, 3, 4}, {5, 6, 7, 8}], [{1, 1, 1, 1}]]
    ws = [for(i <- 1..5, do: {i, 1, 0, 1}), [{2, 2, 2, 2}]]
    assert xs |> zip_with(ws, &C.product/2) |> concat() |> Enum.to_list() == Enum.flat_map(Enum.zip(xs, ws), fn {x, w} -> C.product(x, w) end)
  end

  # the same instances on the CPU, as mix test runs an application's by default
  Code.compile_string(
    File.read!(Path.join(__DIR__, "cases/finite_list_cases.ex"))
    |> String.replace("defmodule FiniteListCases", "defmodule FiniteListCpu")
    |> String.replace(~r/(definstance \w+\([^)]*\)), do: (.*)/, "\\1, on: :cpu do\n\\2\nend")
  )

  test "on the CPU: lists in, several in one call and one call after the other" do
    m = FiniteListCpu
    xs = [[{1, 2, 3, 4}, {5, 6, 7, 8}], [{1, 1, 1, 1}]]
    ws = [for(i <- 1..5, do: {i, 1, 0, 1}), [{2, 2, 2, 2}]]
    want = for {x, w} <- Enum.zip(xs, ws), do: C.product(x, w)
    assert apply(m, :matrix, [xs, ws]) == Enum.concat(want)
    for {x, w, y} <- Enum.zip([xs, ws, want]), do: assert(apply(m, :matrix, [[x], [w]]) == y)
    # the arguments in their order, the kept one being the second
    assert apply(m, :inners, [[[1, 2, 3], []], [[4, 5], [6]]]) == [C.inner([1, 2, 3], [4, 5]), C.inner([], [6])]
    assert apply(m, :energies, [[[1, 2], [], [3]]]) == [5, 0, 9]
    assert apply(m, :doubled_energy, [[[1, 2], [], [3]]]) == [20, 0, 36]
    assert apply(m, :summed, [[[1, 2, 3, 4]]]) == [8, 6]
  end

  @tag :circt
  @tag :tmp_dir
  @tag timeout: 120_000
  test "the circuits give what the functions give", %{tmp_dir: dir} do
    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Sim.run(["--out", dir, "--vectors", "400", Path.join(__DIR__, "cases/finite_list_cases.ex")]) end)
    assert out =~ "10 piece(s) of 10 instance(s) in simulation", out
    refute out =~ ~r/MISMATCH|TIMEOUT|errors=[1-9]/, out
    # an element a clock, the memory in the circuit
    log = File.read!(Path.join(dir, "hw/finite_list_cases_product__list_concat__m_hw__kept.static.log"))
    assert log =~ "a pipeline of", log
  end

  test "a function of lists that is not placed is Elixir's alone" do
    Code.compile_string("defmodule FiniteListPlain do\nuse EHLS\n@spec f(list(u8)) :: list(u8)\ndef f(xs), do: Enum.sort(xs)\nend")
    assert apply(FiniteListPlain, :f, [[3, 1, 2]]) == [1, 2, 3]
  end
end
