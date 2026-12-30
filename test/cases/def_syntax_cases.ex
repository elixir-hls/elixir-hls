defmodule DefSyntaxCases do
  @moduledoc "case, cond, patterns, several clauses and wide values; checked by `mix ehls.compile` in simulation against the CPU."
  use EHLS

  # case on an integer, with a variable and guard
  @spec by_case(u32) :: u32
  def by_case(x) do
    case x &&& 7 do
      0 -> 100
      1 -> x >>> 3
      n when n > 5 -> n * 2
      n -> n + 1000
    end
  end

  # case on a tuple, ^ and _ in it; the clause's names do not reach what follows
  @spec by_tuple(u32) :: u32
  def by_tuple(x) do
    n = x &&& 3
    y =
      case {n, x >>> 2 &&& 3} do
        {0, 0} -> 1
        {a, ^n} -> a + 10
        {_, b} -> b + 20
      end

    y + n
  end

  @spec by_cond(s32) :: s32
  def by_cond(x) do
    cond do
      x < -100 -> -1
      x < 100 and x > 0 -> x * 3
      x == 0 -> 77
      true -> x
    end
  end

  # negative literal
  @spec neg_lit(s8) :: s8
  def neg_lit(x) do
    case x do
      -1 -> 1
      -128 -> 127
      other -> other
    end
  end

  # calls a function defined below it
  @spec calls_below(u32) :: u32
  def calls_below(x) do
    classify(x &&& 0xFF) + 1
  end

  # integer attributes are constants, as in Elixir; a bit reversal with a shift by 8 - j (two constants)
  @low 16
  @span 480

  @squares [0, 1, 4, 9, 16, 25, 36, 49]
  @off 2

  # an attribute in a table's index
  @spec square_off(u3) :: u8
  def square_off(x) do
    Enum.at(@squares, x + @off &&& 7) + Enum.at(@squares, @off) &&& 0xFF
  end

  @spec in_span(u9) :: u1
  def in_span(p) do
    r = Enum.reduce(0..8, 0, fn j, acc -> acc ||| (p >>> j &&& 1) <<< (8 - j) end)
    if r >= @low and r < @low + @span, do: 1, else: 0
  end

  # shifts by the value's width or more (#70): 0, or a signed value's sign, as Elixir's >>>
  @spec sh_var({u1, u3}) :: u2
  def sh_var(p) do
    {x, k} = p
    x >>> k
  end

  @spec sh_var_signed({s4, u4}) :: s4
  def sh_var_signed(p) do
    {x, k} = p
    x >>> k
  end

  @spec sh_loop(u1) :: u2
  def sh_loop(x) do
    for k <- 2..4, reduce: 0 do
      acc -> acc ||| x >>> k
    end
  end

  # shifts left by a value (#257): exact, the width grown by the largest amount
  @spec shl_var({u5, u4}) :: u32
  def shl_var(p) do
    {x, k} = p
    x <<< k
  end

  @spec shl_var_signed({s4, u3}) :: s16
  def shl_var_signed(p) do
    {x, k} = p
    x <<< k
  end

  # bits appended at a counted position, a mask of n bits
  @spec shl_append({u16, u5, u4}) :: u16
  def shl_append(p) do
    {acc, bits, count} = p
    (acc ||| (bits <<< count)) &&& 0xFFFF
  end

  @spec shl_mask(u4) :: u16
  def shl_mask(k), do: (1 <<< k) - 1

  @spec sh_const(u8) :: u8
  def sh_const(x), do: x + (1 >>> 4)
  @spec shr_small(u2) :: u8
  def shr_small(x), do: x >>> 8
  @spec sar_small(s2) :: s8
  def sar_small(x), do: x >>> 8

  # several clauses, with patterns and guards
  @spec classify(u8) :: u8
  def classify(0) do
    200
  end

  def classify(x) when x < 16 do
    x * 2
  end

  def classify(x) do
    x >>> 1
  end

  @spec pair_sum({u16, u16}) :: u16
  def pair_sum({0, b}) do
    b
  end

  def pair_sum({a, b}) do
    a + b &&& 0xFFFF
  end

  @spec of_pair(u32) :: u32
  def of_pair(x) do
    pair_sum({x &&& 0xFFFF, x >>> 16})
  end

  # a step function with clauses: state and an output list
  @spec every_third(u32, u2) :: {[u32], u2}
  def every_third(x, 2) do
    {[x], 0}
  end

  def every_third(_x, n) do
    {[], n + 1 &&& 3}
  end

  # an output list of up to 4: branches of different lengths, [h | t], ++ after a list of a length known only in
  # the circuit (its count selects where the second one's elements go)
  @spec spread(u16, u8) :: {list(u16, 4), u8}
  def spread(x, n) do
    k = x &&& 3
    tail = if k == 3, do: [x + 2 &&& 0xFFFF], else: []

    ys =
      cond do
        k == 0 -> []
        k == 1 -> [x]
        true -> [x, x + 1 &&& 0xFFFF | tail]
      end

    {ys ++ if(x >>> 15 == 1, do: [n], else: []), n + 1 &&& 0xFF}
  end

  # an output list of tuples: none or three
  @spec halves(u32, u1) :: {list({u16, u16}, 3), u1}
  def halves(x, on) do
    a = {x &&& 0xFFFF, x >>> 16}
    if on == 1, do: {[a, {x >>> 16, x &&& 0xFFFF}, a], 0}, else: {[], 1}
  end

  # wider than a port: only inside. A 48-bit product of which the kernel keeps the high word
  @spec mul48(u24, u24) :: u48
  def mul48(a, b) do
    a * b
  end

  @spec high(u48) :: u32
  def high(v) do
    v >>> 16
  end

  @spec wide(u32) :: u32
  def wide(x) do
    high(mul48(x &&& 0xFFFFFF, x >>> 8))
  end

  # kernels with 64-bit ports: a value over 32 bits out, in, both, with a state and in a tuple
  @spec mul_wide(u32) :: u48
  def mul_wide(x) do
    x * 0xABCD
  end

  @spec high_of(u48) :: u16
  def high_of(v) do
    v >>> 32
  end

  @spec neg_wide(s60) :: s60
  def neg_wide(x) do
    signed(0 - x, 60)
  end

  @spec flip64(u64) :: u64
  def flip64(x) do
    x ^^^ 0xFFFF_0000_FFFF_0000
  end

  @spec acc_wide(s40, s32) :: {s40, s32}
  def acc_wide(x, s) do
    {signed(x + s, 40), signed(s + 1, 32)}
  end

  @spec pair_wide({u8, s48}) :: {s48, u8}
  def pair_wide(p) do
    {a, b} = p
    {signed(b - a, 48), a + 1 &&& 0xFF}
  end
end
