defmodule EHLS.CallsTest do
  # flat_map(steps, fn {@add, ...} -> instance([...]) end): instances chosen by a value
  use ExUnit.Case

  @tmp Path.join(System.tmp_dir!(), "ehls_calls")

  defp with_env(env, fun) do
    old = Map.new(env, fn {k, _} -> {k, System.get_env(k)} end)
    System.put_env(env)

    try do
      fun.()
    after
      for {k, v} <- old, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end
  end

  defp source(n, on, run) do
    """
    defmodule CallsOther#{n} do
      use EHLS
      @spec sum(s16, s16) :: s17
      def sum(a, b), do: a + b
      @spec neg(s16) :: s17
      def neg(a), do: -a
      @spec add(stream(s16), stream(s16)) :: stream(s17)
      definstance add(xs, ys), on: #{on} do
        zip_with(xs, ys, &sum/2)
      end
      @spec negate(stream(s16)) :: stream(s17)
      definstance negate(xs), on: #{on} do
        map(xs, &neg/1)
      end
      @spec again(stream(s16)) :: stream(s17)
      definstance again(xs), on: #{on} do
        map(xs, &neg/1)
      end
    end

    defmodule Calls#{n} do
      use EHLS
      alias CallsOther#{n}, as: Other
      @add 0
      @negate 1
      @scale 2
      @none 3
      @spec step({u2, {s16, s16}, u8}) :: {u2, {s16, s16}, u8}
      def step(s), do: s
      @spec half(u8) :: u7
      def half(x), do: x >>> 1
      @spec scaled({s8, u7}) :: s16
      def scaled({a, by}), do: a * by
      @spec next(s17) :: s18
      def next(x), do: x + 1
      # below the one that calls it
      #{run}
      @spec scale(stream({s8, u7})) :: stream(s16)
      definstance scale(xs), on: #{on} do
        map(xs, &scaled/1)
      end
      def none, do: @none
      @spec big?(s16) :: u1
      def big?(x), do: if(x > 5, do: 1, else: 0)
      @spec some(stream(s16), stream(s16)) :: stream(s17)
      definstance some(xs, ys), on: #{on} do
        zip_with(xs, filter(ys, &big?/1), &Other.sum/2)
      end
      @spec inner(stream({u2, {s16, s16}, u8})) :: stream(s17)
      definstance inner(ss), on: #{on} do
        ss |> map(&step/1) |> flat_map(fn {@add, {x, _}, _} -> Other.again([x]); _ -> [] end)
      end
    end
    """
  end

  @run """
  @spec run(stream({u2, {s16, s16}, u8})) :: stream(s18)
  definstance run(steps) do
    steps
    |> map(&step/1)
    |> flat_map(fn
      {@add, {x, y}, _} -> Other.add([x], [y])
      {@negate, {x, _}, _} -> Other.negate([x])
      {@scale, {x, _}, by} ->
        by = half(by)
        scale([{signed(x, 8), by}])
      _ -> []
    end)
    |> map(&next/1)
  end
  """

  defp host(run, on \\ ":cpu") do
    n = System.unique_integer([:positive])
    with_env(%{"EHLS_SOC" => ""}, fn -> Code.compile_string(source(n, on, String.replace(run, "(steps) do", "(steps), on: #{on} do"))) end)
    Module.concat([:"Calls#{n}"])
  end

  defp build(run) do
    n = System.unique_integer([:positive])
    hw = Path.join(@tmp, "#{n}")
    File.rm_rf!(hw)
    with_env(%{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}, fn -> Code.compile_string(source(n, ":fpga", run)) end)
    {msg, status} = System.cmd("python3", [Path.join(to_string(:code.priv_dir(:elixir_hls)), "gen_manifest.py"), hw], stderr_to_stdout: true)
    ps = if status == 0, do: Path.join(hw, "pipelines.json") |> File.read!() |> JSON.decode!() |> Map.new(&{&1["name"], &1})
    {status, msg, ps, hw}
  end

  test "in Elixir: as Enum.flat_map, one step after the other" do
    m = host(@run)
    steps = [{0, {3, 4}, 0}, {3, {1, 1}, 1}, {1, {5, 0}, 0}, {2, {-7, 0}, 9}, {0, {-32768, -32768}, 0}]
    assert m.run(steps) == [8, -4, -27, -65535]
  end

  test "a circuit: the clauses one function, the instances wired to one block, their arguments sharing outputs of a type" do
    {0, _, ps, hw} = build(@run)
    run = ps["run"]
    [choose] = Enum.filter(run["stages"], &(&1["block"] == "hw__choose"))
    assert [%{"places" => [0, 1], "gives" => 1}, %{"places" => [0]}, %{"places" => [2, 3]}] = choose["calls"]
    assert choose["fields"] == [[17, true]]
    assert ps["add"]["wired"] == %{"in" => ["xs", "ys"], "out" => true}
    for p <- ["add", "negate", "scale"], do: assert(ps[p]["ends"] == [])
    assert Enum.map(run["ends"], & &1["name"]) == ["steps", "out"]

    calls = hw |> Path.join("kernels.json") |> File.read!() |> JSON.decode!() |> Enum.find(&(&1["function"] == "run__calls"))
    # which: three instances, none, no clause
    assert calls["ret"] == ["u3", "s16", "s16", "s8", "u7"]
  end

  test "the steps are an argument, their type in the @spec" do
    {0, _, ps, _} = build("@spec run(stream({u2, {s16, s16}, u8})) :: stream(s17)\ndefinstance run(steps) do\nsteps |> flat_map(fn {@add, {x, y}, _} -> Other.add([x], [y]) end)\nend")
    assert Enum.any?(ps["run"]["stages"], &(&1["block"] == "hw__choose"))
  end

  test "what it gives held as a level keeps its type" do
    {0, _, ps, _} = build(String.replace(@run, "|> map(&next/1)", "|> hold(:last)") |> String.replace(":: stream(s18)", ":: :ok"))
    assert %{"hold_type" => "s17"} = Enum.find(ps["run"]["stages"], &(&1["block"] == "hold"))
  end

  test "a tuple is held whole: a word for each of its values" do
    fns = "@spec parts(s17) :: {{u8, s16}, u1}\ndef parts(x), do: {{x &&& 0xFF, x >>> 1}, x &&& 1}\n"
    body = String.replace(@run, "|> map(&next/1)", "|> map(&parts/1) |> hold(:last)") |> String.replace(":: stream(s18)", ":: :ok")
    {0, _, ps, hw} = build(fns <> body)
    assert %{"hold_type" => [["u8", "s16"], "u1"], "state_words" => 3, "args" => ["last", 3]} = Enum.find(ps["run"]["stages"], &(&1["block"] == "hold"))

    erl = Path.join(hw, "hw_kernels.erl")
    {_, 0} = System.cmd("python3", ["priv/gen_hw_kernels.py", hw, erl, "hwstream"], stderr_to_stdout: true)
    assert File.read!(erl) =~ "'last') -> {0, [{8, false}, {16, true}, {1, false}], {{0, 0}, 0}};"
  end

  test "what cannot be stops the compile" do
    for {body, msg} <- [
          {"steps |> map(&step/1) |> flat_map(fn {_, {x, _}, _} -> Other.add([x]) end)", ~r/takes 2 argument\(s\), got 1/},
          {"steps |> map(&step/1) |> flat_map(fn {_, {x, y}, _} -> Other.negate([x, y]) end)", ~r/one element/},
          {"steps |> map(&step/1) |> flat_map(fn {_, {x, _}, _} -> [x] end)", ~r/ends in the call of an instance/},
          {"steps |> map(&step/1) |> flat_map(fn {_, {x, _}, _} -> Other.nope([x]) end)", ~r/is no instance of streams/},
          # (one input steady, the other not; an instance of steps, some of which give nothing)
          {"steps |> map(&step/1) |> flat_map(fn {_, {x, y}, _} -> some([x], [y]) end)", ~r/how many come out of .*some/},
          {"steps |> map(&step/1) |> flat_map(fn s -> inner([s]) end)", ~r/how many come out of .*inner/},
          {"steps |> map(&step/1) |> flat_map(&step/1)", ~r/a fn whose clauses/},
          {"steps |> map(&step/1) |> flat_map(fn _ -> run([1]) end)", ~r/it calls itself/}
        ] do
      assert_raise CompileError, msg, fn -> build("@spec run(stream({u2, {s16, s16}, u8})) :: stream(s17)\ndefinstance run(steps) do\n#{body}\nend") end
      unless Regex.source(msg) =~ ~r/itself|how many/, do: assert_raise(CompileError, msg, fn -> host("@spec run(stream({u2, {s16, s16}, u8})) :: stream(s17)\ndefinstance run(steps) do\n#{body}\nend") end)
    end
  end

  describe "the generated function" do
    @describetag :circt
    @describetag timeout: 120_000

    defp sim(run) do
      n = System.unique_integer([:positive])
      dir = Path.join(@tmp, "sim#{n}")
      File.rm_rf!(dir)
      File.mkdir_p!(dir)
      file = Path.join(dir, "calls.ex")
      File.write!(file, source(n, ":fpga", run))
      me = self()

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          send(me, {:done, try(do: Mix.Tasks.Ehls.Sim.run(["--out", dir, "--vectors", "300", file]), rescue: (e in Mix.Error -> {:stopped, e.message}))})
        end)

      receive do
        {:done, r} -> {r, out}
      end
    end

    test "equals the clauses" do
      {r, out} = sim(@run)
      refute match?({:stopped, _}, r), out
      assert out =~ ~r/RESULT \S*run__calls: .*errors=0/, out
    end

    test "a value the instance's type does not hold is found" do
      {r, out} = sim(String.replace(@run, "signed(x, 8)", "x"))
      assert {:stopped, _} = r
      assert out =~ "outside s8", out
    end
  end
end
