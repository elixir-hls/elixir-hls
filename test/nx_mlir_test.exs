defmodule EHLS.NxMLIRTest do
  # use EHLS.Nx, through: :mlir. What the tools make of the defns is saved in test/mlir (support/saved_mlir.ex)
  use ExUnit.Case
  import Bitwise, only: [&&&: 2]

  EHLS.SavedMLIR.use!()
  Code.require_file("cases/nx_mlir_cases.ex", __DIR__)

  # the calculations on vectors of cases/nx_cases.ex, through MLIR as well
  Code.compile_string(
    File.read!(Path.join(__DIR__, "cases/nx_cases.ex"))
    |> String.split("\n# a vector's elements in rows")
    |> hd()
    |> String.replace("defmodule NxCalc do\n  use EHLS.Nx\n", "defmodule NxCalcMLIR do\n  use EHLS.Nx, through: :mlir\n")
  )

  alias NxCalcMLIR.Lists, as: C
  alias NxMatrix.Lists, as: M
  alias NxMatrices.Lists, as: Ms
  alias NxBlocks.Lists, as: B
  alias NxPlaces.Lists, as: P

  setup do
    :rand.seed(:exsss, {1, 2, 3})
    :ok
  end

  defp int(bits), do: :rand.uniform(2 ** bits) - 1 - 2 ** (bits - 1)
  defp uint(bits), do: :rand.uniform(2 ** bits) - 1

  # of all magnitudes, now and then all at an end of the type
  defp ints(n, bits) do
    case :rand.uniform(12) do
      1 -> List.duplicate(-(2 ** (bits - 1)), n)
      2 -> List.duplicate(2 ** (bits - 1) - 1, n)
      _ -> (fn b -> for(_ <- 1..n, do: int(b)) end).(:rand.uniform(bits))
    end
  end

  defp t(x, type), do: Nx.tensor(x, type: type)
  defp list({value, vector}), do: [Nx.to_number(value) | Nx.to_flat_list(vector)]
  defp list(vector), do: Nx.to_flat_list(vector)

  test "calculations on vectors give what the defn gives" do
    for _ <- 1..100 do
      n = :rand.uniform(64)
      {x, y, e} = {ints(n, 16), ints(n, 16), int(9)}
      assert C.scale(x, y, e) == list(NxCalcMLIR.scale(t(x, :s16), t(y, :s16), t(e, :s16)))
      assert C.both(x, y) == list(NxCalcMLIR.both(t(x, :s16), t(y, :s16)))
      {m, by} = {uint(8), uint(4)}
      assert C.norm(x, y, {e, {m, by}}) == list(NxCalcMLIR.norm(t(x, :s16), t(y, :s16), {t(e, :s16), {t(m, :u8), t(by, :u8)}}))
      {best, unit} = {int(16), uint(7)}
      assert C.mass(x, {best, unit}) == Nx.to_number(NxCalcMLIR.mass(t(x, :s16), {t(best, :s16), t(unit, :u8)}))

      {x, y, z} = {ints(n, 8), ints(n, 8), int(8)}
      assert C.all(x, y, z) == list(NxCalcMLIR.all(t(x, :s8), t(y, :s8), t(z, :s8)))
      x = ints(n, 12)
      assert C.above(x) == list(NxCalcMLIR.above(t(x, :s16)))
      assert C.ends(x) == {Enum.min(x), Enum.max(x)}
    end
  end

  # the elements as the circuit takes them, tuples of so many
  defp words(l, n), do: l |> Enum.chunk_every(n) |> Enum.map(&List.to_tuple/1)

  # the weights in blocks of `rows` rows, a word of each
  defp blocks(m, 1, lanes), do: Enum.flat_map(m, &words(&1, lanes))
  defp blocks(m, rows, lanes), do: for(g <- Enum.chunk_every(m, rows), w <- g |> Enum.map(&words(&1, lanes)) |> Enum.zip(), do: w)
  defp elements(l), do: Enum.flat_map(l, &Tuple.to_list/1)

  defp matrix(rows, columns), do: for(_ <- 1..rows, do: ints(columns, 8))

  test "the sums of a matrix by a vector, of any size up to the one given" do
    for _ <- 1..60 do
      {m, x} = with c = 32 * :rand.uniform(4), do: {matrix(:rand.uniform(64), c), ints(c, 16)}
      assert M.product_nx_sums(blocks(m, 1, 32), words(x, 32)) == list(NxMatrix.product(t(m, :s8), t(x, :s16)))
    end

    # the farthest a sum can go
    {m, x} = {List.duplicate(List.duplicate(-128, 128), 2), List.duplicate(-32_768, 128)}
    assert M.product_nx_sums(blocks(m, 1, 32), words(x, 32)) == [2 ** 29, 2 ** 29]
  end

  test "what is calculated from the sums, some rows in a clock" do
    for _ <- 1..60 do
      {r, c} = {4 * :rand.uniform(16), 8 * :rand.uniform(4)}
      {m, x, scales, e, se} = {matrix(r, c), ints(c, 16), for(_ <- 1..r, do: uint(16)), int(12), int(12)}
      want = list(NxMatrix.project(t(m, :s8), {t(se, :s16), t(scales, :u16)}, {t(e, :s16), t(x, :s16)}))
      sums = M.project_nx_sums(blocks(m, 4, 8), words(x, 8))
      assert length(sums) == div(r, 4)
      assert M.project_after(elements(sums), {se, scales}, e) == want

      {r, c} = {2 * :rand.uniform(16), 8 * :rand.uniform(4)}
      {m, x} = {matrix(r, c), ints(c, 16)}
      assert m |> blocks(2, 8) |> M.step_nx_sums(words(x, 8)) |> elements() |> M.step_after() == list(NxMatrix.step(t(m, :s8), t(x, :s16)))

      {m, x} = with c = 16 * :rand.uniform(2), do: {matrix(r, c), ints(c, 16)}
      assert m |> blocks(2, 16) |> M.total_nx_sums(words(x, 16)) |> elements() |> M.total_after() == Nx.to_number(NxMatrix.total(t(m, :s8), t(x, :s16)))
    end
  end

  # the functions one after the other, as an instance has them: each vector as if it went alone
  test "several vectors at a time by the same weights, each with its exponent" do
    across = fn l -> l |> Enum.zip() end
    # (of the results' {row, row, ..} of each vector the vector's own)
    own = fn out, v -> Enum.flat_map(out, &(&1 |> elem(v) |> Tuple.to_list())) end

    for _ <- 1..30 do
      {r, c} = {4 * :rand.uniform(16), 8 * :rand.uniform(4)}
      {m, xs, scales, es, se} = {matrix(r, c), for(_ <- 1..4, do: ints(c, 16)), for(_ <- 1..r, do: uint(16)), for(_ <- 1..4, do: int(12)), int(12)}
      s = Ms.project_after_nx_vals_0({se, List.to_tuple(es)})
      out = m |> blocks(4, 8) |> Ms.project_nx_sums(across.(Enum.map(xs, &words(&1, 8)))) |> Ms.project_after_nx_wide(words(scales, 4), s) |> Ms.project_after_nx_last(s)

      for {{x, e}, v} <- xs |> Enum.zip(es) |> Enum.with_index() do
        assert [0, 0, 0 | y] = own.(out, v)
        assert y == list(NxMatrix.project(t(m, :s8), {t(se, :s16), t(scales, :u16)}, {t(e, :s16), t(x, :s16)}))
      end

      {r, c} = {2 * :rand.uniform(16), 8 * :rand.uniform(4)}
      {m, xs} = {matrix(r, c), for(_ <- 1..3, do: ints(c, 16))}
      out = m |> blocks(2, 8) |> Ms.step_nx_sums(across.(Enum.map(xs, &words(&1, 8)))) |> Ms.step_after_nx_last()
      for {x, v} <- Enum.with_index(xs), do: assert(own.(out, v) == list(NxMatrix.step(t(m, :s8), t(x, :s16))))

      {m, xs} = with c = 16 * :rand.uniform(2), do: {matrix(r, c), for(_ <- 1..2, do: ints(c, 16))}
      out = m |> blocks(2, 16) |> Ms.total_nx_sums(across.(Enum.map(xs, &words(&1, 16)))) |> Ms.total_after_nx_reds_0() |> Ms.total_after_nx_vals_1()
      assert Tuple.to_list(out) == for(x <- xs, do: Nx.to_number(NxMatrix.total(t(m, :s8), t(x, :s16))))

      {m, xs} = with c = 32 * :rand.uniform(4), do: {matrix(r, c), for(_ <- 1..4, do: ints(c, 16))}
      assert Ms.product_nx_sums(blocks(m, 1, 32), across.(Enum.map(xs, &words(&1, 32)))) == across.(for(x <- xs, do: list(NxMatrix.product(t(m, :s8), t(x, :s16)))))
    end
  end

  test "a matrix in blocks, each with its scale" do
    for _ <- 1..60 do
      {r, b} = {4 * :rand.uniform(8), :rand.uniform(4)}
      m = for(_ <- 1..r, do: ints(8 * b, 4))
      in_blocks = m |> Enum.map(&Enum.chunk_every(&1, 8)) |> t(:s4)
      {xs, es, se, scales} = {for(_ <- 1..2, do: ints(8 * b, 16)), for(_ <- 1..2, do: int(12)), int(12), for(_ <- 1..r, do: ints(b, 16))}

      s = B.blocks_after_nx_vals_0({se, List.to_tuple(es)})
      its = for rows <- Enum.chunk_every(scales, 4), by <- Enum.zip(rows), do: by
      out = m |> blocks(4, 8) |> B.blocks_nx_scaled(its) |> B.blocks_nx_sums(Enum.zip(Enum.map(xs, &words(&1, 8)))) |> B.blocks_after_nx_last(s)

      for {{x, e}, v} <- xs |> Enum.zip(es) |> Enum.with_index() do
        assert [0, 0, 0 | y] = Enum.flat_map(out, &(&1 |> elem(v) |> Tuple.to_list()))
        assert y == list(NxBlocks.blocks(in_blocks, {t(se, :s16), t(scales, :s16)}, {t(e, :s16), t(x, :s16)}))
      end

      {scales, x} = {for(_ <- 1..r, do: for(_ <- 1..b, do: uint(16))), ints(8 * b, 16)}
      assert m |> blocks(1, 8) |> B.weighed_nx_scaled(List.flatten(scales)) |> B.weighed_nx_sums(words(x, 8)) == list(NxBlocks.weighed(in_blocks, t(scales, :u16), t(x, :s16)))
    end
  end

  test "values after a vector, the place of the largest among them" do
    for _ <- 1..100 do
      n = :rand.uniform(256)
      # (often some are equal)
      x = for y <- ints(n, 16), do: if(:rand.uniform(2) == 1, do: y, else: y &&& -4096)
      {at, sum} = NxPlaces.last(t(x, :s16))
      assert P.last(x) == {Nx.to_number(at), Nx.to_number(sum)}
      {ys, at} = NxPlaces.up(t(x, :s16), t(7, :s16))
      assert P.up(x, 7) == {Nx.to_flat_list(ys), Nx.to_number(at)}

      {a, b, at} = NxPlaces.around(t(x, :s16))
      assert P.around(x) == {Nx.to_number(a), Nx.to_number(b), Nx.to_number(at)}
      z = Enum.map(x, &(&1 &&& 65_535))
      {ys, at} = NxPlaces.square(t(z, :u16))
      assert P.square(z) == {Nx.to_flat_list(ys), Nx.to_number(at)}

      m = for _ <- 1..4, do: for(_ <- 1..64, do: Enum.random([uint(8), 255]))
      [a, b] = for _ <- 1..2, do: for(_ <- 1..64, do: Enum.random([uint(16), 65_535]))
      out = m |> blocks(2, 32) |> P.counted_nx_sums(Enum.zip(words(a, 32), words(b, 32)))

      for {x, v} <- [{a, 0}, {b, 1}], do: assert Enum.flat_map(out, &(&1 |> elem(v) |> Tuple.to_list())) == Nx.to_flat_list(NxPlaces.counted(t(m, :u8), {t(1, :s16), t(x, :u16)}))

      {r, c} = {2 * :rand.uniform(16), 16 * :rand.uniform(2)}
      {m, xs, es} = {matrix(r, c) |> Enum.flat_map(&[&1, &1]) |> Enum.take(r), for(_ <- 1..2, do: ints(c, 16)), for(_ <- 1..2, do: int(12))}
      s = P.next_after_nx_vals_0(List.to_tuple(es))
      out = m |> blocks(2, 16) |> P.next_nx_sums(Enum.zip(Enum.map(xs, &words(&1, 16)))) |> P.next_after_nx_last(s)

      for {{x, e}, v} <- xs |> Enum.zip(es) |> Enum.with_index() do
        {exp, ys, at, most} = NxPlaces.next(t(m, :s8), {t(e, :s16), t(x, :s16)})
        assert [0, y | rest] = out |> P.next_after_nx_vector() |> Enum.flat_map(&(&1 |> elem(v) |> Tuple.to_list()))
        assert {y, rest} == {Nx.to_number(exp), Nx.to_flat_list(ys)}
        assert {out |> P.next_after_nx_value_0() |> elem(v), out |> P.next_after_nx_value_1() |> elem(v)} == {Nx.to_number(at), Nx.to_number(most)}
      end
    end
  end

  test "values after a vector without elements: 0" do
    assert P.up([], 7) == {[], 0}
  end

  defp error(defn, spec, opts \\ "") do
    code = "defmodule NxMLIRError#{System.unique_integer([:positive])} do\nuse EHLS.Nx, through: :mlir#{opts}\n@spec #{spec}\n#{defn}\nend"
    assert_raise(CompileError, fn -> Code.compile_string(code) end).description
  end

  # (each of a name of its own: its MLIR is saved by it)
  @tag :tmp_dir
  test "what cannot be a circuit is a compile error that says why", %{tmp_dir: dir} do
    tuned = Path.join(dir, "tune.exs")
    File.write!(tuned, "%{{NxMLIRTaken, :f, 3} => [parallel: {1, 32}], {NxMLIRAlone, :f, 1} => [vectors: 4]}")
    wide = "Nx.dot(Nx.as_type(w, :s64), Nx.as_type(x, :s64))"
    assert error("defn no_float(x), do: Nx.as_type(x * 0.5, :s16)", "no_float(tensor(s16, {64})) :: tensor(s16, {64})") =~ "integers only"
    assert error("defn no_room(x), do: x + 1", "no_room(tensor(s8, {64})) :: tensor(s4, {64})") =~ "outside s4"
    assert error("defn no_place(x), do: Nx.reverse(x)", "no_place(tensor(s8, {64})) :: tensor(s8, {64})") =~ "in another order"
    assert error("defn no_order(x), do: Nx.dot(x, Nx.reverse(x))", "no_order(tensor(s8, {64})) :: s32") =~ "in another order"
    assert error("defn no_part(x), do: x + x[0]", "no_part(tensor(s8, {64})) :: tensor(s9, {64})") =~ "defn no_part: "
    assert error("defn x_twice(w, x), do: #{wide} + Nx.reduce_max(x)", "x_twice(tensor(s8, {32, 32}), tensor(s16, {32})) :: tensor(s40, {32})") =~ "a second time"
    assert error("defn across(w, x), do: Nx.dot(Nx.as_type(x, :s64), Nx.as_type(w, :s64))", "across(tensor(s8, {32, 32}), tensor(s16, {32})) :: tensor(s40, {32})") =~ "shapes to be compatible"
    assert error("defn two(w, x), do: #{wide} + Nx.dot(Nx.as_type(w, :s64) * 3 - 1, Nx.as_type(x, :s64))", "two(tensor(s8, {64, 32}), tensor(s16, {32})) :: tensor(s40, {64})") =~ "2 products in it"
    assert error("defn narrow(w, x), do: #{wide}", "narrow(tensor(s8, {64, 32}), tensor(s16, {32})) :: tensor(s24, {64})") =~ "a sum of 32 may be"
    assert error("defn product_narrow(w, x), do: Nx.dot(Nx.as_type(w, :s16), x)", "product_narrow(tensor(s8, {64, 32}), tensor(s16, {32})) :: tensor(s40, {64})") =~ "defn product_narrow: "

    # (blocks: the scales as they are; the place of an element in what is reduced only)
    in_blocks = "weights = Nx.as_type(w, :s64) * Nx.reshape(Nx.as_type(x, :s64), {1, Nx.axis_size(w, 1), 32})"
    types = "(tensor(s4, {64, 4, 32}), tensor(s16, {64, 4}), tensor(s16, {128})) :: tensor(s48, {64})"
    assert error("defn blocks_plus(w, by, x) do\n#{in_blocks}\nNx.sum(Nx.sum(weights, axes: [2]) + by, axes: [1])\nend", "blocks_plus#{types}") =~ "another sum in the product"
    assert error("defn blocks_twice(w, by, x) do\n#{in_blocks}\nNx.sum(Nx.sum(weights, axes: [2]) * Nx.as_type(by, :s64), axes: [1]) + Nx.sum(Nx.as_type(by, :s64), axes: [1])\nend", "blocks_twice#{types}") =~ "its loops are others"
    assert error("defn placed(x), do: x + Nx.iota({Nx.size(x)}, type: :s16)", "placed(tensor(s8, {64})) :: tensor(s16, {64})") =~ "known only in what is"
    assert error("defn sum_narrow(w, x), do: Nx.dot(Nx.as_type(w, :s32), Nx.as_type(x, :s32)) >>> 8", "sum_narrow(tensor(s8, {64, 8192}), tensor(s16, {8192})) :: tensor(s32, {64})") =~ "outside s32"

    assert error("defn anew(w, x), do: Nx.dot(Nx.as_type(Nx.as_type(w, :s8), :s64), Nx.as_type(x, :s64))", "anew(tensor(u8, {64, 32}), tensor(s16, {32})) :: tensor(s40, {64})") =~ "an argument of u8 taken as one of s8"
    round = "Nx.as_type(Nx.as_type(w, :s32) * Nx.reshape(Nx.as_type(x, :s32), {1, Nx.axis_size(w, 1), 32}), :s64)"
    assert error("defn round(w, by, x), do: Nx.sum(Nx.sum(#{round}, axes: [2]) * Nx.as_type(by, :s64), axes: [1])", "round(tensor(u16, {64, 4, 32}), tensor(s8, {64, 4}), tensor(u16, {128})) :: tensor(s60, {64})") =~ "taken as one of s32"

    # before any of the tools
    assert error("defn f(w, x), do: w", "f(tensor(s4, {64, 4, 32}), tensor(s16, {128})) :: tensor(s48, {64})") =~ "goes with the scales of its blocks"
    taken = "defmodule NxMLIRTaken do\nuse EHLS.Nx, through: :mlir, tune: #{inspect(tuned)}\n@spec f(tensor(s4, {64, 4, 48}), tensor(s16, {64, 4}), tensor(s16, {192})) :: tensor(s48, {64})\ndefn f(w, by, x), do: w\nend"
    assert_raise CompileError, ~r/are taken whole/, fn -> Code.compile_string(taken) end
    alone = "defmodule NxMLIRAlone do\nuse EHLS.Nx, through: :mlir, tune: #{inspect(tuned)}\n@spec f(tensor(s16, {64})) :: tensor(s16, {64})\ndefn f(x), do: x\nend"
    assert_raise CompileError, ~r/\[vectors: 4\] is for a matrix/, fn -> Code.compile_string(alone) end
    assert error("defn f(x), do: {x, x}", "f(tensor(s8, {4})) :: {tensor(s8), u8, tensor(s8)}") =~ "and values after it"
    assert error("defn f(w, x), do: #{wide}", "f(tensor(s8, {64, 48}), tensor(s16, {48})) :: tensor(s40, {64})") =~ "no multiple of parallel: {1, 32}"
    assert error("defn f(w, x), do: #{wide}", "f(tensor(s8, {64, 32}), tensor(s16, {16})) :: tensor(s40, {64})") =~ "one tensor(s16, {columns})"
    assert_raise CompileError, ~r/use EHLS.Nx, through: :mlir/, fn -> Code.compile_string("defmodule NxThrough do\nuse EHLS.Nx, through: :xla\nend") end
  end

  @tag :tmp_dir
  test "tune: says how many in a clock, and nothing else", %{tmp_dir: dir} do
    for given <- ["[lanes: 4]", "[parallel: 4]", "[parallel: {0, 8}]", "[vectors: 0]"] do
      file = Path.join(dir, "tune.exs")
      File.write!(file, "%{{NxTuned, :f, 2} => #{given}}")
      assert_raise ArgumentError, ~r/parallel: \{rows, products of a row\}/, fn -> Code.compile_string("defmodule NxTuned do\nuse EHLS.Nx, through: :mlir, tune: #{inspect(file)}\nend") end
    end
  end

  # (`use EHLS.Nx, saved:`, not what the tests have saved)
  defp without_the_tests_own(calculate) do
    Application.delete_env(:elixir_hls, :nx_mlir)
    calculate.()
  after
    EHLS.SavedMLIR.use!()
  end

  defp keeping(name, dir, by), do: "defmodule #{name} do\nuse EHLS.Nx, through: :mlir, saved: #{inspect(dir)}\n@spec f(tensor(s16, {64})) :: tensor(s24, {64})\ndefn f(x), do: Nx.as_type(x, :s32) * #{by}\nend"

  defp again(name, dir, by) do
    for m <- [Module.concat([name]), Module.concat([name, Lists])], do: (:code.purge(m); :code.delete(m))
    Code.compile_string(keeping(name, dir, by))
  end

  @tag :tmp_dir
  @tag :mlir
  test "saved: made once, and anew for another calculation", %{tmp_dir: dir} do
    without_the_tests_own(fn ->
      Code.compile_string(keeping("NxKept", dir, 3))
      assert [_, _] = files = Path.wildcard(dir <> "/NxKept.f_s16x*.mlir")
      texts = Enum.map(files, &File.read!/1)
      iree = System.get_env("IREE_OPT")
      System.put_env("IREE_OPT", "/none")

      try do
        again("NxKept", dir, 3)
        assert apply(NxKept.Lists, :f, [[1, -2]]) == [3, -6]
        assert Enum.map(files, &File.read!/1) == texts
        # (by an example of the arguments too)
        assert is_function(Nx.Defn.compile(Function.capture(NxKept, :f, 1), [Nx.template({64}, {:s, 16})], compiler: EHLS.NxBoard, file: "nofile"))
        assert Code.ensure_loaded?(EHLS.Nx.compiled(NxKept, :f))
        # (no tool to ask)
        assert_raise CompileError, ~r/is of another calculation/, fn -> again("NxKept", dir, 5) end
        assert_raise CompileError, ~r/there is no .*NxKeptNot/, fn -> Code.compile_string(keeping("NxKeptNot", dir, 3)) end
        # (cut off)
        File.write!(hd(files), binary_part(hd(texts), 0, 400))
        assert_raise CompileError, ~r/iree-opt.*NxKept.f_s16x/, fn -> again("NxKept", dir, 3) end
      after
        if iree, do: System.put_env("IREE_OPT", iree), else: System.delete_env("IREE_OPT")
      end

      again("NxKept", dir, 5)
      assert apply(NxKept.Lists, :f, [[1, -2]]) == [5, -10]
      assert Enum.map(files, &File.read!/1) != texts
    end)
  end

  @tag :mlir
  @tag timeout: 600_000
  test "what is saved is what the tools make" do
    made = EHLS.SavedMLIR.taken()
    assert map_size(made) > 20
    for {file, make} <- made, do: assert(EHLS.SavedMLIR.text(make) == File.read!(file), "#{file} is another now: EHLS_TEST_MLIR=write mix test test/nx_mlir_test.exs")
  end

  @tag :circt
  @tag :tmp_dir
  @tag timeout: 300_000
  test "the circuits of a matrix give what the functions give", %{tmp_dir: dir} do
    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Sim.run(["--out", dir, "--vectors", "400", Path.join(__DIR__, "cases/nx_mlir_cases.ex")]) end)
    assert out =~ "of 16 instance(s) in simulation", out
    refute out =~ ~r/MISMATCH|TIMEOUT|errors=[1-9]/, out
  end
end
