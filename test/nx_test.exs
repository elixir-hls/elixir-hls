defmodule EHLS.NxTest do
  use ExUnit.Case

  Code.require_file("cases/nx_cases.ex", __DIR__)
  alias NxCalc.Lists, as: C

  # the same instances on the CPU
  Code.compile_string(
    File.read!(Path.join(__DIR__, "cases/nx_cases.ex"))
    |> String.split("defmodule NxCases do")
    |> List.last()
    |> then(&("defmodule NxCasesCpu do" <> &1))
    |> String.replace(~r/(definstance \w+\([^)]*\)), do: (.*)/, "\\1, on: :cpu do\n\\2\nend")
    |> String.replace(~r/(definstance \w+\([^)]*\)) do\n/, "\\1, on: :cpu do\n")
  )

  setup do
    :rand.seed(:exsss, {1, 2, 3})
    :ok
  end

  defp int(bits), do: :rand.uniform(2 ** bits) - 1 - 2 ** (bits - 1)
  # integers of up to `bits`, of all magnitudes, now and then all at an end of the type
  defp ints(n, bits) do
    case :rand.uniform(12) do
      1 -> List.duplicate(-(2 ** (bits - 1)), n)
      2 -> List.duplicate(2 ** (bits - 1) - 1, n)
      _ -> (fn b -> for(_ <- 1..n, do: int(b)) end).(:rand.uniform(bits))
    end
  end

  defp t(l, type) when is_list(l), do: Nx.tensor(l, type: type)
  defp t(x, type), do: Nx.tensor(x, type: type)
  defp list({value, vector}), do: [Nx.to_number(value) | Nx.to_flat_list(vector)]
  defp list(vector), do: Nx.to_flat_list(vector)

  defp cases(count, most, make), do: for(_ <- 1..count, do: make.(:rand.uniform(most)))

  test "each function gives what the defn gives" do
    for {x, y, e} <- cases(200, 64, &{ints(&1, 16), ints(&1, 16), int(9)}) do
      assert C.scale(x, y, e) == list(NxCalc.scale(t(x, :s16), t(y, :s16), t(e, :s16)))
      assert C.both(x, y) == list(NxCalc.both(t(x, :s16), t(y, :s16)))
      {m, by} = {:rand.uniform(256) - 1, :rand.uniform(16) - 1}
      assert C.norm(x, y, {e, {m, by}}) == list(NxCalc.norm(t(x, :s16), t(y, :s16), {t(e, :s16), {t(m, :u8), t(by, :u8)}}))
      {best, unit} = {int(16), :rand.uniform(128) - 1}
      assert C.mass(x, {best, unit}) == Nx.to_number(NxCalc.mass(t(x, :s16), {t(best, :s16), t(unit, :u8)}))
    end

    for {x, y, z} <- cases(200, 64, &{ints(&1, 8), ints(&1, 8), int(8)}) do
      assert C.all(x, y, z) == list(NxCalc.all(t(x, :s8), t(y, :s8), t(z, :s8)))
      x = ints(length(x), 12)
      assert C.above(x) == list(NxCalc.above(t(x, :s16)))
      assert C.ends(x) == {Enum.min(x), Enum.max(x)}
    end
  end

  test "the instances give the functions' results" do
    m = NxCasesCpu
    {xs, ys, es, vs} = {for(_ <- 1..50, do: ints(9, 16)), for(_ <- 1..50, do: ints(9, 16)), for(_ <- 1..50, do: int(9)), for(_ <- 1..50, do: {int(9), {int(8) + 128, int(4) + 8}})}
    assert apply(m, :scales, [xs, ys, es]) == Enum.concat(Enum.zip_with([xs, ys, es], fn [x, y, e] -> C.scale(x, y, e) end))
    assert apply(m, :boths, [xs, ys]) == Enum.concat(Enum.zip_with(xs, ys, &C.both/2))
    small = for x <- xs, do: Enum.map(x, &Bitwise.bsr(&1, 8))
    assert apply(m, :alls, [small, Enum.reverse(small), Enum.map(small, &hd/1)]) == Enum.concat(Enum.zip_with([small, Enum.reverse(small), Enum.map(small, &hd/1)], fn [x, y, z] -> C.all(x, y, z) end))
    scales = for x <- xs, do: {Enum.max(x), 100}
    assert apply(m, :masses, [xs, scales]) == Enum.zip_with(xs, scales, &C.mass/2)
    twelve = for x <- xs, do: Enum.map(x, &Bitwise.bsr(&1, 4))
    assert apply(m, :range, [twelve]) == Enum.map(twelve, &C.ends/1)

    # those that go through a list more than once read it as often
    data = EHLS.Memory.load(EHLS.pack(Enum.concat(xs), :s16), :s16)
    places = for i <- 0..49, do: {i * 9, 9}
    assert apply(m, :norms, [data, places, ys, vs]) == Enum.concat(Enum.zip_with([xs, ys, vs], fn [x, y, v] -> C.norm(x, y, v) end))
    assert places("xs |> map(&NxCalc.above/1) |> concat()", "list(s12)") =~ "goes through its argument 1 2 times"
  end

  # what the compile of a definstance of `xs` says
  defp places(chain, type \\ "list(s16)") do
    n = System.unique_integer([:positive])
    assert_raise(CompileError, fn -> Code.compile_string("defmodule NxPlaces#{n} do\nuse EHLS\n@spec a(stream(#{type})) :: stream(s16)\ndefinstance a(xs), do: #{chain}\nend") end).description
  end

  defp calc(code), do: Code.compile_string("defmodule NxErrorCalc#{System.unique_integer([:positive])} do\nuse EHLS.Nx\n#{code}\nend")
  defp error(defn, spec), do: assert_raise(CompileError, fn -> calc("@spec #{spec}\n#{defn}") end).description

  test "what cannot be a circuit is a compile error that says why" do
    assert error("defn f(x), do: x * x", "f(tensor(s8)) :: tensor(s16)") =~ "Nx.multiply may be 0 to 16384, outside s8"
    assert error("defn f(x), do: Nx.dot(x, x)", "f(tensor(s8, {100})) :: s32") =~ "outside s8"
    # a number beyond the type Nx takes one for: -1 without a word
    assert error("defn f(x), do: Nx.min(Nx.as_type(x, :s64), 0xFFFFFFFF)", "f(tensor(s40)) :: tensor(s40)") =~ "Nx.s64(4294967295)"
    assert error("defn f(x), do: x / 2", "f(tensor(s8)) :: tensor(s8)") =~ "integers only"
    assert error("defn f(x), do: Nx.quotient(x, 3)", "f(tensor(s8)) :: tensor(s8)") =~ "Nx.quotient cannot be a circuit"
    assert error("defn f(x), do: x + Nx.size(x)", "f(tensor(s32)) :: tensor(s34)") =~ ~r/depends on how long|outside s32/
    assert error("defn f(x), do: Nx.as_type(x, :s32) + Nx.size(x)", "f(tensor(s8)) :: tensor(s16)") =~ "depends on how long the vectors are"
    assert error("defn f(x), do: Nx.sum(x)", "f(tensor(s8)) :: s32") =~ "tensor(t, {n})"
    assert error("defn f(x, i), do: x + Nx.take(Nx.tensor([1, 2, 3]), i)", "f(tensor(s8), u2) :: tensor(s32)") =~ "Nx.clip(i, 0, 2)"
    assert error("defn f(x, by), do: x >>> by", "f(tensor(s8), s8) :: tensor(s8)") =~ "shifts by -128 to 127"
    assert error("defn f(x, k) do\nif k > 0, do: x, else: -x\nend", "f(tensor(s8), s4) :: tensor(s8)") =~ "Nx.select(condition, a, b)"
    assert error("defn f(x) do\n{_, y} = while {i = 0, y = x}, i < 3, do: {i + 1, y}\ny\nend", "f(tensor(s8)) :: tensor(s8)") =~ "unroll: true"
    assert error("defn f(x), do: x", "f(tensor(f32)) :: tensor(f32)") =~ "f32 is no type here"
    assert error("defn f(x), do: Nx.reverse(x)", "f(tensor(s8)) :: tensor(s8)") =~ "Nx.reverse"
    assert error("defn f(x), do: Nx.outer(x, x)", "f(tensor(s8)) :: tensor(s8)") =~ "vectors and single values only"
    assert error("defn f(x, _y), do: x", "f(tensor(s8), s8) :: tensor(s8)") =~ "its argument 2, s8, has no part"
    assert error("defn f(x, y), do: x + y", "f(s8, s8) :: tensor(s8)") =~ "none of its arguments is a vector"
    assert error("defn f(x, y, z), do: x + y + z", "f(tensor(s8), s8, s8) :: s8") =~ "make a tuple"
    assert error("defn f(x), do: x", "f(tensor(s8)) :: tensor(s4)") =~ "outside s4"
    assert error("defn f(x), do: Nx.sum(x)", "f(tensor(s8, {9})) :: tensor(s32)") =~ "a vector"
    assert error("defn f(x), do: x", "f(tensor(float)) :: tensor(s4)") =~ "float is no type"
    assert error("defn f(x, y, z), do: Nx.as_type(x, :s32) + y + z", "f(tensor(s8), tensor(s8), tensor(s8)) :: tensor(s10)") =~ "takes two"
    assert error("defn f(x), do: {Nx.reduce_max(Nx.as_type(x, :s32) + 1), Nx.as_type(x, :s32) + 1}", "f(tensor(s8)) :: {s9, tensor(s9)}") =~ "how many at most"
  end

  test "in rows of a vector's elements" do
    t = &Nx.tensor(&1, type: :s16)

    for _ <- 1..30 do
      n = 8 * Enum.random(1..8)
      [x, y] = for _ <- 1..2, do: for(_ <- 1..n, do: Enum.random(-32768..32767))
      for f <- [:swap, :signs, :stacked, :eight], do: assert(apply(NxRows.Lists, f, [x]) == Nx.to_flat_list(apply(NxRows, f, [t.(x)])))
      for f <- [:strided, :dots], do: assert(apply(NxRows.Lists, f, [x, y]) == Nx.to_flat_list(apply(NxRows, f, [t.(x), t.(y)])))
      for f <- [:power, :columns], do: assert(Tuple.to_list(apply(NxRows.Lists, f, [x])) == NxRows |> apply(f, [t.(x)]) |> Tuple.to_list() |> Enum.map(&Nx.to_number/1))
      m = Enum.random(-128..127)
      assert NxRows.Lists.norm(x, m) == Nx.to_flat_list(NxRows.norm(t.(x), Nx.tensor(m, type: :s8)))
    end

    assert NxRows.Lists.swap([1, 2, 3, 4]) == [2, 1, 4, 3]
    spec = "f(tensor(s16, {64})) :: tensor(s16, {64})"
    # (each would put elements into other rows)
    assert error("defn f(x), do: x |> Nx.reshape({2, :auto}) |> Nx.flatten()", spec) =~ "of {n} it makes {2, n / 2}"
    assert error("defn f(x), do: x |> Nx.reshape({:auto, 2}) |> Nx.transpose() |> Nx.flatten()", spec) =~ "of {2, n / 2} it makes {n}"
    assert error("defn f(x), do: Nx.concatenate([x[0..-2//2], x[1..-1//2]])", spec) =~ "one after the other"
    assert error("defn f(x), do: x[0..3]", spec) =~ "takes a part of a vector"
    assert error("defn f(x), do: x[0]", spec) =~ "takes a part of a vector"
    assert error("defn f(x), do: x[0..-2//2]", spec) =~ "{n / 2}"
    assert error("defn f(x), do: Nx.flatten(Nx.reshape(x, {:auto, 2})) + Nx.flatten(Nx.reshape(x, {:auto, 4}))", spec) =~ "{n / 4, 4}"
    assert error("defn f(x), do: x |> Nx.reshape({:auto, 2}) |> Nx.flatten()", "f(tensor(s16, {63})) :: tensor(s16, {63})") =~ "no multiple"
  end

  test "what is alike but of two types is calculated for each" do
    [{m, _} | _] = calc("@spec f(tensor(s16)) :: tensor(s40)\ndefn f(x), do: Nx.as_type(Nx.as_type(x, :u8), :s64) * 65536 + Nx.as_type(x, :u16)")
    assert Module.concat(m, Lists).f([-1, 300]) == [255 * 65_536 + 65_535, 44 * 65_536 + 300]
    [{m, _} | _] = calc("@spec f(tensor(u8)) :: tensor(u32)\ndefn f(x), do: Nx.as_type(Nx.bitwise_not(x), :u32) * 65536 + Nx.bitwise_not(Nx.as_type(x, :u16))")
    assert Module.concat(m, Lists).f([1]) == [254 * 65_536 + 65_534]
  end

  # calculations made at random, each of a few steps: what compiles gives what Nx gives
  test "random calculations" do
    given = for i <- 1..150, do: {i, random_calc(i)}

    ran =
      for {i, body} <- given, m = compiled(i, body), m != nil do
        for n <- [1, 7, 16] do
          {x, y, k} = {ints(n, 16), Enum.map(ints(n, 8), &(&1 + 128)), int(8)}
          assert Module.concat(m, Lists).f(x, y, k) == list(m.f(t(x, :s16), t(y, :u8), t(k, :s8))), body
        end
      end

    assert length(ran) > 40
  end

  defp compiled(i, body) do
    Code.with_diagnostics(fn ->
      try do
        [{m, _} | _] = Code.compile_string("defmodule NxRandom#{i} do\nuse EHLS.Nx\n@spec f(tensor(s16, {16}), tensor(u8, {16}), s8) :: tensor(s64)\ndefn f(x, y, k) do\n#{body}\nend\nend")
        if function_exported?(m, :f, 3), do: m, else: :"Elixir.NxRandom#{i}"
      rescue
        # (most often a value that may not fit its type)
        e in CompileError -> (assert e.description =~ "outside"; nil)
      end
    end)
    |> elem(0)
  end

  defp random_calc(_) do
    {vars, lines} =
      Enum.reduce(1..(2 + :rand.uniform(8)), {["x", "y", "k"], []}, fn i, {vars, lines} ->
        {a, b} = {Enum.random(vars), Enum.random(vars)}

        e =
          Enum.random(
            ["#{a} + #{b}", "#{a} - #{b}", "#{a} * #{b}", "#{a} &&& #{b}", "#{a} ||| #{b}", "Nx.bitwise_xor(#{a}, #{b})", "Nx.bitwise_not(#{a})", "Nx.max(#{a}, #{b})",
             "Nx.min(#{a}, #{b})", "#{a} >>> 3", "Nx.select(#{a} > #{b} or not (#{b} == 3), #{a}, #{b})", "Nx.count_leading_zeros(#{a})", "Nx.clip(#{a}, -90, 100)",
             "Nx.reduce_max(x) - Nx.as_type(#{a}, :s64)", "Nx.sum(Nx.as_type(x, :s64) * Nx.clip(#{a}, -9, 9))"] ++ for(t <- ~w(s8 u8 u16 s32 u32 s64 s64), do: "Nx.as_type(#{a}, :#{t})")
          )

        {["v#{i}" | vars], ["v#{i} = #{e}" | lines]}
      end)

    sum = vars |> Enum.take(3) |> Enum.map_join(" + ", &"Nx.as_type(Nx.as_type(#{&1}, :s32), :s64)")
    Enum.join(Enum.reverse(lines), "\n") <> "\nNx.as_type(x, :s64) * 3 + y + k + #{sum}"
  end

  test "the types and the calls that are none" do
    assert error("defn f(x), do: x", "f(tensor(s8, {4, 4})) :: tensor(s8)") =~ "vectors only"
    assert error("defn f(x), do: x", "f(tensor(s8, {4})) :: tensor(s8, {5})") =~ "as long as the arguments, {4}"
    assert error("defn f(x), do: {x, x}", "f(tensor(s8, {4})) :: {tensor(s8), tensor(s8)}") =~ "a value and it"
    assert error("defn f(x), do: {Nx.reduce_max(x), x}", "f(tensor(u64, {4})) :: {s64, tensor(u64)}") =~ ~r/outside s64|no type has room/
    assert places("xs |> map(&NxCalc.wide/1)") =~ "its defn needs a @spec"
    assert places("xs |> map(&NxCalc.none/1)") =~ "there is no such defn"
    assert places("zip_with(xs, xs, &NxCalc.ends/2)") =~ "takes 1 argument"
    assert places("NxCalc.ends(xs)") =~ "a function of tensors, not of streams of them: xs |> map(&NxCalc.ends/1)"
    for use <- ["use EHLS\nuse EHLS.Nx", "use EHLS.Nx\nuse EHLS"],
        do: assert_raise(CompileError, ~r/are of two modules/, fn -> Code.compile_string("defmodule NxTwo do\n#{use}\nend") end)

    # a @spec without a tensor is Nx's only
    [{m, _} | _] = calc("@spec f(Nx.Tensor.t()) :: Nx.Tensor.t()\ndefn f(x), do: x / 2\n@spec g(tensor(s8)) :: tensor(s8)\ndefn g(x), do: x")
    assert Module.concat(m, Lists).g([1, -2]) == [1, -2]
    refute function_exported?(Module.concat(m, Lists), :f, 1)
  end

  test "a value and a vector of two types come out as one list with room for both" do
    [{m, _} | _] = calc("@spec f(tensor(u8, {4})) :: {s4, tensor(u8, {4})}\ndefn f(x), do: {Nx.as_type(Nx.reduce_max(x) &&& 7, :s8) - 8, x}")
    assert Module.concat(m, Lists).f([255, 3]) == [-1, 255, 3]
  end

  @tag :circt
  @tag :tmp_dir
  @tag timeout: 120_000
  test "the circuits give what the functions give, an element a clock", %{tmp_dir: dir} do
    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Sim.run(["--out", dir, "--vectors", "400", Path.join(__DIR__, "cases/nx_cases.ex")]) end)
    assert out =~ "of 12 instance(s) in simulation", out
    refute out =~ ~r/MISMATCH|TIMEOUT|errors=[1-9]/, out
    for k <- ~w(scale_nx_wide__list norm_nx_wide__list norm_nx_reds_0__list norm_nx_last__list_concat mass_nx_reds_0__list), do: assert(out =~ ~r/RESULT nx_cases_#{k}: vectors=\d+ errors=0 clocks\/word=1 /, k)
    # each value as wide as it can become: a sum of 64 squares of 16 bits, not Nx's 64
    assert out =~ "norm_nx_reds_0__list ({{s9,u23},{s16,u1,u1}} -> list(1) of u37" or out =~ "norm_nx_reds_0__list ({s16,u1,u1} -> list(1) of u37", out
  end
end
