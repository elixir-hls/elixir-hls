defmodule Mix.Tasks.Ehls.Sim do
  @shortdoc "Checks instances in simulation against their Elixir functions"
  @moduledoc """
  Compiles like `mix ehls.compile`, which checks each kernel by itself, then checks the instances:
  consecutive stages with what is between them, from random words into the first to
  the words out of the last, in iverilog against the same stages run by Elixir, with random gaps
  between the inputs given and between the outputs taken, as in a real circuit. No board and no LiteX.

      mix ehls.sim --out build file.ex...

  An instance of levels (values in its `@spec`) is called as the CPU calls it, its result checked
  after each call that waits for it, with calls that do not wait and stops and starts in between.

  A stage starts from the initial value it was given, a level is at the value it is wired to at first (an instance of levels' `initial:`, an integer, a pin's 0). What is in a block
  (a device, `ticks`, `hold`, ...) is not simulated: an instance is checked piece by piece between
  its blocks, its CPU ends included only as the words of the first and last stage.

  ## The whole of an instance

      mix ehls.sim --out build --calls calls.exs file.ex...

  Joins, forks, lists and memories are between the pieces. With `--calls` whole instances are called too, their stages and blocks linked as in
  the FPGA. The file is Elixir: it makes the memories the instances take, and its last value is the calls, each `{module, name, arguments}`:

  ```elixir
  weights = EHLS.Memory.load(File.read!("weights.bin"), :s8)

  [
    {MyApp, :matrix, [weights, [1, 2, 3], [{0, 6}], [out: 2]]},
    {MyApp, :matrix, [weights, [4, 5, 6], [{6, 6}], [out: 2]]}
  ]
  ```

  The calls run one after the other in Elixir, each with what the ones before left (states, data written); the inputs are lists. Memories are made there without an `Agent` (`EHLS.Memory.new/2`), and each call goes on in what the ones before wrote. The circuit of each instance
  gets its calls three times, each time from the initial state: one after the other with random gaps, then all at once without gaps and with long
  ones (where the calls write data, or it changes between them: one after the other each time), the memory answering late. What comes out must be what Elixir gave, and what is written
  too. Where a circuit stands still, the links with an element that is not taken are listed. What depends on time or a device (`ticks`, `latest`, a pin, an
  instance of levels, an agent's functions), values of several shapes (`{:add, x} | :none`) and instances called inside another are not simulated in this way. Needs migen, litex and litedram for python3.

  Takes the options
  of `mix ehls.compile`; `--vectors N` is also the number of elements into each piece (default 2000).
  """
  use Mix.Task

  import Bitwise

  @switches [out: :string, with: :keep, vectors: :integer, target: :string, calls: :string]

  @impl true
  def run(args) do
    {opts, files, invalid} = OptionParser.parse(args, strict: @switches)
    calls = opts[:calls] && Path.expand(opts[:calls], Mix.Tasks.Ehls.Compile.caller_dir())
    if calls && not File.exists?(calls), do: Mix.raise("ehls.sim: --calls #{opts[:calls]}: no such file")
    # (the rest are its options, a wrong one its error)
    Mix.Tasks.Ehls.Compile.run(OptionParser.to_argv(Keyword.delete(opts, :calls)) ++ Enum.flat_map(invalid, fn {k, v} -> [k | List.wrap(v)] end) ++ files)
    out = Mix.Tasks.Ehls.Compile.out_dir(opts)
    hw = Path.join(out, "hw")
    Code.prepend_path(Path.join(out, "hostc"))
    kernels = hw |> Path.join("kernels.json") |> read() |> Map.new(&{&1["kernel"], &1})
    pipelines = hw |> Path.join("pipelines.json") |> read()
    n = opts[:vectors] || 2000
    :rand.seed(:exsss, {1, 2, 3})

    {levels, streams} = pipelines |> Enum.with_index() |> Enum.split_with(fn {p, _} -> p["level"] end)

    pieces =
      for {p, pi} <- streams, {first, last} <- pieces(p), do: {p, pi, first, last}

    # (the words one piece after the other, by the seed; then half of the cores for the simulations, one of them a core)
    written =
      for({p, pi, first, last} <- pieces, do: write(hw, kernels, p, pi, first, last, n)) ++
        for {p, pi} <- levels, do: write_level(hw, kernels[hd(p["stages"])["kernel"]], p, pi, n)

    results =
      written
      |> Task.async_stream(fn {pi, first, last} -> simulate(hw, pi, first, last) end, max_concurrency: max(div(System.schedulers_online(), 2), 1), timeout: :infinity)
      |> Enum.map(fn {:ok, lines} ->
        for l <- lines, do: Mix.shell().info(l)
        if Enum.any?(lines, &String.contains?(&1, "errors=0 ")), do: :ok, else: :failed
      end)

    for {p, _} <- streams, pieces(p) == [],
        do: Mix.shell().info("not simulated: #{p["name"]} has no function")

    if Enum.any?(results, &(&1 != :ok)), do: Mix.raise("ehls.sim: an instance differs from its Elixir functions")
    Mix.shell().info("#{length(results)} piece(s) of #{length(pipelines)} instance(s) in simulation")
    if calls, do: EHLS.SimCalls.run(out, calls, kernels, pipelines, Keyword.get_values(opts, :with) ++ files)
  end

  # An instance of levels, called as the CPU does: n calls, each waiting for its result and checking it,
  # or not waiting (the next start then comes while it computes), and now and then a stop and a start,
  # after which the result is the initial one again. Every result held is checked against the call it
  # says it is for.
  defp write_level(hw, k, p, pi, n) do
    mod = Module.concat([k["module"]])
    fun = String.to_atom(k["function"])
    lane = (1 <<< (k["lane"] || 32)) - 1
    ni = length(flat_type(k["arg"]))
    bits = for t <- flat_type(k["ret"]), do: (1 <<< String.to_integer(String.slice(t, 1..-1//1))) - 1
    cut = fn vs -> Enum.zip_with(vs, bits, &(&1 &&& &2)) end
    initial = cut.(p["level"]["initial"])

    {ins, outs} =
      Enum.reduce(1..n, {[], [initial]}, fn _, {ins, outs} ->
        case :rand.uniform(10) do
          1 ->
            {[[2] | ins], [initial | outs]}

          r ->
            xs = EHLS.Tagged.legal(for(_ <- 1..ni, do: :rand.uniform(lane + 1) - 1), k["arg"], mod) |> Enum.map(&(&1 &&& lane))
            y = cut.(flat(held!(EHLS.Definition.call(mod, fun, [element(xs, k)], k["written"] == true), k)))
            {[[if(r <= 4, do: 0, else: 1) | xs] | ins], [y | outs]}
        end
      end)

    base = Path.join(hw, "sim_#{pi}_0")
    write_hex(base <> ".in.hex", ins |> Enum.reverse() |> Enum.concat())
    write_hex(base <> ".out.hex", outs |> Enum.reverse() |> Enum.concat())
    {pi, 0, 0}
  end

  defp read(path), do: path |> File.read!() |> JSON.decode!()

  # the runs of kernel stages one after the other, each linked to the next, as {first, last} (a join is
  # a block: the pipes into it and out of it are pieces of their own)
  defp pieces(p) do
    linked = MapSet.new(for l <- p["links"], l["to"] == l["from"] + 1 and (l["port"] || 0) == 0 and (l["from_port"] || 0) == 0, do: l["from"])

    p["stages"]
    |> Enum.with_index()
    |> Enum.chunk_while([], fn {st, i}, run ->
      cond do
        not Map.has_key?(st, "kernel") -> {:cont, Enum.reverse(run), []}
        run != [] and MapSet.member?(linked, i - 1) -> {:cont, [i | run]}
        true -> {:cont, Enum.reverse(run), [i]}
      end
    end, fn run -> {:cont, Enum.reverse(run), []} end)
    |> Enum.reject(&(&1 == []))
    |> Enum.map(fn run -> {hd(run), List.last(run)} end)
  end

  # the words into the stages from `first` to `last` and what comes out in Elixir, as files for `simulate/4`
  defp write(hw, kernels, p, pi, first, last, n) do
    stages = Enum.slice(p["stages"], first..last)
    ks = Enum.map(stages, &kernels[&1["kernel"]])
    lane = fn k -> (1 <<< (k["lane"] || 32)) - 1 end
    words = for _ <- 1..(n * length(flat_type(hd(ks)["arg"]))), do: :rand.uniform(lane.(hd(ks)) + 1) - 1
    # (values of several shapes: each one of them)
    size = length(flat_type(hd(ks)["arg"]))
    words = words |> Enum.chunk_every(size) |> Enum.flat_map(&EHLS.Tagged.legal(&1, hd(ks)["arg"], Module.concat([hd(ks)["module"]]))) |> Enum.map(&(&1 &&& lane.(hd(ks))))
    # (a function of finite lists first: as lists follow each other)
    words =
      case hd(ks)["lists"] do
        nil -> words
        bounds -> words |> Enum.chunk_every(length(flat_type(hd(ks)["arg"]))) |> EHLS.FiniteList.legal(bounds, Module.concat([hd(ks)["module"]]), hd(ks)["arg"]) |> Enum.concat()
      end

    expected = Enum.zip(stages, ks) |> Enum.reduce(words, fn {st, k}, ws -> run_stage(st, k, ws) end)
    expected = Enum.map(expected, &(&1 &&& lane.(List.last(ks))))

    base = Path.join(hw, "sim_#{pi}_#{first}")
    write_hex(base <> ".in.hex", words)
    write_hex(base <> ".out.hex", expected)
    {pi, first, last}
  end

  @doc false
  # the piece against the words in its .in.hex and .out.hex: the lines of the testbench's verdict
  def simulate(hw, pi, first, last) do
    base = Path.join(hw, "sim_#{pi}_#{first}")
    tb = base <> ".tb.sv"
    priv = :code.priv_dir(:elixir_hls) |> to_string()
    args = [Path.join(priv, "gen_pipeline_tb.py"), hw] ++ Enum.map([pi, first, last], &to_string/1)
    {files, 0} = System.cmd("python3", args ++ [base <> ".in.hex", base <> ".out.hex", tb])
    sim = base <> ".vvp"
    {log, 0} = System.cmd("iverilog", ["-g2012", "-o", sim, tb | String.split(files, "\n", trim: true)], stderr_to_stdout: true)
    if log != "", do: Mix.shell().info(log)
    {log, _} = System.cmd("vvp", ["-n", sim], stderr_to_stdout: true)
    log |> String.split("\n") |> Enum.filter(&String.match?(&1, ~r/^(RESULT|MISMATCH|TIMEOUT)/))
  end

  defp write_hex(path, words) do
    File.write!(path, Enum.map(words, &[:io_lib.format("~16.16.0b", [&1]), "\n"]))
  end

  # one stage on the CPU: the words in, as elements the function takes, the words out
  defp run_stage(st, k, words) do
    mod = Module.concat([k["module"]])
    fun = String.to_atom(k["function"])
    # a level at the value its stage is wired to at first (gen_manifest.py)
    params = for {p, a} <- Enum.zip(st["args"] || k["args"], k["args"]), do: if(k["written"], do: EHLS.Definition.value([p["default"]], a["type"]), else: p["default"])
    frames = words |> Enum.chunk_every(length(flat_type(k["arg"])), length(flat_type(k["arg"])), :discard)
    frames = Enum.map(frames, &element(&1, k))

    if k["state"] == [] or k["pure"] do
      Enum.flat_map(frames, &flat(held!(EHLS.Definition.call(mod, fun, [&1 | params], k["written"] == true), k)))
    else
      {out, _} =
        Enum.flat_map_reduce(frames, initial(st, k, mod, fun), fn x, state ->
          {y, state} = EHLS.Definition.call(mod, fun, [x, state | params], k["written"] == true)
          {flat(held!(y, k)), state}
        end)

      out
    end
  end

  # the stage's initial words in the shape of the function's state; a memory starts as zeros
  defp initial(st, k, mod, fun) do
    zero = apply(mod, :"__hw_zero_#{fun}__", [])
    words = st["init"] || k["init"]
    # (a kernel EHLS made cuts its state itself)
    words = if k["written"], do: Enum.zip_with(words, k["state"], &EHLS.Definition.value([&1], &2)), else: words
    from_words = :"__hw_init_#{fun}__"

    cond do
      # a state holding tuples: as written, its values from the words, its tuples zeros
      function_exported?(mod, from_words, 1) ->
        apply(mod, from_words, [words])

      k["memories"] != [] ->
        put_elem(zero, 0, fill(elem(zero, 0), words) |> elem(0))

      true ->
        fill(zero, words) |> elem(0)
    end
  end

  defp fill(zero, words) when is_tuple(zero) do
    {items, rest} = zero |> Tuple.to_list() |> Enum.map_reduce(words, &fill/2)
    {List.to_tuple(items), rest}
  end

  defp fill(_zero, [w | rest]), do: {w, rest}

  defp flat_type(t) when is_list(t), do: Enum.flat_map(t, &flat_type/1)
  defp flat_type(t), do: [t]

  # the words as the function takes them: a `def` values of its types, a kernel EHLS made cuts them itself
  defp element(words, %{"written" => true} = k), do: EHLS.Definition.value(words, k["arg"])
  defp element(words, k), do: shape(words, k["arg"])

  # what a `def` gives is not cut to its type: outside it, it is not what the circuit gives
  defp held!(y, k) do
    y = if k["written"], do: EHLS.Definition.bits(y), else: y
    why = k["written"] && EHLS.Definition.outside(y, k["ret"])
    if why, do: Mix.raise("simulation failed: #{k["module"]}.#{k["function"]}: #{why}, which the circuit cuts: a wider type, or the wrap written (&&&, unsigned, signed)")
    y
  end

  defp shape([x], t) when not is_list(t), do: x

  defp shape(words, t) do
    {items, []} = Enum.map_reduce(t, words, fn e, ws ->
      n = length(flat_type(e))
      {shape(Enum.take(ws, n), e), Enum.drop(ws, n)}
    end)

    List.to_tuple(items)
  end

  # a list: the output list's elements, one after the other; a result is as wide as its type, here as a 64-bit word
  defp flat(ys) when is_list(ys), do: Enum.flat_map(ys, &flat/1)
  defp flat(y) when is_tuple(y), do: y |> Tuple.to_list() |> Enum.flat_map(&flat/1)
  defp flat(y), do: [y &&& 0xFFFFFFFFFFFFFFFF]
end
