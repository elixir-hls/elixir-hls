# A block package that says only its endpoints/1 (use EHLS.Blocks), in the FPGA: registers of the CPU, a sink (the last of its
# values held, each of them counted, equal ones in a row too) and a source, there only where the options ask for it.
#
#     mix ehls.build ... test/board/package.ex
#     PackageBoard.run()      :ok, or it raises
defmodule PackageBoard.Meter do
  use EHLS.Blocks

  def endpoints(options) do
    ends = %{limit: {:register, :w, 8, written: :limit_new}, seen: {:register, :r, 8}, over: {:register, :r, 1},
             count: {:register, :r, 32}, sum: {:register, :r, 32}, wide: {:sink, {:s16, :u32}}, wide_seen: {:register, :r, 17}, meter: {:sink, :u8}}
    if options[:limits], do: Map.put(ends, :limits, {:source, options[:limits], buffer: 16}), else: ends
  end
end

defmodule PackageBoard.Meter.Circuits do
  use EHLS, blocks: [{PackageBoard.Meter, limits: :u16}]

  @spec above({u8, u8}) :: u1
  def above({x, limit}), do: if(x > limit, do: 1, else: 0)
  @spec wide(u8) :: u16
  def wide(x), do: x * 257

  @spec each({u1, u8}, {u32, u32}) :: {[{u32, u32}], {u32, u32}}
  def each({valid, v}, {n, sum}) do
    next = if valid == 1, do: {n + 1 &&& 0xFFFFFFFF, sum + v &&& 0xFFFFFFFF}, else: {n, sum}
    {[next], next}
  end

  # (the sign beside the low bits of the other field)
  @spec pair({s16, u32}) :: u17
  def pair({a, b}), do: if(a < 0, do: 65536, else: 0) ||| (b &&& 0xFFFF)

  definstance drive, on: :fpga do
    value = input(:meter) |> to_value(initial: 3)
    value |> output(:seen)
    input(:meter) |> to_clocked(:sys, initial: 0) |> transform({0, 0}, &each/2) |> output([:count, :sum])
    input(:wide) |> to_value(initial: {-1, 7}) |> pair() |> output(:wide_seen)
    {value, input(:limit)} |> above() |> output(:over)
    input(:limit) |> wide() |> to_event(on: :change) |> output(:limits)
  end
end

defmodule PackageBoard do
  use EHLS, blocks: [{PackageBoard.Meter, limits: :u16}]

  @spec next(u8) :: u8
  def next(x), do: x + 1 &&& 0xFF
  @spec show(stream(u8)) :: :ok
  definstance show(xs), on: :fpga, do: xs |> map(&next/1) |> meter()
  @spec both(u32) :: {s16, u32}
  def both(x), do: {signed(x &&& 0xFFFF, 16), x >>> 16}
  @spec wides(stream(u32)) :: :ok
  definstance wides(xs), on: :fpga, do: xs |> map(&both/1) |> wide()
  @spec less(u16) :: u16
  def less(x), do: x - 1 &&& 0xFFFF
  definstance changed, on: :fpga, overflow: :drop, do: limits() |> map(&less/1)

  def run do
    "package_board_meter" = PackageBoard.Meter.gateware()
    :ok = show(:start)
    :ok = changed(:start)
    :ok = wides(:start)
    {counted, summed} = {read(:count), read(:sum)}
    # equal values in a row, more than the links hold: each arrives once, all in one call
    :ok = show(:in, List.duplicate(0x54, 200) ++ [0, 0, 0] ++ List.duplicate(0x54, 2))
    :timer.sleep(20)
    same(:equal, {read(:count) - counted &&& 0xFFFFFFFF, read(:sum) - summed &&& 0xFFFFFFFF}, {205, 0x55 * 202 + 3})
    same(:last, read(:seen), 0x55)
    for {word, seen} <- [{0x1234FFFE, 0x11234}, {0x43210002, 0x04321}] do
      :ok = wides(:in, [word])
      :timer.sleep(5)
      same({:wide, word}, read(:wide_seen), seen)
    end

    for limit <- [100, 7, 200, 0] do
      # (asked for before it comes: without `buffer:` what nobody waits for is dropped)
      :ok = changed(:request, :out, 1)
      write(:limit, limit)
      got = receive do {:changed, :out, <<v::little-16>>} -> [v] after 1000 -> :timeout end
      same({:limits, limit}, got, [limit * 257 - 1 &&& 0xFFFF])
      for x <- [limit, 255, 9] do
        :ok = show(:in, [x])
        :timer.sleep(5)
        seen = x + 1 &&& 0xFF
        same({:seen, limit, x}, {read(:seen), read(:over)}, {seen, if(seen > limit, do: 1, else: 0)})
      end
    end

    :ok = changed(:stop)
    held = {read(:seen), read(:count), read(:wide_seen)}
    :ok = show(:stop)
    :ok = wides(:stop)
    :timer.sleep(5)
    # stopped: the held values stay, and nothing more arrives
    same(:stopped, {read(:seen), read(:count), read(:wide_seen)}, held)
    :ok
  end

  defp write(name, v), do: :hw_kernels.runtime().reg_write(:hw_kernels.reg(:package_board_meter, name), v)
  defp read(name), do: :hw_kernels.runtime().reg_read(:hw_kernels.reg(:package_board_meter, name))

  defp same(_, a, a), do: :ok
  defp same(what, got, wanted), do: :erlang.error({:package, what, got, wanted})
end
