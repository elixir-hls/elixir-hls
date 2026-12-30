defmodule EHLS.GoesOnTest do
  # a stream has no borders at its calls: what is over at the end of one goes on with the next (EHLS.__goes_on__/5; at the boards:
  # test/board/lists_out.ex)
  use ExUnit.Case, async: true

  defp pipe, do: {:goes_on_test, make_ref()}

  # a call of `n` elements: {how many went in, how many are asked for}
  defp call(pipe, plan, n, opts \\ []), do: EHLS.__goes_on__(pipe, opts, plan, [{:binary.copy(<<7>>, 2 * n), 2}], fn [bin], out -> {div(byte_size(bin), 2), out} end)

  test "how many come of a stream, and how many it takes" do
    assert for(n <- 0..7, do: EHLS.come([{1, 3, 0}], n)) == [0, 0, 0, 1, 1, 1, 2, 2]
    # chunk_every(4, 1, :discard), chunk_every(2, 5, :discard)
    assert for(n <- 0..6, do: EHLS.come([{1, 1, -3}], n)) == [0, 0, 0, 0, 1, 2, 3]
    assert for(n <- 0..8, do: EHLS.come([{1, 5, 3}], n)) == [0, 0, 1, 1, 1, 1, 1, 2, 2]

    for steps <- [[], [{1, 3, 0}], [{1, 1, -3}], [{1, 5, 3}], [{2, 1, 0}, {1, 3, 0}], [{1, 2, -6}, {1, 3, 0}], [{1, 4, 0}, {3, 1, 0}, {1, 2, 0}]], m <- 1..9 do
      n = EHLS.needed(steps, m)
      assert EHLS.come(steps, n) >= m and EHLS.come(steps, n - 1) < m
    end
  end

  test "values: all goes in, and what is over counts for the next call" do
    p = pipe()
    plan = {[{1, 3, 0}], 1, false}
    assert for(n <- [5, 3, 1, 0, 2, 1], do: call(p, plan, n)) == [{5, 1}, {3, 1}, {1, 1}, {0, 0}, {2, 0}, {1, 1}]
    # (what `out:` says is asked for)
    assert call(p, plan, 2, out: 9) == {2, 9}
    assert call(p, plan, 1) == {1, 1}
  end

  test "as many as come of one long call, whatever its parts" do
    :rand.seed(:exsss, {1, 2, 3})

    for steps <- [[{1, 3, 0}], [{1, 1, -3}], [{1, 5, 3}], [{2, 1, 0}, {1, 3, 0}], [{1, 2, -6}, {1, 3, 0}]], waits? <- [false, true] do
      p = pipe()

      for _ <- 1..200, reduce: {0, 0, 0} do
        {given, went, came} ->
          n = :rand.uniform(9) - 1
          {go, out} = call(p, {steps, 1, waits?}, n)
          {given, went, came} = {given + n, went + go, came + out}
          assert came == EHLS.come(steps, given)
          assert went == if(waits?, do: EHLS.needed(steps, came), else: given)
          {given, went, came}
      end

      # (the counts do not grow for ever)
      [{_, [{n, _}]}] = :ets.lookup(:ehls_turns, {p, :over})
      assert n < 60
    end
  end

  test "an output of lists: what is over waits, in its order" do
    p = pipe()
    plan = {[{1, 3, 0}], 3, true}
    list = fn data, opts -> EHLS.__goes_on__(p, opts, plan, [{data, 1}], fn [go], out -> {go, out} end) end
    assert list.("ab", []) == {"", 0}
    assert list.("cdefg", []) == {"abcdef", 6}
    assert list.("h", out: 2) == {"gh", 2}
    # (two are in the circuit)
    assert list.("ijk", []) == {"i", 3}
    # f(:in, ..), then one element without DMA
    assert EHLS.__goes_in__(p, plan, 1, 1, "m", 1, 100, & &1) == "jkm"
    # (what that made is for f(:out, 3))
    assert list.("no", []) == {"", 0}
    assert list.("p", []) == {"nop", 3}
    # lists going in, as they are
    p = pipe()
    lists = fn data -> EHLS.__goes_on__(p, [], {[{1, 2, 0}], :lists, true}, [{data, 1}], fn [go], out -> {go, out} end) end
    assert lists.([[1], [], [2]]) == {[[1], []], {:lists, 1}}
    assert lists.([[3]]) == {[[2], [3]], {:lists, 1}}
  end

  test "two inputs: as many of each" do
    p = pipe()
    plan = {[{1, 2, 0}], 2, true}
    f = fn a, b -> EHLS.__goes_on__(p, [], plan, [{a, 1}, {b, 2}], fn go, out -> {go, out} end) end
    assert f.("abc", "AABBCC") == {["ab", "AABB"], 2}
    assert_raise ArgumentError, fn -> f.("d", "") end
    assert f.("d", "DD") == {["cd", "CCDD"], 2}
  end

  test "a call that fails leaves what was over; f(:stop) drops it" do
    p = pipe()
    plan = {[{1, 3, 0}], 3, true}
    fail = fn data, why -> EHLS.__goes_on__(p, [], plan, [{data, 1}], fn _, _ -> :erlang.error(why) end) end
    ok = fn data -> EHLS.__goes_on__(p, [], plan, [{data, 1}], fn [go], out -> {go, out} end) end
    assert ok.("a") == {"", 0}
    assert_raise ErlangError, ~r/busy/, fn -> fail.("bcd", :busy) end
    assert EHLS.__goes_in__(p, plan, 1, 1, "x", 1, nil, fn _ -> {:error, :busy} end) == {:error, :busy}
    assert ok.("bcd") == {"abc", 3}
    EHLS.__goes_anew__(p, :stop)
    # (the circuit is not asked)
    assert_raise ErlangError, ~r/stopped/, fn -> ok.("e") end
    EHLS.__goes_anew__(p, :start)
    assert ok.("f") == {"", 0}
    # (started already: the stream goes on)
    EHLS.__goes_anew__(p, :start)
    # what goes in without a call does not wait for one on its way
    assert EHLS.__goes_on__(p, [], plan, [{"gh", 1}], fn [go], _ -> {go, Task.await(Task.async(fn -> EHLS.__goes_in__(p, plan, 1, 1, "x", 1, nil, & &1) end))} end) == {"fgh", {:error, :busy}}
    assert ok.("fgh") == {"fgh", 3}
    assert ok.("i") == {"", 0}
    # one that ends while it is stopped does not bring it back
    assert_raise ErlangError, ~r/stopped/, fn -> EHLS.__goes_on__(p, [], plan, [{"jkl", 1}], fn _, _ -> EHLS.__goes_anew__(p, :stop) && :erlang.error(:stopped) end) end
    assert [{_, :stopped}] = :ets.lookup(:ehls_turns, {p, :over})
  end

  defmodule Push do
    def pack(list, layout), do: EHLS.Packing.pack(list, layout)

    def end_push(_e, _p, words) do
      n = Process.get(:room, 0)
      Process.put(:room, n - 1)
      if n > 0, do: Process.put(:words, Process.get(:words, []) ++ words)
      if n > 0, do: :ok, else: :full
    end
  end

  test "one element without DMA goes after those that wait" do
    p = pipe()
    plan = {[{1, 4, 0}], 4, true}
    assert EHLS.__goes_on__(p, [], plan, [{<<1, 2>>, 1}], fn [go], out -> {go, out} end) == {"", 0}
    push = fn x -> EHLS.__goes_in_one__(Push, p, plan, 1, 1, 0, x, 8, 1) end
    Process.put(:room, 1)
    assert push.(3) == {:error, :full}
    Process.put(:room, 9)
    assert push.(3) == :ok
    assert Process.get(:words) == [1, 2, 3]
    assert EHLS.__goes_on__(p, [], plan, [{<<4>>, 1}], fn [go], out -> {go, out} end) == {<<4>>, 4}
  end
end
