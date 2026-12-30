# An instance called as the function it places (EHLS.Pipeline, "Lists and the board's memory"): one list in, one result out, against the same functions
# in Elixir.
#
#     mix ehls.build ... test/board/one_list.ex
#     OneListBoard.run()      :ok, or it raises
#     OneListBoard.one(1000)  the microseconds of one small call
defmodule OneListBoard do
  use EHLS

  @spec add(u8, u32) :: u32
  def add(x, sum), do: x + sum
  @spec total(list(u8)) :: u32
  def total(xs), do: Enum.reduce(xs, 0, &add/2)
  @spec half(u32) :: u32
  def half(x), do: x >>> 1
  @spec louder(list(s16), u8) :: list(s24)
  def louder(xs, by), do: Enum.map(xs, fn x -> x * by end)
  @spec up_to(u8) :: list(u9)
  def up_to(n), do: for(i <- 1..n//1, do: i + 1)

  @spec total_hw(list(u8)) :: u32
  definstance total_hw(xs), on: :fpga, do: total(xs)
  @spec half_hw(list(u8)) :: u32
  definstance half_hw(xs), on: :fpga, do: xs |> total() |> half()
  @spec louder_hw(list(s16), u8) :: list(s24)
  definstance louder_hw(xs, by), on: :fpga, do: louder(xs, by)
  @spec made_hw(u8) :: list(u9)
  definstance made_hw(n), on: :fpga, do: up_to(n)
  @spec totals(stream(list(u8))) :: stream(u32)
  definstance totals(lists), on: :fpga, do: lists |> map(&total/1)
  @spec total_beam(list(u8)) :: u32
  definstance total_beam(xs), on: :beam, do: total(xs)

  def run do
    same(:example, total_hw([1, 2, 3]), 6)
    same(:empty, total_hw([]), 0)
    for _ <- 1..20, n <- [1, 7, 100, 1000], do: same(:total, total_hw(bytes(n)), total(bytes(n)))
    same(:bytes, total_hw(<<1, 2, 3>>), 6)
    same(:beam, total_beam([1, 2, 3]), 6)
    same(:half, half_hw([4, 6]), 5)
    same(:louder, louder_hw([1, -2], 3), [3, -6])
    same(:louder_empty, louder_hw([], 3), [])
    for _ <- 1..20, n <- [1, 7, 256], do: same(:louder, louder_hw(numbers(n), 200), louder(numbers(n), 200))
    same(:binary, louder_hw([1, -2], 3, as: :binary), EHLS.pack([3, -6], :s24))
    same(:made, made_hw(3), [2, 3, 4])
    same(:made_empty, made_hw(0), [])
    same(:made_long, made_hw(200), for(i <- 2..201, do: i))
    same(:made_out, made_hw(3, out: 3, timeout: 1000), [2, 3, 4])
    same(:lists, totals([[1, 2, 3], [], [4]]), [6, 0, 4])
    :ok = total_hw(:stop)
    :ok = total_hw(:start)
    same(:after, total_hw([9]), 9)
    same(:together, together(20), 0)
    :ok
  end

  # wrong answers and errors of four processes at one instance
  defp together(n) do
    me = self()
    for k <- 1..4, do: spawn(fn -> send(me, {:told, wrong(n, k, 0)}) end)
    # (AtomVM has no Enum.sum)
    Enum.reduce(1..4, 0, fn _, sum -> receive(do: ({:told, w} -> w + sum)) end)
  end

  defp wrong(0, _k, sum), do: sum

  defp wrong(n, k, sum) do
    wrong(n - 1, k, sum + try do
      if total_hw([k, n]) == k + n, do: 0, else: 1
    catch
      _, _ -> 1
    end)
  end

  def one(n) do
    t = :erlang.monotonic_time(:millisecond)
    for _ <- 1..n, do: total_hw([1, 2, 3])
    div((:erlang.monotonic_time(:millisecond) - t) * 1000, n)
  end

  defp bytes(n), do: for(i <- 1..n, do: rem(i * 7, 256))
  defp numbers(n), do: for(i <- 1..n, do: rem(i * i * 7919, 65_521) - 32_768)

  defp same(_, a, a), do: :ok
  defp same(what, got, wanted), do: :erlang.error({:one_list, what, got, wanted})
end
