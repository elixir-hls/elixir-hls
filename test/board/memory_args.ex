# A circuit that adds what is in a memory, the memory its argument (EHLS.Memory): its size in a build, and on a board its results and the time of a call.
#
#     mix ehls.build ... test/board/memory_args.ex
#     MemoryArgsBoard.run()
#     {:ok, screen} = Agent.start_link(fn -> EHLS.Nerves.Memory.at(address, :u32, width * height) end)
#     MemoryArgsBoard.draw(screen, width)      256 lines of 256 dots at the top left, from black to blue
defmodule MemoryArgsBoard.Sum do
  use EHLS
  @type eight :: {s16, s16, s16, s16, s16, s16, s16, s16}
  @spec sum(list(eight), list(eight)) :: list(eight)
  def sum(xs, ys), do: Enum.zip_with(xs, ys, &each/2)
  @spec each(eight, eight) :: eight
  def each({a, b, c, d, e, f, g, h}, {i, j, k, l, m, n, o, p}) do
    {signed(a + i, 16), signed(b + j, 16), signed(c + k, 16), signed(d + l, 16), signed(e + m, 16), signed(f + n, 16), signed(g + o, 16), signed(h + p, 16)}
  end

  @spec step({u32, u32, u32, u32}) :: {u32, u32, u32, u32}
  def step(s), do: s

  @spec line({u32, u16}) :: list(u32)
  def line({color, n}), do: for(_ <- 1..n//1, do: color)
end

defmodule MemoryArgsBoard.Values do
  use EHLS
  alias MemoryArgsBoard.Sum

  @spec add(memory, stream({u32, u32}), stream({u32, u32}), stream({u32, u32})) :: :ok
  definstance add(mem, xs, ys, to) do
    sums = zip_with(read(mem, xs), read(mem, ys), &Sum.sum/2)
    write(mem, to, sums)
  end

  @spec steps(memory, stream({u32, u32, u32, u32})) :: :ok
  definstance steps(mem, xs) do
    xs |> map(&Sum.step/1) |> each(fn {x, y, to, n} -> add_step(mem, [{x, n}], [{y, n}], [{to, n}]) end)
  end

  @spec draw(memory, stream({u32, u16}), stream({u32, u32})) :: :ok
  definstance draw(screen, colors, places), do: write(screen, places, colors |> map(&Sum.line/1))

  @spec add_step(memory, stream({u32, u32}), stream({u32, u32}), stream({u32, u32})) :: :ok
  definstance add_step(mem, xs, ys, to) do
    sums = zip_with(read(mem, xs), read(mem, ys), &Sum.sum/2)
    write(mem, to, sums)
  end
end

defmodule MemoryArgsBoard do
  alias EHLS.Memory
  alias MemoryArgsBoard.Values
  @eight Tuple.duplicate(:s16, 8)
  # elements of 8 values
  @size 1000
  @calls 1000

  def run do
    xs = for i <- 1..(8 * @size), do: rem(i * 7919, 20_000) - 10_000
    ys = for i <- 1..(8 * @size), do: rem(i * 104_729, 20_000) - 10_000
    sums = Enum.zip_with(xs, ys, &(&1 + &2))
    twice = Enum.zip_with(sums, ys, &wrap(&1 + &2))
    steps = [{0, @size, 2 * @size, @size}, {2 * @size, @size, 3 * @size, @size}]
    whole = 8 * @size

    {:ok, agent} =
      Agent.start_link(fn ->
        mem = Memory.new(@eight, 4 * @size)
        Memory.write(mem, [{0, whole}, {whole, whole}], [xs, ys], :s16)
        %{mem: mem, other: Memory.new(@eight, 4 * @size)}
      end)

    one = time(agent, fn s, _ -> :ok = Values.add(s.mem, [{0, @size}], [{@size, @size}], [{2 * @size, @size}]) end)
    two = time(agent, fn s, _ -> :ok = Values.steps(s.mem, steps) end)
    short = time(agent, fn s, _ -> :ok = add_one(s.mem) end)
    [^sums, ^twice] = Agent.get(agent, &Memory.read(&1.mem, [{2 * whole, whole}, {3 * whole, whole}], :s16))

    # two memories in turns: the circuit's table of pages is written before each call
    turns = time(agent, fn s, i -> :ok = add_one(if(rem(i, 2) == 0, do: s.mem, else: s.other)) end)
    [^sums] = Agent.get(agent, &Memory.read(&1.mem, [{2 * whole, whole}], :s16))
    [[0]] = Agent.get(agent, &Memory.read(&1.other, [{2 * whole, 1}], :s16))
    Agent.stop(agent)
    [add: one, steps: two, add_of_one: short, add_of_one_in_turns: turns]
  end

  # `screen`: an agent that holds EHLS.Nerves.Memory.at(address, :u32, width * height)
  def draw(screen, width), do: Agent.get(screen, &Values.draw(&1, for(y <- 0..255, do: {y, 256}), for(y <- 0..255, do: {y * width, 256})))

  defp add_one(mem), do: Values.add(mem, [{0, 1}], [{@size, 1}], [{2 * @size, 1}])
  defp wrap(x), do: rem(x + 32_768 + 65_536, 65_536) - 32_768

  # µs a call
  defp time(agent, fun) do
    Agent.get(agent, fn s ->
      {us, _} = :timer.tc(fn -> Enum.each(1..@calls, &fun.(s, &1)) end)
      us / @calls
    end, :infinity)
  end
end
