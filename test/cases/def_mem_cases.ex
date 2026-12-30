defmodule DefMemCases do
  @moduledoc "Functions with tuples in the state placed as memories (block_ram(...) in the initial value), tables and loops; checked by `mix ehls.compile test/cases/def_mem_cases.ex` (test/ehls_test.exs)."
  use EHLS

  @taps [1, -2, 3, 4]
  # FIR-like coefficient tables of 32 and 224 taps (a windowed sinc in Q15, symmetric)
  @fir1 for k <- 0..31, do: round(4000 * :math.cos(:math.pi() * (k - 15.5) / 32) * (1 - abs(k - 15.5) / 16))
  @fir2 for k <- 0..223, do: round(1500 * :math.cos(:math.pi() * (k - 111.5) / 224) * (1 - abs(k - 111.5) / 112))
  @taps6 [3, -1, 4, 1, -5, 9]

  # 4-tap FIR: the history a tuple in the state (a memory), the coefficients in a table
  @spec fir4(s16, {u8, tuple(s16, 8)}) :: {[s32], {u8, tuple(s16, 8)}}
  def fir4(x, {pos, hist}) do
    acc =
      for k <- 1..3, reduce: x * Enum.at(@taps, 0) do
        acc -> acc + elem(hist, (pos - k) &&& 7) * Enum.at(@taps, k)
      end

    {[acc], {pos + 1, put_elem(hist, pos &&& 7, x)}}
  end

  # 6 taps, every third sample (a loop inside a branch)
  @spec dec3(s16, {u8, u8, tuple(s16, 16)}) :: {[s32], {u8, u8, tuple(s16, 16)}}
  def dec3(x, {pos, cnt, hist}) do

    out =
      if cnt == 2 do
        acc =
          for k <- 1..5, reduce: x * Enum.at(@taps6, 0) do
            acc -> acc + elem(hist, (pos - k) &&& 15) * Enum.at(@taps6, k)
          end

        {[acc >>> 1], 0}
      else
        {[], cnt + 1}
      end

    {y, cnt2} = out
    {y, {pos + 1, cnt2, put_elem(hist, pos &&& 15, x)}}
  end

  # The FM FIRs written out by hand (ring buffer, counter, loop): what
  # FMRadio.mpx_tap / audio_tap, with a history from zeros (chunk_every waits for a whole chunk instead).
  # d (s16, 960 kS/s) -> MPX x (s18, 240 kS/s): 32-tap FIR, every 4th sample, saturated.
  # The history a tuple in the state, the coefficients in a table, the taps in a loop (time
  # multiplexed); bit-exact with fir_dec.v (TAPS 32, DEC 4, PHASE 3, SH 15, SAT 1).
  @spec mpx_fir(s16, {u8, u8, tuple(s16, 64)}) :: {[s18], {u8, u8, tuple(s16, 64)}}
  def mpx_fir(x, {pos, cnt, hist}) do

    out =
      if cnt == 3 do
        acc =
          for k <- 1..31, reduce: x * Enum.at(@fir1, 0) do
            acc -> acc + elem(hist, (pos - k) &&& 63) * Enum.at(@fir1, k)
          end

        v = acc >>> 15
        {[if(v > 131_071, do: 131_071, else: if(v < -131_072, do: -131_072, else: v))], 0}
      else
        {[], cnt + 1}
      end

    {y, cnt2} = out
    {y, {pos + 1, cnt2, put_elem(hist, pos &&& 63, x)}}
  end

  # MPX x (s18, 240 kS/s) -> L+R (s22, 48 kHz): 224-tap FIR, every 5th sample (fir_dec.v
  # TAPS 224, DEC 5, PHASE 4, SH 17, SAT 0: the low 22 bits)
  @spec audio_fir(s18, {u8, u8, tuple(s18, 256)}) :: {[s22], {u8, u8, tuple(s18, 256)}}
  def audio_fir(x, {pos, cnt, hist}) do

    out =
      if cnt == 4 do
        acc =
          for k <- 1..223, reduce: x * Enum.at(@fir2, 0) do
            acc -> acc + elem(hist, (pos - k) &&& 255) * Enum.at(@fir2, k)
          end

        {[acc >>> 17], 0}
      else
        {[], cnt + 1}
      end

    {y, cnt2} = out
    {y, {pos + 1, cnt2, put_elem(hist, pos &&& 255, x)}}
  end

  # each placed with its history as a memory (block RAM), so that the circuits are those of a memory
  @spec fir4_m(stream(s16)) :: stream(s32)
  definstance fir4_m(x) do
    x |> transform({0, block_ram(Tuple.duplicate(0, 8))}, &fir4/2)
  end

  # the same function with its history in registers (elem / put_elem with a variable index: selects)
  @spec fir4_r(stream(s16)) :: stream(s32)
  definstance fir4_r(x) do
    x |> transform({0, Tuple.duplicate(0, 8)}, &fir4/2)
  end

  # every other sample: it and the one four before (an output list of up to two, with a memory)
  @spec pairs4(s16, {u8, tuple(s16, 8)}) :: {list(s16, 2), {u8, tuple(s16, 8)}}
  def pairs4(x, {pos, hist}) do
    ys = if (pos &&& 1) == 1, do: [x, elem(hist, (pos - 4) &&& 7)], else: []
    {ys, {pos + 1, put_elem(hist, pos &&& 7, x)}}
  end

  @spec pairs4_m(stream(s16)) :: stream(s16)
  definstance pairs4_m(x) do
    x |> transform({0, block_ram(Tuple.duplicate(0, 8))}, &pairs4/2)
  end

  # a level into a function with a memory: the sample and the one `back` before, every other sample
  @spec pairs_back(s16, {u8, tuple(s16, 8)}, u3) :: {list(s16, 2), {u8, tuple(s16, 8)}}
  def pairs_back(x, {pos, hist}, back) do
    ys = if (pos &&& 1) == 1, do: [x, elem(hist, (pos - back) &&& 7)], else: []
    {ys, {pos + 1, put_elem(hist, pos &&& 7, x)}}
  end

  @spec back_hw(u3) :: u3
  definstance back_hw(b), initial: 5 do
    b
  end

  @spec pairs_back_l(stream(s16)) :: stream(s16)
  definstance pairs_back_l(x) do
    x |> transform({0, block_ram(Tuple.duplicate(0, 8))}, &pairs_back(&1, &2, back_hw(:value)))
  end

  @spec pairs_back_c(stream(s16)) :: stream(s16)
  definstance pairs_back_c(x) do
    x |> transform({0, block_ram(Tuple.duplicate(0, 8))}, &pairs_back(&1, &2, 3))
  end

  # a memory of 36-bit words: two 18-bit values side by side, one block RAM word for both (#116)
  @spec pair_delay({s18, s18}, {u3, tuple(u36, 8)}) :: {[{s18, s18}], {u3, tuple(u36, 8)}}
  def pair_delay(x, {pos, h}) do
    {a, b} = x
    w = elem(h, pos)
    {[{signed(w &&& 0x3FFFF, 18), signed(w >>> 18, 18)}], {pos + 1 &&& 7, put_elem(h, pos, (a &&& 0x3FFFF) ||| (b &&& 0x3FFFF) <<< 18)}}
  end

  # the whole state one memory, a word of it read at a constant place
  @spec last4(u8, tuple(u8, 4)) :: {[u8], tuple(u8, 4)}
  def last4(x, h), do: {[elem(h, 3)], put_elem(h, x &&& 3, x)}

  @spec last4_m(stream(u8)) :: stream(u8)
  definstance last4_m(x) do
    x |> transform(block_ram(Tuple.duplicate(0, 4)), &last4/2)
  end

  @spec pair_delay_m(stream({s18, s18})) :: stream({s18, s18})
  definstance pair_delay_m(x) do
    x |> transform({0, block_ram(Tuple.duplicate(0, 8))}, &pair_delay/2)
  end

  @spec dec3_m(stream(s16)) :: stream(s32)
  definstance dec3_m(x) do
    x |> transform({0, 0, block_ram(Tuple.duplicate(0, 16))}, &dec3/2)
  end

  @spec mpx_fir_m(stream(s16)) :: stream(s18)
  definstance mpx_fir_m(x) do
    x |> transform({0, 0, block_ram(Tuple.duplicate(0, 64))}, &mpx_fir/2)
  end

  @spec audio_fir_m(stream(s18)) :: stream(s22)
  definstance audio_fir_m(x) do
    x |> transform({0, 0, block_ram(Tuple.duplicate(0, 256))}, &audio_fir/2)
  end
end
