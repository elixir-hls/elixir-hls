defmodule EHLS.ListOfPartsTest do
  use ExUnit.Case
  doctest EHLS.Stream, only: [chunk_every: 2]

  # chunk_every(n) in an instance: a stream's elements as lists of n, for what takes lists
  defp code(name, on) do
    """
    defmodule #{name} do
      use EHLS
      @spec inc(u16) :: u16
      def inc(x), do: unsigned(x + 1, 16)
      @spec two(u16) :: {u8, s16}
      def two(x), do: {unsigned(x, 8), signed(x - 5, 16)}
      @spec line(u16) :: {u32, u32}
      def line(i), do: {i * 10, 4}
      @spec total(list(u16)) :: u32
      def total(xs), do: Enum.reduce(xs, 0, fn x, acc -> unsigned(x + acc, 32) end)
      @spec put(memory, stream(u16), stream(u16)) :: :ok
      definstance put(mem, xs, is), on: #{on} do
        mem |> write(map(is, &line/1), xs |> map(&inc/1) |> chunk_every(4))
      end
      @spec pairs(memory, stream(u16), stream({u32, u32})) :: :ok
      definstance pairs(mem, xs, to), on: #{on} do
        write(mem, to, xs |> map(&two/1) |> chunk_every(3))
      end
      @spec ones(memory, stream(u16), stream({u32, u32})) :: :ok
      definstance ones(mem, xs, to), on: #{on} do
        write(mem, to, xs |> map(&inc/1) |> chunk_every(1))
      end
      @spec less(u16) :: u16
      def less(x), do: if(x == 0, do: 0, else: unsigned(x - 1, 16))
      @spec of_def(memory, stream(u16), stream({u32, u32})) :: :ok
      definstance of_def(mem, xs, to), on: #{on} do
        write(mem, to, xs |> map(&less/1) |> chunk_every(2))
      end
      @spec totals(stream(u16)) :: stream(u32)
      definstance totals(xs), on: #{on} do
        xs |> map(&inc/1) |> chunk_every(5) |> map(&total/1)
      end
      @spec of_totals(memory, stream(list(u16)), stream({u32, u32})) :: :ok
      definstance of_totals(mem, rows, to), on: #{on} do
        write(mem, to, rows |> map(&total/1) |> chunk_every(2))
      end
    end
    """
  end

  test "on the CPU: as Stream.chunk_every" do
    [{m, _}] = Code.compile_string(code("ListOfPartsCpu", ":cpu"))
    # what the instance leaves in a memory of its own, read by the ranges
    left = fn {f, args}, {type, count}, ranges ->
      {:ok, agent} = Agent.start_link(fn -> EHLS.Memory.new(type, count) end)
      assert Agent.get(agent, &apply(m, f, [&1 | args])) == :ok
      Agent.get(agent, &EHLS.Memory.read(&1, ranges))
    end

    assert left.({:put, [Enum.to_list(1..12), [0, 2, 1]]}, {:u16, 100}, [{0, 5}, {10, 4}, {20, 5}]) == [[2, 3, 4, 5, 0], [10, 11, 12, 13], [6, 7, 8, 9, 0]]
    assert left.({:pairs, [[1, 2, 3, 4, 5, 6], [{3, 3}, {0, 3}]]}, {{:u8, :s16}, 60}, [{0, 6}]) == [[{4, -1}, {5, 0}, {6, 1}, {1, -4}, {2, -3}, {3, -2}]]
    assert left.({:ones, [[7, 8], [{1, 1}, {0, 1}]]}, {:u16, 10}, [{0, 3}]) == [[9, 8, 0]]
    assert left.({:of_def, [[7, 8, 0, 1], [{1, 2}, {5, 2}]]}, {:u16, 10}, [{0, 7}]) == [[0, 6, 7, 0, 0, 0, 0]]
    assert left.({:of_totals, [[[1, 2], [3], [4, 5], [6]], [{2, 2}, {0, 2}]]}, {:u32, 10}, [{0, 4}]) == [[9, 6, 3, 3]]
    assert apply(m, :totals, [Enum.to_list(1..10)]) == [20, 45]
  end

  @tag :circt
  @tag :tmp_dir
  @tag timeout: 120_000
  test "as a circuit: its parts", %{tmp_dir: dir} do
    file = Path.join(dir, "parts.ex")
    File.write!(file, code("ListOfPartsCircuit", ":fpga"))
    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Sim.run(["--out", dir, "--vectors", "200", file]) end)
    refute out =~ ~r/MISMATCH|TIMEOUT|errors=[1-9]/, out
    assert out =~ "inc__chunks4"
  end

  test "in the FPGA: what would wait for itself, what a step gives, lists too long" do
    functions = """
    @spec inc(u16) :: u16
    def inc(x), do: unsigned(x + 1, 16)
    @spec total(list(u16)) :: u32
    def total(xs), do: Enum.reduce(xs, 0, fn x, acc -> unsigned(x + acc, 32) end)
    @spec less(list(u16), u32) :: list(u16)
    def less(xs, t), do: Enum.map(xs, fn x -> unsigned(t - x, 16) end)
    @spec add(u16, u16) :: u16
    def add(x, acc), do: unsigned(x + acc, 16)
    @spec turn(list(u16, 4)) :: list(u16)
    def turn(xs) do
      t = Enum.reduce(xs, 0, &add/2)
      Enum.map(xs, fn x -> unsigned(t - x, 16) end)
    end
    """

    for {body, text} <- [
          {"@spec i(stream(u16)) :: stream(u16)\ndefinstance i(xs), on: :fpga do\nls = xs |> map(&inc/1) |> chunk_every(100)\nzip_with(ls, ls |> map(&total/1), &less/2) |> concat()\nend", "cannot wait for it"},
          {"@spec i(stream(u16)) :: stream(u16)\ndefinstance i(xs), on: :fpga do\nxs |> map(&inc/1) |> chunk_every(5) |> map(&turn/1) |> concat()\nend", "lists of up to 4"},
          {"@spec i(stream(u16)) :: stream(u16)\ndefinstance i(xs), on: :fpga do\nls = xs |> map(&inc/1) |> chunk_every(5)\nls |> map(&turn/1) |> concat()\nend", "lists of up to 4"},
          {"@spec i(stream(u16)) :: stream(list(u16, 5))\ndefinstance i(xs), on: :fpga, overflow: :drop do\nxs |> map(&inc/1) |> chunk_every(5)\nend", "drops elements, the ends of lists too"},
          {"@spec five(stream(u16)) :: stream(u32)\ndefinstance five(xs), on: :fpga do\nxs |> map(&inc/1) |> chunk_every(5) |> map(&total/1)\nend\n@spec i(stream(u16)) :: stream(u32)\ndefinstance i(xs), on: :fpga do\nxs |> map(&inc/1) |> flat_map(fn x -> five([x]) end)\nend", "depends on more than the step"}
        ] do
      code = "defmodule ListOfPartsFpga#{System.unique_integer([:positive])} do\nuse EHLS\n#{functions}\n#{body}\nend"
      e = assert_raise CompileError, fn -> Code.compile_string(code) end
      assert e.description =~ text, "#{body}: #{e.description}"
    end
  end

  test "what it cannot do says why" do
    for {body, text} <- [
          {"xs |> map(&inc/1) |> chunk_every(0) |> write(to, :p_x)", "from 1 on"},
          {"xs |> map(&inc/1) |> chunk_every(2) |> chunk_every(2) |> write(to, :p_x)", "takes single values"},
          {"xs |> map(&inc/1) |> chunk_every(2) |> map(&inc/1) |> write(to, :p_x)", "gives lists"}
        ] do
      code = "defmodule ListOfPartsError#{System.unique_integer([:positive])} do\nuse EHLS\n@spec inc(u16) :: u16\ndef inc(x), do: x\n@spec i(stream(u16), stream({u32, u32})) :: :ok\ndefinstance i(xs, to), on: :cpu do\n#{body}\nend\nend"
      e = assert_raise CompileError, fn -> Code.compile_string(code) end
      assert e.description =~ text, "#{body}: #{e.description}"
    end
  end
end
