defmodule EHLS.StreamBodyTest do
  # functions of streams that make lists of them, or take several (EHLS.StreamBody), and the parts of lists (their circuits: test/linked_test.exs)
  use ExUnit.Case, async: true

  defmodule Cpu do
    use EHLS
    import EHLS.Stream
    @spec add(s16, s32) :: s32
    def add(x, sum), do: x + sum
    @spec total(list(s16)) :: s32
    def total(xs), do: Enum.reduce(xs, 0, &add/2)
    @spec larger(s16, s16) :: s16
    def larger(x, y), do: max(x, y)
    @spec largest(list(s16)) :: s16
    def largest(xs), do: Enum.reduce(xs, -32_768, &larger/2)
    @spec scaled(list(s16), s16) :: list(s32)
    def scaled(xs, k), do: Enum.map(xs, fn x -> x * k end)
    @spec both(s16, s16) :: s17
    def both(x, y), do: x + y
    @spec half(s16) :: s16
    def half(x), do: x >>> 1

    @spec totals(stream(s16)) :: stream(s32)
    def totals(xs), do: xs |> map(&half/1) |> chunk_every(3) |> map(&total/1)
    @spec louder(stream(s16), stream(s16)) :: stream(s32)
    def louder(xs, ys) do
      tops = ys |> chunk_every(2) |> map(&largest/1)
      xs |> chunk_every(2) |> zip_with(tops, &scaled/2) |> concat()
    end

    @spec tops(stream(list(s16))) :: stream(s16)
    def tops(lists), do: lists |> map(&largest/1)
    @spec in_twos(stream(s16)) :: stream(s16)
    def in_twos(xs), do: xs |> chunk_every(2) |> tops()
    @spec sums(stream(s16), stream(s16)) :: stream(s17)
    def sums(xs, ys), do: zip_with(xs, ys, &both/2)
    # one stream, used twice
    @spec with_half(stream(s16)) :: stream(s17)
    def with_half(xs), do: xs |> map(&half/1) |> sums(xs)

    @spec named(stream(s16), stream(s16)) :: stream(s17)
    def named(xs, ys) do
      xs = xs |> map(&half/1)
      xs = xs |> map(&half/1)
      zip_with(xs, ys, &both/2)
    end

    # (no instance calls it: any Elixir)
    @spec any(stream(s16), stream(s16)) :: stream(s17)
    def any([], _), do: []
    def any(xs, ys), do: Enum.zip_with(xs, ys, &both/2)

    @spec i_totals(stream(s16)) :: stream(s32)
    definstance i_totals(xs), on: :cpu, do: totals(xs)
    @spec i_louder(stream(s16), stream(s16)) :: stream(s32)
    definstance i_louder(xs, ys), on: :cpu, do: louder(xs |> map(&half/1), ys)
    @spec i_twos(stream(s16)) :: stream(s16)
    definstance i_twos(xs), on: :cpu, do: xs |> in_twos() |> map(&half/1) |> in_twos()
    @spec i_half(stream(s16)) :: stream(s17)
    definstance i_half(xs), on: :cpu, do: xs |> map(&half/1) |> with_half()
    @spec parts(stream(s16)) :: stream(list(s16, 3))
    definstance parts(xs), on: :cpu, do: xs |> chunk_every(3)

    @spec whole(list(s16)) :: list(s32)
    def whole(xs), do: xs |> Enum.chunk_every(3, 3, :discard) |> Enum.map(fn part -> Enum.reduce(part, 0, &add/2) end)
    @spec ones(list(s16)) :: list(s32)
    def ones(xs), do: xs |> Enum.chunk_every(1, 1, :discard) |> Enum.map(fn part -> Enum.reduce(part, 0, &add/2) end)
    @spec product(list(s16), list(s16, 5)) :: list(s40)
    def product(xs, ws), do: xs |> Enum.chunk_every(length(ws), length(ws), :discard) |> Enum.map(fn part -> Enum.zip_reduce(part, ws, 0, &dot/3) end)
    @spec dot(s16, s16, s40) :: s40
    def dot(x, w, sum), do: signed(sum + x * w, 40)
    @spec i_whole(stream(list(s16))) :: stream(list(s32))
    definstance i_whole(lists), on: :cpu, do: lists |> map(&whole/1)
    @spec i_whole_in(stream(list(s16))) :: stream(s32)
    definstance i_whole_in(lists), on: :cpu, do: lists |> map(&whole/1) |> concat()
    @spec i_ones(stream(list(s16))) :: stream(list(s32))
    definstance i_ones(lists), on: :cpu, do: lists |> map(&ones/1)
    @spec i_product(stream(list(s16)), stream(list(s16, 5))) :: stream(list(s40))
    definstance i_product(lists, ws), on: :cpu, do: zip_with(lists, ws, &product/2)
  end

  defmodule Other do
    use EHLS
    alias EHLS.StreamBodyTest.Cpu
    @spec i(stream(s16), stream(s16)) :: stream(s32)
    definstance i(xs, ys), on: :cpu, do: Cpu.louder(xs, ys)
    @spec j(stream(s16), stream(s16)) :: stream(s17)
    definstance j(xs, ys), on: :cpu, do: xs |> Cpu.named(ys)
  end

  test "of another module; a name bound again" do
    {xs, ys} = {numbers(8), Enum.reverse(numbers(8))}
    assert Other.i(xs, ys) == Enum.to_list(Cpu.louder(xs, ys))
    assert Other.j(xs, ys) == Enum.to_list(Cpu.named(xs, ys))
    assert Cpu.any([1], [2]) == [3]
  end

  defp numbers(n), do: for(i <- 1..n//1, do: rem(i * 7919, 1000) - 500)

  test "an instance gives what the function gives, however its calls part the stream" do
    xs = numbers(24)
    ys = Enum.reverse(xs)
    two = fn f, a, b -> f.(Enum.take(a, 7), Enum.take(b, 7)) ++ f.(Enum.drop(a, 7), Enum.drop(b, 7)) end
    one = fn f -> f.(Enum.take(xs, 7)) ++ f.([]) ++ f.(Enum.slice(xs, 7, 1)) ++ f.(Enum.drop(xs, 8)) end
    assert one.(&Cpu.i_totals/1) == Enum.to_list(Cpu.totals(xs))
    assert one.(&Cpu.i_half/1) == xs |> Enum.map(&Cpu.half/1) |> Cpu.with_half() |> Enum.to_list()
    assert one.(&Cpu.i_twos/1) == xs |> Cpu.in_twos() |> Enum.map(&Cpu.half/1) |> Cpu.in_twos() |> Enum.to_list()
    assert one.(&Cpu.parts/1) == Enum.chunk_every(xs, 3)
    assert two.(&Cpu.i_louder/2, xs, ys) == xs |> Enum.map(&Cpu.half/1) |> Cpu.louder(ys) |> Enum.to_list()
  end

  test "Enum.chunk_every(list, n, n, :discard): a list's last part only where it is whole" do
    lists = for n <- [0, 1, 2, 3, 4, 6, 0, 11, 15], do: numbers(n)
    assert Cpu.i_whole(lists) == Enum.map(lists, &Cpu.whole/1)
    assert Cpu.i_whole_in(lists) == Enum.flat_map(lists, &Cpu.whole/1)
    assert Cpu.i_ones(lists) == Enum.map(lists, &Cpu.ones/1)
    ws = for k <- [1, 2, 3, 4, 5, 1, 2, 3, 4], do: numbers(k)
    assert Cpu.i_product(lists, ws) == Enum.zip_with(lists, ws, &Cpu.product/2)
  end

  test "what it cannot do says why" do
    fns = """
    @spec one(u8) :: u8
    def one(x), do: x
    @spec sum(u8, u8) :: u9
    def sum(x, y), do: x + y
    @spec total(u8, u16) :: u16
    def total(x, y), do: x + y
    """

    for {code, text} <- [
          {"@spec f(stream(u8), stream(u8)) :: stream(u8)\ndef f(xs, _ys), do: xs |> map(&one/1)\n@spec i(stream(u8), stream(u8)) :: stream(u8)\ndefinstance i(xs, ys), do: f(xs, ys)", "nothing happens to"},
          {"@spec f(stream(u8), stream(u8)) :: stream(u9)\ndef f(xs, ys), do: zip_with(xs, ys, &sum/2)\n@spec i(stream(u8)) :: stream(u9)\ndefinstance i(xs), do: f(xs)", "f takes 2 argument"},
          {"@spec f(stream(u8), stream(u8)) :: stream(u9)\ndef f(xs, ys), do: sum(xs, ys)\n@spec i(stream(u8), stream(u8)) :: stream(u9)\ndefinstance i(xs, ys), do: f(xs, ys)", "zip_with(xs, ys, &sum/2)"},
          {"@spec f(list(u8)) :: list(u16)\ndef f(xs), do: xs |> Enum.chunk_every(3, 2, :discard) |> Enum.map(fn p -> Enum.reduce(p, 0, &total/2) end)\n@spec i(stream(list(u8))) :: stream(list(u16))\ndefinstance i(xs), do: xs |> map(&f/1)", "Enum.chunk_every(n, n, :discard)"},
          {"@spec i(stream(u8)) :: stream(u16)\ndefinstance i(xs), do: xs |> chunk_every(2) |> chunk_every(2)", "takes single values"}
        ] do
      e = assert_raise CompileError, fn -> Code.compile_string("defmodule StreamBodyBad#{System.unique_integer([:positive])} do\nuse EHLS\nimport EHLS.Stream\n#{fns}#{code}\nend") end
      assert Exception.message(e) =~ text
    end
  end
end
