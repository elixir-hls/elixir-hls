defmodule EHLS.LinkedTest do
  # mix ehls.sim --calls: whole instances, linked as in the SoC, against their calls in Elixir
  use ExUnit.Case

  @moduletag :tmp_dir
  @cases Path.expand("cases/linked_cases.ex", __DIR__)

  defp sim(dir, calls) do
    {out, code} = System.cmd("mix", ["ehls.sim", "--out", dir, "--vectors", "100", "--calls", calls, @cases], env: [{"EHLS_SOC", "litex"}], stderr_to_stdout: true)
    {code, out}
  end

  # the circuit of calls_<i> again, against what is written there now
  defp again(hw, dir) do
    script = Path.join(:code.priv_dir(:elixir_hls), "backend/litex/hls_sim_calls.py")
    {_, 0} = System.cmd("python3", ["-B", script, hw, dir])
    files = File.read!(Path.join(dir, "files.txt"))
    {_, 0} = System.cmd("iverilog", ["-g2012", "-s", "bench", "-o", "sim", "bench.v", "top.v" | String.split(files, "\n", trim: true)], cd: dir, stderr_to_stdout: true)
    {log, 0} = System.cmd("vvp", ["-n", "sim"], cd: dir)
    log
  end

  @tag :circt
  @tag timeout: 240_000
  test "forks and joins, lists, data read and written, instances chosen: the circuits give what Elixir gives", %{tmp_dir: dir} do
    {code, out} = sim(dir, Path.expand("cases/linked_calls.exs", __DIR__))
    assert code == 0, out
    assert out =~ "79 call(s) of 58 whole instance(s) in simulation", out
    for i <- ~w(forked matrix add add_in total_in as_two copied adds_in summed_in mixed_in kept nested twice_through gained sums odd large marked steps lists_doubled lists_heights lists_sums lists_read lists_parts lists_whole lists_whole_in streams_tops streams_under lists_made lists_tuples lists_products one_top one_heights one_made one_lifted one_lifted_top), do: assert(out =~ ~r/RESULT LinkedCases\.#{i}: calls=\d+ elements=[1-9]\d* errors=0 /, out)
    for i <- ~w(Twice.i Twice.same Twice.three Twice.lists Twice.at Zips.besides Zips.all_products Zips.nameds Zips.wholes Zips.dots Zips.dotteds Zips.all_rows Zips.scaleds Ifs.ia Ifs.ib Ifs.ic Ifs.id Ifs.ie Ifs.outside Ifs.outside2 Ifs.alone), do: assert(out =~ ~r/RESULT Linked#{i}: calls=1 elements=[1-9]\d* errors=0 /, out)

    # and it says so where they do not: a value, the data written, an element that does not come
    hw = Path.join(dir, "hw")
    pipelines = hw |> Path.join("pipelines.json") |> File.read!() |> JSON.decode!()
    calls = fn name -> Path.join(hw, "calls_#{Enum.find_index(pipelines, &(&1["name"] == name))}") end

    at = calls.("forked")
    want = Path.join(at, "out.hex")
    lines = want |> File.read!() |> String.split("\n")
    File.write!(want, lines |> List.replace_at(101, "0000000000000123") |> Enum.join("\n"))
    log = again(hw, at)
    assert log =~ "MISMATCH pass 1, element 101 of all: " and log =~ "errors=3 ", log
    File.write!(want, Enum.join(lines, "\n"))

    json = Path.join(at, "calls.json")
    spec = json |> File.read!() |> JSON.decode!()
    File.write!(json, JSON.encode!(update_in(spec, ["calls", Access.at(-1), "out"], &(&1 + 1))))
    log = again(hw, at)
    assert log =~ "STALL pass 1, call 3 of 3: 37 of its 38 elements came out" and not (log =~ "RESULT"), log

    at = calls.("add")
    bins = Path.wildcard(Path.join(at, "data*_*.bin"))
    # (what the last call left: 16 bytes a word, the last first)
    last = Enum.max_by(bins, &(&1 |> Path.basename(".bin") |> String.split("_") |> then(fn ["data" <> m, n] -> {String.to_integer(m), byte_size(File.read!(&1)) == 4000, n} end)))
    <<first::binary-size(15), b, rest::binary>> = File.read!(last)
    File.write!(last, <<first::binary, Bitwise.bxor(b, 1), rest::binary>>)
    log = again(hw, at)
    assert log =~ ~r/MISMATCH pass 1, call 2: .*LinkedCases.add.sums from byte 0 on: /, log
  end

  @tag :circt
  @tag timeout: 120_000
  test "what cannot be called so says why", %{tmp_dir: dir} do
    file = Path.join(dir, "calls.exs")
    assert {code, out} = sim(dir, file)
    assert code != 0 and out =~ "--calls #{file}: no such file", out

    File.write!(file, "[{LinkedCases, :held, [[1, 2]]}]")
    assert {code, out} = sim(dir, file)
    assert code != 0 and out =~ ~r/LinkedCases.held is not simulated as a whole: (nothing comes out|hold)/, out

    File.write!(file, "[{LinkedCases, :halves, [[1, 2]]}]")
    assert {code, out} = sim(dir, file)
    assert code != 0 and out =~ "LinkedCases.halves is not simulated as a whole: LinkedCases.shown chooses it: ", out
  end

  test "an if of tuples in memory: what it cannot give says so" do
    for {next, msg} <- [
          {"{if(x > 3, do: put_elem(a, 0, x), else: b), b}", ~r/an if gives a or b: a tuple goes on in its own place/},
          {"{if(x > 3, do: put_elem(a, 0, x), else: {1, 2, 3, 4}), b}", ~r/the next tuple is the one of the state with put_elem, or an if choosing between two such, got \{1, 2, 3, 4\}/},
          {"{put_elem(a, 0, elem(if(x > 3, do: a, else: put_elem(a, 1, x)), 1)), b}", ~r/name the tuple first/}
        ] do
      source = """
      defmodule IfOfTuples#{System.unique_integer([:positive])} do
        use EHLS
        @spec f(u8, {tuple(u8, 4), tuple(u8, 4)}) :: {[u8], {tuple(u8, 4), tuple(u8, 4)}}
        def f(x, {a, b}), do: {[elem(a, 0) + elem(b, 0) &&& 255], #{next}}
        @spec i(stream(u8)) :: stream(u8)
        definstance i(xs), on: :fpga, do: transform(xs, {block_ram({0, 0, 0, 0}), block_ram({0, 0, 0, 0})}, &f/2)
      end
      """

      assert_raise CompileError, msg, fn -> Code.compile_string(source) end
    end
  end
end
