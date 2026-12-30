defmodule EHLS.TypeCheck do
  @moduledoc """
  In `mix test`: finds the values that leave the types of a `@spec`, `u8` or `{u1, s16}`, where the C of a module `on: :nif`
  (`EHLS.NIF.Module`) and the FPGA cut them and the Elixir under test does not. One line in `test/test_helper.exs`:

      ExUnit.start()
      EHLS.TypeCheck.start()

  The application's functions stay as they are. While the tests run, the calls of the functions that are such C are watched, from any
  process, those within a module too. If an argument or a result was outside its type, `mix test` fails and says which:

      EHLS.TypeCheck: 1 place where a value is outside its type. ...
        MyApp.Ctrl.request/2, argument 1: 300 is outside u7 (2 times)
          first: MyApp.Ctrl.request(300, 8)
          @spec request(u7, u16) :: u32

  A value that is to go round is written so where it is made, `n + 1 &&& 0xFF`, or the type is made wider.

  What is watched: in the modules of the project and its dependencies placed `use EHLS, on: :nif` (or `on: :cpu`, where the
  configuration makes that C) and all they name, directly or through others, the functions that are C in the widths of their types.
  One that is C with Elixir's values, for a list, a `u64` or another reason in the report of `mix ehls.compile --target cpu`, cuts
  nothing and is not looked at, nor is an argument that the function does not read. `true` and `false` are no `u1` in an argument:
  this C takes integers only.

  It is not on by itself: Erlang traces a process for one tracer, so that tests which trace on their own (`:dbg`, `:erlang.trace/3`)
  need it off, and each watched call takes a few microseconds more (two messages, with the arguments and the result copied).
  """

  @doc """
  Starts watching, and has `mix test` fail at its end where a value was outside its type. After `ExUnit.start/1`.

    * `modules:` the modules to watch, instead of those found from the project's `on: :nif` ones.
  """
  def start(opts \\ []) do
    functions = watchable(opts[:modules] || modules())

    # (an umbrella's applications are tested one after the other in one VM, and ExUnit keeps what is to run after each)
    if pid = Process.whereis(__MODULE__) do
      send(pid, {:add, functions})
      trace(functions)
    else
      pid = collector(functions)
      Process.register(pid, __MODULE__)
      ExUnit.after_suite(fn _ -> finish(pid) end)
    end

    :ok
  end

  # after each run (mix test --repeat-until-failure has several)
  defp finish(pid) do
    with [_ | _] = found <- take(pid) do
      IO.puts("\n" <> report(found))

      # at the end of the VM, after what else follows the tests (--cover's report, an umbrella's next application); but these two
      # go by the tests that failed, and would take this run as good
      if Enum.any?(System.argv(), &(&1 in ["--stale", "--repeat-until-failure"])),
        do: exit({:shutdown, 1}),
        else: System.at_exit(fn _ -> exit({:shutdown, 1}) end)
    end
  end

  @doc false
  # Starts watching the modules' functions. Each found: %{mfa, place, why, args, spec, count}, from stop/1
  def watch(modules) do
    functions = watchable(modules)
    {collector(functions), functions}
  end

  @doc false
  # what was found
  def stop({pid, functions}) do
    for {mfa, _} <- functions, do: :erlang.trace_pattern(mfa, false, [:local])
    found = take(pid)
    :erlang.trace(:all, false, [:call, {:tracer, pid}])
    Process.exit(pid, :kill)
    found
  end

  defp watchable(modules) do
    functions = for m <- modules, Code.ensure_loaded?(m), f <- functions(m), into: %{}, do: f

    if functions == %{} do
      raise ArgumentError,
            "EHLS.TypeCheck: no function to watch: no module of the project is placed `use EHLS, on: :nif`, or none it names has a function that " <>
              "is C in the types of its @spec (or name them, modules: [MyApp.Ctrl]). Not with EHLS_RUNTIME set: the modules are the board's then"
    end

    functions
  end

  defp collector(functions) do
    state = %{functions: functions, open: %{}, found: %{}, held: []}
    pid = :erlang.spawn_opt(fn -> collect(state) end, priority: :high, message_queue_data: :off_heap)
    trace(functions)
    :erlang.trace(:all, true, [:call, {:tracer, pid}])
    pid
  end

  defp trace(functions) do
    for {mfa, _} <- functions, do: :erlang.trace_pattern(mfa, [{:_, [], [{:exception_trace}]}], [:local])
  end

  # what was found since the last time, all calls made until now included
  defp take(pid) do
    traced = :erlang.trace_delivered(:all)
    receive(do: ({:trace_delivered, :all, ^traced} -> :ok))
    ref = Process.monitor(pid)
    send(pid, {:take, self(), ref})

    receive do
      {^ref, found} ->
        Process.demonitor(ref, [:flush])
        found |> Map.values() |> Enum.sort_by(&{&1.mfa, &1.place})

      {:DOWN, ^ref, _, _, why} ->
        raise "EHLS.TypeCheck: the watch has ended before the tests: #{inspect(why)}"
    end
  end

  @doc false
  def report(found) do
    n = length(found)

    lines =
      for %{mfa: {m, f, a}} = x <- found do
        shown = Enum.map_join(x.args, ", ", &inspect(&1, limit: 60))
        "  #{inspect(m)}.#{f}/#{a}, #{x.place}: #{x.why}#{if x.count > 1, do: " (#{x.count} times)"}\n" <>
          "    first: #{inspect(m)}.#{f}(#{shown})\n    @spec #{x.spec}\n"
      end

    "EHLS.TypeCheck: #{n} #{if n == 1, do: "place", else: "places"} where a value is outside its type. These tests went on with it; the FPGA, and the C " <>
      "of a module on: :nif, cut it to the type and go on with another. Write the wrap (&&&, EHLS.unsigned, EHLS.signed) or a wider type:\n" <>
      Enum.join(lines)
  end

  # ---- the calls. open: those not back yet, by process, [{mfa, args}] (a function that is such C never calls itself)

  @queue 50_000

  # held: the processes made to wait, so that the messages of a test that calls faster than they are read do not fill the memory
  defp collect(st) do
    {:message_queue_len, queue} = Process.info(self(), :message_queue_len)
    st = if st.held != [] and queue < div(@queue, 10), do: %{st | held: resume(st.held)}, else: st

    receive do
      {:trace, pid, :call, {m, f, args}} ->
        st = if queue > @queue and pid not in st.held, do: %{st | held: hold(pid, st.held)}, else: st
        st |> called(pid, {m, f, length(args)}, args) |> collect()

      {:trace, pid, :return_from, mfa, y} ->
        st |> returned(pid, mfa, {:value, y}) |> collect()

      {:trace, pid, :exception_from, mfa, _} ->
        st |> returned(pid, mfa, :raised) |> collect()

      {:add, functions} ->
        collect(%{st | functions: Map.merge(st.functions, functions)})

      {:take, from, ref} ->
        send(from, {ref, st.found})
        collect(%{st | found: %{}})
    end
  end

  defp called(st, pid, mfa, args) do
    function = Map.fetch!(st.functions, mfa)

    found =
      Enum.zip(args, function.args)
      |> Enum.with_index(1)
      |> Enum.reduce(st.found, fn {{x, t}, i}, found -> note(found, function, mfa, "argument #{i}", outside(x, t), args) end)

    %{st | found: found, open: Map.update(st.open, pid, [{mfa, args}], &[{mfa, args} | &1])}
  end

  defp returned(st, pid, mfa, result) do
    case st.open do
      %{^pid => [{^mfa, args} | calls]} ->
        function = Map.fetch!(st.functions, mfa)

        found =
          case result do
            {:value, y} -> note(st.found, function, mfa, "the result", outside(y, function.ret), args)
            :raised -> st.found
          end

        %{st | found: found, open: if(calls == [], do: Map.delete(st.open, pid), else: %{st.open | pid => calls})}

      # called before the watch began
      _ ->
        st
    end
  end

  defp hold(pid, held) do
    :erlang.suspend_process(pid, [:asynchronous])
    [pid | held]
  rescue
    # (it has ended)
    ArgumentError -> held
  end

  defp resume(held) do
    for pid <- held do
      try do
        :erlang.resume_process(pid)
      rescue
        ArgumentError -> :ok
      end
    end

    []
  end

  defp note(found, _function, _mfa, _place, nil, _args), do: found

  defp note(found, function, mfa, place, why, args) do
    first = %{mfa: mfa, place: place, why: why, args: args, spec: function.spec, count: 1}
    Map.update(found, {mfa, place}, first, &%{&1 | count: &1.count + 1})
  end

  # ---- types: {bits, signed?} | {:tuple, [type]} | :any, not looked at

  # the first value outside its type, as text, or nil
  defp outside(_, :any), do: nil

  defp outside(x, {:tuple, ts}) when is_tuple(x) and tuple_size(x) == length(ts),
    do: x |> Tuple.to_list() |> Enum.zip(ts) |> Enum.find_value(fn {x, t} -> outside(x, t) end)

  defp outside(x, {n, signed?} = type) when is_integer(n) and is_integer(x),
    do: if(EHLS.wrap(x, n, signed?) != x, do: "#{x} is outside #{text(type)}")

  defp outside(x, type), do: "#{inspect(x, limit: 60)} is outside #{text(type)}"

  defp text({:tuple, ts}), do: "{#{Enum.map_join(ts, ", ", &text/1)}}"
  defp text(:any), do: "_"
  defp text({n, signed?}), do: "#{if signed?, do: "s", else: "u"}#{n}"

  # ---- the functions of a module that are typed C

  defp functions(m) do
    if function_exported?(m, :__ehls_calls__, 0) do
      for {{name, arity}, args, used, ret} <- EHLS.Compiler.typed_calls(m) do
        {read, []} = Enum.map_reduce(args, used, &read/2)
        {{m, name, arity}, %{args: read, ret: ret, spec: "#{name}(#{Enum.map_join(args, ", ", &text/1)}) :: #{text(ret)}"}}
      end
    else
      []
    end
  end

  # the type without the leaves the function does not read (used: of each leaf)
  defp read({:tuple, ts}, used) do
    {ts, used} = Enum.map_reduce(ts, used, &read/2)
    {if(Enum.all?(ts, &(&1 == :any)), do: :any, else: {:tuple, ts}), used}
  end

  defp read(t, [used? | rest]), do: {if(used?, do: t, else: :any), rest}

  # ---- the modules: those placed on: :nif, and all they name, through any module of the project and its dependencies

  defp modules do
    # (Erlang's modules too)
    known =
      for f <- Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin/*.beam")),
          f |> Path.dirname() |> Path.dirname() |> Path.basename() != "elixir_hls",
          into: %{},
          do: {f |> Path.basename(".beam") |> String.to_atom(), String.to_charlist(f)}

    placed = for {m, f} <- known, on = placed(f), into: %{}, do: {m, on}
    # (on: :beam is kept out of the C)
    known = Map.reject(known, fn {m, _} -> placed[m] == :beam end)
    reach(for({m, :nif} <- placed, do: m), known, MapSet.new())
  end

  defp placed(file) do
    with {:ok, {_, [attributes: attributes]}} <- :beam_lib.chunks(file, [:attributes]), [on] <- attributes[:ehls_on], do: on, else: (_ -> nil)
  end

  defp reach([], _known, seen), do: Enum.sort(seen)

  defp reach([m | rest], known, seen) do
    if is_map_key(known, m) and m not in seen,
      do: reach(named(known[m]) ++ rest, known, MapSet.put(seen, m)),
      else: reach(rest, known, seen)
  end

  # the atoms of a module, those in its constants (`@codecs [MyApp.Calc]`) too, which are in a table of their own
  defp named(file) do
    # (read first: :beam_lib makes an atom of a file's name where a chunk is not there, and a long path is too long for one)
    beam = File.read!(file)
    {:ok, {_, [atoms: atoms]}} = :beam_lib.chunks(beam, [:atoms])

    <<_count::32, constants::binary>> =
      case :beam_lib.chunks(beam, [~c"LitT"]) do
        # (not compressed from OTP 28 on: the size is 0 then)
        {:ok, {_, [{_, <<0::32, table::binary>>}]}} -> table
        {:ok, {_, [{_, <<_::32, table::binary>>}]}} -> :zlib.uncompress(table)
        _ -> <<0::32>>
      end

    in_constants = for <<size::32, term::binary-size(size) <- constants>>, a <- atoms_in(:erlang.binary_to_term(term)), do: a
    Enum.map(atoms, &elem(&1, 1)) ++ in_constants
  end

  defp atoms_in(a) when is_atom(a), do: [a]
  defp atoms_in(t) when is_tuple(t), do: t |> Tuple.to_list() |> atoms_in()
  defp atoms_in(m) when is_map(m), do: m |> :maps.to_list() |> atoms_in()
  defp atoms_in([h | t]), do: atoms_in(h) ++ atoms_in(t)
  # (&MyApp.Calc.next/1)
  defp atoms_in(f) when is_function(f), do: [f |> :erlang.fun_info(:module) |> elem(1)]
  defp atoms_in(_), do: []
end
