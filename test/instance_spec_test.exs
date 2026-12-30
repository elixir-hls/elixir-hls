defmodule EHLS.InstanceSpecTest do
  @moduledoc "The types of an instance in its `@spec` (EHLS.InstanceSpec), and how its streams go into functions (EHLS.Placed)."
  use ExUnit.Case, async: true

  @functions """
  @spec gain(u8) :: u8
  def gain(x), do: x
  @spec wide(s16) :: s32
  def wide(x), do: x
  @spec scale(s16, u8) :: s32
  def scale(x, k), do: x * k
  @spec total(list(u8)) :: u32
  def total(xs), do: Enum.reduce(xs, 0, fn x, sum -> unsigned(sum + x, 32) end)
  """

  defp compile(body) do
    name = "InstanceSpec#{System.unique_integer([:positive])}"
    [{module, _} | _] = Code.compile_string("defmodule #{name} do\nuse EHLS\n#{@functions}\n#{body}\nend")
    module
  end

  defp refused(body), do: assert_raise(CompileError, fn -> compile(body) end) |> Exception.message()

  test "a stream function that no instance places is any Elixir" do
    m = compile("""
    @spec report(stream(u8), u8) :: stream(u16)
    def report(xs, k) do
      g = gain(k)
      Stream.map(xs, &(&1 * g))
    end

    @spec sum(stream(u8)) :: u32
    def sum(xs), do: xs |> Enum.to_list() |> total()

    @spec mixed(stream(u8)) :: stream(u16)
    def mixed(xs), do: EHLS.Stream.zip_with([xs, xs, xs], fn [x, y, z] -> x * y + z end)
    """)

    assert Enum.to_list(m.report([1, 2], 3)) == [3, 6]
    assert m.sum([1, 2, 3]) == 6
    assert Enum.to_list(m.mixed([2, 3])) == [6, 12]
  end

  test "one that an instance places takes its streams apart as the instance does" do
    body = "@spec s(stream(u8)) :: stream(u8)\ndef s(xs), do: xs |> gain()\n"
    compile(body)
    assert refused(body <> "@spec i(stream(u8)) :: stream(u8)\ndefinstance i(xs), do: xs |> s()") =~ "xs |> map(&gain/1)"
  end

  test "a module's own function named as a function of streams, in an instance of values" do
    m = compile("""
    @spec filter(list(s16, 64), u4) :: list(s16, 32)
    def filter(xs, k), do: xs |> Enum.chunk_every(2) |> Enum.map(fn part -> Enum.reduce(part, k, fn x, sum -> signed(sum + x, 16) end) end)
    @spec filter_hw(list(s16, 64), u4) :: list(s16, 32)
    definstance filter_hw(xs, k), on: :cpu, do: filter(xs, k)
    """)

    assert m.filter_hw([1, 2, 3, 4], 1) == [4, 8]
  end

  test "an argument may be the output too, beside what else takes it" do
    body = "xs |> map(&wide/1) |> hold(:last)\nxs\nend"
    m = compile("@spec t(stream(s16)) :: stream(s16)\ndefinstance t(xs), on: :cpu do\n" <> body)
    assert m.t([1, -2]) == [1, -2]
    assert m.t(:value, :last) == -2
    for on <- [:cpu, :fpga], do: assert(refused("@spec t(stream(s16)) :: stream(s16)\ndefinstance t(xs), on: :#{on}, do: xs") =~ "nothing happens to xs")
  end

  test "the result of an instance that ends in a stage on the CPU is the @spec's" do
    level = "@spec k_hw(u8) :: u8\ndefinstance k_hw(k), on: :fpga, do: k\n"
    radio = fn ret -> level <> "@spec radio(stream(s16)) :: stream(#{ret})\ndefinstance radio(xs), on: :fpga do\nxs |> map(&same/1) |> map(&scale(&1, k_hw(:value)), on: :cpu)\nend\n@spec same(s16) :: s16\ndef same(x), do: x" end
    compile(radio.("s32"))
    assert refused(radio.("u8")) =~ "scale, on the CPU, gives s32"
  end
end
