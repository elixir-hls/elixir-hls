defmodule EHLS.FiniteListAccumulatorTest do
  use ExUnit.Case, async: true

  Code.require_file("cases/finite_list_accumulator.ex", __DIR__)
  alias FiniteListAccumulator, as: A

  Code.compile_string(
    File.read!(Path.join(__DIR__, "cases/finite_list_accumulator.ex"))
    |> String.replace("defmodule FiniteListAccumulator", "defmodule FiniteListAccumulatorCpu")
    |> String.replace(~r/(definstance \w+\([^)]*\)), do: (.*)/, "\\1, on: :cpu do\n\\2\nend")
  )

  defp random(n, bits), do: for(_ <- 1..n//1, do: :rand.uniform(2 ** bits) - 1 - 2 ** (bits - 1))

  # {a list of parts, how many of the other list}: no part, a short last one, more or fewer of the other
  defp shape(size) do
    rows = :rand.uniform(6) - 1
    {max(rows * size - Enum.random([0, 0, :rand.uniform(size) - 1]), 0), max(rows + Enum.random(-2..2), 0)}
  end

  setup do
    :rand.seed(:exsss, {1, 2, 3})
    :ok
  end

  test "each instance gives what the functions give" do
    m = FiniteListAccumulatorCpu
    cases = for _ <- 1..300, n = :rand.uniform(15), {nx, np} = shape(n), do: {random(nx, 16), Enum.map(random(np, 8), &{&1 + 128, rem(abs(&1), 8)}), n}
    assert Enum.any?(cases, &(elem(&1, 0) == [])) and Enum.any?(cases, &(elem(&1, 1) == []))
    [xs, ps, ns] = for i <- 0..2, do: Enum.map(cases, &elem(&1, i))
    wanted = Enum.zip_with([xs, ps, ns], fn [x, p, n] -> A.average(x, p, n) end)
    assert m.averages(xs, ps, ns) == Enum.concat(wanted)
    for {{x, p, n}, w} <- Enum.zip(Enum.take(cases, 30), wanted), do: assert(m.averages([x], [p], [n]) == w)

    fives = for _ <- 1..300, {nx, np} = shape(5), do: {random(np, 8), Enum.zip(random(nx, 16), random(nx, 16))}
    {signs, xs} = Enum.unzip(fives)
    assert m.mixes(signs, xs) == Enum.concat(Enum.zip_with(signs, xs, &A.mixed/2))

    ones = for _ <- 1..100, {nx, np} = shape(1), do: {random(nx, 4), random(np, 4)}
    {xs, ys} = Enum.unzip(ones)
    assert m.narrows(xs, ys, List.duplicate(1, 100)) == Enum.concat(Enum.zip_with(xs, ys, &A.narrow(&1, &2, 1)))

    cases = for _ <- 1..200, n = :rand.uniform(31), {nx, np} = shape(n), do: [random(1, 8) |> hd(), random(nx, 16), n, random(np, 8)]
    [ls, xs, ns, ys] = Enum.zip_with(cases, & &1)
    assert m.froms(ls, xs, ns, ys) == Enum.flat_map(cases, &apply(A, :from, &1))
  end

  test "a part has an element" do
    assert_raise ArgumentError, ~r/a part has one element at least/, fn -> FiniteListAccumulatorCpu.averages([[1]], [[{1, 1}]], [0]) end
  end

  test "the check's random elements follow each other as the block gives them" do
    es = for i <- 1..3000, do: [i, 0, rem(i, 7), i, i, 0, 0, 0, 0, 0, 0]
    made = EHLS.FiniteList.legal(es, ["rows", 1, 1, 1, nil, 3])
    assert length(made) == 3000
    # a value the same for the whole list, which ends with a place
    for l <- made |> Enum.chunk_while([], fn e, a -> if(List.last(e) == 1, do: {:cont, [e | a], []}, else: {:cont, [e | a]}) end, fn _ -> {:cont, []} end),
        do: assert(l |> Enum.map(&{hd(&1), Enum.at(&1, 2)}) |> Enum.uniq() |> length() == 1)
    assert Enum.count(made, &(Enum.at(&1, 1) == 1)) > 300 and Enum.any?(made, &match?([_, 0, _, _, _, 1, 0, 0 | _], &1)) and Enum.any?(made, &match?([_, 0, _, _, _, 0, 1, 0 | _], &1))
  end

  test "what is refused says why" do
    f = fn head, body ->
      Code.compile_string("defmodule FiniteListAccumulatorNo do\nuse EHLS\n@spec add(s16, s32) :: s32\ndef add(x, a), do: a + x\n@spec m(s16, s16, s32) :: s32\ndef m(x, y, a), do: a + x * y\n@spec #{head}\n#{body}\nend")
    end

    ok = "xs |> Enum.chunk_every(n) |> Enum.zip_reduce(ys, List.duplicate(0, n), fn x, y, acc -> Enum.zip_with(x, acc, &m(&1, y, &2)) end)"
    i = "\n@spec i(stream(list(s16)), stream(list(s16)), stream(u8)) :: stream(s32)\ndefinstance i(a, b, c), do: zip_with([a, b, c], fn [a, b, c] -> f(a, b, c) end) |> concat()"

    for {head, body, message} <- [
          {"f(list(s16), list(s16), u8) :: list(s32)", "def f(xs, ys, n), do: #{String.replace(ok, "duplicate(0, n)", "duplicate(0, 4)")}" <> i, "are of one size, got n and 4"},
          {"f(list(s16), list(s16), u8) :: list(s32)", "def f(xs, ys, n) do\nn = max(n, 2)\n#{ok}\nend" <> i, "n is bound again"},
          {"f(list(s16), list(s16), u32) :: list(s32)", "def f(xs, ys, n), do: #{ok}" <> String.replace(i, "stream(u8)", "stream(u32)"), "n is a u32"},
          {"f(list(s16), list(s16), s8) :: list(s32)", "def f(xs, ys, n), do: #{ok}" <> String.replace(i, "stream(u8)", "stream(s8)"), "an argument of a type uN, got n"},
          {"f(list(s16), list(s16), u8) :: list(s32)", "def f(xs, ys, n) do\nt = Enum.reduce(ys, 0, &add/2)\n#{String.replace(ok, "&m(&1, y, &2)", "&m(&1, t, &2)")}\nend" <> i, "t is known only at the lists' end"},
          {"f(list(s16), list(s16), u8) :: list(s32)", "def f(xs, ys, n), do: #{String.replace(ok, "Enum.zip_with(x, acc, &m(&1, y, &2))", "Enum.map(acc, &(&1 + y))")}" <> i, "Enum.zip_with of the part and the accumulator"},
          {"f(list(s16), list(s16), u8) :: list(s32)", "def f(xs, ys, n), do: #{String.replace(ok, "&m(&1, y, &2)", "&(&1 * y + &2)")} |> Enum.map(&(&1 + 1))" <> i, "how wide the elements of the accumulator are"},
          {"f(list(s16), list(s16), u8) :: list(s32)", "def f(xs, ys, n), do: #{ok}\n@spec same(s16) :: s16\ndef same(x), do: x\n@spec i(stream(list(s16)), stream(u8)) :: stream(s32)\ndefinstance i(a, c) do\nb = a |> map(&all/1)\nzip_with([b, b |> map(&all/1), c], fn [x, y, n] -> f(x, y, n) end) |> concat()\nend\n@spec all(list(s16)) :: list(s16)\ndef all(xs), do: Enum.map(xs, &same/1)", "come from one stream"}
        ] do
      e = assert_raise(CompileError, fn -> f.(head, body) end)
      assert Exception.message(e) =~ message
    end
  end

  @tag :circt
  @tag :tmp_dir
  @tag timeout: 120_000
  test "the circuits equal the functions, an element a clock", %{tmp_dir: dir} do
    {log, code} =
      System.cmd("mix", ["ehls.sim", "--out", dir, "--vectors", "4000", Path.expand("cases/finite_list_accumulator.ex", __DIR__)], env: [{"EHLS_SOC", "litex"}], stderr_to_stdout: true)

    assert code == 0, log
    for i <- ~w(averages mixes narrows froms), do: assert(log =~ ~r/RESULT #{i}\[\S+: .*errors=0/, i)
    for f <- ~w(average mixed narrow from), do: assert(log =~ ~r/RESULT \S*#{f}__list_concat\S*: .*errors=0.*pipelined/, f <> log)
  end
end
