defmodule EHLS.PackageMemoryTest do
  # EHLS.Memory.of: a memory of a block package, read and written by the CPU, over a runtime that keeps the memories in the agent's process
  use ExUnit.Case, async: false
  alias EHLS.Memory
  defmodule Runtime do
    def memory_read(m, offset, count), do: binary_part(Process.get({:mem, m}), offset, count)
    def memory_write(m, offset, bin) do
      old = Process.get({:mem, m})
      Process.put({:mem, m}, binary_part(old, 0, offset) <> bin <> binary_part(old, offset + byte_size(bin), byte_size(old) - offset - byte_size(bin)))
      :ok
    end
  end
  defmodule Pkg do
    def gateware, do: "pkg"
  end
  setup_all do
    Code.compile_quoted(quote do
      defmodule :hw_kernels do
        def runtime, do: EHLS.PackageMemoryTest.Runtime
        def memory(:pkg, :bins), do: {0, 16, false, 256, true}
        def memory(:pkg, :tx), do: {0, 8, false, 16, true}
        def memory(:pkg, :rx), do: {1, 16, true, 8, false}
      end
    end)
    on_exit(fn -> :code.purge(:hw_kernels); :code.delete(:hw_kernels) end)
  end

  # the former notation, on a tuple: what each must give
  defmodule Old do
    import Bitwise
    def set(m, i, v), do: put_elem(m, i, v)
    def histogram(m, xs), do: Enum.reduce(xs, m, fn x, m -> put_elem(m, x, elem(m, x) + 1) end)
    def largest(m, xs), do: Enum.reduce(xs, m, fn {i, v}, m -> if(v > elem(m, i), do: put_elem(m, i, v), else: m) end)
    def fib(m, n), do: Enum.reduce(2..(n - 1), m, fn i, m -> put_elem(m, i, elem(m, i - 1) + elem(m, i - 2) &&& 0xFFFF) end)
    def swap(m, i, j) do
      {a, b} = {elem(m, i), elem(m, j)}
      m |> put_elem(i, b) |> put_elem(j, a)
    end
    def find(m, i, v), do: if(elem(m, i) == v, do: i, else: find(m, i + 1, v))
  end

  defmodule New do
    import Bitwise
    def set(m, i, v), do: Memory.write(m, [{i, 1}], [[v]])

    def histogram(m, xs) do
      Enum.each(xs, fn x ->
        [[n]] = Memory.read(m, [{x, 1}])
        Memory.write(m, [{x, 1}], [[n + 1]])
      end)
    end

    # read once, a pure function, written once
    def histogram_at_once(m, xs) do
      [bins] = Memory.read(m, [{0, 256}])
      Memory.write(m, [{0, 256}], [counted(bins, xs)])
    end
    def counted(bins, xs) do
      new = Enum.frequencies(xs)
      for {n, x} <- Enum.with_index(bins), do: n + Map.get(new, x, 0)
    end

    def largest(m, xs) do
      for {i, v} <- xs, [[old]] = Memory.read(m, [{i, 1}]), v > old, do: Memory.write(m, [{i, 1}], [[v]])
      :ok
    end

    def fib(m, n) do
      Enum.each(2..(n - 1), fn i ->
        [[a, b]] = Memory.read(m, [{i - 2, 2}])
        Memory.write(m, [{i, 1}], [[a + b &&& 0xFFFF]])
      end)
    end

    def swap(m, i, j) do
      [a, b] = Memory.read(m, [{i, 1}, {j, 1}])
      Memory.write(m, [{i, 1}, {j, 1}], [b, a])
    end
    def find(m, i, v), do: if(Memory.read(m, [{i, 1}]) == [[v]], do: i, else: find(m, i + 1, v))
  end

  test "each gives what elem and put_elem gave" do
    xs = for i <- 1..5000, do: rem(i * i * 7919 + i, 251)
    pairs = for i <- 1..2000, do: {rem(i * 31, 200), rem(i * 7919, 60_000)}
    first = [0, 1 | List.duplicate(3, 254)]
    {:ok, a} = Agent.start_link(fn -> Process.put({:mem, 0}, :binary.copy(<<0>>, 512)); Memory.of(Pkg, :bins) end)
    run = fn f, args -> Agent.get(a, fn m -> Memory.write(m, [{0, 256}], [first]); r = apply(New, f, [m | args]); {r, Memory.read(m, [{0, 256}]) |> hd() |> List.to_tuple()} end) end
    t = List.to_tuple(first)
    for {new, old, args} <- [{:set, :set, [7, 99]}, {:histogram, :histogram, [xs]}, {:histogram_at_once, :histogram, [xs]}, {:largest, :largest, [pairs]}, {:fib, :fib, [40]}, {:swap, :swap, [1, 9]}],
        do: assert({new, run.(new, args)} == {new, {:ok, apply(Old, old, [t | args])}})
    assert run.(:find, [0, 3]) == {Old.find(t, 0, 3), t}
  end

  test "beside the memory of a process: a range beyond, a value too large" do
    Process.flag(:trap_exit, true)
    for {r, l} <- [{{256, 1}, [1]}, {{0, 1}, [70_000]}, {{0, 2}, [1]}] do
      {:ok, a} = Agent.start_link(fn -> Process.put({:mem, 0}, :binary.copy(<<0>>, 512)); Memory.of(Pkg, :bins) end)
      ExUnit.CaptureLog.capture_log(fn -> assert {{%ArgumentError{}, _}, _} = catch_exit(Agent.get(a, &Memory.write(&1, [r], [l]))) end)
    end
  end

  test "elements smaller than a word: those beside them stay; the side the CPU has" do
    {:ok, agent} =
      Agent.start_link(fn ->
        Process.put({:mem, 0}, :binary.copy(<<255>>, 16))
        Process.put({:mem, 1}, <<-3::little-16, 1000::little-16, 0::96>>)
        %{tx: Memory.of(Pkg, :tx), rx: Memory.of(Pkg, :rx)}
      end)

    assert :ok = Agent.update(agent, fn s -> Memory.write(s.tx, [{2, 3}], [[0x2D, 0, 0x10]]); s end)
    assert Agent.get(agent, &Memory.read(&1.tx, [{0, 6}, {15, 1}, {16, 0}])) == [[255, 255, 0x2D, 0, 0x10, 255], [255], []]
    assert Agent.get(agent, &Memory.read(&1.rx, [{0, 3}])) == [[-3, 1000, 0]]
    Agent.get(agent, fn s -> assert_raise ArgumentError, ~r/the CPU reads/, fn -> Memory.write(s.rx, [{0, 1}], [[1]]) end end)
    assert_raise ArgumentError, ~r/a memory is an agent's/, fn -> Memory.of(Pkg, :tx) end
  end
end
