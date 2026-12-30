defmodule EHLS.Agent do
  @moduledoc """
  One state for several lines of an instance, as Elixir's `Agent`: the functions an instance writes with this module.

  After 0.4.0 this module is to go, when Elixir's `Agent` can be written inside a circuit too.

  ```elixir
  @spec set_n(u16, u16) :: {u16, u16}
  def set_n(k, _n) do
    {k, k}
  end

  @spec inc_n(u32, u16) :: {u16, u16}
  def inc_n(_tick, n) do
    {n + 1 &&& 0xFFFF, n + 1 &&& 0xFFFF}
  end

  definstance panel do
    {:ok, n} = EHLS.Agent.start_link(0, name: MyApp.Count)
    changes(k_hw(:value)) |> EHLS.Agent.update(n, &set_n/2)
    ticks(200) |> EHLS.Agent.get_and_update(n, &inc_n/2) |> EHLS.PubSub.broadcast(:count)
  end

  EHLS.Agent.get(MyApp.Count, & &1)    # the state, from the CPU (an agent with a name)
  ```

  Placed, the agent is a register in the circuit, and its functions take it in turn, one element at a time, in the
  order the elements come (in turn among those that come at once); each sees the state the one before left. Called as
  functions, on the CPU, they are `Agent`'s, on a real agent: so the same lines can be tried in `iex` or `mix test`.

  Two things differ from `Agent`, both because the functions are in a pipe:

  - the function given to `get_and_update/3` and `update/3` takes the element as well as the state, `f(x, state)`, and
    returns `{value, next_state}`, the value itself as `Agent.get_and_update/3`'s (a function of `EHLS.Stream.transform/3` gives a list, `{[y], next_state}`);
  - `start_link/1` takes the initial value itself, written with literals, not a function giving it.

  The CPU reads the state while the instance runs when the agent has a name, `start_link(initial, name: MyApp.Count)`:
  `EHLS.Agent.get(MyApp.Count, fun)`. Without a name the circuit to read it is not made.
  """

  @doc """
  An agent starting at `initial`, as `Agent.start_link/2`: `{:ok, agent}`.

  In a `definstance`, `{:ok, n} = EHLS.Agent.start_link(initial)` names the agent `n` in the instance; with
  `name: MyApp.Count` (a module name, as an `Agent`'s name usually is) the CPU reads it with
  `EHLS.Agent.get(MyApp.Count, fun)`.
  """
  def start_link(initial, opts \\ []), do: Agent.start_link(fn -> initial end, opts)

  @doc """
  Each element through `f(x, state)`, as `Agent.get_and_update/3` does for one call: the state becomes the next state, and
  the output goes on in the pipe. The output is the value itself, `{y, s}`, one for each element.
  """
  def get_and_update(enum, agent, f) when is_function(f, 2) do
    Stream.flat_map(enum, fn x ->
      Agent.get_and_update(agent, fn s ->
        {y, s} = f.(x, s)
        {[y], s}
      end)
    end)
  end

  @doc """
  Each element through `f(x, state)`, as `Agent.update/3`: only the next state is kept. It ends a pipe; returns `:ok`.
  """
  def update(enum, agent, f) when is_function(f, 2) do
    Enum.each(enum, fn x -> Agent.update(agent, fn s -> elem(f.(x, s), 1) end) end)
  end

  @doc """
  The agent's state through `fun`, as `Agent.get/2`: an agent of an instance by the name it was given,
  `EHLS.Agent.start_link(initial, name: MyApp.Count)` (read from the instance, in the FPGA or on the CPU), or one
  `start_link/2` started as a function.
  """
  def get(agent, fun \\ & &1) do
    if is_atom(agent) and :erlang.whereis(agent) == :undefined do
      {module, instance, n} = agent.__ehls_agent__()
      fun.(apply(module, instance, [:get, n]))
    else
      Agent.get(agent, fun)
    end
  end
end
