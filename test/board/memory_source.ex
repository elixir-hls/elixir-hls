# What a source gives, in parts of a list each, into a memory: the call ends with the places given (docs/syntax_and_rules.md, "Memory"). The
# source waits between the calls, so the numbers in the memory go on without a gap.
#
#     mix ehls.build ... test/board/memory_source.ex
#     MemorySourceBoard.run()      [of_ticks: first number, wired: first number], or it raises
defmodule MemorySourceBoard do
  use EHLS
  @part 64
  @parts 32

  @spec same(u32) :: u32
  def same(n), do: n
  @spec next(u32) :: u32
  def next(n), do: n + 1 &&& 0xFFFFFFFF

  @spec of_ticks(memory, stream({u32, u32})) :: :ok
  definstance of_ticks(mem, to), do: write(mem, to, ticks(100_000) |> map(&same/1) |> chunk_every(64))

  # the source an instance of its own
  definstance numbers(), do: ticks(100_000) |> map(&same/1)
  @spec wired(memory, stream({u32, u32})) :: :ok
  definstance wired(mem, to), do: write(mem, to, numbers() |> map(&next/1) |> chunk_every(64))

  def run, do: [of_ticks: check(&of_ticks/2), wired: check(&wired/2)]

  # three calls with a pause after each, the parts of each in the order last to first
  defp check(write) do
    {:ok, agent} = Agent.start_link(fn -> EHLS.Memory.new(:u32, 3 * @parts * @part) end)

    for call <- 0..2 do
      Agent.update(agent, fn mem ->
        write.(mem, for(p <- (@parts - 1)..0//-1, do: {(call * @parts + p) * @part, @part}))
        mem
      end)

      Process.sleep(50)
    end

    parts = Agent.get(agent, &EHLS.Memory.read(&1, for(call <- 0..2, p <- (@parts - 1)..0//-1, do: {(call * @parts + p) * @part, @part})))
    [first | _] = numbers = Enum.concat(parts)
    ^numbers = Enum.to_list(first..(first + 3 * @parts * @part - 1))
    first
  end
end
