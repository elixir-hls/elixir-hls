defmodule DefCallCases do
  @moduledoc "Functions calling others; checked by `mix ehls.compile test/cases/...` in simulation against the CPU."
  use EHLS

  # saturation, the usual reason to have a function
  @spec sat8(s18) :: s8
  def sat8(x) do
    if x > 127, do: 127, else: if(x < -128, do: -128, else: x)
  end

  @spec mix2(s8, s8, u4) :: s18
  def mix2(a, b, k) do
    a * k + b
  end

  # a call with its arguments and result wrapped, used twice: its names do not meet
  @spec twice(u32) :: u32
  def twice(x) do
    a = sat8(signed(x, 18))
    b = sat8(signed(x >>> 14, 18))
    unsigned(mix2(a, b, 3), 18) ||| unsigned(mix2(b, a, 5), 14) <<< 18
  end

  # tuples in and out
  @spec swap({u16, u16}) :: {u16, u16}
  def swap(p) do
    {a, b} = p
    {b, a}
  end

  @spec swapped(u32) :: u32
  def swapped(x) do
    {l, h} = swap({x &&& 0xFFFF, x >>> 16})
    l ||| h <<< 16
  end

  # a table in the callee; a callee calling a callee
  @t [3, 1, 4, 1, 5, 9, 2, 6]
  @spec look(u3) :: u8
  def look(i) do
    Enum.at(@t, i)
  end

  @spec look2(u3, u3) :: u8
  def look2(i, j) do
    look(i) + look(j)
  end

  @spec tabled(u32) :: u32
  def tabled(x) do
    look2(x &&& 7, x >>> 3 &&& 7)
  end

  # a loop in the callee, called inside an if
  @spec sum4(u32) :: u18
  def sum4(x) do
    for k <- 0..3, reduce: 0 do
      acc -> acc + (x >>> (k * 8) &&& 0xFF)
    end
  end

  @spec loop_in_if(u32) :: u32
  def loop_in_if(x) do
    if (x &&& 1) == 1, do: sum4(x), else: x >>> 4
  end

  # unrolled: k stays a constant through the call, so the shift by it is wiring
  @spec bit(u32, u5) :: u1
  def bit(x, k) do
    x >>> k &&& 1
  end

  @spec popcount(u32) :: u32
  def popcount(x) do
    Enum.reduce(0..31, 0, fn k, acc -> acc + bit(x, k) end)
  end

  # a sum of terms as a balanced tree, its bounds made of an attribute; the term after or before the accumulator, one
  # that starts from a value, and one that is no sum of terms (the accumulator is read twice: a chain)
  @lanes 64
  @spec dot64({s32, s32}) :: s40
  def dot64(x) do
    {a, b} = x
    Enum.reduce(0..(@lanes - 1), 0, fn i, sum -> sum + signed(a >>> (i &&& 15), 16) * signed(b >>> (i >>> 2), 16) end)
  end

  @spec sum_from(s32) :: s40
  def sum_from(x) do
    Enum.reduce(1..5, x, fn i, sum -> x * i - 7 + sum end)
  end

  @spec horner(u4) :: u32
  def horner(x) do
    Enum.reduce(0..(@lanes - 60), 1, fn i, acc -> (acc + (acc >>> 1) + x * i) &&& 0xFFFF end)
  end

  @spec looped(u8) :: u16
  def looped(x) do
    for i <- 0..(@lanes - 1), reduce: 0 do
      acc -> acc + (x >>> (i &&& 7))
    end
  end

  # terms of different widths: the sum needs 64 bits, as added one after the other
  @spec shift_add({u32, u32}) :: u64
  def shift_add(x) do
    {a, b} = x
    Enum.reduce(0..31, 0, fn i, sum -> sum + if((b >>> i &&& 1) == 1, do: a <<< i, else: 0) end)
  end

  @spec around(s16) :: s32
  def around(x) do
    Enum.reduce(-3..3, -5, fn i, sum -> sum + x * i + i * i end)
  end
end
