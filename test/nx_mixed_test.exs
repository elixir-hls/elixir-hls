defmodule EHLS.NxMixedTest do
  # one memory for tensors
  use ExUnit.Case

  # a matrix's circuit by hand, 2 rows and 4 weights at a time: what EHLS.Nx makes of a defn through MLIR, for which the tools are not here
  defmodule Calc do
    import Nx.Defn
    def __ehls_nx__, do: %{circuits: true}

    defn project(weights, {scale_exp, scales}, {exp, xs}) do
      wide = Nx.as_type(Nx.dot(Nx.as_type(weights, :s64), Nx.as_type(xs, :s64)) * Nx.as_type(scales, :s64), :s64)
      wide = Nx.right_shift(wide, 8)
      by = Nx.max(64 - Nx.count_leading_zeros(Nx.reduce_max(Nx.abs(wide))) - 15, 0)
      y = Nx.select(by == 0, wide, Nx.right_shift(Nx.right_shift(wide, Nx.max(by - 1, 0)) + 1, 1))
      {Nx.as_type(exp + scale_exp - by, :s16), Nx.as_type(Nx.clip(y, -32_768, 32_767), :s16)}
    end
  end

  defmodule Calc.Circuits do
    @memory EHLS.NxCircuits.memory()
    def __ehls_nx_circuits__ do
      leaves = [{:matrix, {:s, 8}, {64, 32}, 2, 4}, {:value, {:s, 16}}, {:vector, {:u, 16}, 64, 2}, {:value, {:s, 16}}, {:vector, {:s, 16}, 32, 4, :across}]
      %{{:project, 3} => %{leaves: leaves, result: {:vector, true, {:s, 16}, 2}, by: 2, again: true}}
    end

    # places packed, a binary for a binary, as an instance
    def project(places, _) when is_binary(places) do
      send(EHLS.NxMixedTest, {:vectors, div(byte_size(places), 52)})
      for <<p::binary-52 <- places>>, into: <<>>, do: <<one(List.to_tuple(for <<x::little-32 <- p>>, do: x))::little-32>>
    end

    def project(places, _), do: for(p <- places, do: p |> Tuple.to_list() |> Enum.flat_map(&Tuple.to_list/1) |> List.to_tuple() |> one())

    defp one({at, next, words, se, 1, s, groups, e, 1, x, parts, to, out}) do
      columns = 4 * parts
      halves = for part <- 0..1, do: ints(at * 4 + part * next * 4, words * 4, 8) |> Enum.chunk_every(columns)
      rows = halves |> Enum.zip_with(& &1) |> Enum.concat()
      [xs, scales] = [ints(x * 8, columns, 16), ints(s * 4, 2 * groups, 16) |> Enum.map(&Integer.mod(&1, 65_536))]
      wide = for {row, k} <- Enum.zip(rows, scales), do: Bitwise.bsr(Enum.zip_reduce(row, xs, 0, &(&1 * &2 + &3)) * k, 8)
      by = max(length(Integer.digits(Enum.max(Enum.map(wide, &abs/1)), 2)) - 15, 0)
      y = for w <- wide, do: if(by == 0, do: w, else: Bitwise.bsr(Bitwise.bsr(w, by - 1) + 1, 1)) |> min(32_767)
      [a, b] = [hd(ints(e * 2, 1, 16)), hd(ints(se * 2, 1, 16))]
      :ok = EHLS.MemoryPlace.bytes_to(@memory, to * 4, for(v <- [0, a + b - by | y], into: <<>>, do: <<v::little-16>>))
      out
    end

    defp ints(at, n, bits), do: for(<<x::little-signed-size(bits) <- EHLS.MemoryPlace.bytes_at(@memory, at, div(n * bits, 8))>>, do: x)
  end

  @nx Nx.BinaryBackend
  setup do
    Process.register(self(), __MODULE__)
    :rand.seed(:exsss, {1, 2, 3})
    :ok
  end

  defp floats(shape), do: for(_ <- 1..Tuple.product(shape), into: <<>>, do: <<:rand.normal()::little-float-32>>) |> Nx.from_binary(:f32, backend: @nx) |> Nx.reshape(shape)
  defp there(t), do: Nx.backend_transfer(t, EHLS.NxBoard.Backend)
  defp opts(more \\ []), do: [compiler: EHLS.NxMixed, matrix: &Calc.project/3, cpu: Nx.Defn.Evaluator] ++ more
  defp near(a, b), do: Nx.subtract(a, b) |> Nx.abs() |> Nx.reduce_max() |> Nx.divide(Nx.reduce_max(Nx.abs(b))) |> Nx.to_number()
  defp calls(got \\ []), do: receive(do: ({:vectors, n} -> calls([n | got])), after: (0 -> Enum.reverse(got)))


  test "many vectors at once give what one after the other does, all lengths" do
    for _ <- 1..60 do
      {rows, columns, n} = {:rand.uniform(64), :rand.uniform(32), :rand.uniform(9)}
      kept = [w, se, s] = [
        there(Nx.from_binary(:rand.bytes(rows * columns), :s8, backend: @nx) |> Nx.reshape({rows, columns})),
        there(Nx.tensor(:rand.uniform(9), type: :s16, backend: @nx)), there(Nx.from_binary(:rand.bytes(2 * rows), :u16, backend: @nx))]
      {exps, xs} = {for(_ <- 1..n, into: <<>>, do: <<:rand.uniform(20)::little-16>>), :rand.bytes(2 * n * columns)}

      # twice: the second time by the places kept from the first
      for _ <- 1..2 do
        [e, y] = EHLS.NxBoard.each(&Calc.project/3, kept, [{exps, {:s, 16}, {}}, {xs, {:s, 16}, {columns}}], n)
        assert byte_size(y) == 2 * rows * n
        for i <- 0..(n - 1) do
          x = Nx.from_binary(binary_part(xs, 2 * columns * i, 2 * columns), :s16, backend: @nx)
          exp = Nx.from_binary(binary_part(exps, 2 * i, 2), :s16, backend: @nx) |> Nx.squeeze()
          [w, se, s] = for t <- [w, se, s], do: Nx.backend_copy(t, @nx)
          {want_e, want_y} = Nx.Defn.jit_apply(&Calc.project/3, [w, {se, s}, {exp, x}], compiler: Nx.Defn.Evaluator)
          assert {binary_part(e, 2 * i, 2), binary_part(y, 2 * rows * i, 2 * rows)} == {Nx.to_binary(want_e), Nx.to_binary(want_y)}
        end
      end

      Nx.backend_deallocate({w, se, s})
    end
  end

  test "a model's matrices are the circuit's, the rest is the CPU's" do
    f = Nx.Defn.jit(fn w, x -> Nx.add(Nx.dot(Nx.tanh(Nx.dot(x, w.a)), w.b), Nx.sum(Nx.dot(x, w.c))) end, opts(on: :fpga))
    w = %{a: floats({16, 24}), b: floats({24, 8}), c: floats({16, 12})}
    x = floats({2, 5, 16})
    want = Nx.add(Nx.dot(Nx.tanh(Nx.dot(x, w.a)), w.b), Nx.sum(Nx.dot(x, w.c)))
    got = f.(w, x)
    assert got.type == {:f, 32} and got.shape == {2, 5, 8}
    assert near(got, want) < 0.03
    # those of the same vectors, a and c, are one call
    assert calls() == [10, 10]

    # other weights are other weights
    w = %{w | b: floats({24, 8})}
    assert near(f.(w, x), Nx.add(Nx.dot(Nx.tanh(Nx.dot(x, w.a)), w.b), Nx.sum(Nx.dot(x, w.c)))) < 0.03
  end

  test "zeros, the smallest and the largest of the floats" do
    f = Nx.Defn.jit(fn w, x -> Nx.dot(x, w) end, opts(on: :fpga))
    w = floats({8, 6})
    assert f.(w, Nx.broadcast(Nx.tensor(0.0, backend: @nx), {3, 8})) |> Nx.to_flat_list() |> Enum.all?(&(&1 == 0))
    assert f.(Nx.multiply(w, 0), floats({3, 8})) |> Nx.to_flat_list() |> Enum.all?(&(&1 == 0))
    for k <- [1.0e-20, 1.0e-3, 1.0e4, 1.0e15] do
      x = Nx.multiply(floats({3, 8}), k)
      assert near(f.(w, x), Nx.dot(x, w)) < 0.03
    end
  end

  test "where the matrices are" do
    f = fn w, x -> Nx.dot(Nx.dot(x, w.a), w.b) end
    args = [%{a: floats({16, 24}), b: floats({24, 8})}, floats({5, 16})]
    on = fn more -> EHLS.NxMixed.where(f, args, [matrix: &Calc.project/3] ++ more) |> Enum.map(& &1.on) end
    # 5 * 16 * 24 and 5 * 24 * 8 products
    assert on.([]) == [:cpu, :cpu]
    assert on.(from: 1000) == [:fpga, :cpu]
    assert on.(on: :fpga) == [:fpga, :fpga]
    assert on.(on: :cpu, from: 0) == [:cpu, :cpu]
    assert_raise ArgumentError, ~r/:auto, :fpga or :cpu/, fn -> on.(on: :gpu) end

    # what the circuit does not take is the CPU's, and asked for it raises
    large = [%{a: floats({40, 24}), b: floats({24, 8})}, floats({5, 40})]
    assert EHLS.NxMixed.where(f, large, matrix: &Calc.project/3, from: 0) |> Enum.map(& &1.on) == [:cpu, :fpga]
    assert_raise ArgumentError, ~r/the circuit takes 64 x 32/, fn -> EHLS.NxMixed.where(f, large, matrix: &Calc.project/3, on: :fpga) end

    apply(Nx.Defn.jit(f, opts()), args)
    assert calls() == []
  end

  test "nothing stays in the memory but the weights" do
    f = Nx.Defn.jit(fn w, x -> Nx.dot(x, w) end, opts(on: :fpga))
    [w, x] = [floats({16, 24}), floats({5, 16})]
    f.(w, x)
    before = :sys.get_state(EHLS.NxBoard.Memory)
    for _ <- 1..20, do: f.(w, x)
    f.(floats({16, 24}), x)
    later = :sys.get_state(EHLS.NxBoard.Memory)
    assert {map_size(later.tensors), map_size(later.blocks), map_size(later.plans)} == {map_size(before.tensors), map_size(before.blocks), map_size(before.plans)}
  end
end
