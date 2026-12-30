defmodule EHLS.PipelineTest do
  # Kernels with a state as pipelines taking an element every clock (priv/pipeline_hw.py, #296)
  use ExUnit.Case, async: true

  @moduletag :circt
  @moduletag timeout: 120_000
  @cases Path.expand("cases/pipeline_cases.ex", __DIR__)

  defp mix(task, dir, file, env \\ [], vectors \\ 600) do
    System.cmd("mix", [task, "--out", dir, "--vectors", "#{vectors}", file], env: [{"EHLS_SOC", "litex"} | env], stderr_to_stdout: true)
  end

  defp clocks(log), do: Regex.scan(~r/RESULT pipeline_cases_([a-z_]+?)__\w+: vectors=\d+ errors=0 clocks\/word=(\d+)/, log) |> Map.new(fn [_, f, n] -> {f, String.to_integer(n)} end)
  defp why(dir, kernel), do: File.read!(Path.join([dir, "hw", kernel <> ".static.log"]))

  @tag :tmp_dir
  test "an element every clock, the results of one after the other", %{tmp_dir: dir} do
    # (with the input and the output waiting at random; never; and by the state machine. The clocks hold the check's reads
    # of the memories too: enough elements to make them few)
    [{stalled, 0}, {free, 0}, {sequential, 0}] =
      [{"stalled", []}, {"free", [{"EHLS_STALLS", "0"}]}, {"sequential", [{"EHLS_STALLS", "0"}, {"EHLS_SCHEDULE", "sequential"}]}]
      |> Task.async_stream(fn {d, env} -> mix("ehls.compile", Path.join(dir, d), @cases, env, 3000) end, timeout: 100_000)
      |> Enum.map(&elem(&1, 1))

    assert map_size(clocks(stalled)) == 25
    free = clocks(free)
    sequential = clocks(sequential)

    for f <- ~w(row load_row shaped chained keep histogram moved whole two dot few) do
      assert free[f] == 1, f
      assert sequential[f] > 1, f
    end

    # the values of an element are one memory; what is written on another condition is one of its own
    memories = fn k -> Regex.scan(~r/reg \[(\d+):0\] r\d+_mem0/, File.read!(Path.join([dir, "free", "hw", "pipeline_cases_" <> k <> ".sv"])), capture: :all_but_first) |> Enum.map(&hd/1) end
    assert memories.("whole__m_m") == ["39"]
    assert memories.("two__m_m_n") == ["15", "15"]

    assert Regex.scan(~r/reg \[(\d+):0\] r0_mem0_\d/, File.read!(Path.join([dir, "free", "hw", "pipeline_cases_broad__m_m.sv"])), capture: :all_but_first) == [["511"], ["127"]]
    assert why(Path.join(dir, "free"), "pipeline_cases_broad__m_m") =~ "a pipeline of"
    # one of more words than a LUT holds asks for block RAM of Vivado too
    style = fn k -> File.read!(Path.join([dir, "free", "hw", "pipeline_cases_" <> k <> ".sv"])) =~ ~s(ram_style = "block") end
    assert style.("spread__m_m") and not style.("whole__m_m")

    # what a clock cannot hold stays an element at a time, and the log says why
    out = Path.join(dir, "free")
    assert why(out, "pipeline_cases_feedback__s") =~ "an element at a time: a next state made of the state does not fit in a clock"
    # (one in four finds its place still to be written)
    assert why(out, "pipeline_cases_weighed__m_m") =~ "a pipeline of"
    assert free["weighed"] <= sequential["weighed"]
    assert why(out, "pipeline_cases_spread__m_m") =~ "a pipeline of"
    assert why(out, "pipeline_cases_comb__m_line") =~ "a pipeline of"
  end

  test "which memories are for UltraRAM, where the device has it" do
    code = "import pipeline_hw as p; print([bool(p.ultra(*x)) for x in ((72, 4096), (32, 4096), (72, 2048), (72, 1024), (27, 4096), (16, 16384), (512, 1024), (512, 2048))])"
    {out, 0} = System.cmd("python3", ["-c", code], env: [{"PYTHONPATH", Path.expand("../priv", __DIR__)}], stderr_to_stdout: true)
    assert out == "[True, True, True, False, True, False, False, True]\n"
  end

  @tag :tmp_dir
  test "in an instance: its initial state, the CPU's reads, a stop and a start", %{tmp_dir: dir} do
    {log, code} = mix("ehls.sim", dir, @cases)
    assert code == 0, log
    for i <- ~w(rows loaded combed curved chain fed counted moves weighs spreads keeps wholes twos broads dots fews leaks stores turned twices images unevens placed curve_level), do: assert(log =~ ~r/RESULT #{i}\[0\.\.0\]: .*errors=0/, i)

    for sim <- ~w(sim_pipelined_stage.py sim_pipelined_level.py) do
      {log, code} = System.cmd("python3", ["-B", Path.expand(sim, __DIR__), Path.join(dir, "hw")], stderr_to_stdout: true)
      assert code == 0 and log =~ "PASS", log
    end
  end

  @tag :tmp_dir
  test "a device whose block RAM does not read where it writes: a memory is written later than read", %{tmp_dir: dir} do
    {log, code} = mix("ehls.compile", dir, @cases, [{"EHLS_DEVICE", "gowin_gw5a"}])
    assert code == 0, log
    assert map_size(clocks(log)) == 25
    for k <- ~w(row__m_xs_c19 comb__m_line keep__m_m), do: assert(why(dir, "pipeline_cases_" <> k) =~ "a pipeline of", k)
    assert why(dir, "pipeline_cases_shaped__s_cm321") =~ "a pipeline of"
  end

  @tag :tmp_dir
  test "a device whose DSPs add up their products: the same results, and the sums in them", %{tmp_dir: dir} do
    {log, code} = mix("ehls.compile", dir, @cases, [{"EHLS_DEVICE", "ultrascale"}])
    assert code == 0, log
    assert map_size(clocks(log)) == 25
    chains = fn k -> Regex.scan(~r/_c(\d+) = /, File.read!(Path.join([dir, "hw", "pipeline_cases_" <> k <> ".sv"])), capture: :all_but_first) |> Enum.map(&hd/1) end
    # 33 products: four times eight, and one; the sum so far is added last, so that it is there for the next element
    assert chains.("dot__s") == List.flatten(List.duplicate(~w(0 1 2 3 4 5 6 7), 4))
    assert clocks(log)["dot"] == clocks(log)["row"]
    assert why(dir, "pipeline_cases_dot__s") =~ "a pipeline of"
    assert length(chains.("few__s")) >= 2
    assert why(dir, "pipeline_cases_leaky__s") =~ "a pipeline of" and why(dir, "pipeline_cases_stored__m_m") =~ "a pipeline of"
    assert length(chains.("turns__s")) == 32 and why(dir, "pipeline_cases_turns__s") =~ "a pipeline of"
    assert chains.("twice__s") == ~w(0 1) and chains.("pixels__s") == ~w(0 1 2 3 4 5 6 7)
    assert chains.("uneven__s") == ~w(0 1)
    # of the three rows two share their multipliers, seven in a chain (the lower sum has 22 bits), and two; the third has its own
    assert chains.("sharing__s") |> Enum.sort() == Enum.sort(~w(0 1 2 3 4 5 6 7) ++ ~w(0 1 2 3 4 5 6) ++ ~w(0 1))
    assert why(dir, "pipeline_cases_sharing__s") =~ "a pipeline of"
    # (elements for the same place would wait longer for each other)
    assert why(dir, "pipeline_cases_places__m_m") =~ "sums of products in logic, in the multipliers an element for the same place"
    # products of what comes at different times are made in the same clock, the one before the sum
    assert [[_, d], [_, d]] = Regex.scan(~r/_c\d+ = .*signed\(v\d+_d(\d+)/, File.read!(Path.join([dir, "hw", "pipeline_cases_stored__m_m.sv"])))
    assert chains.("leaky__s") == ~w(0 1) and chains.("stored__m_m") == ~w(0 1)
  end

  @tag :tmp_dir
  test "an agent's function keeps its state outside: an element at a time", %{tmp_dir: dir} do
    file = Path.join(dir, "agent.ex")

    File.write!(file, """
    defmodule PipelineAgent do
      use EHLS
      @spec add({s16, s16}, s32) :: {s32, s32}
      def add({a, b}, s), do: {s, signed(s + a * b * 5, 32)}

      @spec both(stream({s16, s16}), stream({s16, s16})) :: stream(s33)
      definstance both(xs, ys) do
        {:ok, n} = EHLS.Agent.start_link(0)
        a = xs |> EHLS.Agent.get_and_update(n, &add/2)
        b = ys |> EHLS.Agent.get_and_update(n, &add/2)
        zip_with(a, b, &sum/2)
      end

      @spec sum(s32, s32) :: s33
      def sum(a, b), do: a + b
    end
    """)

    {log, code} = mix("ehls.compile", dir, file)
    assert code == 0, log
    logs = Path.wildcard(Path.join(dir, "hw/pipeline_agent_add*.static.log")) |> Enum.map_join(&File.read!/1)
    assert logs =~ "an element at a time: an agent's"
  end
end
