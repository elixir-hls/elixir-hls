defmodule DefhlsSyntaxCases do
  @moduledoc "case, cond, patterns, several clauses and wide values; checked by `mix ehls.compile` in simulation against the CPU."
  use EHLS

  # case on an integer, with a variable and guard
  defhls by_case(x :: u32) :: u32 do
    case x &&& 7 do
      0 -> 100
      1 -> x >>> 3
      n when n > 5 -> n * 2
      n -> n + 1000
    end
  end

  # case on a tuple, ^ and _ in it; the clause's names do not reach what follows
  defhls by_tuple(x :: u32) :: u32 do
    n = x &&& 3
    y =
      case {n, x >>> 2 &&& 3} do
        {0, 0} -> 1
        {a, ^n} -> a + 10
        {_, b} -> b + 20
      end

    y + n
  end

  defhls by_cond(x :: s32) :: s32 do
    cond do
      x < -100 -> -1
      x < 100 and x > 0 -> x * 3
      x == 0 -> 77
      true -> x
    end
  end

  # negative literal
  defhls neg_lit(x :: s8) :: s8 do
    case x do
      -1 -> 1
      -128 -> 127
      other -> other
    end
  end

  # calls a function defined below it
  defhls calls_below(x :: u32) :: u32 do
    classify(x &&& 0xFF) + 1
  end

  # integer attributes are constants, as in Elixir; a bit reversal with a shift by 8 - j (two constants)
  @low 16
  @span 480

  @squares [0, 1, 4, 9, 16, 25, 36, 49]
  @off 2

  # an attribute in a table's index
  defhls square_off(x :: u3) :: u8 do
    Enum.at(@squares, x + @off &&& 7) + Enum.at(@squares, @off)
  end

  defhls in_span(p :: u9) :: u1 do
    r = Enum.reduce(0..8, 0, fn j, acc -> acc ||| (p >>> j &&& 1) <<< (8 - j) end)
    if r >= @low and r < @low + @span, do: 1, else: 0
  end

  # shifts by the value's width or more (#70): 0, or a signed value's sign, as Elixir's >>>
  defhls sh_var(p :: {u1, u3}) :: u2 do
    {x, k} = p
    x >>> k
  end

  defhls sh_var_signed(p :: {s4, u4}) :: s4 do
    {x, k} = p
    x >>> k
  end

  defhls sh_loop(x :: u1) :: u2 do
    for k <- 2..4, reduce: 0 do
      acc -> acc ||| x >>> k
    end
  end

  # shifts left by a value (#257): exact, the width grown by the largest amount
  defhls shl_var(p :: {u5, u4}) :: u32 do
    {x, k} = p
    x <<< k
  end

  defhls shl_var_signed(p :: {s4, u3}) :: s16 do
    {x, k} = p
    x <<< k
  end

  # bits appended at a counted position, a mask of n bits
  defhls shl_append(p :: {u16, u5, u4}) :: u16 do
    {acc, bits, count} = p
    (acc ||| (bits <<< count)) &&& 0xFFFF
  end

  defhls shl_mask(k :: u4) :: u16, do: (1 <<< k) - 1

  defhls sh_const(x :: u8) :: u8, do: x + (1 >>> 4)
  defhls shr_small(x :: u2) :: u8, do: x >>> 8
  defhls sar_small(x :: s2) :: s8, do: x >>> 8

  # several clauses, with patterns and guards
  defhls classify(0 :: u8) :: u8 do
    200
  end

  defhls classify(x :: u8) :: u8 when x < 16 do
    x * 2
  end

  defhls classify(x :: u8) :: u8 do
    x >>> 1
  end

  defhls pair_sum({0, b} :: {u16, u16}) :: u16 do
    b
  end

  defhls pair_sum({a, b} :: {u16, u16}) :: u16 do
    a + b
  end

  defhls of_pair(x :: u32) :: u32 do
    pair_sum({x &&& 0xFFFF, x >>> 16})
  end

  # a step function with clauses: state and an output list
  defhls every_third(x :: u32, 2 :: u2) :: {[u32], u2} do
    {[x], 0}
  end

  defhls every_third(_x :: u32, n :: u2) :: {[u32], u2} do
    {[], n + 1}
  end

  # an output list of up to 4: branches of different lengths, [h | t], ++ after a list of a length known only in
  # the circuit (its count selects where the second one's elements go)
  defhls spread(x :: u16, n :: u8) :: {list(u16, 4), u8} do
    k = x &&& 3
    tail = if k == 3, do: [x + 2], else: []

    ys =
      cond do
        k == 0 -> []
        k == 1 -> [x]
        true -> [x, x + 1 | tail]
      end

    {ys ++ if(x >>> 15 == 1, do: [n], else: []), n + 1}
  end

  # an output list of tuples: none or three
  defhls halves(x :: u32, on :: u1) :: {list({u16, u16}, 3), u1} do
    a = {x &&& 0xFFFF, x >>> 16}
    if on == 1, do: {[a, {x >>> 16, x &&& 0xFFFF}, a], 0}, else: {[], 1}
  end

  # wider than a port: only inside. A 48-bit product of which the kernel keeps the high word
  defhls mul48(a :: u24, b :: u24) :: u48 do
    a * b
  end

  defhls high(v :: u48) :: u32 do
    v >>> 16
  end

  defhls wide(x :: u32) :: u32 do
    high(mul48(x, x >>> 8))
  end

  # kernels with 64-bit ports: a value over 32 bits out, in, both, with a state and in a tuple
  defhls mul_wide(x :: u32) :: u48 do
    x * 0xABCD
  end

  defhls high_of(v :: u48) :: u16 do
    v >>> 32
  end

  defhls neg_wide(x :: s60) :: s60 do
    0 - x
  end

  defhls flip64(x :: u64) :: u64 do
    x ^^^ 0xFFFF_0000_FFFF_0000
  end

  defhls acc_wide(x :: s40, s :: s32) :: {s40, s32} do
    {x + s, s + 1}
  end

  defhls pair_wide(p :: {u8, s48}) :: {s48, u8} do
    {a, b} = p
    {b - a, a + 1}
  end
end
