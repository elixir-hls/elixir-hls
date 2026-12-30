defmodule InstanceCases do
  @moduledoc "Instances for `mix ehls.sim`: what happens between the stages and at their start."
  use EHLS
  import EHLS.Stream

  @taps [3, -1, 4, 1, -5, 9, 2, 6]

  @spec low16(s32) :: s16
  def low16(x) do
    signed(x, 16)
  end

  @spec low8(u32) :: s8
  def low8(x) do
    signed(x, 8)
  end

  @spec count(u32, u16) :: {[u16], u16}
  def count(_x, n) do
    {[n], n + 1 &&& 0xFFFF}
  end

  # what came in and the state both go on: no stage's initial value is lost in the next
  @spec plus(u16, u16) :: {[u16], u16}
  def plus(x, n) do
    {[x + n &&& 0xFFFF], n + 1 &&& 0xFFFF}
  end

  @spec add(s16, s32) :: {[s32], s32}
  def add(x, s) do
    sum = signed(s + x, 32)
    {[sum], sum}
  end

  @spec scale(s32, u8) :: s32
  def scale(x, k) do
    signed(x * k, 32)
  end

  @spec pair(s16, {s16, u8}) :: {[{s16, u8}], {s16, u8}}
  def pair(x, st) do
    {last, n} = st
    {[{last, n}], {x, n + 1 &&& 0xFF}}
  end

  # two words out, a state, two branches returning different ones: the words kept while the stream waits
  @spec pair_branch(s16, {s16, u8}) :: {[{s16, u8}], {s16, u8}}
  def pair_branch(x, st) do
    {last, n} = st
    if x > last do
      {[{x, n}], {x, n + 1 &&& 0xFF}}
    else
      m = Enum.reduce(0..3, n, fn k, a -> (a + k * x) &&& 0xFF end)
      {[{signed(last - x, 16), m}], {signed(last - 1, 16), n + 3 &&& 0xFF}}
    end
  end

  @spec sum2({s16, u8}) :: s32
  def sum2(p) do
    {a, b} = p
    a + b
  end

  @spec every_other(s32, u1) :: {[s32], u1}
  def every_other(x, on) do
    if on == 1, do: {[x], 0}, else: {[], 1}
  end

  @spec fir(tuple(s16, 8)) :: s32
  def fir(w) do
    Enum.sum(for k <- 0..7, do: elem(w, k) * Enum.at(@taps, k))
  end

  # the same function with two initial values
  @spec from_seven(stream(u16)) :: stream(u16)
  definstance from_seven(x) do
    x |> transform(7, &plus/2) |> transform(100, &plus/2)
  end

  # a negative s8 widened by the link, then a negative initial state
  @spec signs(stream(u32)) :: stream(s32)
  definstance signs(x) do
    x |> map(&low8/1) |> transform(-1000, &add/2) |> map(&scale(&1, 3))
  end

  # a frame of two words from a state, taken by a function, a rate of 1/2
  @spec frames(stream(s16)) :: stream(s32)
  definstance frames(x) do
    x |> transform({-5, 200}, &pair/2) |> map(&sum2/1) |> transform(1, &every_other/2)
  end

  # an output list: up to three elements for one, to another function and to the end
  @spec thrice_odd(s32, u8) :: {list(s32, 3), u8}
  def thrice_odd(x, n) do
    if (x &&& 1) == 1, do: {[x, n, signed(-x, 32)], n + 1 &&& 0xFF}, else: {[], n}
  end

  @spec lists(stream(s32)) :: stream(s32)
  definstance lists(x) do
    x |> transform(0, &thrice_odd/2) |> map(&scale(&1, 3)) |> transform(5, &thrice_odd/2)
  end

  # several words out of a fixed-schedule kernel with branches
  @spec branch_pairs(stream(s16)) :: stream(s32)
  definstance branch_pairs(x) do
    x |> transform({0, 0}, &pair_branch/2) |> map(&sum2/1)
  end

  # chunks with a rate, with stages on both sides
  @spec windowed(stream(u32)) :: stream(s32)
  definstance windowed(x) do
    x |> map(&low8/1) |> chunk_every(8, 4, :discard) |> map(&fir/1) |> map(&low16/1) |> transform(0, &add/2)
  end

  # chunks apart: the elements between them left out
  @spec gapped(stream(u32)) :: stream(s16)
  definstance gapped(x) do
    x |> map(&low8/1) |> chunk_every(8, 12, :discard) |> map(&fir/1) |> map(&low16/1)
  end

  # a chain with a name, used twice: its stages expanded, a state each
  @spec smooth(stream(u32)) :: stream(u32)
  def smooth(x) do
    x |> map(&low8/1) |> transform(-1000, &add/2) |> map(&scale(&1, 3)) |> map(&wrap_u32/1)
  end

  @spec wrap_u32(s32) :: u32
  def wrap_u32(x) do
    unsigned(x, 32)
  end

  @spec chained(stream(u32)) :: stream(u32)
  definstance chained(x) do
    x |> smooth() |> smooth()
  end

  @spec widen(u32) :: u48
  def widen(x) do
    x * 0x10001 &&& 0xFFFF_FFFF_FFFF
  end

  @spec fold(u48) :: u16
  def fold(v) do
    v >>> 32 ^^^ (v &&& 0xFFFF)
  end

  @spec acc48(u48, u32) :: {[u48], u32}
  def acc48(x, s) do
    {[x + s &&& 0xFFFF_FFFF_FFFF], s + 3 &&& 0xFFFF_FFFF}
  end

  # a value over 32 bits between stages: a 32-bit kernel, two of 64-bit ports, back to 32
  @spec wide_links(stream(u32)) :: stream(u16)
  definstance wide_links(x) do
    x |> map(&widen/1) |> transform(5, &acc48/2) |> map(&fold/1)
  end

  # instances of levels: a loop of several clocks, so calls come while it computes; two arguments;
  # values over 32 bits in a tuple
  @spec sum4(u32) :: u18
  def sum4(x) do
    for k <- 0..3, reduce: 0 do
      acc -> acc + (x >>> (k * 8) &&& 0xFF)
    end
  end

  @spec mix2(s16, s16) :: s17
  def mix2(a, b) do
    a + b
  end

  @spec sum_hw(u32) :: u18
  definstance sum_hw(x), initial: 7 do
    sum4(x)
  end

  @spec mix_hw(s16, s16) :: s17
  definstance mix_hw(a, b), initial: -1 do
    mix2(a, b)
  end

  @spec wide_hw(u8, s40) :: {s40, u8}
  definstance wide_hw(a, b), initial: {1, -1} do
    {b, a}
  end

  # a level wired into a function placed in the stream: checked at its initial: value (7)
  @spec times(s32, s19) :: s32
  def times(x, k) do
    signed(x * k, 32)
  end

  @spec wired(stream(s32)) :: stream(s32)
  definstance wired(x) do
    x |> map(&times(&1, sum_hw(:value))) |> map(&times(&1, -1))
  end

  # a function with a state and a level: an integer, then an instance of levels (checked at its initial: -7)
  @spec addk(s16, s32, s8) :: {[s32], s32}
  def addk(x, s, k) do
    {[signed(s + x + k, 32)], signed(s + x, 32)}
  end

  @spec k8_hw(s8) :: s8
  definstance k8_hw(v), initial: -7 do
    v
  end

  @spec stepped(stream(s32)) :: stream(s32)
  definstance stepped(x) do
    x |> map(&low16/1) |> transform(0, &addk(&1, &2, -3)) |> map(&low16/1) |> transform(5, &addk(&1, &2, k8_hw(:value)))
  end

  # two streams into one function: the pipes into the join and out of it are pieces of their own
  @spec joined(stream(u32), stream(s32)) :: stream(s32)
  definstance joined(left, right) do
    zip_with(left |> map(&low8/1), right |> map(&low16/1), &mix2/2) |> map(&wrap_s32/1)
  end

  @spec wrap_s32(s17) :: s32
  def wrap_s32(x) do
    x
  end

  # between blocks, the piece in the middle
  definstance between do
    ticks(10) |> transform(3, &count/2) |> map(&low8/1) |> run()
  end
end
