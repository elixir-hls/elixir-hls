defmodule EHLS.MemoryAgentTest do
  # a memory of an agent, which instances read and write (EHLS.Memory)
  use ExUnit.Case, async: true
  import EHLS.InAgent
  alias EHLS.Memory

  defmodule Cases do
    use EHLS
    @spec sum(list(s16), list(s16)) :: list(s16)
    def sum(xs, ys), do: Enum.zip_with(xs, ys, &(&1 + &2))
    @spec half(list(s16)) :: list(s16)
    def half(xs), do: Enum.map(xs, &(&1 >>> 1))
    @spec total(list(s16)) :: s32
    def total(xs), do: Enum.reduce(xs, 0, &(&1 + &2))
    @spec step({u32, u32, u32, u32}) :: {u32, u32, u32, u32}
    def step(s), do: s

    @spec add(memory, stream({u32, u32}), stream({u32, u32}), stream({u32, u32})) :: :ok
    definstance add(mem, xs, ys, to), on: :cpu do
      sums = zip_with(read(mem, xs), read(mem, ys), &sum/2)
      write(mem, to, sums)
    end

    @spec norm(memory, stream({u32, u32}), stream({u32, u32})) :: :ok
    definstance norm(mem, xs, to), on: :cpu, do: write(mem, to, read(mem, xs) |> map(&half/1))
    @spec total_of(memory, stream({u32, u32})) :: stream(s32)
    definstance total_of(mem, xs), on: :cpu, do: read(mem, xs) |> map(&total/1)
    @spec total_too(memory, stream({u32, u32})) :: stream(s32)
    definstance total_too(mem, xs), on: :cpu, do: read(mem, xs) |> map(&total/1)
    @spec beside(memory, memory, stream({u32, u32})) :: stream(s32)
    definstance beside(a, b, xs), on: :cpu, do: zip_with(read(a, xs), read(b, xs), &sum/2) |> map(&total/1)

    # what it writes, and a list
    @spec summed(memory, stream({u32, u32}), stream({u32, u32})) :: stream(s32)
    definstance summed(mem, xs, to), on: :cpu do
      ys = read(mem, xs) |> map(&half/1)
      write(mem, to, ys)
      map(ys, &total/1)
    end

    @spec both(memory, memory, stream({u32, u32}), stream({u32, u32})) :: :ok
    definstance both(a, b, xs, to), on: :cpu do
      from_b = read(b, xs) |> map(&half/1)
      write(b, to, read(a, xs) |> map(&half/1))
      write(a, to, from_b)
    end

    # one step after the other, each with what the ones before wrote
    @spec run(memory, stream({u32, u32, u32, u32})) :: :ok
    definstance run(mem, steps), on: :cpu do
      steps |> map(&step/1) |> each(fn
        {0, x, y, to} -> add(mem, [{x, 1}], [{y, 1}], [{to, 1}])
        {_, x, _, to} -> norm(mem, [{x, 1}], [{to, 1}])
      end)
    end

    @spec some(memory, stream({u32, u32, u32, u32})) :: stream(s32)
    definstance some(mem, steps), on: :cpu do
      steps |> map(&step/1) |> flat_map(fn
        {0, x, y, to} ->
          add(mem, [{x, 1}], [{y, 1}], [{to, 1}])
          []
        {1, x, _, to} -> summed(mem, [{x, 1}], [{to, 1}])
        {_, x, n, _} -> total_of(mem, [{x, n}])
      end)
    end
  end

  defp agent(lists) do
    {:ok, pid} =
      Agent.start_link(fn ->
        mem = Memory.new(:s16, 100)
        :ok = Memory.write(mem, [{0, length(lists)}], [lists])
        mem
      end)

    pid
  end

  test "as Agent's functions: one after the other, read again" do
    v = agent([1, 2, 3, 4, 5, 6])

    assert :ok =
             Agent.update(v, fn mem ->
               :ok = Cases.add(mem, [{0, 3}], [{3, 3}], [{20, 3}])
               Cases.norm(mem, [{20, 3}], [{30, 3}])
               mem
             end)

    assert Agent.get(v, &Memory.read(&1, [{20, 3}, {30, 3}])) == [[5, 7, 9], [2, 3, 4]]
    assert Agent.get(v, &Cases.summed(&1, [{0, 4}], [{40, 4}])) == [4]
    assert Agent.get(v, &Memory.read(&1, [{40, 4}])) == [[0, 1, 1, 2]]
  end

  test "steps" do
    v = agent([10, 20, 30])
    assert Agent.get(v, &Cases.run(&1, [{0, 0, 1, 5}, {1, 5, 0, 6}, {0, 6, 2, 7}])) == :ok
    assert Agent.get(v, &Memory.read(&1, [{5, 3}])) == [[30, 15, 45]]
    assert Agent.get(v, &Cases.some(&1, [{0, 0, 1, 5}, {1, 5, 0, 6}, {2, 5, 2, 0}])) == [15, 45]
  end

  test "several in one agent, and data" do
    {:ok, v} = Agent.start_link(fn -> %{a: Memory.new(:s16, 10), b: Memory.new(:s16, 10)} end)
    data = Memory.load(EHLS.pack([8, 6], :s16), :s16)
    assert Cases.total_of(data, [{0, 2}]) == [14]

    Agent.update(v, fn s ->
      Memory.write(s.a, [{0, 2}], [[4, 6]])
      Memory.write(s.b, [{0, 2}], [[40, 60]])
      Cases.both(s.a, s.b, [{0, 2}], [{4, 2}])
      s
    end)

    assert Agent.get(v, &{Memory.read(&1.a, [{4, 2}]), Memory.read(&1.b, [{4, 2}])}) == {[[20, 30]], [[2, 3]]}
  end

  test "only in the agent" do
    assert_raise ArgumentError, ~r/a memory is an agent's/, fn -> Memory.new(:s16, 10) end
    assert Task.await(Task.async(fn -> catch_error(Memory.new(:s16, 10)).message end)) =~ "a memory is an agent's"
    mem = Agent.get(agent([1]), & &1)

    for f <- [&Memory.read(&1, [{0, 1}]), &Memory.write(&1, [{0, 1}], [[1]]), &Cases.total_of(&1, [{0, 1}])] do
      assert_raise ArgumentError, ~r/used in the agent that made it/, fn -> f.(mem) end
    end
  end

  test "50 processes, no addition lost" do
    v = agent([1, 0])

    1..50
    |> Task.async_stream(fn _ ->
      Agent.update(v, fn mem ->
        Cases.add(mem, [{1, 1}], [{0, 1}], [{2, 1}])
        Memory.write(mem, [{1, 1}], Memory.read(mem, [{2, 1}]))
        mem
      end)
    end, max_concurrency: 16)
    |> Stream.run()

    assert Agent.get(v, &Memory.read(&1, [{1, 1}])) == [[50]]
  end

  test "an error ends the agent, and it begins anew" do
    start_supervised!(%{id: :v, start: {Agent, :start_link, [fn -> Memory.new(:s16, 10) end, [name: EHLS.MemoryAgentTest.Vectors]]}})
    ref = EHLS.MemoryAgentTest.Vectors |> Process.whereis() |> Process.monitor()

    ExUnit.CaptureLog.capture_log(fn ->
      assert {{%ArgumentError{}, _}, _} = catch_exit(Agent.update(EHLS.MemoryAgentTest.Vectors, fn mem -> Memory.write(mem, [{0, 1}], [[7]]) && Memory.write(mem, [{0, 2}], [[1]]) end))
      assert_receive {:DOWN, ^ref, _, _, _}
    end)

    assert again(fn -> Agent.get(EHLS.MemoryAgentTest.Vectors, &Memory.read(&1, [{0, 1}])) end) == [[0]]
  end

  defp again(fun, tries \\ 100) do
    fun.()
  catch
    :exit, {:noproc, _} when tries > 0 ->
      Process.sleep(10)
      again(fun, tries - 1)
  end

  defmodule Outside do
    use EHLS
    @spec step({u32, u32}) :: {u32, u32}
    def step(s), do: s
    @spec neg(s32) :: s33
    def neg(x), do: -x

    @spec sums(memory, stream({u32, u32})) :: :ok
    definstance sums(v, xs), on: :cpu do
      xs |> map(&step/1) |> each(fn {at, n} -> Cases.add(v, [{at, n}], [{at + n, n}], [{at + 2 * n, n}]) end)
    end

    # its steps are steps themselves
    @spec twice(memory, stream({u32, u32})) :: :ok
    definstance twice(m, xs), on: :cpu do
      xs |> map(&step/1) |> each(fn {at, n} -> sums(m, [{at, n}]) end)
    end

    # what such steps give, written
    @spec kept(s32) :: s16
    def kept(x), do: signed(x, 16)
    @spec totals(memory, memory, stream({u32, u32}), stream({u32, u32})) :: :ok
    definstance totals(m, into, xs, to), on: :cpu do
      write(into, to, xs |> map(&step/1) |> flat_map(fn s -> Cases.total_of(m, [s]) end) |> map(&kept/1) |> chunk_every(2))
    end

    # a label and a type of its own named memory
    @spec labelled(memory :: EHLS.Memory.t(), integer) :: list
    def labelled(memory, n), do: Memory.read(memory, [{0, n}])
    @spec own(memory) :: memory when memory: integer
    def own(n), do: n

    # steps that only read, of two memories
    @spec looked(memory, memory, stream({u32, u32})) :: stream(s33)
    definstance looked(m, other, xs), on: :cpu do
      xs
      |> map(&step/1)
      |> flat_map(fn
        {0, at} -> Cases.total_of(m, [{at, 2}])
        {_, at} ->
          range = {at, 1}
          Cases.total_too(other, [range])
      end)
      |> map(&neg/1)
    end
  end

  test "steps of steps in another module; steps that only read" do
    v = agent([1, 2])
    assert Agent.get(v, &Outside.twice(&1, [{0, 1}, {1, 1}])) == :ok
    assert Agent.get(v, &Memory.read(&1, [{0, 4}])) == [[1, 2, 3, 5]]
    data = Memory.load(EHLS.pack([10, 20, 30], :s16), :s16)
    assert Agent.get(v, &Outside.looked(&1, data, [{0, 0}, {1, 2}, {0, 2}])) == [-3, -30, -8]
  end

  test "what steps give, written" do
    in_agent(fn ->
      {a, b} = {Memory.new(:s16, 10), Memory.new(:s16, 10)}
      Memory.write(a, [{0, 4}], [[1, 2, 3, 4]])
      assert Outside.totals(a, b, [{0, 2}, {2, 2}, {0, 4}, {3, 1}], [{0, 2}, {5, 2}]) == :ok
      assert Outside.labelled(b, 7) == [[3, 7, 0, 0, 0, 10, 4]]
    end)
  end

  test "a call that does not begin, one that is given up, one with a range too many" do
    in_agent(fn ->
      a = Memory.new(:s16, 20)
      Memory.write(a, [{0, 2}], [[1, 2]])
      Outside.sums(:stop)
      assert_raise RuntimeError, ~r/the instance is stopped, and nothing was written/, fn -> Outside.sums(a, [{0, 1}]) end
      Outside.sums(:start)
      assert Outside.sums(a, [{0, 1}]) == :ok

      # (the steps that are left would go into the next call's memory)
      many = for _ <- 1..20_000, do: {0, 1}
      assert catch_error(Outside.sums(a, many, timeout: 1))
      b = Memory.new(:s16, 20)
      Memory.write(b, [{0, 2}], [[7, 8]])
      assert Outside.sums(b, [{0, 1}]) == :ok
      Process.sleep(20)
      assert Memory.read(b, [{0, 4}]) == [[7, 8, 15, 0]]

      assert_raise ArgumentError, ~r/add: as many of (to|xs|ys) as of (to|xs|ys)/, fn -> Cases.add(b, [{0, 1}], [{1, 1}], [{2, 1}, {5, 1}]) end
      assert Cases.add(b, [{0, 1}], [{1, 1}], [{9, 1}]) == :ok
      assert Memory.read(b, [{8, 2}]) == [[0, 15]]
      assert_raise ArgumentError, ~r/one memory as two of its arguments/, fn -> Cases.both(b, b, [{0, 1}], [{4, 1}]) end
      assert_raise ArgumentError, ~r/takes the steps as a list/, fn -> Cases.some(b, EHLS.pack([{0, 0, 1, 12}], {:u32, :u32, :u32, :u32})) end
    end)
  end

  test "agents of their own and one instance" do
    for i <- 1..8 do
      Task.async(fn ->
        v = agent([0, i])

        for n <- 1..30 do
          Agent.get(v, fn mem ->
            Memory.write(mem, [{0, 1}], [[n]])
            Cases.add(mem, [{0, 1}], [{1, 1}], [{2, 1}])
            assert Memory.read(mem, [{2, 1}]) == [[i + n]]
          end)
        end
      end)
    end
    |> Task.await_many()
  end

  test "data nobody writes: any process, twice in one call, in pieces" do
    bin = EHLS.pack([1, 2, 3, 4, 5], :s16)
    data = Memory.load(bin, :s16)
    assert Memory.read(data, [{1, 2}, {0, 5}]) == [[2, 3], [1, 2, 3, 4, 5]]
    assert Cases.beside(data, data, [{0, 5}]) == [30]
    # stopped, a circuit has it no more
    Cases.beside(:stop)
    assert :persistent_term.get({EHLS.MemoryPlace, :"EHLS.MemoryAgentTest.Cases.beside.a"}, nil) == nil
    Cases.beside(:start)
    assert 1..8 |> Task.async_stream(fn _ -> Cases.total_of(data, [{0, 5}, {4, 1}]) end) |> Enum.map(&elem(&1, 1)) |> Enum.uniq() == [[15, 5]]

    <<a::binary-size(3), b::binary>> = bin
    assert [a, b] |> Memory.load(:s16, bytes: 10) |> Memory.read([{0, 5}]) == [[1, 2, 3, 4, 5]]
    assert_raise ArgumentError, ~r/the pieces have 10 bytes, not the 12/, fn -> Memory.load([a, b], :s16, bytes: 12) end
    assert_raise ArgumentError, ~r/no whole number of elements/, fn -> Memory.load(a, :s16) end
    assert_raise ArgumentError, ~r/bytes: is how many/, fn -> Memory.load([a, b], :s16) end
    assert_raise ArgumentError, ~r/is only read/, fn -> Memory.write(data, [{0, 1}], [[1]]) end
    assert_raise ArgumentError, ~r/is only read/, fn -> Cases.add(data, [{0, 1}], [{1, 1}], [{2, 1}]) end
    assert_raise ArgumentError, ~r/the data's elements are :s16, not :u32/, fn -> Memory.read(data, [{0, 1}], :u32) end
  end

  test "an instance refused" do
    refused = fn body, text ->
      code = """
      defmodule MemoryRefused#{System.unique_integer([:positive])} do
        use EHLS
        @spec same(list(s16)) :: list(s16)
        def same(xs), do: Enum.map(xs, & &1)
        @spec step({u32, u32}) :: {u32, u32}
        def step(s), do: s
        @spec g(memory, stream({u32, u32})) :: :ok
        definstance g(m, xs), on: :cpu, do: write(m, xs, m |> read(xs) |> map(&same/1))
        @spec h(memory, stream({u32, u32})) :: stream(s16)
        definstance h(m, xs), on: :cpu, do: m |> read(xs) |> map(&same/1) |> concat()
        #{body}
      end
      """

      assert_raise CompileError, text, fn -> Code.compile_string(code) end
    end

    wrote = "write(m, to, m |> read(xs) |> map(&same/1))"

    for {body, text} <- [
          {"n = #{wrote}\nn", ~r/write gives :ok/},
          {"m = #{wrote}\nm", ~r/write gives :ok|stays the one it was given/},
          {"#{wrote} |> write(xs, m |> read(xs) |> map(&same/1))", ~r/write gives :ok, not the memory/},
          {"#{wrote}\nm |> read(xs) |> map(&same/1) |> concat()", ~r/after write\(m, ...\) in the same instance/},
          {"#{wrote}\nxs |> map(&step/1) |> each(fn s -> g(m, [s]) end)", ~r/before steps that write/},
          {"ys = xs |> map(&step/1) |> flat_map(fn s -> h(m, [s]) end)\nwrite(m, to, m |> read(xs) |> map(&same/1))", ~r/steps of flat_map read m, and the instance writes it/}
        ],
        do: refused.("@spec f(memory, stream({u32, u32}), stream({u32, u32})) :: :ok\ndefinstance f(m, xs, to), on: :cpu do\n#{body}\nend", text)

    refused.("@spec f(memory) :: stream(u8)\ndefinstance f(m), on: :cpu, do: m", ~r/it takes a list/)

    for {body, text} <- [
          {"map(m, &same/1)", ~r/m is a memory: read\(m, ranges\)/},
          {"xs |> map(&step/1) |> each(fn s -> f(m, [s]) end)", ~r/it calls itself/},
          {"xs |> map(&step/1) |> each(fn s -> h(m, [s]) end)", ~r/none of its steps writes a memory/},
          {"xs |> map(&step/1) |> flat_map(fn s -> g(m, [s]) end)", ~r/end the step in \[\], or take each/},
          {"xs |> map(&step/1) |> each(&g(m, [&1]))", ~r/its function is written there, with fn/},
          {"xs |> map(&step/1) |> each(fn s ->\ng(m, [s])\ng(m, [s])\nend)", ~r/a step calls one instance/}
        ],
        do: refused.("@spec f(memory, stream({u32, u32})) :: :ok\ndefinstance f(m, xs), on: :cpu do\n#{body}\nend", text)

    refused.("@spec f(memory, memory, stream({u32, u32})) :: :ok\ndefinstance f(a, b, xs), on: :cpu do\nxs |> map(&step/1) |> each(fn\n{0, n} -> g(a, [{0, n}])\ns -> g(b, [s])\nend)\nend", ~r/its steps give a and b to one argument/)
    # (memory is EHLS.Memory.t(), in the @spec of a def too)
    assert [{m, _}] = Code.compile_string("defmodule MemoryInSpec do\nuse EHLS\n@spec f(memory) :: memory\ndef f(m), do: m\nend")
    {:ok, agent} = Agent.start_link(fn -> EHLS.Memory.new(:u8, 1) end)
    assert Agent.get(agent, &(apply(m, :f, [&1]) == &1))
  end
end
