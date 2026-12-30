defmodule EHLS.ListArgsTest do
  # an instance called as the function it places: `@spec total_hw(list(u8)) :: u32 ## definstance total_hw(xs), do: total(xs)` (its circuits: test/linked_test.exs; its calls
  # to a board: test/ehls_test.exs)
  use ExUnit.Case, async: true

  defmodule Cpu do
    use EHLS
    @type sample :: s16
    @type step :: {:go, u8} | :rest
    @spec add(u8, u32) :: u32
    def add(x, sum), do: x + sum
    @spec total(list(u8)) :: u32
    def total(xs), do: Enum.reduce(xs, 0, &add/2)
    @spec half(u32) :: u32
    def half(x), do: x >>> 1
    @spec louder(list(s16), u8) :: list(s24)
    def louder(xs, by), do: Enum.map(xs, &(&1 * by))
    @spec up_to(u8) :: list(u9)
    def up_to(n), do: for(i <- 1..n//1, do: i + 1)
    @spec product(s16, s16, s40) :: s40
    def product(x, y, sum), do: sum + x * y
    @spec dot(list(s16), list(s16)) :: s40
    def dot(a, b), do: Enum.zip_reduce(a, b, 0, &product/3)
    @spec steps(list(u8)) :: list(step)
    def steps(xs), do: Enum.map(xs, &step/1)
    @spec step(u8) :: step
    def step(0), do: :rest
    def step(n), do: {:go, n}
    @spec far(list(step)) :: list(u8)
    def far(xs), do: Enum.map(xs, &far_one/1)
    @spec far_one(step) :: u8
    def far_one(:rest), do: 0
    def far_one({:go, n}), do: n

    @spec total_hw(list(u8)) :: u32
    definstance total_hw(xs), on: :cpu, do: total(xs)
    @spec half_hw([u8]) :: u32
    definstance half_hw(xs), on: :cpu, do: xs |> total() |> half()
    @spec louder_hw(list(sample), u8) :: list(s24)
    definstance louder_hw(xs, by), on: :cpu, do: louder(xs, by)
    @spec up_to_hw(u8) :: list(u9)
    definstance up_to_hw(n), on: :cpu, do: up_to(n)
    @spec dot_hw(list(s16), list(s16)) :: s40
    definstance dot_hw(a, b), on: :cpu, do: dot(a, b)
    @spec steps_hw(list(u8)) :: list(step)
    definstance steps_hw(xs), on: :cpu, do: steps(xs)
    @spec far_hw(list(step)) :: list(u8)
    definstance far_hw(xs), on: :cpu, do: far(xs)

    @spec named_hw(list(u8)) :: u32
    definstance named_hw(xs), on: :cpu do
      sum = total(xs)
      half(sum)
    end

    # (a value in, a value out: one of levels, as before)
    @spec half_of(u32) :: u32
    definstance half_of(x), on: :cpu, do: half(x)
    @spec totals(stream(list(u8))) :: stream(u32)
    definstance totals(lists), on: :cpu, do: lists |> map(&total/1)
  end

  test "gives what the function gives" do
    assert Cpu.total_hw([1, 2, 3]) == Cpu.total([1, 2, 3])
    assert Cpu.total_hw([]) == 0
    assert Cpu.half_hw([4, 6]) == 5
    assert Cpu.named_hw([4, 6]) == 5
    assert Cpu.louder_hw([1, -2], 3) == [3, -6]
    assert Cpu.louder_hw([], 3) == []
    assert Cpu.up_to_hw(3) == [2, 3, 4]
    assert Cpu.up_to_hw(0) == []
    assert Cpu.dot_hw([1, 2], [3, 4]) == 11
    assert Cpu.steps_hw([0, 2]) == [:rest, {:go, 2}]
    assert Cpu.far_hw([:rest, {:go, 2}]) == [0, 2]
    assert Cpu.half_of(8) == 4
    assert Cpu.half_of(:value) == 4
    # (without types: a list of lists, as before)
    assert Cpu.totals([[1, 2, 3], []]) == [6, 0]
  end

  test "a list may be a binary of its elements, and a list given as one; start and stop" do
    assert Cpu.total_hw(<<1, 2, 3>>) == 6
    assert Cpu.total_hw([1, 2], as: :binary) == 3
    assert Cpu.louder_hw(<<1, 0, 2, 0>>, 3) == [3, 6]
    assert Cpu.louder_hw([1, -2], 3, as: :binary) == EHLS.pack([3, -6], :s24)
    assert Cpu.total_hw(:stop) == :ok
    assert Cpu.total_hw(:start) == :ok
    assert Cpu.total_hw([1], timeout: 1000) == 1
    assert_raise FunctionClauseError, fn -> Cpu.total_hw(5) end
  end

  defp refused(instance) do
    Code.compile_string("""
    defmodule ListArgsRefused#{System.unique_integer([:positive])} do
      use EHLS
      @spec add(u8, u32) :: u32
      def add(x, sum), do: x + sum
      @spec total(list(u8)) :: u32
      def total(xs), do: Enum.reduce(xs, 0, &add/2)
      @spec same(u8) :: u8
      def same(x), do: x
      @spec louder(list(u8), u8) :: list(u16)
      def louder(xs, by), do: Enum.map(xs, &(&1 * by))
      @type samples :: list(u8)
      @type cmd :: {:go, u8} | :stop
      @spec made(cmd) :: list(u8)
      def made(:stop), do: []
      def made({:go, x}), do: [x]
      #{instance}
      @spec total_hw(list(u8)) :: u32
      definstance total_hw(xs), on: :fpga, do: total(xs)
    end
    """)
  end

  test "what is no call of functions with these types is refused with the reason" do
    for {code, said} <- [
          {"@spec i(samples) :: list(u8)\ndefinstance i(xs), on: :fpga, do: xs |> map(&same/1)", ~r/map is of streams.*Enum\.map/},
          {"@spec i(cmd) :: list(u8)\ndefinstance i(c), on: :fpga, do: made(c)", ~r/i\(:stop\) stops the circuit/},
          {"@spec i(list(u8)) :: u32\ndefinstance i(xs), on: :fpga, do: Enum.sum(xs)", ~r/a call of this module's functions with a @spec/},
          {"@spec i(list(u8)) :: u32\ndefinstance i(xs), on: :fpga, do: total(xs) + 1", ~r/a call of this module's functions/},
          {"@spec i(list(u8)) :: u32\ndefinstance i(xs), on: :fpga, do: louder(xs, 3)", ~r/a call of this module's functions.*got 3/},
          {"@spec i(list(u8)) :: u32\ndefinstance i(xs), on: :fpga, do: xs", ~r/nothing happens to xs/},
          {"@spec i(list(u16)) :: u32\ndefinstance i(xs), on: :fpga, do: total(xs)", ~r/xs is list\(u16\) in its @spec, and total takes list\(u8\)/},
          {"@spec i(list(s8, 9)) :: u32\ndefinstance i(xs), on: :fpga, do: total(xs)", ~r/xs is list\(s8, 9\) in its @spec, and total takes list\(u8\)/},
          {"definstance i(xs), on: :fpga, do: total(xs)", ~r/@spec i\(list\(u8\)\) :: u32\n    definstance i\(xs\)/},
          {"definstance i(xs :: list(u8)), on: :fpga, do: total(xs)", ~r/@spec i\(list\(u8\)\) :: u32\n    definstance i\(xs\)/},
          {"definstance i(xs :: list(u8), by), on: :fpga, do: louder(xs, by)", ~r/@spec i\(list\(u8\), u8\) :: list\(u16\)\n    definstance i\(xs, by\)/},
          {"@spec i(list(u8)) :: u8\ndefinstance i(xs), on: :fpga, do: total(xs)", ~r/its @spec says `:: u8`, and its functions give u32, which would change the value/},
          {"@spec i(list(u8), u8) :: u32\ndefinstance i(xs, by), on: :fpga, do: total(xs)", ~r/nothing happens to by/},
          {"@spec i(list(u8)) :: u32\ndefinstance i(xs), on: :fpga, do: total(ys)", ~r/ys is neither an argument/},
          {"@spec i(list(u8)) :: u32\ndefinstance i(xs), on: :fpga, do: total(xs, xs)", ~r/total takes 1 argument/},
          {"@spec i(list(u8)) :: u32\ndefinstance i(xs), on: :fpga, initial: 3, do: total(xs)", ~r/unknown option initial/},
          {"@spec i(memory, list(u8)) :: :ok\ndefinstance i(m, xs), on: :fpga, do: write(m, read(m, xs) |> map(&total/1))", ~r/./},
          {"@spec i(stream(u8)) :: stream(u32)\ndefinstance i(xs), on: :fpga, do: xs |> map(&same/1) |> total_hw()", ~r/total_hw is called as a function/},
          {"@spec i(stream(list(u8))) :: stream(u32)\ndefinstance i(xs), on: :fpga, do: xs |> map(&total_hw/1)", ~r/total_hw/},
          {"@spec i(stream(u8)) :: stream(u32)\ndefinstance i(xs), on: :fpga, do: xs |> map(&same/1) |> flat_map(fn x -> total_hw([x]) end)", ~r/total_hw is called as a function/}
        ] do
      e = assert_raise CompileError, fn -> refused(code) end
      assert Exception.message(e) =~ said, "#{code}\n#{Exception.message(e)}"
    end
  end
end
