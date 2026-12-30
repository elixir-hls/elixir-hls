defmodule EHLS.MemoryTest do
  use ExUnit.Case

  # A tuple in a function's state is a value, as in Elixir: the next state replaces it whole. Placed with transform it
  # is registers; with block_ram(...) in the initial value the tuple is a memory (block RAM), written in place (EHLS.TupleState)

  defmodule Mem do
    use EHLS

    # the old one under another name, and a read of the one rewritten in the step
    @spec swap(u8, {u2, tuple(u8, 4)}) :: {u16, {u2, tuple(u8, 4)}}
    def swap(x, {pos, m}) do
      old = m
      m2 = put_elem(m, pos, x)
      {elem(old, pos) + elem(m2, pos) * 256, {pos + 1 &&& 3, m2}}
    end

    # the tuple the whole state, a list for a missing output, an if choosing the next one
    @spec every2(u8, tuple(u8, 2)) :: {[u8], tuple(u8, 2)}
    def every2(x, m) do
      if elem(m, 0) == 1, do: {[x], put_elem(m, 0, 0)}, else: {[], put_elem(m, 0, 1)}
    end

    # a new tuple as the next state: fine in registers
    @spec shift(u8, {u8, u8, u8}) :: {[u8], {u8, u8, u8}}
    def shift(x, m) do
      {a, b, _} = m
      {[elem(m, 2)], {x, a, b}}
    end

    # two tuples, one a memory, the other registers; and a tuple written out
    @spec two(u8, {u2, tuple(u8, 4), {u8, u8, u8, u8}}) :: {[u8], {u2, tuple(u8, 4), {u8, u8, u8, u8}}}
    def two(x, {pos, a, b}) do
      {[elem(a, pos) + elem(b, pos) &&& 0xFF], {pos + 1 &&& 3, put_elem(a, pos, x + 200 &&& 0xFF), put_elem(b, pos, x + 100 &&& 0xFF)}}
    end

    # a chunk is no state: a function of a chunk and a state, its output a list
    @spec sums(tuple(u8, 2), u8) :: {[u8], u8}
    def sums(w, acc) do
      s = elem(w, 0) + elem(w, 1)
      if s > acc, do: {[s], s}, else: {[], acc}
    end

    @spec two_a(stream(u8)) :: stream(u8)
    definstance two_a(w), on: :cpu do
      w |> transform({0, block_ram(Tuple.duplicate(0, 4)), {0, 0, 0, 0}}, &two/2)
    end

    @spec two_b(stream(u8)) :: stream(u8)
    definstance two_b(w), on: :cpu do
      w |> transform({0, Tuple.duplicate(0, 4), block_ram({0, 0, 0, 0})}, &two/2)
    end

    @spec halves(stream(u8)) :: stream(u8)
    definstance halves(w), on: :cpu do
      w |> transform(Tuple.duplicate(0, 2), &every2/2)
    end

    @spec halves_m(stream(u8)) :: stream(u8)
    definstance halves_m(w), on: :cpu do
      w |> transform(block_ram(Tuple.duplicate(0, 2)), &every2/2)
    end

    @spec shifted(stream(u8)) :: stream(u8)
    definstance shifted(w), on: :cpu do
      w |> transform({7, 8, 9}, &shift/2)
    end
  end

  test "a function with a tuple in its state is the Elixir function" do
    assert Mem.swap(44, {1, {1, 2, 3, 4}}) == {2 + 44 * 256, {2, {1, 44, 3, 4}}}
    assert Mem.every2(7, {1, 0}) == {[7], {0, 0}}
  end

  test "placed in registers or in a memory, an instance gives the same" do
    assert Mem.halves([1, 2, 3, 4]) == [2, 4]
    assert Mem.halves_m([1, 2, 3, 4]) == [2, 4]
    xs = [1, 2, 3, 4, 100, 150, 200]
    {want, last} = EHLS.run_cpu(&Mem.two/2, xs, {0, Tuple.duplicate(0, 4), {0, 0, 0, 0}})
    assert Mem.two_a(xs) == want and Mem.two_b(xs) == want
    # the function made where it is placed, as the simulation runs it
    assert EHLS.run_cpu(&Mem.two__m_b/2, xs, Mem.two__m_b(:zero)) == {want, last}
    assert EHLS.run_cpu(&Mem.two__m_a/2, xs, Mem.two__m_a(:zero)) == {want, last}
    assert Mem.sums({1, 5}, 0) == {[6], 6} and Mem.sums({1, 2}, 6) == {[], 6}
    # registers take any initial value and a new tuple as the next state
    assert Mem.shifted([1, 2, 3]) == [9, 8, 7]
  end

  defmodule FakeRT do
    # a stage's words, as the board's runtime gives them
    def peek(3, 2), do: [7, 0xFE]
  end

  test "an agent's state is read in the shape it is written in" do
    assert EHLS.__state__(FakeRT, 3, [{8, false}, {8, true}], {0, {0}}) == {7, {-2}}
  end

  test "a large tuple that a step reads and writes an element at a time is in block RAM by itself" do
    placed = fn n, init, read ->
      name = "MemAuto#{System.unique_integer([:positive])}"

      Code.compile_string("""
      defmodule #{name} do
        use EHLS
        @spec line(s16, {u8, tuple(s16, #{n})}) :: {[s16], {u8, tuple(s16, #{n})}}
        def line(x, {pos, h}) do
          {[#{read}], {rem(pos + 1, #{n}), put_elem(h, pos, x)}}
        end
        @spec i(stream(s16)) :: stream(s16)
        definstance i(w), on: :cpu do
          w |> transform({0, #{init}}, &line/2)
        end
      end
      """)

      m = Module.concat([name])
      xs = Enum.to_list(1..200)
      {want, _} = Enum.flat_map_reduce(xs, {0, Tuple.duplicate(0, n)}, &m.line/2)
      if init =~ "0, #{n})", do: assert(m.i(xs) == want)
      function_exported?(m, :line__m_h, 2)
    end

    one = "elem(h, pos)"
    assert placed.(64, "Tuple.duplicate(0, 64)", one)
    refute placed.(63, "Tuple.duplicate(0, 63)", one)
    assert placed.(63, "block_ram(Tuple.duplicate(0, 63))", one)
    refute placed.(64, "registers(Tuple.duplicate(0, 64))", one)
    refute placed.(64, "Tuple.duplicate(1, 64)", one)
    # a clock an element read: many of them in registers
    refute placed.(64, "Tuple.duplicate(0, 64)", "Enum.sum(for k <- 0..3, do: elem(h, k)) &&& 0x7FFF")
  end

  test "block_ram: what a memory cannot be stops the compile" do
    place = fn body, init ->
      Code.compile_string("""
      defmodule MemBad#{System.unique_integer([:positive])} do
        use EHLS
        @spec f(u8) :: u8
        def f(x) do
          x
        end
        @spec g(u8, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
        def g(x, {pos, m}) do
          #{body}
        end
        @spec i(stream(u8)) :: stream(u8)
        definstance i(w), on: :cpu do
          w |> transform(#{init}, &g/2)
        end
      end
      """)
    end

    zero = "{0, block_ram(Tuple.duplicate(0, 4))}"

    for {body, init, msg} <- [
          {"{[f(m)], {pos, m}}", zero, ~r/m, a tuple of the state, is read with elem\(m, i\)/},
          {"{[x], {pos, Tuple.duplicate(0, 4)}}", zero, ~r/a new tuple would be a copy/},
          {"{[x], {pos, put_elem(m, 0, x)}}", "{0, block_ram({1, 0, 0, 0})}", ~r/starts from zeros/},
          {"{[x], {pos, put_elem(m, 0, x)}}", "{block_ram(0), Tuple.duplicate(0, 4)}", ~r/block_ram\(...\) marks a tuple\(t, n\) with a name in g's state/},
          {"{[x], {pos, put_elem(m, 0, x)}}", "{0, block_ram(Tuple.duplicate(0, 4)), 0}", ~r/state/},
          {"{[x], {pos, put_elem(m, 0, x)}}", "{0, {block_ram(0), 0, 0, 0}}", ~r/is a part of the initial state/}
        ] do
      assert_raise CompileError, msg, fn -> place.(body, init) end
    end

    # without block_ram: the same bodies are registers, fine
    for body <- ["{[f(elem(m, 0))], {pos, m}}", "{[x], {pos, Tuple.duplicate(0, 4)}}"] do
      Code.compile_string("""
      defmodule MemReg#{System.unique_integer([:positive])} do
        use EHLS
        @spec f(u8) :: u8
        def f(x) do
          x
        end
        @spec g(u8, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
        def g(x, {pos, m}) do
          #{body}
        end
        @spec i(stream(u8)) :: stream(u8)
        definstance i(w), on: :cpu do
          w |> transform({0, {1, 2, 3, 4}}, &g/2)
        end
      end
      """)
    end

    one = fn src ->
      Code.compile_string("defmodule MemOne#{System.unique_integer([:positive])} do\nuse EHLS\nimport EHLS.Stream, only: [transform: 3, transform: 4, block_ram: 1]\n#{src}\nend")
    end

    # a whole state of one type written out is a memory as tuple(t, n) is
    [{m, _}] =
      one.("""
      @spec r(u8, {u8, u8, u8, u8}) :: {[u8], {u8, u8, u8, u8}}
      def r(x, h) do
        {[elem(h, 3)], put_elem(h, x &&& 3, x)}
      end
      @spec i(stream(u8)) :: stream(u8)
      definstance i(w), on: :cpu do
        w |> transform(block_ram(Tuple.duplicate(0, 4)), &r/2)
      end
      """)

    assert m.i([1, 3, 7, 2]) == [0, 0, 3, 7]

    # a state that is a tuple of one part, {h}: a tuple holding the memory, on the CPU too
    [{m1, _}] =
      one.("""
      @spec r1(u8, {tuple(u8, 4)}) :: {[u8], {tuple(u8, 4)}}
      def r1(x, {h}) do
        {[elem(h, 3)], {put_elem(h, x &&& 3, x)}}
      end
      @spec i(stream(u8)) :: stream(u8)
      definstance i(w), on: :cpu do
        w |> transform({block_ram(Tuple.duplicate(0, 4))}, &r1/2)
      end
      """)

    assert m1.r1__m_h(:zero) == {{0, 0, 0, 0}}
    assert m1.i([1, 3, 7, 2]) == [0, 0, 3, 7]

    # a level (here an integer) after the state, with a memory
    [{ml, _}] =
      one.("""
      @spec l(u8, {u2, tuple(u8, 4)}, u8) :: {[u8], {u2, tuple(u8, 4)}}
      def l(x, {pos, h}, k) do
        {[elem(h, pos) + k], {pos + 1 &&& 3, put_elem(h, pos, x)}}
      end
      @spec i(stream(u8)) :: stream(u8)
      definstance i(w), on: :cpu do
        w |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &l(&1, &2, 3))
      end
      """)

    assert ml.i([1, 2, 3, 4, 5, 6]) == [3, 3, 3, 3, 4, 5]

    # an integer the argument's type does not hold
    assert_raise CompileError, ~r/l's k is 300, outside u8/, fn ->
      one.("""
      @spec l(u8, {u2, tuple(u8, 4)}, u8) :: {[u8], {u2, tuple(u8, 4)}}
      def l(x, {pos, h}, k) do
        {[elem(h, pos) + k], {pos + 1 &&& 3, put_elem(h, pos, x)}}
      end
      @spec i(stream(u8)) :: stream(u8)
      definstance i(w), on: :cpu do
        w |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &l(&1, &2, 300))
      end
      """)
    end

    # an integer attribute given to a stream function's level (the expansion does not walk what it put in), and as
    # an instance's initial:
    [{ma, _}] =
      one.("""
      @k 3
      @spec l(u8, {u2, tuple(u8, 4)}, u8) :: {[u8], {u2, tuple(u8, 4)}}
      def l(x, {pos, h}, k) do
        {[elem(h, pos) + k], {pos + 1 &&& 3, put_elem(h, pos, x)}}
      end
      @spec chain(stream(u8), u8) :: stream(u8)
      def chain(x, k) do
        x |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &l(&1, &2, k))
      end
      @spec i(stream(u8)) :: stream(u8)
      definstance i(w), on: :cpu do
        w |> chain(@k)
      end
      @spec k_hw(u8) :: u8
      definstance k_hw(k), initial: @k, on: :cpu do
        k
      end
      """)

    assert ma.i([1, 2, 3, 4, 5, 6]) == [3, 3, 3, 3, 4, 5]
    assert ma.k_hw(:value) == 3

    assert_raise CompileError, ~r/test its parts in the body/, fn ->
      one.("""
      @spec gd(u8, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
      def gd(x, {pos, h}) when pos < 3 do
        {[x], {pos, h}}
      end
      @spec i(stream(u8)) :: stream(u8)
      definstance i(w), on: :cpu do
        w |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &gd/2)
      end
      """)
    end
  end
end
