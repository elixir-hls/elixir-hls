defmodule EHLS.StreamTest do
  use ExUnit.Case

  defmodule Fns do
    use EHLS
    alias EHLS.Stream, as: S

    @spec twice(u8) :: u16
    def twice(x) do
      x * 2
    end

    @spec odd(u8) :: u1
    def odd(x) do
      x &&& 1
    end

    @spec count(u16, u8) :: {[u8], u8}
    def count(_x, n) do
      {[n], n + 1}
    end

    @spec half(u16, u1) :: {[u16], u1}
    def half(x, on) do
      if on == 1, do: {[x], 0}, else: {[], 1}
    end

    @spec mix(u8, u8) :: u16
    def mix(a, b) do
      a + b * 256
    end

    @spec diff(tuple(s16, 3)) :: s18
    def diff(w) do
      elem(w, 2) - elem(w, 0)
    end

    @spec plain(stream(u8)) :: stream(u16)
    definstance plain(w), on: :cpu do
      w |> filter(&odd/1) |> map(&twice/1) |> transform(1, &half/2)
    end

    @spec moduled(stream(u8)) :: stream(u16)
    definstance moduled(w), on: :cpu do
      w |> EHLS.Stream.filter(&odd/1) |> S.map(&twice/1) |> S.transform(1, &half/2)
    end

    @spec counted(stream(u16)) :: stream(u8)
    definstance counted(w), on: :cpu do
      w |> transform(5, &count/2)
    end

    @spec zipped(stream(u8), stream(u8)) :: stream(u16)
    definstance zipped(a, b), on: :cpu do
      zip_with(a, b, &mix/2)
    end

    @spec gaps(stream(s16)) :: stream(s18)
    definstance gaps(w), on: :cpu do
      w |> chunk_every(3, 4, :discard) |> map(&diff/1)
    end

    @spec chunks(stream(s16)) :: stream(s18)
    definstance chunks(w), on: :cpu do
      w |> chunk_every(3, 2, :discard) |> map(&diff/1)
    end
  end

  alias EHLS.Stream, as: S

  test "called as functions they give what the instance gives, as Stream does" do
    xs = Enum.to_list(1..9)
    expected = xs |> S.filter(&Fns.odd/1) |> S.map(&Fns.twice/1) |> S.transform(1, &Fns.half/2) |> Enum.to_list()
    assert expected == [2, 10, 18]
    assert Fns.plain(xs) == expected
    assert Fns.moduled(xs) == expected
    assert Fns.counted([0, 0, 0]) == Enum.to_list(S.transform([0, 0, 0], 5, &Fns.count/2))
    assert Fns.zipped([1, 2], [3, 4]) == Enum.to_list(S.zip_with([1, 2], [3, 4], &Fns.mix/2))
  end

  test "chunk_every: as Stream.chunk_every with :discard, the first chunk once count elements have come" do
    xs = [1, 5, 2, 8, 3, 9, 4]
    # Stream.chunk_every's chunks, each as a tuple
    expected = xs |> Stream.chunk_every(3, 2, :discard) |> Enum.map(&Fns.diff(List.to_tuple(&1)))
    assert expected == [1, 1, 1]
    assert Enum.to_list(xs |> S.chunk_every(3, 2, :discard) |> S.map(&Fns.diff/1)) == expected
    assert Fns.chunks(xs) == expected
    # the instance goes on from where it was, as the circuit does; from the start, two are no chunk yet
    Fns.chunks(:stop)
    Fns.chunks(:start)
    assert Fns.chunks([1, 2]) == []
    assert Fns.chunks([7]) == [6]
  end

  test "chunk_every with a step over the count: the elements between the chunks left out, as Stream.chunk_every" do
    xs = [1, 5, 2, 8, 3, 9, 4, 7, 6, 0]
    expected = xs |> Stream.chunk_every(3, 4, :discard) |> Enum.map(&Fns.diff(List.to_tuple(&1)))
    assert expected == [1, 1]
    assert Fns.gaps(xs) == expected
  end

  test "run takes every element and gives :ok; options are checked" do
    assert S.run(S.map([1, 2], &Fns.twice/1)) == :ok
    assert_raise ArgumentError, ~r/unknown option/, fn -> S.map([1], &Fns.twice/1, nope: 1) end
    # what the CPU reads is an output, and where a state is kept is the compiler's
    assert_raise ArgumentError, ~r/no option name: .* hold\(:level\)/, fn -> S.transform([1], 0, &Fns.count/2, name: :n) end
    assert_raise ArgumentError, ~r/no option memory: .*block_ram\(Tuple.duplicate/, fn -> S.transform([1], 0, &Fns.count/2, memory: [:n]) end
    # a mark is the value itself
    t = {0, 0}
    assert {S.block_ram(t), S.registers(t)} == {t, t}
  end

  test "what chunk_every cannot be stops the compile" do
    for {src, msg} <- [
          {"w |> chunk_every(3, 2) |> map(&diff/1)", ~r/chunk_every\(count, step, :discard\)/},
          {"w |> chunk_every(4, 2, :discard) |> map(&diff/1)", ~r/a function of 3 elements/},
          {"w |> chunk_every(3, 2, :discard)", ~r/followed by map\(&f\/1\)/}
        ] do
      assert_raise CompileError, msg, fn ->
        Code.compile_string("""
        defmodule ChunkCase#{System.unique_integer([:positive])} do
          use EHLS
          @spec diff(tuple(s16, 3)) :: s18
          def diff(w) do
            elem(w, 2) - elem(w, 0)
          end
          @spec i(stream(u32)) :: stream(u32)
          definstance i(w) do
            #{src}
          end
        end
        """)
      end
    end

    assert_raise CompileError, ~r/w is a tuple: elem\(w, i\)/, fn ->
      Code.compile_string("""
      defmodule ChunkIndex#{System.unique_integer([:positive])} do
        use EHLS
        @spec f(tuple(s16, 2)) :: s16
        def f(w) do
          w[0]
        end
        @spec i(stream(u32)) :: stream(s16)
        definstance i(w), do: w |> chunk_every(2, 2, :discard) |> map(&f/1)
      end
      """)
    end
  end
end
