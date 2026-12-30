defmodule EHLS.TypeCheckTest do
  # (traces every process: not beside other tests)
  use ExUnit.Case, async: false

  defmodule Calc do
    use EHLS

    @spec next(u8) :: u8
    def next(n), do: n + 1

    @spec twice(u8) :: u8
    def twice(n), do: next(next(n))

    @spec parts({u1, s8}, u4) :: {u2, s8}
    def parts({on, x}, _), do: {if(on == 1, do: 2, else: 0), -x}

    @spec second({u8, u8}, u8) :: u8
    def second(_, x), do: x

    @spec only_low(u8) :: u8
    def only_low(n) when n < 10, do: n

    @spec sum([u8]) :: u16
    def sum(xs), do: Enum.sum(xs)

    @spec wide(u64) :: u64
    def wide(n), do: n * 2

    @spec either(u8) :: u8
    @spec either(u16) :: u16
    def either(n), do: n

    @spec pick(u1, u8) :: u8
    def pick(on, x), do: if(on == 1, do: x, else: 0)

    @spec more(u8) :: u1
    def more(x), do: x > 3

    @spec down(u8, u8) :: u8
    def down(0, acc), do: acc
    def down(n, acc), do: down(n - 1, acc + 1)

    # not a circuit's types
    @spec plain(integer) :: integer
    def plain(n), do: n * 1000
  end

  defp watched(fun) do
    w = EHLS.TypeCheck.watch([Calc])

    try do
      fun.()
    after
      send(self(), {:found, EHLS.TypeCheck.stop(w)})
    end

    receive do: ({:found, found} -> for(x <- found, do: {elem(x.mfa, 1), x.place, x.why, x.args, x.count}))
  end

  test "values within their types: nothing found" do
    assert [] == watched(fn -> {Calc.twice(3), Calc.parts({1, -5}, 3), Calc.sum([1, 255]), Calc.plain(5)} end)
  end

  test "an argument and a result outside, from calls within the module too" do
    assert [{:next, "argument 1", "256 is outside u8", [256], 1}, {:next, "the result", "256 is outside u8", [255], 2}, {:twice, "the result", "257 is outside u8", [255], 1}] =
             watched(fn -> Calc.twice(255) end)
  end

  test "in a tuple; an argument no clause reads is not looked at" do
    assert [{:parts, "the result", "128 is outside s8", [{0, -128}, 99], 1}] = watched(fn -> {Calc.parts({0, -128}, 99), Calc.second(nil, 3)} end)
  end

  test "C with Elixir's values is not looked at: a list, a u64, several @specs, a comparison as the result, a function that calls itself" do
    assert [] == watched(fn -> {Calc.sum([3, -1]), Calc.wide(0x8000000000000000), Calc.either(300), Calc.more(300), Calc.down(3, 254)} end)
  end

  test "true and false are no u1 in an argument" do
    assert [{:pick, "argument 1", "true is outside u1", [true, 5], 1}] = watched(fn -> {Calc.pick(1, 5), Calc.pick(true, 5)} end)
  end

  test "results go with their own calls: ones that raised, and other processes'" do
    assert [{:next, "the result", _, [255], 2}] =
             watched(fn ->
               assert_raise FunctionClauseError, fn -> Calc.only_low(20) end
               assert Calc.next(1) == 2
               1..2 |> Enum.map(fn _ -> Task.async(fn -> Calc.next(255) end) end) |> Task.await_many()
             end)
  end

  test "the message: the function, the arguments and the @spec" do
    w = EHLS.TypeCheck.watch([Calc])
    Calc.next(255)
    text = EHLS.TypeCheck.report(EHLS.TypeCheck.stop(w))
    assert text =~ "EHLS.TypeCheckTest.Calc.next/1, the result: 256 is outside u8"
    assert text =~ "first: EHLS.TypeCheckTest.Calc.next(255)"
    assert text =~ "@spec next(u8) :: u8"
  end

  test "no function with a type of EHLS's: said" do
    assert_raise ArgumentError, ~r/no function to watch/, fn -> EHLS.TypeCheck.watch([String]) end
  end

  @tag :tmp_dir
  @tag timeout: 120_000
  test "in a project: one line in test_helper.exs, the modules found from the on: :nif one, mix test fails", %{tmp_dir: dir} do
    files = %{
      "mix.exs" => "defmodule T.MixProject do\n  use Mix.Project\n  def project, do: [app: :t, version: \"0.1.0\", prune_code_paths: false]\nend\n",
      "test/test_helper.exs" => "ExUnit.start()\nEHLS.TypeCheck.start()\n",
      "lib/calc.ex" => """
      defmodule T.Calc do
        use EHLS
        @spec next(u8) :: u8
        def next(n), do: n + 1
      end
      defmodule T.Between do
        @codecs [T.Calc]
        def go(n), do: @codecs |> Enum.map(& &1.next(n)) |> Enum.map(&T.Last.same/1) |> hd()
      end
      defmodule T.Last do
        use EHLS
        @spec same(u8) :: u16
        def same(n), do: n
      end
      defmodule T.Apart do
        use EHLS
        @spec next(u8) :: u8
        def next(n), do: n + 1
      end
      defmodule T.Server do
        use GenServer
        use EHLS, on: :nif
        def init(n), do: {:ok, n}
        def handle_call(:next, _, n), do: {:reply, :t_front.go(n), n}
      end
      """,
      "src/t_front.erl" => "-module(t_front).\n-export([go/1]).\ngo(N) -> 'Elixir.T.Between':go(N).\n"
    }

    for {f, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(dir, f)))
      File.write!(Path.join(dir, f), text)
    end

    env = [{"MIX_ENV", "test"}, {"ERL_LIBS", Path.join(Mix.Project.build_path(), "lib")}, {"MIX_BUILD_PATH", nil}, {"EHLS_RUNTIME", nil}]

    run = fn n, more ->
      File.write!(Path.join(dir, "test/t_test.exs"), """
      defmodule TTest do
        use ExUnit.Case
        test "next" do
          {:ok, pid} = GenServer.start_link(T.Server, #{n})
          assert GenServer.call(pid, :next) == #{n + 1}
          assert T.Apart.next(255) == 256
        end
      end
      """)

      System.cmd("mix", ["test" | more],
        cd: dir,
        stderr_to_stdout: true,
        env: env
      )
    end

    {out, status} = run.(7, [])
    assert status == 0, out
    refute out =~ "outside"

    {out, status} = run.(255, [])
    assert status != 0
    assert out =~ "1 test, 0 failures"
    assert out =~ "T.Calc.next/1, the result: 256 is outside u8"
    assert out =~ "T.Last.same/1, argument 1: 256 is outside u8"
    refute out =~ "T.Apart"

    # what follows the tests still runs
    {out, status} = run.(255, ["--cover"])
    assert status != 0
    assert out =~ "Total", out

    # a failed run too where Mix goes by that
    {out, status} = run.(255, ["--repeat-until-failure", "3"])
    assert status != 0
    assert length(String.split(out, "1 test, 0 failures")) == 2, out

    # after a build for a runtime in the same place, whose modules keep nothing to watch
    {out, status} = System.cmd("mix", ["compile", "--force"], cd: dir, stderr_to_stdout: true, env: env ++ [{"EHLS_RUNTIME", "EHLS.TestRuntime"}, {"EHLS_SOC", "litex"}])
    assert status == 0, out
    {out, status} = run.(255, [])
    assert status != 0
    assert out =~ "T.Calc.next/1, the result", out

    # several runs in one VM
    {out, status} = run.(7, ["--repeat-until-failure", "3"])
    assert status == 0, out
  end
end
