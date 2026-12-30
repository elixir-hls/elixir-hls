defmodule EHLS.FiniteListBesideTest do
  use ExUnit.Case, async: true

  Code.require_file("cases/finite_list_beside.ex", __DIR__)
  alias FiniteListBeside, as: B

  # the same instances on the CPU
  Code.compile_string(
    File.read!(Path.join(__DIR__, "cases/finite_list_beside.ex"))
    |> String.replace("defmodule FiniteListBeside", "defmodule FiniteListBesideCpu")
    |> String.replace(~r/(definstance \w+\([^)]*\)), do: (.*)/, "\\1, on: :cpu do\n\\2\nend")
  )

  defp random(n, bits), do: for(_ <- 1..n//1, do: :rand.uniform(2 ** bits) - 1 - 2 ** (bits - 1))
  defp lists(most, bits), do: for(_ <- 1..200, do: random(:rand.uniform(most + 1) - 1, :rand.uniform(bits)))

  setup do
    :rand.seed(:exsss, {1, 2, 3})
    :ok
  end

  test "a value for each list: each instance gives what the functions give" do
    m = FiniteListBesideCpu
    {xs, us} = {lists(9, 16), lists(9, 16)}
    assert Enum.any?(xs, &(&1 == []))
    by = random(200, 8)
    small = Enum.map(by, &Bitwise.band(&1, 15))
    from = Enum.zip(random(200, 16), Enum.map(by, &Bitwise.band(&1, 1)))
    assert apply(m, :gate, [xs, us, by]) == Enum.concat(Enum.zip_with([xs, us, by], fn [x, u, b] -> B.gates(x, u, b) end))
    assert apply(m, :shift, [small, xs]) == Enum.concat(Enum.zip_with(small, xs, &B.shifted/2))
    # (a value of its own for the empty list too)
    assert apply(m, :totals, [xs, from]) == Enum.zip_with(xs, from, &B.total/2)
    assert apply(m, :all_parts, [xs, by]) == Enum.concat(Enum.zip_with(xs, by, &B.parts/2))
    short = Enum.map(xs, &Enum.take(&1, 8))
    two = Enum.map(by, &Bitwise.band(&1, 3))
    assert apply(m, :levels, [short, by, two]) == Enum.concat(Enum.zip_with([short, by, two], fn [x, f, b] -> B.leveled(x, f, b) end))
    ys = for l <- lists(8, 8), do: Enum.map(if(l == [], do: [1], else: l), &{&1, abs(&1)})
    assert apply(m, :products, [xs, by, ys]) == Enum.concat(Enum.zip_with([xs, by, ys], fn [x, b, y] -> B.product(x, b, y) end))
    # one call after the other
    for {x, f} <- Enum.zip(Enum.take(xs, 20), from), do: assert(apply(m, :totals, [[x], [f]]) == [B.total(x, f)])
    assert_raise ArgumentError, fn -> apply(m, :gate, [[1, 2], [[3]], [4]]) end
  end

  test "a list as a binary, its elements packed" do
    m = FiniteListBesideCpu
    {xs, us} = {lists(9, 16), lists(9, 16)}
    by = random(200, 8)
    bin = fn ls -> Enum.map(ls, &EHLS.pack(&1, :s16)) end
    wanted = apply(m, :gate, [xs, us, by])
    assert apply(m, :gate, [bin.(xs), us, EHLS.pack(by, :s8)]) == wanted
    assert apply(m, :gate, [bin.(xs), bin.(us), by, [as: :binary]]) == EHLS.pack(wanted, :s40)
    assert_raise ArgumentError, fn -> apply(m, :gate, [[<<1, 2, 3>>], [[1]], [2]]) end
  end

  test "to a CPU end: each list its length and its elements (test/sim_lists_in.py has the same bytes)" do
    go = fn ls, layout, size -> EHLS.__packed_lists__(EHLS.Packing, ls, layout, size) end
    assert go.([[1, -2], [], <<3, 0>>], -16, 2) == <<2, 0, 0, 0, 1, 0, 254, 255, 0, 0, 0, 0, 1, 0, 0, 0, 3, 0>>
    assert go.([[7], [8, 9]], 8, 1) == <<1, 0, 0, 0, 7, 2, 0, 0, 0, 8, 9>>
    # an element longer than a length: the rest of its place is 0; three bytes: two places
    assert go.([[{1, 2}]], {32, 8}, 5) == <<1, 0, 0, 0, 0, 1, 0, 0, 0, 2>>
    assert go.([[{1, 2}]], {16, 8}, 3) == <<1, 0, 0, 0, 0, 0, 1, 0, 2>>
    assert go.([], 8, 1) == <<>>
    assert_raise ArgumentError, fn -> go.([<<1, 2, 3>>], 16, 2) end
    assert_raise ArgumentError, fn -> go.([1, 2], 16, 2) end
    assert_raise ArgumentError, fn -> go.(<<1, 2>>, 16, 2) end
  end

  test "the check's random elements: a value the same for the whole list" do
    es = for i <- 1..2000, do: [i, 5, i, 5, 5]
    for {bounds, twice} <- [{[0, nil, 6, 1], false}, {[0, nil, -4, 1], true}, {[1, 3, 9, 1], true}] do
      EHLS.FiniteList.legal(es, bounds)
      |> Enum.chunk_while([], fn e, l -> if(List.last(e) == 1 and (not twice or Enum.at(e, 1) == 1), do: {:cont, [e | l], []}, else: {:cont, [e | l]}) end, fn _ -> {:cont, []} end)
      |> Enum.each(fn l -> assert l |> Enum.map(&hd/1) |> Enum.uniq() |> length() == 1 end)
    end
  end

  defp message(code) do
    assert_raise(CompileError, fn ->
      Code.compile_string("defmodule FiniteListBesideError#{System.unique_integer([:positive])} do\nuse EHLS\n@spec add(u8, u16) :: u16\ndef add(x, acc), do: x + acc\n" <>
        "@spec sum(list(u8)) :: u16\ndef sum(xs), do: Enum.reduce(xs, 0, &add/2)\n@spec by(list(u8), u16) :: list(u17)\ndef by(xs, b), do: Enum.map(xs, fn x -> x + b end)\n" <>
        "@spec same(list(u8)) :: list(u8)\ndef same(xs), do: Enum.map(xs, fn x -> x end)\n#{code}\nend")
    end).description
  end

  test "what a circuit cannot do says why" do
    for {code, text} <- [
          {"@spec i(stream(list(u8))) :: stream(u17)\ndefinstance i(xs) do\ny = xs |> map(&same/1)\nzip_with(y, map(y, &sum/1), &by/2) |> concat()\nend", "a value is computed from the list it goes with"},
          {"@spec i(stream(list(u8)), stream(list(u8))) :: stream(u17)\ndefinstance i(xs, b), do: zip_with(xs, map(b, &same/1), &by/2) |> concat()", "b is a value for each list"},
          {"@spec i(stream(list(u8))) :: stream(u17)\ndefinstance i(xs), do: xs |> zip_with(3, &by/2) |> concat()", "b is a stream, got 3"},
          {"@spec i(stream(list(s16)), stream(list(s16)), stream(list(s16))) :: stream(u17)\ndefinstance i(xs, a, b), do: zip_with([xs, a, b], fn [a, b, c] -> by(a, b, c) end) |> concat()", "by takes 2 argument(s), and 3 are given"},
          {"@spec f(u8) :: list(u8)\ndef f(a), do: [a, a]\n@spec i(stream(u8)) :: stream(u8)\ndefinstance i(a), do: a |> map(&f/1) |> concat()", "gives a list and takes none"},
          {"@spec f(list(u8, 4)) :: list(u17)\ndef f(xs) do\na = Enum.reduce(xs, 0, &add/2)\nb = a + 1\nc = Enum.reduce(xs, b, &add/2)\nEnum.map(xs, fn x -> x + c end)\nend\n@spec i(stream(list(u8, 4))) :: stream(u17)\ndefinstance i(a), do: a |> map(&f/1) |> concat()", "gone through a third time"},
          {"@spec dot(u8, u8, u16) :: u16\ndef dot(x, y, acc), do: acc + x * y\n@spec f(list(u8), list(u8, 4)) :: list(u16)\ndef f(xs, ys) do\nn = length(ys)\ns = Enum.reduce(ys, n, &add/2)\n" <>
             "xs |> Enum.chunk_every(length(ys)) |> Enum.map(fn p -> Enum.zip_reduce(p, ys, s, &dot/3) end)\nend\n@spec i(stream(list(u8)), stream(list(u8, 4))) :: stream(u16)\ndefinstance i(a, b), do: zip_with(a, b, &f/2) |> concat()", "begins with the length of ys"}
        ] do
      assert message(code) =~ text
    end
  end

  # what the compiler noted of the instances' arguments
  defmodule Noted do
    defmacro __before_compile__(env) do
      send(self(), {:pairs, Module.get_attribute(env.module, :hw_list_pairs)})
      nil
    end
  end

  test "lists read from one stream of ranges do not wait for each other; as many of each argument, whatever stands before them" do
    Code.compile_string("""
    defmodule FiniteListBesideReads do
      use EHLS
      @before_compile EHLS.FiniteListBesideTest.Noted
      @spec add(u8, u16) :: u16
      def add(x, acc), do: x + acc
      @spec sum(list(u8)) :: u16
      def sum(xs), do: Enum.reduce(xs, 0, &add/2)
      @spec by(list(u8), u16) :: list(u17)
      def by(xs, b), do: Enum.map(xs, fn x -> x + b end)
      @spec both(list(u8), list(u8)) :: list(u9)
      def both(xs, ys), do: Enum.zip_with(xs, ys, &(&1 + &2))
      @spec moved({u32, u32}) :: {u32, u32}
      def moved({at, n}), do: {EHLS.unsigned(at + 1, 32), n}
      @spec counted({u32, u32}, u8) :: {[{u32, u32}], u8}
      def counted(range, n), do: {[range], EHLS.unsigned(n + 1, 8)}
      @spec three(list(u8), list(u8), u8) :: list(u10)
      def three(xs, ys, c), do: Enum.zip_with(xs, ys, &(&1 + &2 + c))

      @spec value(memory, memory, stream({u32, u32})) :: stream(u17)
      definstance value(a, b, ranges) do
        r = ranges |> map(&moved/1)
        zip_with(read(a, r), read(b, r) |> map(&sum/1), &by/2) |> concat()
      end

      @spec step(memory, memory, stream({u32, u32})) :: stream(u9)
      definstance step(a, b, ranges) do
        r = ranges |> map(&moved/1)
        zip_with(read(a, r), read(b, r), &both/2) |> concat()
      end

      # (how many ranges come out of transform is not known)
      @spec after_state(memory, stream({u32, u32}), stream(list(u8)), stream(u8)) :: stream(u10)
      definstance after_state(a, ranges, xs, cs), do: zip_with([a |> read(ranges |> transform(0, &counted/2)), xs, cs], fn [a, b, c] -> three(a, b, c) end) |> concat()
    end
    """)

    assert_received {:pairs, %{after_state: [{:xs, :cs}]}}
  end

  @tag :circt
  @tag :tmp_dir
  @tag timeout: 120_000
  test "the circuits give what the functions give", %{tmp_dir: dir} do
    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Sim.run(["--out", dir, "--vectors", "400", Path.join(__DIR__, "cases/finite_list_beside.ex")]) end)
    assert out =~ "of 6 instance(s) in simulation", out
    refute out =~ ~r/MISMATCH|TIMEOUT|errors=[1-9]/, out
    log = File.read!(Path.join(dir, "hw/finite_list_beside_gates__list_concat.static.log"))
    assert log =~ "a pipeline of", log
  end
end
