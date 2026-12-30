# Instances placed on the CPU, run in AtomVM by host_placement.sh (ehls_placement_test.erl calls them).
defmodule PlacementDemo do
  use EHLS

  @spec inc(u8) :: u8
  def inc(x) do
    x + 1 &&& 0xFF
  end

  @spec double(u8) :: u16
  def double(x) do
    x * 2
  end

  @spec running(u16, u32) :: {[u32], u32}
  def running(x, acc) do
    sum = acc + x &&& 0xFFFF_FFFF
    {[sum], sum}
  end

  @spec mix(s16, s16) :: s17
  def mix(a, b) do
    a + b
  end

  @spec half(s17) :: s16
  def half(x) do
    x >>> 1
  end

  @spec smooth(s16, s16) :: {[s16], s16}
  def smooth(x, y) do
    {[(x + y) >>> 1], x}
  end

  @spec low8(s16) :: u8
  def low8(x) do
    x &&& 0xFF
  end

  @spec id(u32) :: u32
  def id(x) do
    x
  end

  @spec count(u32, u32) :: {[u32], u32}
  def count(_x, n) do
    {[n + 1 &&& 0xFFFF_FFFF], n + 1 &&& 0xFFFF_FFFF}
  end

  @spec scale(u8, u8) :: u16
  def scale(x, k) do
    x * k
  end

  @spec avg(tuple(u8, 2)) :: u9
  def avg(w) do
    elem(w, 0) + elem(w, 1)
  end

  # a negative initial state and a signed level: as C, a word may come sign-extended (the step sees the type's bits)
  @spec first_neg(s16, s16) :: {[s16], s16}
  def first_neg(x, s) do
    {[if(s == -1, do: x, else: 0)], x}
  end

  @spec offset(s16, s8) :: s16
  def offset(x, k) do
    signed(if(k == -3, do: x - 100, else: x + 100), 16)
  end

  @spec negs(stream(s16)) :: stream(s16)
  definstance negs(x) do
    x |> transform(-1, &first_neg/2)
  end

  @spec offs(stream(s16)) :: stream(s16)
  definstance offs(x) do
    x |> map(&offset(&1, -3))
  end

  # a generated kernel: the last two elements, every second one
  @spec pairs(stream(u8)) :: stream(u9)
  definstance pairs(x) do
    x |> chunk_every(2, 2, :discard) |> map(&avg/1)
  end

  @spec summing(stream(u8)) :: stream(u32)
  definstance summing(x) do
    x |> map(&inc/1) |> map(&double/1) |> transform(0, &running/2, name: :sum)
  end

  @spec mixer(stream(s16), stream(s16)) :: stream(s16)
  definstance mixer(left, right) do
    zip_with(left, right, &mix/2) |> map(&half/1)
  end

  @spec tapped(stream(s16)) :: stream(s16)
  definstance tapped(x) do
    y = x |> transform(0, &smooth/2)
    y |> map(&low8/1) |> hold(:last)
    y |> map(&half/1)
  end

  definstance counts, buffer: 16 do
    ticks(1000) |> map(&id/1)
  end

  definstance presses do
    ticks(1000) |> transform(0, &count/2) |> hold(:n)
  end

  @spec gain(u8) :: u8
  definstance gain(k), initial: 3 do
    k
  end

  @spec scaled(stream(u8)) :: stream(u16)
  definstance scaled(x) do
    x |> map(&scale(&1, gain(:value)))
  end
end
