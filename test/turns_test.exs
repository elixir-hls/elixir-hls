defmodule EHLS.TurnsTest do
  # callers of one instance, one after the other (its use at the boards: test/board/lists_out.ex, together/1)
  use ExUnit.Case, async: true

  defp key, do: {:turns_test, make_ref()}

  # a process within a call of `key`, until it is told
  defp holder(key) do
    me = self()

    pid =
      spawn(fn ->
        EHLS.__in_turn__(key, 1000, fn ->
          send(me, {:in, self()})
          receive do: (:out -> :ok)
        end)
      end)

    assert_receive {:in, ^pid}
    pid
  end

  test "gives what the function gives, and goes on after an error of it" do
    k = key()
    assert EHLS.__in_turn__(k, 100, fn -> :this end) == :this
    assert_raise RuntimeError, fn -> EHLS.__in_turn__(k, 100, fn -> raise "no" end) end
    assert catch_throw(EHLS.__in_turn__(k, 100, fn -> throw(:no) end)) == :no
    assert EHLS.__in_turn__(k, 0, fn -> :again end) == :again
  end

  test "one at a time" do
    k = key()
    at = :counters.new(1, [])

    for _ <- 1..8 do
      Task.async(fn ->
        for _ <- 1..50 do
          EHLS.__in_turn__(k, 60_000, fn ->
            :counters.add(at, 1, 1)
            now = :counters.get(at, 1)
            :erlang.yield()
            :counters.sub(at, 1, 1)
            now
          end)
        end
      end)
    end
    |> Task.await_many(60_000)
    |> List.flatten()
    |> then(&assert Enum.uniq(&1) == [1])
  end

  test "another instance does not wait" do
    pid = holder(k = key())
    assert EHLS.__in_turn__(key(), 0, fn -> :there end) == :there
    assert_raise ErlangError, ~r/timeout/, fn -> EHLS.__in_turn__(k, 5, fn -> flunk("not its turn") end) end
    send(pid, :out)
    # (the one that gave up is not waited for)
    assert EHLS.__in_turn__(k, 1000, fn -> :there end) == :there
    assert EHLS.__in_turn__(k, 0, fn -> :there end) == :there
  end

  test "a process that ends within its call, or waiting for it, leaves its place" do
    pid = holder(k = key())
    waiting = spawn(fn -> EHLS.__in_turn__(k, :infinity, fn -> :ok end) end)
    Process.sleep(20)
    for p <- [waiting, pid], do: Process.exit(p, :kill)
    assert EHLS.__in_turn__(k, 1000, fn -> :there end) == :there
  end

  test "a process that calls again and again lets another in" do
    k = key()
    busy = spawn(fn -> Stream.repeatedly(fn -> EHLS.__in_turn__(k, :infinity, fn -> Process.sleep(1) end) end) |> Stream.run() end)
    for _ <- 1..10, do: assert(EHLS.__in_turn__(k, 1000, fn -> :there end) == :there)
    Process.exit(busy, :kill)
  end

  test "after f(:stop) nobody waits for a call that stands still" do
    pid = holder(k = key())
    assert EHLS.__turn_over__(k) == :ok
    other = holder(k)
    # (the one from before ends, and the turn stays the other's)
    send(pid, :out)
    Process.sleep(20)
    assert_raise ErlangError, ~r/timeout/, fn -> EHLS.__in_turn__(k, 5, fn -> flunk("not its turn") end) end
    send(other, :out)
    assert EHLS.__in_turn__(k, 1000, fn -> :there end) == :there
  end

  test "its table outlives a new version of the module: its process runs no code of EHLS" do
    EHLS.__in_turn__(key(), 100, fn -> :ok end)
    keeper = :ets.info(:ehls_turns, :owner)
    Process.sleep(20)
    refute :erlang.check_process_code(keeper, EHLS)
    assert {:timer, :sleep, 1} = Process.info(keeper, :current_function) |> elem(1)
  end
end
