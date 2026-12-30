defmodule DefCases do
  @moduledoc "Functions exercising EHLS.MLIR; checked by `mix ehls.compile test/cases/def_cases.ex` (test/ehls_test.exs)."
  use EHLS

  # unsigned compare, xor, left shift
  @spec mix(u32) :: u32
  def mix(x) do
    lo = x &&& 0xFFFF
    hi = x >>> 16
    if lo < hi, do: (lo ^^^ hi) <<< 4, else: lo - hi
  end

  # negative constants, unary minus, signed result
  @spec neg(s16) :: s16
  def neg(x) do
    y = -x * 5 - 1000
    signed(if(y >= -3, do: y, else: 3 - y), 16)
  end

  # nested if, and/or, |||
  @spec clampish(u32) :: u32
  def clampish(x) do
    b0 = x &&& 0xFF
    b1 = (x >>> 8) &&& 0xFF
    if b0 > 200 and b1 < 50 do
      0xFF
    else
      if b0 == b1 or not (b0 < 10), do: b0 ||| (b1 <<< 8), else: 0
    end
  end

  # byte-size types, wrap-around of the result
  @spec wrap8(u8) :: s8
  def wrap8(x) do
    signed(x * 3 + 100, 8)
  end

  # multiplies by constants: shifts and adds when few signed digits (-1, -16, -17 = -1 - 16, 15 = 16 - 1,
  # -15 = 1 - 16), a multiplier otherwise (87: four digits)
  @spec const_muls(s32) :: s32
  def const_muls(x) do
    a = x * -1 + x * -16
    b = x * -17 - x * 15
    c = x * -15 + x * 87
    signed(a ^^^ b ^^^ c, 32)
  end

  # the same in 8 bits, wrapping
  @spec const_muls8(u8) :: u8
  def const_muls8(x) do
    x * 255 + x * 240 - x * 7 &&& 0xFF
  end

  # arithmetic shift of a negative value, s32 arithmetic
  @spec sar(s32) :: s32
  def sar(x) do
    signed((x >>> 3) - (x <<< 1), 32)
  end
end
