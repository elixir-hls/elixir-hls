defmodule EHLS.SimCalls do
  @moduledoc false
  # `mix ehls.sim --calls`: calls of whole instances, run in Elixir, then given to their circuits, linked as in the SoC (priv/backend/litex/hls_sim_calls.py)

  import Bitwise

  # what stands between an instance's functions and gives the same at any speed
  @blocks ~w(hw__zip hw__turns hw__pairs hw__whole hw__again hw__choose hw__beside hw__rows hw__times hw__read hw__write hw__fork)

  def run(out, file, kernels, pipelines, sources) do
    # (one called inside another is a part of that circuit)
    inside = for p <- pipelines, %{"call" => name} <- p["stages"], into: %{}, do: {name, "#{called(p)} calls it"}
    why = Map.new(pipelines, &{called(&1), inside[called(&1)] || not_simulated(&1)}) |> chosen(pipelines)
    here(out, for({name, nil} <- why, do: name), sources)
    # (the memories are this process's: it makes the calls)
    Process.put(:"$ehls_holds_memories", true)
    {calls, _} = Code.eval_file(file)
    unless is_list(calls) and Enum.all?(calls, &match?({m, f, a} when is_atom(m) and is_atom(f) and is_list(a), &1)),
      do: Mix.raise("ehls.sim: --calls #{file}: its last value is a list of calls, each {module, name, arguments}, not #{inspect(calls, limit: 5)}")

    at = pipelines |> Enum.with_index() |> Map.new(fn {p, i} -> {called(p), {p, i}} end)

    for {m, f, _} <- calls, name = "#{inspect(m)}.#{f}" do
      cond do
        at[name] == nil -> Mix.raise("ehls.sim: --calls: there is no circuit of an instance #{name}")
        why[name] -> Mix.raise("ehls.sim: --calls: #{name} is not simulated as a whole: #{why[name]}")
        true -> :ok
      end
    end

    shared!(calls |> Enum.map(fn {m, f, _} -> elem(at["#{inspect(m)}.#{f}"], 0) end) |> Enum.uniq(), kernels, pipelines)

    # in the order of the file, for the data they share; the circuits one by one
    made = for {m, f, args} <- calls, {p, i} = at["#{inspect(m)}.#{f}"], do: {i, call(m, f, args, p, names(p, pipelines))}

    results =
      made
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {i, calls} -> write(Path.join([out, "hw", "calls_#{i}"]), Enum.at(pipelines, i), i, calls, pipelines) end)
      |> Task.async_stream(&simulate(Path.join(out, "hw"), &1), max_concurrency: max(div(System.schedulers_online(), 2), 1), timeout: :infinity)
      |> Enum.map(fn {:ok, lines} ->
        for l <- lines, do: Mix.shell().info(l)
        Enum.any?(lines, &String.contains?(&1, "errors=0 "))
      end)

    unless Enum.all?(results), do: Mix.raise("ehls.sim: an instance's circuit differs from its calls in Elixir")
    Mix.shell().info("#{length(calls)} call(s) of #{length(results)} whole instance(s) in simulation")
  end

  defp called(p), do: "#{p["module"]}.#{p["name"]}"

  defp not_simulated(%{"level" => _}), do: "its arguments are levels (it is checked without --calls)"
  defp not_simulated(%{"output" => nil}), do: "nothing comes out"
  defp not_simulated(%{"inputs" => []}), do: "nothing goes in"

  defp not_simulated(p) do
    if(p["output_shapes"] || Enum.any?(p["inputs"], & &1["shapes"]), do: "its elements are of several shapes") || Enum.find_value(p["stages"], fn
      %{"kernel" => _, "args" => args} -> Enum.find_value(args, &(is_map(&1) && (&1["pin"] || &1["from"]) && "a level goes into it"))
      %{"call" => name} -> "it calls #{name}"
      %{"agent" => name} -> "the functions of the agent #{name} take turns by when they are asked"
      %{"block" => b} when b not in @blocks -> "#{String.replace_prefix(b, "hw__", "")} depends on time or a device"
      _ -> nil
    end)
  end

  # an instance that chooses others (EHLS.Calls): as far as they are; and those, as far as it is: a circuit chooses circuits
  defp chosen(why, pipelines) do
    calls = for p <- pipelines, st <- p["stages"], c <- st["calls"] || [], do: {called(p), c["call"]}

    next =
      Map.new(why, fn {name, no} ->
        {name, no || Enum.find_value(calls, fn
          {^name, c} -> why[c] && "#{c}: #{why[c]}"
          {by, ^name} -> why[by] && "#{by} chooses it: #{why[by]}"
          _ -> nil
        end)}
      end)

    if next == why, do: why, else: chosen(next, pipelines)
  end

  # An instance with a state that two of those called use, itself or chosen, goes on in Elixir from what the calls of the other left; the circuits are
  # simulated one by one
  defp shared!(ps, kernels, pipelines) do
    # (that of a function of lists is of one list)
    state? = &(Map.has_key?(&1, "init") and kernels[&1["kernel"]]["lists"] == nil)
    used = for p <- ps, q <- uses(p, pipelines), Enum.any?(q["stages"], state?), do: {called(q), called(p)}

    for {q, [a, b | _]} <- Enum.group_by(used, &elem(&1, 0), &elem(&1, 1)),
        do: Mix.raise("ehls.sim: --calls: #{q} keeps a state between calls, and those of #{a} and #{b} both use it: give their calls in two files")
  end

  defp uses(p, pipelines), do: Enum.uniq([p | for(st <- p["stages"], c <- st["calls"] || [], q <- pipelines, called(q) == c["call"], u <- uses(q, pipelines), do: u)])

  # {the place, the name for it here} of the data an instance reads or writes, and those it chooses (one memory may have several: EHLS.MemoryArgs)
  defp names(p, pipelines) do
    found = for q <- uses(p, pipelines), %{"block" => b, "args" => [name | _], "place" => place} <- q["stages"], b in ["hw__read", "hw__write"], uniq: true, do: {place, name}
    Enum.uniq_by(found, &elem(&1, 0))
  end

  defp writes?(p, pipelines), do: Enum.any?(uses(p, pipelines), fn q -> Enum.any?(q["stages"], &(&1["block"] == "hw__write")) end)

  # the sources compiled again, those instances for this computer, and loaded instead of the circuits'
  defp here(out, names, sources) do
    # (hw is made anew by each compile)
    dir = Path.join([out, "hw", "calls_beam"])
    File.mkdir_p!(dir)
    env = [{"EHLS_CALLED_HERE", Enum.join(names, ",")}, {"EHLS_PLACEMENT", to_string(EHLS.placement(:fpga))}, {"EHLS_CPU", to_string(EHLS.cpu_code())}, {"EHLS_OUT_DIR", nil}, EHLS.Blocks.options_env()] ++ EHLS.Backend.chosen_env()
    pa = Mix.Tasks.Ehls.Compile.ebin_paths() |> String.split(":") |> Enum.flat_map(&["-pa", &1])
    sources = Enum.map(sources, &Path.expand(&1, Mix.Tasks.Ehls.Compile.caller_dir()))

    case System.cmd("elixir", pa ++ [Path.join(to_string(:code.priv_dir(:elixir_hls)), "elixirc.exs"), "-o", dir | sources], env: env, stderr_to_stdout: true) do
      {_, 0} -> :ok
      {log, _} -> Mix.raise("ehls.sim: --calls: the instances do not run on this computer:\n" <> log)
    end

    Code.delete_path(Path.join(out, "hostc"))
    Code.prepend_path(dir)

    for beam <- Path.wildcard(Path.join(dir, "*.beam")), m = beam |> Path.basename(".beam") |> String.to_atom() do
      :code.purge(m)
      :code.delete(m)
      :code.purge(m)
    end
  end

  # one call in Elixir: the values of its inputs' elements and of its result's, the data before and after
  defp call(m, f, args, p, names) do
    shown = "#{inspect(m)}.#{f}"
    # (its memories are data under names: the calls go on in them one after the other, whatever version each was given)
    args = EHLS.MemoryArgs.streams(m, f, args)
    # (the circuit's inputs are in an order of their own)
    order = for {v, _} <- m.__ehls_instances__()[f].inputs, do: to_string(v)
    if length(args) < length(order), do: Mix.raise("ehls.sim: --calls: #{shown} takes #{length(order)} inputs, not #{length(args)}")
    {streams, as_stream} = EHLS.ListArgs.streams(m.__ehls_instances__()[f], args)
    given = Map.new(Enum.zip(order, streams))
    ins = for i <- p["inputs"], do: elements(given[i["name"]], i, shown)
    before = data(names)

    result =
      case as_stream.(apply(m, f, args)) do
        ys when is_list(ys) -> ys
        other -> Mix.raise("ehls.sim: --calls: #{shown} gave #{inspect(other)}, not a list")
      end

    out = %{"lists" => m.__ehls_instances__()[f].gives_lists, "type" => p["output_type"], "name" => "the result"}
    %{in: ins, out: elements(result, out, shown), lists: out["lists"], before: before, after: data(names)}
  end

  defp data(names), do: for({_, n} <- names, do: EHLS.MemoryPlace.__bytes__(String.to_atom(n)))

  defp elements(xs, i, shown) when is_list(xs) do
    if i["lists"], do: Enum.flat_map(xs, &list(&1, i, shown)), else: Enum.map(xs, &flat/1)
  end

  defp elements(x, i, shown), do: Mix.raise("ehls.sim: --calls: #{shown}: #{i["name"]} is a list, not #{inspect(x, limit: 5)}")

  # as they go into the circuit: {x, some, last}
  defp list([], i, _), do: [List.duplicate(0, length(List.flatten(i["type"])) - 2) ++ [0, 1]]

  defp list(xs, _, _) when is_list(xs) do
    last = length(xs) - 1
    for {x, k} <- Enum.with_index(xs), do: flat(x) ++ [1, if(k == last, do: 1, else: 0)]
  end

  defp list(x, i, shown), do: Mix.raise("ehls.sim: --calls: #{shown}: an element of #{i["name"]} is a list, not #{inspect(x, limit: 5)}")

  defp flat(x) when is_tuple(x), do: x |> Tuple.to_list() |> Enum.flat_map(&flat/1)
  defp flat(x) when is_boolean(x), do: [if(x, do: 1, else: 0)]
  defp flat(x), do: [x]

  # the calls of an instance as the testbench reads them
  defp write(dir, p, i, calls, pipelines) do
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    names = p |> names(pipelines) |> Enum.map(&elem(&1, 0))
    for {_, k} <- Enum.with_index(p["inputs"]), do: hex(dir, "in#{k}.hex", Enum.flat_map(calls, &Enum.at(&1.in, k)))
    hex(dir, "out.hex", Enum.flat_map(calls, & &1.out))
    # (the same data once)
    memories = calls |> Enum.flat_map(&[&1.before, &1.after]) |> Enum.uniq()

    for {bins, m} <- Enum.with_index(memories), {bin, n} <- Enum.with_index(bins) do
      bin = bin <> :binary.copy(<<0>>, rem(16 - rem(byte_size(bin), 16), 16))
      File.write!(Path.join(dir, "data#{m}_#{n}.bin"), for(<<w::128-little <- bin>>, into: <<>>, do: <<w::128>>))
    end

    {calls_json, _} =
      Enum.map_reduce(calls, {List.duplicate(0, length(p["inputs"])), 0}, fn c, {ins, out} ->
        ins = Enum.zip_with(ins, c.in, &(&1 + length(&2)))
        out = out + length(c.out)
        {%{in: ins, out: out, before: Enum.find_index(memories, &(&1 == c.before)), after: Enum.find_index(memories, &(&1 == c.after))}, {ins, out}}
      end)

    sizes = for bins <- memories, do: Map.new(Enum.zip(names, Enum.map(bins, &byte_size/1)))

    File.write!(Path.join(dir, "calls.json"), JSON.encode!(%{
      name: "#{called(p)}", pipeline: i, calls: calls_json, order: names, memories: sizes, writes: writes?(p, pipelines), gives_lists: hd(calls).lists,
      names: Map.new(names, fn n -> {n, sizes |> Enum.map(& &1[n]) |> Enum.max()} end)
    }))

    dir
  end

  # an element a line, its first value on the right, each in 64 bits
  defp hex(dir, name, elements) do
    File.write!(Path.join(dir, name), for(e <- elements, do: [for(v <- Enum.reverse(e), do: :io_lib.format("~16.16.0b", [v &&& 0xFFFFFFFFFFFFFFFF])), "\n"]))
  end

  defp simulate(hw, dir) do
    script = Path.join(to_string(:code.priv_dir(:elixir_hls)), "backend/litex/hls_sim_calls.py")

    with {_, 0} <- System.cmd("python3", [script, hw, dir], stderr_to_stdout: true),
         files = File.read!(Path.join(dir, "files.txt")),
         {_, 0} <- System.cmd("iverilog", ["-g2012", "-s", "bench", "-o", "sim", "bench.v", "top.v" | String.split(files, "\n", trim: true)], cd: dir, stderr_to_stdout: true),
         {log, 0} <- System.cmd("vvp", ["-n", "sim"], cd: dir, stderr_to_stdout: true) do
      log |> String.split("\n") |> Enum.filter(&String.match?(&1, ~r/^(RESULT|MISMATCH|STALL)/))
    else
      {log, _} -> ["ehls.sim: --calls: #{Path.basename(dir)} was not simulated:\n" <> log]
    end
  end
end
