defmodule EHLS.ListsOutTest do
  # an instance whose output is lists (its circuits: test/linked_test.exs; its calls to a board: test/ehls_test.exs)
  use ExUnit.Case, async: true

  defmodule Cpu do
    use EHLS
    @spec smaller(s16, s16) :: s16
    def smaller(x, least), do: min(x, least)
    @spec heights(list(s16, 1024)) :: list(s17)
    def heights(xs) do
      least = Enum.reduce(xs, 32_767, &smaller/2)
      Enum.map(xs, &(&1 - least))
    end

    @spec total(s17, s32) :: s32
    def total(x, sum), do: x + sum
    @spec sums(list(s17)) :: list(s32)
    def sums(xs), do: xs |> Enum.chunk_every(2) |> Enum.map(fn part -> Enum.reduce(part, 0, &total/2) end)
    @spec half(s16) :: s16
    def half(x), do: x >>> 1
    @type step :: {:go, u8} | :rest
    @spec steps(list(u8)) :: list(step)
    def steps(xs), do: Enum.map(xs, &step/1)
    @spec step(u8) :: step
    def step(0), do: :rest
    def step(n), do: {:go, n}

    @spec lowered(stream(list(s16, 1024))) :: stream(list(s17))
    definstance lowered(lists), on: :cpu, do: lists |> map(&heights/1)
    @spec elements(stream(list(s16, 1024))) :: stream(s17)
    definstance elements(lists), on: :cpu, do: lists |> map(&heights/1) |> concat()
    @spec in_twos(stream(list(s16, 1024))) :: stream(list(s32))
    definstance in_twos(lists), on: :cpu, do: lists |> map(&heights/1) |> map(&sums/1)
    @spec threes(stream(s16)) :: stream(list(s16, 3))
    definstance threes(xs), on: :cpu, do: xs |> map(&half/1) |> chunk_every(3)
    @spec same(s16) :: s17
    def same(x), do: x
    @spec sum(list(s17)) :: s32
    def sum(xs), do: Enum.reduce(xs, 0, &total/2)
    @spec cut(stream(s16)) :: stream(s32)
    definstance cut(xs), on: :cpu, do: xs |> map(&same/1) |> chunk_every(3) |> map(&sum/1)
    @spec walk(stream(list(u8))) :: stream(list(step))
    definstance walk(lists), on: :cpu, do: lists |> map(&steps/1)
    @spec named(stream(list(s16, 1024))) :: stream(list(s32))
    definstance named(lists), on: :cpu do
      ys = lists |> map(&heights/1)
      zs = ys |> map(&sums/1)
    end
  end

  test "a list for each list, the empty ones too; concat() gives the elements" do
    assert Cpu.lowered([[5, 3, 9], [20, 10]]) == [[2, 0, 6], [10, 0]]
    assert Cpu.elements([[5, 3, 9], [20, 10]]) == [2, 0, 6, 10, 0]
    assert Cpu.lowered([[], [7], [], []]) == [[], [0], [], []]
    assert Cpu.lowered([]) == []
    lists = for n <- [0, 1, 7, 2, 0, 5], do: for(i <- 1..n//1, do: rem(i * 7919, 1000) - 500)
    assert Cpu.lowered(lists) == Enum.map(lists, &Cpu.heights/1)
    assert Cpu.in_twos(lists) == Enum.map(lists, &(&1 |> Cpu.heights() |> Cpu.sums()))
    assert Cpu.named(lists) == Cpu.in_twos(lists)
    assert Cpu.walk([[0, 3], [], [0]]) == [[:rest, {:go, 3}], [], [:rest]]
  end

  test "binaries: one for each list" do
    assert Cpu.lowered([[5, 3], []], as: :binary) == [<<2::little-32, 0::little-32>>, <<>>]
    assert Cpu.lowered([<<5, 0, 3, 0>>]) == [[2, 0]]
  end

  test "a stream in parts: what is over goes on with the next call" do
    assert Cpu.threes([2, 4, 6, 8, 10, 12]) == [[1, 2, 3], [4, 5, 6]]
    assert Cpu.threes([2, 4, 6, 8]) == [[1, 2, 3]]
    assert Cpu.threes([10]) == []
    assert Cpu.threes([12, 14], as: :binary) == [<<4::little-16, 5::little-16, 6::little-16>>]
    assert Cpu.cut([1, 2, 3, 4, 5]) == [6]
    assert Cpu.cut([10, 20, 30]) == [19]
    Cpu.threes(:stop)
    Cpu.threes(:start)
    assert Cpu.threes([2, 4, 6]) == [[1, 2, 3]]
  end

  test "how many come out of a circuit whose lists are as long as those that go in: an empty one is one element" do
    assert EHLS.__out_as_long__([], [{[[1, 2], [], <<1, 0, 2, 0, 3, 0>>], 2}]) == [out: 6]
    assert EHLS.__out_as_long__([], [{[[1, 2], [1], [1]], 2}, {[[1], [], [1, 2]], 2}]) == [out: 3]
    assert EHLS.__out_as_long__([], [{[], 2}]) == [out: 0]
    assert EHLS.__out_as_long__([out: 9], [{[[1]], 2}]) == [out: 9]
    assert_raise ArgumentError, fn -> EHLS.__out_as_long__([], [{[1], 2}]) end
  end

  test "an instance called by another gives no lists" do
    code = """
    defmodule ListsOutSteps do
      use EHLS
      @spec up(u8) :: u8
      def up(x), do: x + 1 &&& 255
      @spec one(u8) :: list(u8)
      def one(x), do: [x]
      @spec ones(stream(u8)) :: stream(list(u8))
      definstance ones(xs), on: :fpga, do: xs |> map(&one/1)
      @spec i(stream(u8)) :: stream(u32)
      definstance i(xs), on: :fpga, do: xs |> map(&up/1) |> flat_map(fn x -> ones([x]) end)
    end
    """

    assert_raise CompileError, ~r/threes gives lists, which go to the CPU only: end threes in concat\(\)/, fn ->
      Code.compile_string("""
      defmodule ListsOutCalled do
        use EHLS
        @spec up(u8) :: u8
        def up(x), do: x + 1 &&& 255
        @spec threes(stream(u8)) :: stream(list(u8, 3))
        definstance threes(xs), on: :fpga, do: xs |> map(&up/1) |> chunk_every(3)
        @spec i(stream(u8)) :: stream(u8)
        definstance i(xs), on: :fpga, do: xs |> map(&up/1) |> threes() |> map(&up/1)
      end
      """)
    end

    assert_raise CompileError, ~r/gives lists, which flat_map does not take: end ones in concat\(\)/, fn -> Code.compile_string(code) end
  end
end
