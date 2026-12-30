defmodule NifKdDev do
  # A server placed as C that NifKdUser's C calls directly (GenServer.call on its name, EHLS.NIF.Module): its state held
  # by the runtime. ehls_direct_test.erl runs the same requests on this file built with a runtime (the C) and without
  # one (Elixir, gen_server's messages) and host_atomvm.sh compares the two.
  use GenServer
  # its own slice (the host's shim counts 100 cycles a read at 1 a us: 50 reads a slice, against 20 by default)
  use EHLS, on: :nif, direct: true, slice_ms: 5
  import Bitwise

  # started at the first request, as the USB host's driver is
  def call(request) do
    if Process.whereis(__MODULE__) == nil do
      case GenServer.start(__MODULE__, 7, name: __MODULE__) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
      end
    end

    case GenServer.call(__MODULE__, request, :infinity) do
      :badarg -> :erlang.error(:badarg)
      reply -> reply
    end
  end

  @impl true
  def init(n), do: {:ok, %{regs: %{}, n: n, mod: NifKdTwice}}

  @impl true
  def handle_call({:wr, a, v}, _from, s) when is_integer(a) and is_integer(v),
    do: {:reply, :ok, %{s | regs: Map.put(s.regs, a, v &&& 0xFF), n: s.n + 1}}

  def handle_call({:rd, a}, _from, s), do: {:reply, Map.get(s.regs, a, 0), %{s | n: s.n + 1}}
  def handle_call(:count, _from, s), do: {:reply, s.n, s}
  # long (past several slices), through a module held in the state
  def handle_call({:spin, k}, _from, s), do: {:reply, s.mod.twice(spin(k, 0)), s}
  def handle_call({:div, x}, _from, s), do: {:reply, div(100, x), s}
  def handle_call({:throw, x}, _from, s), do: throw({:reply, {:thrown, x}, %{s | n: s.n + 100}})
  def handle_call({:stop, r}, _from, s), do: {:stop, :normal, r, s}
  def handle_call(:bad, _from, _s), do: :bad
  # an exception in a call-out (a module kept in the BEAM): the server ends as with one in its C
  def handle_call({:boom, x}, _from, s), do: {:reply, NifKdBeam.boom(x), s}
  # a reply with a timeout (gen_server arms it; not reached here)
  def handle_call(:r4, _from, s), do: {:reply, :ok4, %{s | n: s.n + 1}, 60_000}
  def handle_call(_, _from, s), do: {:reply, :badarg, s}

  @impl true
  def handle_cast({:set, n}, s), do: {:noreply, %{s | n: n}}
  def handle_cast(:cont, s), do: {:noreply, s, {:continue, :bump}}

  @impl true
  def handle_continue(:bump, s), do: {:noreply, %{s | n: s.n + 10}}

  # its state seen by an observer (the test's process, registered as :nifkd_obs)
  @impl true
  def terminate(reason, s) do
    case Process.whereis(:nifkd_obs) do
      nil -> :ok
      p -> send(p, {:terminated, reason, s.n})
    end
  end

  defp spin(0, acc), do: acc
  defp spin(k, acc), do: spin(k - 1, acc + (k &&& 7))
end

defmodule NifKdBeam do
  # kept in the BEAM: a call of it from the C is a call-out
  use EHLS, on: :beam
  def boom(x), do: :erlang.error({:boom, x})
end

defmodule NifKdTwice do
  use EHLS, on: :nif
  def twice(x), do: x * 2
end

defmodule NifKdUser do
  # A caller placed as C: its requests to NifKdDev through a module held in a term, each read deciding the next (as a
  # tuner reads its PLL), a counter in its process dictionary
  use EHLS, on: :nif
  import Bitwise

  def tune(f) do
    wr(1, f)
    wr(2, f >>> 8)
    lock(rd(1), 0)
  end

  def count, do: dev().call(:count)
  def req(r), do: dev().call(r)

  # read until the register's low bits are 0, writing a step each time (at most 20)
  defp lock(_x, 20), do: {:nolock, n()}

  defp lock(x, i) do
    if (x &&& 3) == 0 do
      {:lock, i, rd(2), n()}
    else
      wr(1, x + 1)
      lock(rd(1), i + 1)
    end
  end

  defp wr(a, v), do: tally(dev().call({:wr, a, v}))
  defp rd(a), do: tally(dev().call({:rd, a}))
  defp n, do: :erlang.get(:nifkd_n)

  defp tally(r) do
    n =
      case :erlang.get(:nifkd_n) do
        :undefined -> 0
        n -> n
      end

    :erlang.put(:nifkd_n, n + 1)
    r
  end

  # the module with NifKdDev's API: NifKdDev unless the process dictionary names another
  defp dev do
    case :erlang.get(:nifkd_dev) do
      :undefined -> NifKdDev
      m -> m
    end
  end
end
