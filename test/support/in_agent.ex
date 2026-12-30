defmodule EHLS.InAgent do
  @moduledoc false
  # A test's body in an agent, where memories are made and used (EHLS.Memory). What it raises is raised in the test

  def in_agent(fun) do
    {:ok, agent} = Agent.start_link(fn -> nil end)

    result =
      Agent.get(agent, fn _ ->
        try do
          {:ok, fun.()}
        catch
          kind, reason -> {kind, reason, __STACKTRACE__}
        end
      end, :infinity)

    Agent.stop(agent)
    with {kind, reason, stack} <- result, do: :erlang.raise(kind, reason, stack), else: ({:ok, x} -> x)
  end
end
