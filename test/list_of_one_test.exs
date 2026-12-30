defmodule EHLS.ListOfOneTest do
  # [x] as what a function of lists gives: a list of one value
  use ExUnit.Case

  @source """
  defmodule NAME do
    use EHLS
    @spec smaller(s16, s16) :: s16
    def smaller(x, least), do: min(x, least)
    @spec add(s16, s32) :: s32
    def add(x, sum), do: signed(sum + x, 32)
    @spec dot(s16, s16, s40) :: s40
    def dot(a, b, sum), do: signed(sum + a * b, 40)

    @spec least(list(s16)) :: list(s16)
    def least(xs), do: [Enum.reduce(xs, 32_767, &min/2)]
    # computed from it and a value beside the list
    @spec over(list(s16), s16) :: list(s33)
    def over(xs, by) do
      twice = by * 2
      [Enum.reduce(xs, 0, &add/2) + twice]
    end
    @spec product(list(s16), list(s16)) :: list(s40)
    def product(xs, ys), do: [Enum.zip_reduce(xs, ys, 0, &dot/3)]
    # one kept: as many as the other has, from its length
    @spec kept(list(s16, 8), list(s16)) :: list(s40)
    def kept(xs, ys), do: [Enum.zip_reduce(ys, xs, length(xs), &dot/3)]

    @spec alone(s16) :: list(s17)
    def alone(x) do
      y = x + 1
      [y]
    end
    @spec both(s16, s8) :: list({s16, s8})
    def both(x, y), do: [{x, y}]
    # a wide word of its own
    @spec word(tuple(s16, 4)) :: list(tuple(s16, 4))
    def word(w), do: [w]
    @spec total(list(s17)) :: s32
    def total(xs), do: Enum.reduce(xs, 0, &wide/2)
    @spec wide(s17, s32) :: s32
    def wide(x, sum), do: signed(sum + x, 32)

    @spec leasts(stream(list(s16))) :: stream(s16)
    definstance leasts(xs), on: PLACE do
      xs |> map(&least/1) |> concat()
    end
    @spec overs(stream(list(s16)), stream(s16)) :: stream(s33)
    definstance overs(xs, by), on: PLACE do
      xs |> zip_with(by, &over/2) |> concat()
    end
    @spec products(stream(list(s16)), stream(list(s16))) :: stream(s40)
    definstance products(xs, ys), on: PLACE do
      xs |> zip_with(ys, &product/2) |> concat()
    end
    @spec keeps(stream(list(s16, 8)), stream(list(s16))) :: stream(s40)
    definstance keeps(xs, ys), on: PLACE do
      xs |> zip_with(ys, &kept/2) |> concat()
    end
    # a list for each value, taken by a function of lists
    @spec alones(stream(s16)) :: stream(s32)
    definstance alones(xs), on: PLACE do
      xs |> map(&alone/1) |> map(&total/1)
    end
    @spec boths(stream(s16), stream(s8)) :: stream({s16, s8})
    definstance boths(xs, ys), on: PLACE do
      xs |> zip_with(ys, &both/2) |> concat()
    end
    @spec words(stream(tuple(s16, 4))) :: stream(tuple(s16, 4))
    definstance words(xs), on: PLACE do
      xs |> map(&word/1) |> concat()
    end
    # a pattern for the value beside a list
    @spec moved(list(s16), {s8, u4}) :: list(s18)
    def moved(xs, {by, _}), do: Enum.map(xs, &(&1 + by))
    @spec moves(stream(list(s16)), stream({s8, u4})) :: stream(s18)
    definstance moves(xs, by), on: PLACE do
      xs |> zip_with(by, &moved/2) |> concat()
    end
    # .. of a function whose accumulator is a list
    @spec placed(list(s16), list(s8), {s8, u1, u1}) :: list(s32)
    def placed(xs, ps, {by, _, _}) do
      xs
      |> Enum.chunk_every(4)
      |> Enum.zip_reduce(ps, List.duplicate(0, 4), fn row, p, sums -> Enum.zip_with(row, sums, &weigh(p, &1, &2)) end)
      |> Enum.map(&signed(&1 + by, 32))
    end
    @spec shifted(list(s16), list(s8), {s8, u1}) :: list(s32)
    def shifted(xs, ps, {by, _}), do: xs |> Enum.chunk_every(4) |> Enum.zip_reduce(ps, List.duplicate(0, 4), fn row, p, sums -> Enum.zip_with(row, sums, &weigh(p, &1, &2)) end) |> Enum.map(&signed(&1 - by, 32))
    @spec weigh(s8, s16, s32) :: s32
    def weigh(p, x, sum), do: signed(sum + p * x, 32)
    @spec places(stream(list(s16)), stream(list(s8)), stream({s8, u1, u1})) :: stream(s32)
    definstance places(xs, ps, by), on: PLACE do
      zip_with([xs, ps, by], fn [a, b, c] -> placed(a, b, c) end) |> concat()
    end
    @spec shifts(stream(list(s16)), stream(list(s8)), stream({s8, u1})) :: stream(s32)
    definstance shifts(xs, ps, by), on: PLACE do
      zip_with([xs, ps, by], fn [a, b, c] -> shifted(a, b, c) end) |> concat()
    end
    # a value for each list on both sides of a function that takes whole lists
    @spec larger(s16, s16) :: s16
    def larger(x, most), do: max(x, most)
    @spec below(list(s16, 8), s16) :: list(s17)
    def below(xs, least) do
      n = Enum.reduce(xs, 0, &larger/2)
      Enum.map(xs, &(min(&1, n) - least))
    end
    @spec min_of(list(s16)) :: s16
    def min_of(xs), do: Enum.reduce(xs, 32_767, &min/2)
    @spec sum_and(s32, s32) :: s33
    def sum_and(a, b), do: a + b
    @spec sides(stream(list(s16)), stream(list(s16, 8))) :: stream(s33)
    definstance sides(xs, ys), on: PLACE do
      least = map(xs, &min_of/1)
      zip_with(zip_with(ys, least, &below/2) |> map(&total/1), least |> map(&alone/1) |> map(&total/1), &sum_and/2)
    end
    # of a value for each list
    @spec chain(stream(list(s16))) :: stream(s32)
    definstance chain(xs), on: PLACE do
      xs |> map(&least/1) |> concat() |> map(&alone/1) |> map(&total/1)
    end
  end
  """


  # (a name for each place: a module is loaded once)
  defp named(name, place), do: @source |> String.replace("NAME", name) |> String.replace("PLACE", place)
  test "in Elixir" do
    [{m, _}] = Code.compile_string(named("ListOfOneCpu", ":cpu"))
    assert m.leasts([[3, -2, 5], [], [7]]) == [-2, 32_767, 7]
    assert m.overs([[1, 2], []], [10, 20]) == [23, 40]
    assert m.products([[1, 2], []], [[3, 4], []]) == [11, 0]
    assert m.keeps([[1, 2]], [[3, 4]]) == [13]
    assert m.alones([1, 2]) == [2, 3]
    assert m.boths([1, 2], [3, 4]) == [{1, 3}, {2, 4}]
    assert m.moves([[1, 2], [3]], [{10, 0}, {-3, 1}]) == [11, 12, 0]
    assert m.places([[1, 2, 3, 4, 5, 6, 7, 8]], [[1, 2]], [{10, 1, 0}]) == [21, 24, 27, 30]
    assert m.shifts([[1, 2, 3, 4]], [[1]], [{1, 1}]) == [0, 1, 2, 3]
    assert m.sides([[3, -2], [5]], [[1, 2], [4]]) == [3 + 4 - 1, -1 + 6]
    assert m.words([{1, 2, 3, 4}]) == [{1, 2, 3, 4}]
    assert m.chain([[3, -2], [9]]) == [-1, 10]
  end

  @tag :circt
  @tag :tmp_dir
  @tag timeout: 120_000
  test "the circuits give the same", %{tmp_dir: dir} do
    file = Path.join(dir, "one.ex")
    File.write!(file, named("ListOfOne", ":fpga"))
    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Sim.run(["--out", dir, "--vectors", "200", file]) end)
    refute out =~ ~r/MISMATCH|TIMEOUT|errors=[1-9]/, out
    for i <- ~w(leasts overs products keeps alones boths words moves places shifts sides chain), do: assert(out =~ "RESULT #{i}[", out)
  end

  test "written into the memory" do
    [{m, _}] =
      Code.compile_string("""
      defmodule ListOfOneWritten do
        use EHLS
        @spec alone(s16) :: list(s16)
        def alone(x), do: [x]
        @spec smaller(s16, s16) :: s16
        def smaller(x, least), do: min(x, least)
        @spec least(list(s16)) :: list(s16)
        def least(xs), do: [Enum.reduce(xs, 32_767, &smaller/2)]
        @spec put(memory, stream(s16), stream({u32, u32})) :: :ok
        definstance put(mem, xs, to), on: :cpu do
          write(mem, to, xs |> map(&alone/1))
        end
        @spec low(memory, stream({u32, u32}), stream({u32, u32})) :: :ok
        definstance low(mem, r, to), on: :cpu do
          write(mem, to, mem |> read(r) |> map(&least/1))
        end
      end
      """)

    {:ok, agent} = Agent.start_link(fn -> EHLS.Memory.new(:s16, 32) end)
    assert Agent.get(agent, &m.put(&1, [5, -3], [{1, 1}, {4, 1}])) == :ok
    assert Agent.get(agent, &m.low(&1, [{0, 8}], [{10, 1}])) == :ok
    assert Agent.get(agent, &EHLS.Memory.read(&1, [{0, 11}])) == [[0, 5, 0, 0, -3, 0, 0, 0, 0, 0, -3]]
  end

  test "what is refused" do
    refused = fn fun, body, said ->
      xs = if(fun =~ ~r/@spec \w+\(list\(s16\)\)/, do: "list(s16)", else: "s16")
      e = assert_raise CompileError, fn -> Code.compile_string("defmodule OneRefused do\nuse EHLS\n@spec add(s16, s32) :: s32\ndef add(x, s), do: signed(s + x, 32)\n#{fun}\n@spec i(stream(#{xs}), stream(#{if(fun =~ "list(s16, 9)", do: "list(s16, 9)", else: "s16")})) :: stream(s34)\ndefinstance i(xs, ys) do\n#{body}\nend\nend") end
      assert e.description =~ said
    end

    refused.("@spec f(s16) :: list(s16)\ndef f(x), do: [x, x]", "xs |> map(&f/1) |> concat() |> zip_with(ys, &{&1, &2})", "gives one value, [x]")
    refused.("@spec f(s16, s16) :: list(s17)\ndef f(a, b), do: [a + b]", "ys |> zip_with(3, &f/2) |> concat() |> zip_with(xs, &{&1, &2})", "b is a stream, got 3")
    refused.("@spec f(list(s16)) :: list(s32)\ndef f(xs), do: [5 | [Enum.reduce(xs, 0, &add/2)]]", "xs |> map(&f/1) |> concat() |> zip_with(ys, &{&1, &2})", "a list of two")
    refused.("@spec f(list(s16)) :: list(s32)\ndef f(xs), do: Enum.reduce(xs, 0, &add/2)", "xs |> map(&f/1) |> concat() |> zip_with(ys, &{&1, &2})", "[value] is a list of it")
    refused.("@spec g(list(s16)) :: list(s16)\ndef g(xs), do: Enum.map(xs, &(&1))\n@spec f(s16) :: list(s16)\ndef f(x), do: [x]", "xs |> map(&g/1) |> map(&f/1) |> concat() |> zip_with(ys, &{&1, &2})", "takes a value")
    refused.("@spec g(list(s16)) :: list(s16)\ndef g([a | _]), do: [a]", "xs |> map(&g/1) |> concat() |> zip_with(ys, &{&1, &2})", "a list is taken by a name")
    # an element for each of the list's against one value for the list
    refused.("@spec two(s33, s16) :: s34\ndef two(a, b), do: a + b\n@spec low(list(s16)) :: s16\ndef low(xs), do: Enum.reduce(xs, 0, &min/2)\n@spec f(list(s16, 9), s16) :: list(s33)\ndef f(xs, by) do\nn = Enum.reduce(xs, 0, &add/2)\nEnum.map(xs, &(&1 + n + by))\nend", "low = map(xs, &low/1)\nys |> zip_with(low, &f/2) |> concat() |> zip_with(low, &two/2)", "a value for each list, and one of them is the elements")
  end
end
