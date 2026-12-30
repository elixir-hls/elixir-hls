defmodule EHLS.NxBoardTest do
  # one memory for tensors
  use ExUnit.Case
  alias EHLS.NxBoard.{Backend, Memory}

  @compile {:no_warn_undefined, [NxFree, NxSpec]}

  # the instances that are made, as Elixir. (Here, where no other test runs: how they are placed is of the whole VM)
  setup_all do
    placement = System.get_env("EHLS_PLACEMENT")
    System.put_env("EHLS_PLACEMENT", "cpu")
    Code.require_file("cases/nx_board_cases.ex", __DIR__)
    System.put_env("EHLS_PLACEMENT", placement)
  end

  @nx Nx.BinaryBackend

  setup do
    :rand.seed(:exsss, {1, 2, 3})
    :ok
  end

  defp random(shape, {_, b} = type), do: Nx.from_binary(:rand.bytes(Tuple.product(shape) * div(b, 8)), type, backend: @nx) |> Nx.reshape(shape)
  defp there(t), do: Nx.backend_transfer(t, Backend)
  defp board(fun, args), do: Nx.Defn.jit_apply(fun, args, compiler: EHLS.NxBoard)
  defp cpu(fun, args), do: Nx.Defn.jit_apply(fun, args, compiler: Nx.Defn.Evaluator)
  defp all(t), do: [t] |> Nx.Defn.Composite.flatten_list() |> Enum.map(&{&1.type, &1.shape, Nx.to_flat_list(&1)})

  test "by an example of the arguments: what the defn gives, for all sizes up to those" do
    for _ <- 1..40 do
      {r, c} = {:rand.uniform(32), :rand.uniform(16)}
      args = [random({r, c}, {:s, 8}), {Nx.tensor(3, type: :s16), random({r}, {:u, 16})}, {Nx.tensor(-5, type: :s16), random({c}, {:s, 16})}]
      got = board(&NxFree.scaled/3, args)
      # (it is the circuit that gave it: it stays there)
      assert {%{data: %Backend{}}, %{data: %Backend{}}} = got
      assert all(got) == all(cpu(&NxFree.scaled/3, args))
      Nx.backend_deallocate(got)

      n = :rand.uniform(64)
      args = [random({n}, {:s, 16}), random({n}, {:s, 16})]
      got = board(&NxFree.added/2, args)
      assert all(got) == all(cpu(&NxFree.added/2, args))
      Nx.backend_deallocate(got)
    end
  end

  test "by a @spec: a result as the next one's argument, values, a type that is none of Nx's" do
    for _ <- 1..20 do
      n = :rand.uniform(32)
      {w, x} = {random({n, n}, {:s, 8}), random({n}, {:s, 16})}
      kept = there(Nx.backend_copy(w, @nx))
      {got, want} = Enum.reduce(1..4, {x, x}, fn _, {a, b} -> {board(&NxSpec.next/2, [kept, a]), cpu(&NxSpec.next/2, [w, b])} end)
      assert all(got) == all(want)

      n = :rand.uniform(64)
      args = [Nx.tensor(for(_ <- 1..n, do: :rand.uniform(4096) - 2049), type: :s16), {Nx.tensor(:rand.uniform(2000) - 1000, type: :s16), Nx.tensor(:rand.uniform(16) - 1, type: :u8)}]
      assert all(board(&NxSpec.ranged/2, args)) == all(cpu(&NxSpec.ranged/2, args))
    end
  end

  test "a tensor in the board's memory is one of Nx's" do
    x = random({6, 4}, {:s, 16})
    t = there(Nx.backend_copy(x, @nx))
    assert all(t) == all(x)
    assert all(Nx.reshape(t, {24})) == all(Nx.reshape(x, {24}))
    assert all(Nx.add(t, 1)) == all(Nx.add(x, 1))
    assert inspect(t) =~ "s16[6][4]"
    # a defn without a circuit is Nx's, with a tensor from there too
    assert all(board(&NxFree.halved/1, [t])) == all(cpu(&NxFree.halved/1, [x]))
    Nx.backend_deallocate(t)
    assert_raise ArgumentError, ~r/no longer in the board's memory/, fn -> Nx.to_binary(t) end
  end

  test "nothing stays in the memory but what is kept" do
    used = fn -> with(s <- :sys.get_state(Memory), do: {map_size(s.tensors), map_size(s.blocks), Enum.sum_by(s.free, &elem(&1, 1))}) end
    args = [random({32, 16}, {:s, 8}), {Nx.tensor(3, type: :s16), random({32}, {:u, 16})}, {Nx.tensor(-5, type: :s16), random({16}, {:s, 16})}]
    Nx.backend_deallocate(board(&NxFree.scaled/3, args))
    before = used.()
    for _ <- 1..10, do: Nx.backend_deallocate(board(&NxFree.scaled/3, args))
    assert used.() == before
  end

  test "what a circuit does not take raises" do
    [m, x] = [random({40, 16}, {:s, 8}), random({16}, {:s, 16})]
    one = Nx.tensor(1, type: :s16)
    assert_raise ArgumentError, ~r/is larger than its circuit takes, 32 x 16/, fn -> board(&NxFree.scaled/3, [m, {one, random({40}, {:u, 16})}, {one, x}]) end
    assert_raise ArgumentError, ~r/is to be of the type s8/, fn -> board(&NxSpec.next/2, [Nx.as_type(random({16, 16}, {:s, 8}), :s16), x]) end
    assert_raise ArgumentError, ~r/at most 64/, fn -> board(&NxFree.added/2, [random({65}, {:s, 16}), random({65}, {:s, 16})]) end
    assert_raise ArgumentError, ~r/known by its function's name/, fn -> Nx.Defn.compile(fn x -> Nx.add(x, 1) end, [Nx.template({8}, :s8)], compiler: EHLS.NxBoard) end
  end

  # (as mix ehls.build does: the application, then the same file for the FPGA, with the application on the code path)
  @tag :tmp_dir
  @tag timeout: 300_000
  test "a file compiled again, where its circuits are already: they are made again", %{tmp_dir: dir} do
    [app, fpga] = for d <- ~w(app fpga), do: tap(Path.join(dir, d), &File.mkdir_p!/1)

    compile = fn out, more ->
      pa = Enum.flat_map(String.split(Mix.Tasks.Ehls.Compile.ebin_paths(), ":") ++ more, &["-pa", &1])
      script = Path.join(to_string(:code.priv_dir(:elixir_hls)), "elixirc.exs")
      {log, code} = System.cmd("elixir", pa ++ [script, "-o", out, Path.join(__DIR__, "cases/nx_board_cases.ex")], env: [{"EHLS_PLACEMENT", "cpu"}], stderr_to_stdout: true)
      assert code == 0, log
      for beam <- Path.wildcard(Path.join(out, "*.beam")), do: Path.basename(beam)
    end

    made = compile.(app, [])
    assert "Elixir.NxFree.Compiled.Scaled.Circuits.beam" in made
    # (one of a @spec is its module's)
    assert "Elixir.NxSpec.Circuits.beam" in made
    assert compile.(fpga, [app]) == made
  end

  @tag :circt
  @tag :tmp_dir
  @tag timeout: 300_000
  test "the circuits that are made give what the functions give", %{tmp_dir: dir} do
    # (a process of its own: here the modules are those of the CPU)
    {out, code} = System.cmd("mix", ["ehls.sim", "--out", dir, "--vectors", "400", Path.join(__DIR__, "cases/nx_board_cases.ex")], stderr_to_stdout: true)
    assert code == 0, out
    assert out =~ "of 4 instance(s) in simulation", out
    refute out =~ ~r/MISMATCH|TIMEOUT|errors=[1-9]/, out
  end
end
