defmodule EHLS.ThenTest do
  use ExUnit.Case

  # x |> then(&f(a, &1)) in circuits: the call it makes (EHLS.Then)
  @moduletag :tmp_dir

  @fns """
    @spec inc(u16) :: u16
    def inc(x), do: x + 1 &&& 0xFFFF
    @spec add(u16, u16) :: u17
    def add(a, b), do: a + b
    @spec sub(u8, u16) :: s17
    def sub(a, b), do: a - b
    @spec pair(u16) :: {u8, u8}
    def pair(x), do: {x &&& 0xFF, x >>> 8}
  """

  defp compile(body, dir, on \\ ":fpga") do
    System.put_env("EHLS_OUT_DIR", dir)
    # one name for each way of writing it, as the files are compared; one each on the CPU, where an instance goes on running
    name = if on == ":fpga", do: "ThenCase", else: "ThenCase#{System.unique_integer([:positive])}"
    [{m, _}] = Code.compile_string("defmodule #{name} do\nuse EHLS\nimport Bitwise\n#{@fns}\n#{String.replace(body, "ON", on)}\nend")
    m
  after
    System.delete_env("EHLS_OUT_DIR")
    :code.purge(ThenCase)
  end

  defp same!(dir, with_then, without) do
    files = fn body, sub ->
      out = Path.join(dir, sub)
      File.rm_rf!(out)
      compile(body, out)
      for f <- Path.wildcard(Path.join(out, "*")), File.regular?(f), into: %{}, do: {Path.basename(f), File.read!(f)}
    end

    a = files.(with_then, "a")
    assert map_size(a) > 0
    assert a == files.(without, "b")
  end

  test "an instance: the circuit of the call written out", %{tmp_dir: dir} do
    put = fn e -> "@spec put(memory, stream(u16), stream({u32, u32})) :: :ok\ndefinstance put(mem, xs, to), on: ON do\n#{e}\nend" end

    for e <- ["xs |> map(&inc/1) |> chunk_every(4) |> then(&write(mem, to, &1))", "xs |> map(&inc/1) |> chunk_every(4) |> then(fn ys -> write(mem, to, ys) end)",
              "then(xs, &map(&1, &inc/1)) |> chunk_every(4) |> then(&EHLS.Memory.write(mem, to, &1))"],
        do: same!(dir, put.(e), put.("write(mem, to, xs |> map(&inc/1) |> chunk_every(4))"))

    m = compile(put.("xs |> map(&inc/1) |> chunk_every(2) |> then(&write(mem, to, &1))"), dir, ":cpu")
    {:ok, agent} = Agent.start_link(fn -> EHLS.Memory.new(:u16, 4) end)
    assert Agent.get(agent, &m.put(&1, [1, 2], [{1, 2}])) == :ok
    assert Agent.get(agent, &EHLS.Memory.read(&1, [{0, 4}])) == [[0, 2, 3, 0]]
  end

  test "an instance: a stream used twice is computed once", %{tmp_dir: dir} do
    twice = fn e -> "@spec twice(stream(u16)) :: stream(u17)\ndefinstance twice(xs), on: ON do\n#{e}\nend" end
    body = twice.("xs |> map(&inc/1) |> then(fn ys -> zip_with(ys, map(ys, &inc/1), &add/2) end)")
    same!(dir, body, twice.("ys = map(xs, &inc/1)\nzip_with(ys, map(ys, &inc/1), &add/2)"))
    assert compile(body, dir, ":cpu").twice([1, 2]) == [5, 7]
  end

  test "a function: one place, two, a pattern, clauses, and in a branch", %{tmp_dir: dir} do
    f = fn e -> "@spec f(u16) :: s17\ndef f(x) do\n#{e}\nend\n@spec i(stream(u16)) :: stream(s17)\ndefinstance i(xs), on: ON, do: map(xs, &f/1)" end

    for {e, plain} <- [
          {"x |> inc() |> then(&sub(3, &1))", "sub(3, inc(x))"},
          {"x |> then(&inc/1) |> then(&(&1 >>> 1))", "inc(x) >>> 1"},
          {"x |> inc() |> then(&(&1 - (&1 >>> 3)))", "y = inc(x)\ny - (y >>> 3)"},
          {"x |> pair() |> then(fn {x, b} -> x - b end) |> then(fn d -> d + (x >>> 1) end)", "{a, b} = pair(x)\n(a - b) + (x >>> 1)"}
        ],
        do: same!(dir, f.(e), f.(plain))

    for {e, fun} <- [
          {"x |> inc() |> then(fn 7 -> -1; y when y > 100 -> 100; y -> y end)", fn x -> case(x + 1, do: (7 -> -1; y when y > 100 -> 100; y -> y)) end},
          {"if x > 9, do: x |> pair() |> then(fn {a, b} -> a - b end), else: 0", &if(&1 > 9, do: (&1 |> rem(256)) - div(&1, 256), else: 0)},
          {"x |> inc() |> then(fn y ->\n z = y >>> 1\n z - y\nend)", &(div(&1 + 1, 2) - (&1 + 1))}
        ] do
      compile(f.(e), Path.join(dir, "c"))
      assert compile(f.(e), dir, ":cpu").i([6, 5, 1000]) == Enum.map([6, 5, 1000], fun)
    end
  end

  test "inside a capture: its value is each element's", %{tmp_dir: dir} do
    g = fn e -> "@spec g(list(u8)) :: list(u18)\ndef g(xs), do: Enum.map(xs, #{e})\n@spec i(stream(list(u8))) :: stream(list(u18))\ndefinstance i(xs), on: ON, do: map(xs, &g/1)" end
    same!(dir, g.("&then(&1, fn v -> v * v end)"), g.("&(&1 * &1)"))

    then_ = g.("&then(&1 + 1, fn v -> v * v end)")
    compile(then_, Path.join(dir, "c"))
    assert compile(then_, dir, ":cpu").i([[1, 2], [3]]) == [[4, 9], [16]]
  end
end
