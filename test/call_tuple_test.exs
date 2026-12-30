defmodule EHLS.CallTupleTest do
  # a function of one tuple(t, n): of a chunk of a stream (chunk_every), and one that other functions call
  use ExUnit.Case

  @source """
  defmodule NAME do
    use EHLS
    @scales [3, 5, 7, 11]
    @spec scaled(tuple(s16, 4)) :: tuple(s24, 4)
    def scaled({a, b, c, d}), do: {a * 3, b * 5, c * 7, d * 11}
    @spec total(tuple(s16, 4)) :: s24
    def total(w), do: Enum.reduce(0..3, 0, fn i, acc -> acc + elem(w, i) * Enum.at(@scales, i) end)
    # one that calls one
    @spec twice(tuple(s16, 4)) :: s25
    def twice(w), do: 2 * total(w)
    @spec picked({u2, tuple(s16, 4)}) :: s25
    def picked({i, w}), do: elem(w, i) + twice(w)

    @spec all(list(tuple(s16, 4))) :: list(tuple(s24, 4))
    def all(xs), do: Enum.map(xs, &scaled/1)
    @spec add(tuple(s16, 4), s40) :: s40
    def add(w, acc), do: acc + twice(w)
    @spec sum(list(tuple(s16, 4))) :: s40
    def sum(xs), do: Enum.reduce(xs, 0, &add/2)
    @spec best(tuple(s16, 4), tuple(s16, 4)) :: s25
    def best(a, b), do: max(total(a), total(b))
    @spec bests(list(tuple(s16, 4)), list(tuple(s16, 4))) :: list(s25)
    def bests(xs, ys), do: Enum.zip_with(xs, ys, &best/2)

    @spec alls(stream(list(tuple(s16, 4)))) :: stream(tuple(s24, 4))
    definstance alls(xs), on: PLACE do
      xs |> map(&all/1) |> concat()
    end
    @spec sums(stream(list(tuple(s16, 4)))) :: stream(s40)
    definstance sums(xs), on: PLACE do
      xs |> map(&sum/1)
    end
    @spec both(stream(list(tuple(s16, 4))), stream(list(tuple(s16, 4)))) :: stream(s25)
    definstance both(xs, ys), on: PLACE do
      xs |> zip_with(ys, &bests/2) |> concat()
    end
    @spec pick(stream({u2, tuple(s16, 4)})) :: stream(s25)
    definstance pick(xs), on: PLACE do
      xs |> map(&picked/1)
    end
    # the same function of a chunk
    @spec fir(stream(s16)) :: stream(s24)
    definstance fir(xs), on: PLACE do
      xs |> chunk_every(4, 1, :discard) |> map(&total/1)
    end
    # its name bound again
    @spec turned(tuple(s16, 4)) :: tuple(s16, 4)
    def turned({a, b, c, d}), do: {d, c, b, a}
    @spec again(tuple(s16, 4)) :: s32
    def again(w) do
      first = elem(w, 0)
      w = turned(w)
      elem(w, 0) * 10 + elem(w, 1) + first
    end
    @spec back(stream(s16)) :: stream(s32)
    definstance back(xs), on: PLACE do
      xs |> chunk_every(4, 1, :discard) |> map(&again/1)
    end
    @spec fir2(stream(s16)) :: stream(s25)
    definstance fir2(xs), on: PLACE do
      xs |> chunk_every(4, 4, :discard) |> map(&twice/1)
    end
  end
  """


  # (a name for each place: a module is loaded once)
  defp named(name, place), do: @source |> String.replace("NAME", name) |> String.replace("PLACE", place)
  test "called in a function of lists, by another function, with computed places; of a chunk as before" do
    [{m, _}] = Code.compile_string(named("CallTupleCpu", ":cpu"))
    x = [{1, 2, 3, 4}, {-1, 0, 100, 5}]
    total = fn {a, b, c, d} -> 3 * a + 5 * b + 7 * c + 11 * d end
    assert m.alls([x]) == [{3, 10, 21, 44}, {-3, 0, 700, 55}]
    assert m.sums([x, []]) == [2 * Enum.sum(Enum.map(x, total)), 0]
    assert m.both([x], [Enum.reverse(x)]) == List.duplicate(total.({-1, 0, 100, 5}), 2)
    assert m.pick([{2, {1, 2, 3, 4}}]) == [3 + 2 * total.({1, 2, 3, 4})]
    assert m.fir([1, 2, 3, 4, 5]) == [total.({1, 2, 3, 4}), total.({2, 3, 4, 5})]
    assert m.back([1, 2, 3, 4, 5]) == [44, 56]
    assert m.fir2([1, 2, 3, 4]) == [2 * total.({1, 2, 3, 4})]
  end

  @tag :circt
  @tag :tmp_dir
  @tag timeout: 120_000
  test "the circuits give the same", %{tmp_dir: dir} do
    file = Path.join(dir, "call.ex")
    File.write!(file, named("CallTuple", ":fpga"))
    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Sim.run(["--out", dir, "--vectors", "300", file]) end)
    refute out =~ ~r/MISMATCH|TIMEOUT|errors=[1-9]/, out
    for f <- ~w(back all__list_concat sum__list bests__list_concat picked), do: assert(out =~ f, out)
  end
end
