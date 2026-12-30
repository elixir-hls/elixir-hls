defmodule EHLS.NIF.Module do
  @moduledoc """
  A whole module as a NIF: `use EHLS, on: :nif` on a module of ordinary Elixir (a `GenServer`, or the functions it
  calls) runs it as C, the CPU's machine code, as `EHLS.NIF` does for one function with a `@spec`.

      defmodule MyApp.Driver do
        use GenServer
        use EHLS, on: :nif         # on: :cpu leaves it to config :elixir_hls, cpu: :nif | :beam

        @impl true
        def handle_call({:get, k}, _from, s), do: {:reply, Map.get(s, k), s}
      end

  The Elixir stays the definition. With a runtime that has NIFs (`EHLS_RUNTIME`, `on: :nif` or `cpu: :nif`), the
  callbacks the module defines (`init/1`, `handle_call/3`, `handle_cast/2`, `handle_info/2`, `handle_continue/2`,
  `terminate/2`) and its other public
  functions become wrappers that run the module's code as the C `mix ehls.compile --target cpu` writes from it: a call
  from the BEAM enters the C there, once. Their Elixir is kept renamed (`__ehls_beam_<name>`), calling each other as
  Elixir. Without a runtime (`mix test` on the host, `on: :beam`) the module is left as written. A default argument's
  clause, a NIF's stub, `child_spec/1` and GenServer's other callbacks (`code_change/3`, ...) are not wrapped.

  **What runs in the C, and what goes back to the BEAM.** Everything the module reaches is C by default, written
  from Core Erlang: its own functions, those of the modules of the build it calls (the application's, the packages',
  elixir-hls' own), and every BIF or NIF the runtime has (arithmetic, comparisons,
  `element`, `byte_size`, the process dictionary, the package's registers ...), on Erlang terms, in the server's
  process. Only what must run in the BEAM is a **call-out**: the C stops where it is, the call runs here as Elixir,
  and the C goes on with its result. That is a function of Elixir's or OTP's own modules (on the board AtomVM's,
  not the host's), `:io.format`, a sleep, a `fn` called, and a module kept out with `use EHLS, on: :beam`. A function
  the C cannot be written for (it has a `try` of its own, a `receive`, a `fn` inside, a float) runs here as a whole;
  for a clause of a function with several, only that clause (its head is matched in the C). The build lists every
  such place (`<out>/cpu/<module>.callouts`, and one per module reached).

  **Functions with a `@spec` of EHLS's types.** One of them that the module defines or reaches, `@spec step(u8, u16) :: {u8, u16}`, is
  computed as on the FPGA, in integers as wide as the types: its C is made from what its circuit is made from, each argument and
  result cut to its type, and is much smaller than C on Erlang terms. A function of other types (`integer`, `map`) stays Elixir's, whatever
  the size of its values.

      @spec next(u8) :: u8
      def next(n), do: n + 1              # next(255): 256 in Elixir, 0 on the FPGA and in this C

      def next(n), do: n + 1 &&& 0xFF     # 0 everywhere

  `mix ehls.compile --target cpu` compares each such C with its Elixir function on values of the types, and names the first ones where a value
  leaves its type on the way: a wrap to write, a type to widen, or a state that never comes. What the module's own code gives such a function is not
  seen there (a value outside the argument's type is cut in the C) but in the application's tests, with `EHLS.TypeCheck`. A function that cannot be made so is C on terms, with Elixir's values, and
  the report says why: a list, a `u64`, a table read at an index, more than 64 values in the arguments or the result, a loop of more than 1000
  turns, a comparison's `true` or `false` as the result or a `u1` as a condition (a circuit has 1 and 0 for both), a call of a function whose
  values have several shapes, or that `@compile` inlines. A
  value that is no integer where the type has one raises `function_clause`.

  **Slices.** The C gives its place back after the slice and is called again at once: the VM runs its other
  processes in between. A run of the C takes the slice of the module it was entered at (its callback, its public
  function), across its suspensions: the module's own (`use EHLS, on: :nif, slice_ms: n`, 1 to 1000), else 2 ms.
  What the run
  reaches (a direct call of another server, a reached module) runs under that slice: a server's own slice holds for
  the calls that enter at it (from the BEAM, by message), not for a placed caller's direct call, which takes the
  caller's. A call that ends within its
  slice is never suspended, so the VM's other processes may wait that long; a suspension copies the C's frames out and
  back, so a slice shorter than the module's usual call costs time on every call. A module whose calls are bounded and
  longer than the default (a driver's transfer) declares its own.

  **A server called directly.** A placed server declared so (`use EHLS, on: :nif, direct: true`) and registered by
  the name of its module (`name: __MODULE__`) is called directly from a placed module's C: there
  `GenServer.call(Name, request, :infinity)` runs the server's `handle_call/3` itself, in the caller's process,
  without a message (a NIF's call, as a driver written in C is). The declaration is the author's: its
  `handle_call/3` is a change of the server's state, which does not need the server's own process. A process's
  operations in it act on the caller's (`self()`, a monitor, a link, a timer, the process dictionary); `{:noreply,
  s}` with `GenServer.reply/2` later, `{:continue, c}`, a timeout and `:sys.get_state/1` need the call by message.
  The build stops when the server's module shows one of them in its `handle_call/3` or the functions of its own it
  calls (`:noreply`, `:continue`, `self()`, `GenServer.reply/2`, a monitor, link, spawn_link, process flag, port,
  timer or receive). Without the declaration the call goes by message, and the build's report says so. The server's state is then held by the runtime,
  not by its process: a call takes it (a copy on the caller's heap) and keeps the state the callback gives back. One
  process at a time holds it, from the start of a call to its reply across its slices; another waits a millisecond and
  tries again. The server's process stays: for its name, its supervisor and its BEAM callers, whose requests run its
  callbacks on the same state (its own state is the atom `:ehls_store`). Only the instance registered by that name
  holds its state so; another instance of the module keeps its own. The call goes by message as before when no
  process has the name, when the state is another's (a server started again), or when the server is busy (messages
  wait for it, it is running one, or its callback waits for the state: a cast before the call from the same process
  is handled first), or when it is stopping. A `handle_call/3` that returns `{:stop, ...}` or another value ends the
  server as gen_server does (`{:"$stop", reason}`: its `terminate/2` on the held state, then its exit); one that
  raises (in its C or in a call-out) ends it as the exception would have ended its process (no `terminate/2`). The
  runtime sends that end before the caller goes on; the caller is replied or exits as `GenServer.call/3` would,
  once the server is down (an error's reason without its stack). Until then the requests its process takes get no
  reply, and their callers exit with its reason. `{:reply, r, s, timeout}` is taken as `{:reply, r, s}`. A caller
  killed in its direct call (between two slices, or in a call-out) leaves `handle_call/3` cut off halfway, its
  call-outs done (a device's registers) and its state the one before: the server then ends as a crash ends it
  (reason `:ehls_caller_down`, seen at the next call), so that its state and its device do not drift apart; its
  supervisor starts it again. The build's report lists each direct call.

  **Exceptions.** An exception in the C (a failed match, a BIF's `badarg`) is raised by the wrapper with the same
  class and reason, without a stack trace of the C. One in a call-out goes back into the C, which goes on with it
  from where it stopped, as if the C had raised it there. Without the runtime's NIF (on the host, a call at compile
  time) a wrapper runs the Elixir.
  """

  @compile {:no_warn_undefined, [:hwnif]}

  @doc false
  # the wrapper's work: the callback as the module's C, its call-outs run here (in this process)
  # (without the runtime's NIF, on the host: a call at compile time, such as a module attribute, runs the Elixir)
  def run(mod, fun, args) do
    first =
      try do
        :hwnif.server(mod, fun, args)
      catch
        # no hwnif, or its stub (hwnif.erl without the runtime's NIFs)
        :error, :undef -> :no_runtime
        :error, :undefined -> :no_runtime
      end

    case first do
      :no_runtime -> apply(mod, :"__ehls_beam_#{fun}", args)
      r -> rounds(r)
    end
  end

  @doc false
  # a direct call (a placed caller's GenServer.call on a placed server, its state held by the runtime) that ended the
  # server: its process's end sent by the C (a stop as gen_server's, or as the exception ends it), and once it is down
  # the reply given, or the caller's exit, as GenServer.call/3 would
  def direct_end(pid, outcome) do
    # (its end sent by the C before this call)
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    end

    case outcome do
      {:reply, reply} -> reply
      {:exit, e} -> exit(e)
    end
  end

  @doc false
  # a held server's state taken by another process's call: a millisecond, then the C tries again
  def held_wait do
    receive do
    after
      1 -> :ok
    end
  end

  defp rounds({:done, value}), do: value
  defp rounds({:more, cont}), do: rounds(:hwnif.server_resume(cont, :more))
  # a call-out's exception goes back into the C, which goes on with it from where it stopped (a direct call's server
  # ends as gen_server's would, a held store is released)
  defp rounds({:call, m, f, a, cont}) do
    outcome =
      try do
        {:ok, apply(m, f, a)}
      catch
        kind, reason -> {kind, reason}
      end

    case outcome do
      {:ok, value} -> rounds(:hwnif.server_resume(cont, value))
      {kind, reason} -> rounds(:hwnif.server_raise(cont, kind, reason))
    end
  end
  defp rounds({:raise, kind, reason}), do: :erlang.raise(kind, reason, [])
end
