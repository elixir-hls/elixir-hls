defmodule EHLS.ListFromValueTest do
  # for i <- a..b//1, do: .. as what a function of values gives, and a list written on from one range into the next
  use ExUnit.Case

  @source """
  defmodule NAME do
    use EHLS
    @spec heads({u16, u8, u8, u4}) :: list({u32, u32})
    def heads({at, step, size, n}), do: for(h <- 0..(n - 1)//1, do: {at + h * step, size})
    # the first one apart
    @spec rows({u16, u8, u8, u4}) :: list({u32, u32})
    def rows({at, step, size, n}), do: [{at, 1} | for(h <- 0..(n - 1)//1, do: {at + 1 + h * step, size})]
    # neither end a constant, a function in it, something computed before
    @spec square(s9) :: s18
    def square(x), do: x * x
    @spec squares(s8, u3) :: list(s19)
    def squares(from, n) do
      last = from + n

      for i <- (from - 1)..last//1 do
        y = square(signed(i, 9))
        y + n
      end
    end
    # how many is known
    @spec four(s16) :: list(s18)
    def four(x), do: for(i <- 1..4, do: x + i)
    @spec none(s16) :: list(s18)
    def none(x), do: for(i <- 1..0//1, do: x + i)
    @spec one(s16) :: list(s18)
    def one(x), do: [x | for(i <- 1..0//1, do: x + i)]
    @spec pair(tuple(s16, 2)) :: list(s16)
    def pair(w), do: for(i <- 0..1, do: elem(w, i))
    @spec wide(s50, u3) :: list(s51)
    def wide(x, n), do: for(i <- 1..n//1, do: x + i)
    # what holds in the range only, up to its ends
    @spec places(u4) :: list(u4)
    def places(n), do: for(i <- 0..(n - 1)//1, do: n - 1 - i)
    @spec doubled(tuple(s8, 4)) :: list(s9)
    def doubled(t) do
      [0 | for i <- 0..3 do
         y = elem(t, i)
         y * 2
       end]
    end
    # times a wide step: the number is as wide as the range's ends (40 bits here, and 33 * 32 would be too wide)
    @spec apart({u32, u32, u8}) :: list(u32)
    def apart({at, step, n}), do: for(i <- 0..(n - 1)//1, do: unsigned(at + i * step, 32))
    @spec around({s32, s6, s6}) :: list(s40)
    def around({by, from, to}), do: [0 | for(i <- (from - 1)..to//1, do: i * by)]
    # 2^32 of them at most
    @spec far(u32) :: list(u33)
    def far(n), do: [n | for(i <- 0..n//1, do: i + n)]
    @spec add(s19, s32) :: s32
    def add(x, sum), do: signed(sum + x, 32)
    @spec total(list(s19)) :: s32
    def total(xs), do: Enum.reduce(xs, 0, &add/2)
    @spec same(list(s16)) :: list(s16)
    def same(xs), do: Enum.map(xs, & &1)

    @spec all_heads(stream({u16, u8, u8, u4})) :: stream({u32, u32})
    definstance all_heads(xs), on: PLACE do
      xs |> map(&heads/1) |> concat()
    end
    @spec all_rows(stream({u16, u8, u8, u4})) :: stream({u32, u32})
    definstance all_rows(xs), on: PLACE do
      xs |> map(&rows/1) |> concat()
    end
    @spec all_squares(stream(s8), stream(u3)) :: stream(s19)
    definstance all_squares(xs, ns), on: PLACE do
      zip_with(xs, ns, &squares/2) |> concat()
    end
    @spec all_places(stream(u4)) :: stream(u4)
    definstance all_places(xs), on: PLACE do
      xs |> map(&places/1) |> concat()
    end
    @spec all_apart(stream({u32, u32, u8})) :: stream(u32)
    definstance all_apart(xs), on: PLACE do
      xs |> map(&apart/1) |> concat()
    end
    @spec all_around(stream({s32, s6, s6})) :: stream(s40)
    definstance all_around(xs), on: PLACE do
      xs |> map(&around/1) |> concat()
    end
    @spec all_doubled(stream(tuple(s8, 4))) :: stream(s9)
    definstance all_doubled(xs), on: PLACE do
      xs |> map(&doubled/1) |> concat()
    end
    @spec doubled_total(stream(tuple(s8, 4))) :: stream(s32)
    definstance doubled_total(xs), on: PLACE do
      xs |> map(&doubled/1) |> map(&total/1)
    end
    @spec fars(stream(u32)) :: stream(u33)
    definstance fars(xs), on: PLACE do
      xs |> map(&far/1) |> concat()
    end
    @spec fours(stream(s16)) :: stream(s18)
    definstance fours(xs), on: PLACE do
      xs |> map(&four/1) |> concat()
    end
    @spec nones(stream(s16)) :: stream(s18)
    definstance nones(xs), on: PLACE do
      xs |> map(&none/1) |> concat()
    end
    @spec ones(stream(s16)) :: stream(s18)
    definstance ones(xs), on: PLACE do
      xs |> map(&one/1) |> concat()
    end
    @spec pairs(stream(tuple(s16, 2))) :: stream(s16)
    definstance pairs(xs), on: PLACE do
      xs |> map(&pair/1) |> concat()
    end
    @spec wides(stream(s50), stream(u3)) :: stream(s51)
    definstance wides(xs, ns), on: PLACE do
      zip_with(xs, ns, &wide/2) |> concat()
    end
    # taken by a function of lists: a value for each
    @spec totals(stream(s8), stream(u3)) :: stream(s32)
    definstance totals(xs, ns), on: PLACE do
      zip_with(xs, ns, &squares/2) |> map(&total/1)
    end
    @spec put(memory, stream(list(s16)), stream({u16, u8, u8, u4})) :: :ok
    definstance put(mem, xs, to), on: PLACE do
      write(mem, map(to, &rows/1), xs |> map(&same/1))
    end
    # the ranges read from the memory themselves, and the elements
    @spec copy(memory, memory, stream({u32, u32}), stream({u32, u32})) :: :ok
    definstance copy(mem, ranges, from, to), on: PLACE do
      write(mem, read(ranges, to), mem |> read(from) |> map(&same/1))
    end
  end
  """

  defp named(name, place), do: @source |> String.replace("NAME", name) |> String.replace("PLACE", place)

  test "in Elixir" do
    [{m, _}] = Code.compile_string(named("ListFromValueCpu", ":cpu"))
    assert m.heads({100, 10, 3, 2}) == [{100, 3}, {110, 3}]
    assert m.all_heads([{100, 10, 3, 2}, {0, 1, 1, 0}, {5, 0, 7, 1}]) == [{100, 3}, {110, 3}, {5, 7}]
    assert m.all_rows([{100, 10, 3, 2}, {7, 1, 1, 0}]) == [{100, 1}, {101, 3}, {111, 3}, {7, 1}]
    assert m.all_squares([-3, 5], [2, 0]) == Enum.concat(m.squares(-3, 2), m.squares(5, 0))
    assert m.squares(5, 0) == [16, 25]
    assert m.all_places([3, 0, 1]) == [2, 1, 0, 0]
    assert m.all_apart([{5, 100_000, 3}, {1, 2, 0}]) == [5, 100_005, 200_005]
    assert m.all_around([{10, -1, 1}, {10, 5, 3}]) == [0, -20, -10, 0, 10, 0]
    assert m.all_doubled([{1, 2, 3, 4}]) == [0, 2, 4, 6, 8]
    assert m.doubled_total([{1, 2, 3, 4}, {0, 0, 0, 5}]) == [20, 10]
    assert m.fars([2]) == [2, 2, 3, 4]
    assert m.fours([10, 20]) == [11, 12, 13, 14, 21, 22, 23, 24]
    assert m.nones([1, 2]) == []
    assert m.ones([1, 2]) == [1, 2]
    assert m.pairs([{1, 2}, {3, 4}]) == [1, 2, 3, 4]
    assert m.wides([1_000_000_000_000, 5], [2, 0]) == [1_000_000_000_001, 1_000_000_000_002]
    assert m.totals([-3, 5], [2, 0]) == [Enum.sum(m.squares(-3, 2)), 41]
  end

  test "a list goes on from one range into the next" do
    [{m, _}] = Code.compile_string(named("ListFromValueWritten", ":cpu"))
    {:ok, agent} = Agent.start_link(fn -> EHLS.Memory.new(:s16, 50) end)
    assert Agent.get(agent, &m.put(&1, [[9, 1, 2, 3, 4], [7]], [{0, 5, 2, 2}, {20, 1, 1, 0}])) == :ok
    all = fn n -> agent |> Agent.get(&EHLS.Memory.read(&1, [{0, n}])) |> hd() end
    assert all.(21) == [9, 1, 2, 0, 0, 0, 3, 4] ++ List.duplicate(0, 12) ++ [7]
    ranges = EHLS.Memory.load(for({at, n} <- [{30, 2}, {40, 0}, {36, 3}], into: "", do: <<at::little-32, n::little-32>>), {:u32, :u32})
    assert Agent.get(agent, &m.copy(&1, ranges, [{0, 5}], [{0, 3}])) == :ok
    assert Enum.drop(all.(39), 30) == [9, 1, 0, 0, 0, 0, 2, 0, 0]
    Agent.get(agent, fn mem -> assert_raise ArgumentError, ~r/a list of 2 for ranges of 5 together/, fn -> m.copy(mem, ranges, [{0, 2}], [{0, 3}]) end end)
  end

  @tag :circt
  @tag :tmp_dir
  @tag timeout: 120_000
  test "the circuits give the same", %{tmp_dir: dir} do
    file = Path.join(dir, "from.ex")
    File.write!(file, named("ListFromValue", ":fpga"))
    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Sim.run(["--out", dir, "--vectors", "200", file]) end)
    refute out =~ ~r/MISMATCH|TIMEOUT|errors=[1-9]/, out
    for i <- ~w(all_heads all_rows all_squares all_places all_apart all_around all_doubled doubled_total fars fours nones ones pairs wides totals put copy), do: assert(out =~ "RESULT #{i}[", out)
  end

  @tag :nif
  @tag :tmp_dir
  @tag timeout: 120_000
  test "as C", %{tmp_dir: dir} do
    file = Path.join(dir, "from.ex")
    File.write!(file, named("ListFromValueC", ":fpga"))
    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Compile.run(["--target", "cpu", "--out", dir, "--vectors", "100", file]) end)
    refute out =~ ~r/MISMATCH|errors=[1-9]/, out
    assert out =~ "four__list", out
  end

  test "what is refused" do
    refused = fn fun, body, said ->
      memories = for m <- ~w(a b), body =~ ~r/\b#{m} \|>|write\(#{m},/, do: m
      e = assert_raise CompileError, fn -> Code.compile_string("defmodule FromRefused do\nuse EHLS\n#{fun}\n@spec i(#{Enum.map_join(memories, &(&1 && "memory, "))}stream(u8), stream(u8)) :: #{if body =~ ~r/write.*\)$/, do: ":ok", else: "stream(u32)"}\ndefinstance i(#{Enum.map_join(memories, &(&1 <> ", "))}xs, ys) do\n#{body}\nend\nend") end
      assert e.description =~ said
    end

    pipe = "xs |> map(&f/1) |> concat() |> zip_with(ys, &{&1, &2})"
    f = &"@spec f(u8) :: list(u16)\ndef f(n), do: #{&1}"
    refused.(f.("for(i <- 0..n, do: i)"), pipe, "write 0..n//1, which is empty then")
    refused.(f.("for(i <- n..0//-1, do: i)"), pipe, "for goes up by 1")
    refused.(f.("for(i <- 0..n//2, do: i)"), pipe, "for goes up by 1")
    refused.(f.("for(i <- 0..n//1, i > 3, do: i)"), pipe, "one range, no filter")
    refused.(f.("for(i <- 0..n//1, j <- 0..3, do: i + j)"), pipe, "one range, no filter")
    refused.(f.("[n, n]"), pipe, "for i <- a..b//1")
    # the value goes on for the one side while the other takes the elements of its list
    refused.("@spec same(u8) :: u8\ndef same(x), do: x\n@spec two(u16, u8) :: u17\ndef two(a, b), do: a + b\n@spec three(u17, u8) :: u18\ndef three(a, b), do: a + b\n" <> f.("for(i <- 0..n//1, do: i)"), "zs = map(xs, &same/1)\nzip_with(zs |> map(&f/1) |> concat(), zs, &two/2) |> zip_with(ys, &three/2)", "a value for each list")
    # the ranges and what goes there from one list
    refused.(
      "@spec f(u8) :: list({u32, u32})\ndef f(n), do: for(i <- 0..n//1, do: {i, 1})\n@spec g(list({u32, u32})) :: list(u16)\ndef g(rs), do: Enum.map(rs, fn {a, _} -> unsigned(a, 16) end)\n@spec two(u32, u8) :: u33\ndef two(a, b), do: a + b\n@spec one(u8) :: u8\ndef one(a), do: a",
      "rs = map(xs, &f/1)\nwrite(a, rs, rs |> map(&g/1))\nmap(ys, &one/1)",
      "come from one list"
    )

    rs = "@spec f(u8) :: list({u32, u32})\ndef f(n), do: for(i <- 0..n//1, do: {i, 1})\n@spec first({u32, u32}, {u32, u32}) :: {u32, u32}\ndef first({a, _}, {s, n}), do: {unsigned(a + s, 32), n}\n@spec whole(list({u32, u32})) :: {u32, u32}\ndef whole(rs), do: Enum.reduce(rs, {0, 1}, &first/2)\n@spec same(list(u16)) :: list(u16)\ndef same(xs), do: Enum.map(xs, & &1)\n"
    # .. also through what is read
    refused.(rs, "rs = map(xs, &f/1)\nwrite(b, rs, a |> read(rs |> map(&whole/1)) |> map(&same/1))", "come from one list")
  end
end
