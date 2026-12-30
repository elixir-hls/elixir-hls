defmodule EHLS.MemoryWriteTest do
  use ExUnit.Case
  import EHLS.InAgent
  alias EHLS.Memory

  @fns """
    @spec sum1(s16, s16) :: s17
    def sum1(a, b), do: a + b
    @spec sum(list(s16), list(s16)) :: list(s17)
    def sum(xs, ys), do: Enum.zip_with(xs, ys, &sum1/2)
  """

  @cases """
    @spec twice1({s16, s16, s16, s16}) :: {s16, s16, s16, s16}
    def twice1({a, b, c, d}), do: {signed(a * 2, 16), signed(b * 2, 16), signed(c * 2, 16), signed(d * 2, 16)}
    @spec twice(list({s16, s16, s16, s16})) :: list({s16, s16, s16, s16})
    def twice(xs), do: Enum.map(xs, &twice1/1)
    @spec place(u16) :: {u32, u32}
    def place(i), do: {i * 4, 3}
    @spec one({s16, s16, s16, s16}, u16) :: u16
    def one(_, acc), do: acc + 1
    @spec many(list({s16, s16, s16, s16})) :: u16
    def many(xs), do: Enum.reduce(xs, 0, &one/2)
    @spec both(u16, u32) :: u33
    def both(a, b), do: a + b
    @spec at(u32, {u32, u32}) :: u33
    def at(n, {at, _}), do: at + n
    @spec beside({s16, s16, s16, s16}, u32) :: u32
    def beside(_, n), do: n
    @spec odd(u16) :: u1
    def odd(n), do: n &&& 1
    @spec low(u33) :: u32
    def low(n), do: n &&& 0xFFFFFFFF
    @spec both2(u16, u16) :: u17
    def both2(a, b), do: a + b
    @spec first1({s16, s16, s16, s16}, {s16, s16, s16, s16}) :: {s16, s16, s16, s16}
    def first1(a, _), do: a
    @spec firsts(list({s16, s16, s16, s16}), list({s16, s16, s16, s16})) :: list({s16, s16, s16, s16})
    def firsts(xs, ys), do: Enum.zip_with(xs, ys, &first1/2)
    # (ys kept: gone through once for each part of xs)
    @spec kept(list({s16, s16, s16, s16}), list({s16, s16, s16, s16}, 8)) :: list(u16)
    def kept(xs, ys), do: xs |> Enum.chunk_every(length(ys)) |> Enum.map(fn part -> Enum.zip_reduce(part, ys, 0, fn _, _, acc -> acc + 1 end) end)
    @spec manys(list(u16)) :: u16
    def manys(xs), do: Enum.reduce(xs, 0, fn _, acc -> acc + 1 end)
    @spec top({s16, s16, s16, s16}, s17) :: s17
    def top({a, _, _, _}, acc), do: max(a, acc)
    @spec under({s16, s16, s16, s16}, u16) :: u16
    def under(_, acc), do: acc + 1
    @spec spread(list({s16, s16, s16, s16}, 8)) :: u16
    def spread(xs) do
      top = Enum.reduce(xs, 0, &top/2)
      Enum.reduce(xs, 0, fn {a, _, _, _} = x, acc -> if(a < top, do: under(x, acc), else: acc) end)
    end
    @spec more(u16, u33) :: u34
    def more(a, b), do: a + b
    @spec neg(u32) :: s33
    def neg(n), do: -n
  """

  defp instances(on) do
    """
    @spec add(memory, memory, stream({u32, u32}), stream({u32, u32}), stream({u32, u32})) :: :ok
    definstance add(mem, into, xs, ys, to), on: #{on} do
      write(into, to, zip_with(read(mem, xs), read(mem, ys), &sum/2))
    end
    # from the CPU, four at a time, the place made in the circuit
    @spec put(memory, stream(list({s16, s16, s16, s16})), stream(u16)) :: :ok
    definstance put(mem, xs, is), on: #{on} do
      mem |> EHLS.Memory.write(map(is, &place/1), xs |> map(&twice/1))
    end
    @spec call(memory, stream(list({s16, s16, s16, s16})), stream({u32, u32})) :: :ok
    definstance call(mem, xs, to), on: #{on} do
      write(mem, to, xs |> map(&twice/1))
    end
    """
  end

  test "an instance on the CPU writes, the next reads: the function next to it says what an element is" do
    [{m, _}] = Code.compile_string("defmodule MemoryWriteCases do\nuse EHLS\n#{@fns}#{@cases}#{instances(":cpu")}end")

    in_agent(fn ->
      {vectors, wide} = {Memory.new(:s16, 500), Memory.new(:s32, 250)}
      Memory.write(vectors, [{0, 3}, {11, 3}], [[1, -2, 30_000], [5, 6, 30_000]])
      assert apply(m, :add, [vectors, wide, [{0, 3}, {1, 0}], [{11, 3}, {0, 0}], [{3, 3}, {0, 0}]]) == :ok
      assert Memory.read(wide, [{2, 5}]) == [[0, 6, 4, 60_000, 0]]
      # four values an element, read back one by one; packed or not
      assert apply(m, :put, [vectors, [[{1, 2, 3, 4}, {5, 6, 7, 8}, {9, 10, 11, 12}]], [1]]) == :ok
      assert Memory.read(vectors, [{16, 12}]) == [Enum.to_list(2..24//2)]
      assert apply(m, :call, [vectors, [[{1, 1, 1, 1}]], [{0, 1}]]) == :ok
      assert Memory.read(vectors, [{0, 1}, {4, 1}], {:s16, {:s16, :u16}, :u16}) == [[{2, {2, 2}, 2}], [{2, {4, 6}, 8}]]
    end)
  end

  test "a call that reads what it writes raises, and leaves the memory as it was" do
    code = """
    defmodule MemoryOverlap do
    use EHLS
    #{@fns}#{@cases}
    @spec same(list(s16)) :: list(s16)
    def same(xs), do: Enum.map(xs, & &1)
    @spec two({u32, u32}) :: list({u32, u32})
    def two({at, n}), do: for(i <- 0..1, do: {at + i * 10, n})
    @spec step({u32, u32}) :: {u32, u32}
    def step(s), do: s
    @spec move(memory, stream({u32, u32}), stream({u32, u32})) :: :ok
    definstance move(m, from, to), on: :cpu, do: write(m, to, m |> read(from) |> map(&same/1))
    @spec wide(memory, stream({u32, u32}), stream({u32, u32})) :: :ok
    definstance wide(m, from, to), on: :cpu, do: write(m, to, m |> read(from) |> map(&twice/1))
    @spec spread2(memory, stream({u32, u32}), stream({u32, u32})) :: :ok
    definstance spread2(m, from, to), on: :cpu, do: write(m, map(to, &two/1), m |> read(from) |> map(&same/1))
    @spec other(memory, memory, stream({u32, u32}), stream({u32, u32})) :: :ok
    definstance other(m, o, from, to), on: :cpu, do: write(o, to, m |> read(from) |> map(&same/1))
    @spec steps(memory, stream({u32, u32})) :: :ok
    definstance steps(m, xs), on: :cpu do
      xs |> map(&step/1) |> each(fn {at, n} -> move(m, [{at, n}], [{at + n, n}]) end)
    end
    end
    """

    [{m, _}] = Code.compile_string(code)
    before = Enum.to_list(1..50)

    in_agent(fn ->
      mem = Memory.new(:s16, 50)
      Memory.write(mem, [{0, 50}], [before])

      raises = fn f, args, text ->
        assert_raise(ArgumentError, text, fn -> apply(m, f, [mem | args]) end)
        assert Memory.read(mem, [{0, 50}]) == [before]
      end

      raises.(:move, [[{0, 6}], [{1, 6}]], ~r/definstance move: one call reads \{0, 6\} of m and writes \{1, 6\}, which overlap/)
      raises.(:move, [[{5, 1}], [{5, 1}]], ~r/overlap/)
      raises.(:move, [[{0, 20}], [{4, 2}]], ~r/overlap/)
      # one element's with another's, one inside a longer one before it
      raises.(:move, [[{0, 4}, {4, 4}], [{4, 4}, {8, 4}]], ~r/reads \{4, 4\} of m and writes \{4, 4\}/)
      raises.(:move, [[{0, 30}, {2, 1}], [{31, 30}, {29, 1}]], ~r/reads \{0, 30\} of m and writes \{29, 1\}/)
      # a list of ranges
      raises.(:spread2, [[{12, 6}], [{0, 3}]], ~r/reads \{12, 6\} of m and writes \{10, 3\}/)

      # side by side, of no elements, in another memory, and one step after the other
      assert m.move(mem, [{0, 4}, {4, 4}], [{8, 4}, {12, 4}]) == :ok
      assert m.wide(mem, [{0, 2}], [{2, 2}]) == :ok
      assert m.move(mem, [{3, 0}], [{3, 0}]) == :ok
      other = Memory.new(:s16, 10)
      assert m.other(mem, other, [{0, 6}], [{1, 6}]) == :ok
      assert Memory.read(other, [{0, 8}]) == [[0, 1, 2, 3, 4, 5, 6, 0]]
      assert m.steps(mem, [{0, 4}, {4, 4}]) == :ok
      assert mem |> Memory.read([{0, 4}, {4, 4}, {8, 4}]) |> Enum.uniq() |> length() == 1
    end)
  end

  test "what stops an instance with a source is printed" do
    [{m, _}] = Code.compile_string("defmodule MemoryTicks do\nuse EHLS\n@spec at(u32) :: u8\ndef at(i), do: Enum.at([1, 2, 3], i) + 0\ndefinstance clash(), on: :cpu do\nticks(1000) |> map(&at/1)\nend\nend")

    # (the instance's process prints to the group leader of the test, which started it)
    assert ExUnit.CaptureIO.capture_io(fn ->
             :ok = m.clash(:start)
             assert m.clash(:out, 4) == {:error, :stopped}
           end) =~ "clash stopped: error badarith"
  end

  test "an ordinary function: what is not right raises, nothing beside a range changes" do
    in_agent(fn ->
      mem = Memory.new(:u8, 21)
      for {at, n, x} <- [{0, 21, 255}, {0, 1, 0}, {3, 4, 3}, {6, 5, 6}, {8, 8, 8}, {15, 6, 15}, {20, 0, 20}], do: assert(Memory.write(mem, [{at, n}], [List.duplicate(x, n)]) == :ok)
      assert Memory.read(mem, [{0, 21}]) == [[0, 255, 255, 3, 3, 3, 6, 6, 8, 8, 8, 8, 8, 8, 8, 15, 15, 15, 15, 15, 15]]
      assert_raise ArgumentError, ~r/a list of 2 for the range \{0, 3\}/, fn -> Memory.write(mem, [{0, 3}], [[1, 2]]) end
      assert_raise ArgumentError, ~r/\{4, 2\} is beyond its 5 elements/, fn -> Memory.write(mem, [{4, 2}], [[1, 2]], :u32) end
      assert_raise ArgumentError, ~r/2 ranges for 1 lists/, fn -> Memory.write(mem, [{4, 2}, {6, 1}], [[1, 2]]) end
      assert_raise ArgumentError, ~r/is only read/, fn -> Memory.write(Memory.load(<<1>>, :u8), [{0, 1}], [[2]]) end
    end)
  end

  @tag :circt
  @tag :tmp_dir
  @tag timeout: 120_000
  test "the circuits' parts; the number of each memory, with the elements of what reads and writes it", %{tmp_dir: dir} do
    file = Path.join(dir, "write.ex")
    File.write!(file, "defmodule MemoryWriteCircuit do\nuse EHLS\n#{@fns}#{@cases}#{instances(":fpga")}end")
    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Sim.run(["--out", dir, "--vectors", "200", file]) end)
    refute out =~ ~r/MISMATCH|TIMEOUT|errors=[1-9]/, out
    erl = Path.join(dir, "hw_kernels.erl")
    script = Path.join(:code.priv_dir(:elixir_hls), "gen_hw_kernels.py")
    assert {_, 0} = System.cmd("python3", ["-B", script, Path.join(dir, "hw"), erl, "rt"], stderr_to_stdout: true)
    {:ok, :hw_kernels, beam} = :compile.file(String.to_charlist(erl), [:binary])
    {:module, m} = :code.load_binary(:hw_kernels, ~c"hw_kernels", beam)

    try do
      four = [-16, -16, -16, -16]
      there = fn name -> m.storage(:"MemoryWriteCircuit.#{name}") end
      assert [{a, [-16]}, {a, [-16]}] = there.("add.mem")
      assert [{b, [-17]}] = there.("add.into")
      assert [[{c, ^four}], [{d, ^four}]] = [there.("put.mem"), there.("call.mem")]
      assert Enum.sort([a, b, c, d]) == [0, 1, 2, 3]
    after
      :code.purge(m)
      :code.delete(m)
    end
  end

  test "what write cannot do says why" do
    for {body, text, places} <- [
          {"zip_with(a, b, &sum/2) |> write(r, :m)", "a memory has no name: it is an argument of the instance, `memory` in its @spec, and this is write(mem, ranges, lists)"},
          {"zip_with(a, b, &sum/2) |> write(r, :m, -16)", "a memory has no name"},
          {"m |> write(r, a)", "takes what a function gives"},
          {"m |> write(a, read(m, r))", "takes what a function gives"},
          {"m |> write(r, zip_with(a, b, &sum1/2))", "gives single values"},
          # a list of ranges for each list
          {"m |> write(read(m, r), zip_with(a, b, &sum/2))", nil},
          # (the CPU can wait)
          {"y = a |> map(&twice/1)\nm |> write(y |> map(&many/1) |> map(&place/1), y)", "computed from the list it goes with", [":fpga"]},
          # a value for each list on both sides: neither keeps the list from the other, unless there are two
          {"y = a |> map(&twice/1)\nz = b |> map(&twice/1)\nzip_with(zip_with(y, z, &firsts/2) |> map(&many/1), zip_with(z, y, &kept/2) |> map(&manys/1), &both2/2)", "takes its whole list", [":fpga"]},
          {"y = a |> map(&twice/1)\nwrite(m, r, y)\ny |> map(&many/1)", nil, [":cpu", ":fpga"]},
          # (a third branch of the first one is none of the two's)
          {"y = a |> map(&twice/1)\nz = y |> map(&twice/1)\nwrite(m, r, z)\nzip_with(y |> map(&many/1), z |> map(&many/1), &both2/2)", nil, [":cpu", ":fpga"]},
          # the same with a list kept to go through it twice (#319)
          {"y = a |> map(&twice/1)\nzip_with(y |> map(&many/1), y |> map(&spread/1), &both2/2)", nil, [":cpu", ":fpga"]}
        ]
        |> Enum.map(fn {body, text} -> {body, text, [":cpu", ":fpga"]}; one -> one end), place <- places do
      lists = if(body =~ "sum/2" or body =~ "sum1", do: "stream(list(s16))", else: "stream(list({s16, s16, s16, s16}))")
      args = for {v, type} <- [{"m", "memory"}, {"a", lists}, {"b", lists}, {"r", "stream({u32, u32})"}], body =~ ~r/(?<!:)\b#{v}\b/, do: {v, type}
      gives = if(body =~ ~r/both2\/2\)$/, do: "stream(u17)", else: if(body =~ ~r/many\/1\)$/, do: "stream(u16)", else: ":ok"))
      code = "defmodule MemoryWriteError#{System.unique_integer([:positive])} do\nuse EHLS\n#{@fns}#{@cases}@spec i(#{Enum.map_join(args, ", ", &elem(&1, 1))}) :: #{gives}\ndefinstance i(#{Enum.map_join(args, ", ", &elem(&1, 0))}), on: #{place} do\n#{body}\nend\nend"

      if text do
        e = assert_raise CompileError, fn -> Code.compile_string(code) end
        assert e.description =~ text, "#{body} #{place}: #{e.description}"
      else
        assert [_ | _] = Code.compile_string(code)
      end
    end
  end

  defmodule Each do
    defmacro __before_compile__(env) do
      send(Module.get_attribute(env.module, :each_to), {:each, EHLS.FiniteList.each(env.module, :i)})
      nil
    end
  end

  test "a value for each list beside what write gives: as many as lists, so a call needs no size" do
    code = fn on -> "defmodule MemoryWriteEach#{on} do\n@each_to self()\nuse EHLS\n#{@fns}#{@cases}@before_compile EHLS.MemoryWriteTest.Each\n@spec i(memory, stream(list({s16, s16, s16, s16})), stream({u32, u32})) :: stream(u16)\ndefinstance i(m, a, r), on: :#{on} do\ny = a |> map(&twice/1)\nwrite(m, r, y)\ny |> map(&many/1)\nend\nend" end
    [_ | _] = Code.compile_string(code.(:fpga))
    assert_received {:each, :a}
    [{m, _}] = Code.compile_string(code.(:cpu))
    assert_received {:each, :a}
    {:ok, agent} = Agent.start_link(fn -> Memory.new({:s16, :s16, :s16, :s16}, 10) end)
    assert Agent.get(agent, &apply(m, :i, [&1, [[{1, 2, 3, 4}], [{5, 6, 7, 8}, {0, 0, 0, 1}]], [{0, 1}, {4, 2}]])) == [1, 2]
    assert Agent.get(agent, &Memory.read(&1, [{0, 6}])) == [[{2, 4, 6, 8}, {0, 0, 0, 0}, {0, 0, 0, 0}, {0, 0, 0, 0}, {10, 12, 14, 16}, {0, 0, 0, 2}]]
  end

  test "a function of the module's own named write is that function" do
    [{m, _}] = Code.compile_string("defmodule MemoryOwnWrite do\nuse EHLS\n@spec write(u8) :: u8\ndef write(a), do: a + 1\n@spec i(stream(u8)) :: stream(u8)\ndefinstance i(xs), on: :cpu do\nxs |> map(&write/1) |> map(&write/1)\nend\nend")
    assert apply(m, :i, [[1, 5]]) == [3, 7]
  end
end
