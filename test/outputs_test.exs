defmodule EHLS.OutputsTest do
  use ExUnit.Case

  # transform's function gives a list, as Stream.transform's; one that always gives one element is seen to (EHLS.Outputs)
  @moduletag :tmp_dir

  defp compile(body, dir, name \\ "OutputsCase") do
    System.put_env("EHLS_OUT_DIR", dir)
    [{m, _}] = Code.compile_string("defmodule #{name} do\nuse EHLS\nimport Bitwise\n#{body}\nend")
    m
  after
    System.delete_env("EHLS_OUT_DIR")
    :code.purge(OutputsCase)
  end

  defp files(body, out) do
    File.rm_rf!(out)
    compile(body, out)
    for f <- Path.wildcard(Path.join(out, "*")), File.regular?(f), into: %{}, do: {Path.basename(f), File.read!(f)}
  end

  defp error(body, dir), do: Exception.message(assert_raise(CompileError, fn -> compile(body, dir) end))

  defp instance(on), do: "@spec i(stream(u8)) :: stream(u16)\ndefinstance i(xs), on: #{on}, do: transform(xs, 0, &f/2)"

  # (g: another function that always gives one)
  defp f(body, on \\ ":fpga") do
    """
    @spec g(u8, u16) :: {[u16], u16}
    def g(x, n), do: {[x + n &&& 0xFFFF], n + 1 &&& 0xFFFF}
    @spec f(u8, u16) :: {[u16], u16}
    def f(x, n) do
    #{body}
    end
    #{instance(on)}
    """
  end

  test "one element however it is written: one circuit", %{tmp_dir: dir} do
    # (what the circuit is where each branch gives its element, and where one name does)
    direct = files(f("{[if(x > 3, do: x, else: n)], n + 1 &&& 0xFFFF}"), Path.join(dir, "a"))
    assert map_size(direct) > 0

    for body <- [
          "ys = if x > 3, do: [x], else: [n]\n{ys, n + 1 &&& 0xFFFF}",
          "ys = if x > 3, do: [x], else: [n]\nr = {ys, n + 1 &&& 0xFFFF}\nr",
          "{ys, k} = {if(x > 3, do: [x], else: [n]), n + 1 &&& 0xFFFF}\n{ys, k}"
        ],
        do: assert(files(f(body), Path.join(dir, "b")) == direct, body)
  end

  test "what the CPU gives is the function's, and an instance on the CPU's the same", %{tmp_dir: dir} do
    for {body, k} <- Enum.with_index([
          "case x do\n 1 -> {[7], n}\n _ -> {[n], n + x &&& 0xFFFF}\nend",
          "cond do\n x > 3 -> g(x, n)\n true -> {[x], n}\nend",
          "{[y], n} = g(x, n)\n{[y + 1 &&& 0xFFFF], n}",
          "case g(x, n) do\n {[y], n} when y > 4 -> {[y], n}\n {[_], n} -> {[0], n}\nend",
          "r = g(x, n)\nr"
        ]) do
      assert map_size(files(f(body), Path.join(dir, "hw"))) > 0
      m = compile(f(body, ":cpu"), dir, "OutputsCpu#{k}")
      xs = [1, 5, 2, 9, 1]
      assert m.i(xs) == xs |> Stream.transform(0, &m.f/2) |> Enum.to_list(), body
      assert length(m.i(xs)) == 5
    end
  end

  test "one that may give none is a list still", %{tmp_dir: dir} do
    one = files(f("g(x, n)"), Path.join(dir, "a"))
    assert files(f("if(x > 3, do: {[n], n}, else: {[], n})"), Path.join(dir, "b")) != one
    m = compile(f("if(x > 3, do: {[n], n}, else: {[], n})", ":cpu"), dir, "OutputsNone")
    assert m.i([1, 5, 2]) == [0]
  end

  test "{y, next} says how it is written now", %{tmp_dir: dir} do
    value = "@spec f(u8, u16) :: {u16, u16}\ndef f(x, n), do: {n, x}\n"

    for on <- [":fpga", ":cpu"] do
      message = error(value <> instance(on), dir)
      assert message =~ "transform(init, &f/2): f gives a list of its outputs and the next state"
      assert message =~ "{[y], next} where it says {y, next}"
      assert message =~ "@spec f(...) :: {[u16], u16}"
    end

    # in a function of a stream too, and with more arguments
    assert error("@spec f(u8, u16, u8) :: {u16, u16}\ndef f(x, n, k), do: {n + k &&& 0xFF, x}\n@spec s(stream(u8)) :: stream(u16)\n" <>
                   "def s(xs), do: transform(xs, 0, &f(&1, &2, 3))\n@spec i(stream(u8)) :: stream(u16)\ndefinstance i(xs), do: s(xs)", dir) =~ "{[y], next} where it says {y, next}"
  end

  test "a list used as a value", %{tmp_dir: dir} do
    assert error(f("{y, n} = g(x, n)\n{[y], n}"), dir) =~ "f: g gives {[y], next_state}, a list: {[y], s} = g(x, n), then y"
  end

  test "a value where the @spec says a list", %{tmp_dir: dir} do
    for body <- ["{n, n}", "out = n\n{out, n}"],
        do: assert(error(f(body), dir) =~ "the @spec says the output is a list: {[y], s}, {[], s} for none", body)
  end

  test "an agent's function gives the value itself", %{tmp_dir: dir} do
    agent = fn f, spec -> "@spec f(u8, u16) :: #{spec}\ndef f(x, n), do: #{f}\n@spec i(stream(u8)) :: stream(u16)\ndefinstance i(xs) do\n" <>
                            "{:ok, a} = EHLS.Agent.start_link(0)\nxs |> EHLS.Agent.get_and_update(a, &f/2)\nend" end
    assert map_size(files(agent.("{n, x}", "{u16, u16}"), Path.join(dir, "a"))) > 0

    for body <- ["{[n], x}", "if(x > 3, do: {[n], x}, else: {[], x})"] do
      message = error(agent.(body, "{[u16], u16}"), dir)
      assert message =~ "EHLS.Agent.get_and_update(agent, &f/2): f gives the value itself and the next state, {y, next}"
    end

    {:ok, a} = EHLS.Agent.start_link(0)
    assert [1, 2] |> EHLS.Agent.get_and_update(a, fn x, n -> {[x], n + x} end) |> Enum.to_list() == [[1], [2]]
  end

  test "a clocked transform gives one each clock", %{tmp_dir: dir} do
    clocked = fn f, spec -> "@spec f(u1, u8) :: #{spec}\ndef f(b, n), do: #{f}\ndefinstance i, on: :fpga do\n" <>
                              "input(:a) |> sync(:sys) |> transform(0, &f/2) |> output(:b)\nend" end
    System.put_env("EHLS_OUT_DIR", dir)
    use_gpio = fn body -> String.replace("use EHLS, blocks: [{EHLS.GPIO, in: [a: \"j5:0\"], out: [b: \"j5:1\"]}]\n" <> body, "use EHLS\n", "") end
    compile = fn body -> Code.compile_string("defmodule OutputsClocked#{System.unique_integer([:positive])} do\n#{use_gpio.(body)}\nend") end

    try do
      assert [_ | _] = compile.(clocked.("{[b], n + 1}", "{[u1], u8}"))
      none = assert_raise CompileError, fn -> compile.(clocked.("if(b == 1, do: {[b], n + 1}, else: {[], n})", "{[u1], u8}")) end
      assert Exception.message(none) =~ "f gives an output each clock, so every end of it is {[y], next}"
      value = assert_raise CompileError, fn -> compile.(clocked.("{b, n + 1}", "{u1, u8}")) end
      assert Exception.message(value) =~ "{[y], next} where it says {y, next}"
    after
      System.delete_env("EHLS_OUT_DIR")
    end
  end

  test "EHLS.Stream.transform is Stream.transform", _ do
    f = fn x, n -> if x > 3, do: {:halt, n}, else: {[x, n], n + 1} end
    assert [1, 2, 9, 1] |> EHLS.Stream.transform(0, f) |> Enum.to_list() == [1, 0, 2, 1]
  end
end
