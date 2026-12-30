defmodule EHLS.DefSpecTest do
  # Functions of a circuit: `def` with a `@spec` of EHLS's types (#196)
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  # the module compiled with an output directory: {the module, what it printed}
  defp compile(source, dir) do
    old = System.get_env("EHLS_OUT_DIR")
    System.put_env("EHLS_OUT_DIR", dir)

    try do
      with_io(fn -> Code.compile_string(source, "source.ex") |> List.last() |> elem(0) end)
    after
      if old, do: System.put_env("EHLS_OUT_DIR", old), else: System.delete_env("EHLS_OUT_DIR")
    end
  end

  defp purge(module), do: (:code.purge(module); :code.delete(module))

  # (the names of a case's own variables count up)
  defp files(dir) do
    for f <- Path.wildcard(Path.join(dir, "**")), File.regular?(f), into: %{},
        do: {Path.relative_to(f, dir), File.read!(f) |> String.replace(~r/hw__\w+?\d+/, "hw__n") |> plain(Path.extname(f))}
  end

  defp plain(json, ext) when ext in [".sig", ".call"], do: json |> JSON.decode!() |> Map.drop(["written", "skip", "optional"])
  defp plain(text, _), do: text

  defp error(source) do
    ExUnit.CaptureIO.capture_io(:stderr, fn ->
      e = assert_raise(CompileError, fn -> Code.compile_string(source, "source.ex") end)
      send(self(), {:message, Exception.message(e)})
    end)

    assert_received {:message, message}
    message
  end

  test "a def with a @spec is placed and called; other defs are left alone" do
    [{mod, _}] =
      Code.compile_string("""
      defmodule DefSpecPlain do
        use EHLS
        @tab [3, 5, 7, 9]

        @doc "counts"
        @spec count(x :: u8, u16) :: {[u8], u16}
        def count(x, n), do: {[x], n + half(x)}

        @spec half(u8) :: u8
        def half(0), do: 1
        def half(x) when x > 100 when x == 3, do: Enum.at(@tab, x &&& 3)
        def half(x), do: x |> bsr(1)

        @spec name(atom) :: binary
        def name(a, sep \\\\ "."), do: Atom.to_string(a) <> sep

        @spec keep(integer) :: integer
        def keep(x), do: x * 1000

        @spec counted(stream(x :: u8)) :: stream(u8)
        definstance counted(samples), on: :beam do
          samples |> transform(0, &count/2)
        end
      end
      """)

    assert mod.half(0) == 1
    assert mod.half(3) == 9
    assert mod.half(101) == 5
    assert mod.half(8) == 4
    assert mod.count(8, 10) == {[8], 14}
    assert mod.name(:a) == "a."
    assert mod.keep(300) == 300_000
    purge(mod)
  end

  @tag :tmp_dir
  test "a function of a stream, with the functions of EHLS.Stream imported", %{tmp_dir: dir} do
    {mod, _} =
      compile("""
      defmodule DefSpecStream do
        use EHLS
        import EHLS.Stream

        @spec twice(s16) :: s17
        def twice(x), do: x * 2

        @spec sum(s17, s32) :: {[s32], s32}
        def sum(x, s), do: {[s + x], s + x}

        @spec total(stream(s16)) :: stream(s32)
        def total(xs), do: xs |> map(&twice/1) |> EHLS.Stream.transform(0, &sum/2)

        @spec totals(stream(s16)) :: stream(s32)
        definstance totals(samples) do
          samples |> total()
        end
      end
      """, dir)

    assert Enum.to_list(mod.total([1, 2, 3])) == [2, 6, 12]
    assert File.exists?(Path.join(dir, "def_spec_stream_twice.mlir"))
    purge(mod)
  end

  @tag :tmp_dir
  test "the module's own names for types", %{tmp_dir: dir} do
    source = fn types, spec ->
      """
      defmodule DefSpecNamed do
        use EHLS
        #{types}
        @spec #{spec}
        def fir(x, {pos, hist}) do
          acc = Enum.reduce(1..3, x, fn k, acc -> acc + elem(hist, (pos - k) &&& 7) end)
          {[acc], {pos + 1, put_elem(hist, pos &&& 7, x)}}
        end

        @spec filtered(stream(s16)) :: stream(s18)
        definstance filtered(xs), do: xs |> transform({0, Tuple.duplicate(0, 8)}, &fir/2)
      end
      """
    end

    [plain, named] =
      for {form, types, spec} <- [
            {"plain", "", "fir(s16, {u8, tuple(s16, 8)}) :: {[s18], {u8, tuple(s16, 8)}}"},
            {"named", "@type sample :: s16\n@typep taps :: tuple(sample, 8)\n@type state :: {pos :: u8, taps}",
             "fir(sample, state) :: {[s18], state}"}
          ] do
        out = Path.join(dir, form)
        {mod, printed} = compile(source.(types, spec), out)
        assert {[4], {1, {4, 0, 0, 0, 0, 0, 0, 0}}} = mod.fir(4, {0, Tuple.duplicate(0, 8)})
        refute printed =~ "not a circuit"
        purge(mod)
        files(out)
      end

    assert map_size(plain) > 2
    assert plain == named
  end

  test "another module's def is used as in it" do
    mods =
      Code.compile_string("""
      defmodule DefSpecLib do
        use EHLS
        @k 3
        @spec scale(u8) :: u16
        def scale(x), do: x * @k

        @spec more(u8) :: u16
        def more(x), do: scale(x) + 1

        @spec text(u8) :: u8
        def text(x), do: String.to_integer(Integer.to_string(x))
      end

      defmodule DefSpecUser do
        use EHLS
        @spec both(u8) :: u17
        def both(x), do: DefSpecLib.scale(x) + DefSpecLib.more(x)

        @spec placed(stream(u8)) :: stream(u16)
        definstance placed(samples), on: :beam do
          samples |> map(&DefSpecLib.scale/1)
        end
      end
      """)

    assert apply(DefSpecUser, :both, [10]) == 61
    for {m, _} <- mods, do: purge(m)
  end

  @tag :tmp_dir
  test "a def that cannot be a circuit stays as written, and the compile says why", %{tmp_dir: dir} do
    {mod, printed} =
      compile("""
      defmodule DefSpecNot do
        use EHLS
        @names [:a, :b]
        @k 1

        @spec digits(u16) :: u8
        def digits(x), do: x |> Integer.digits() |> length()

        @spec fact(u8) :: u32
        def fact(0), do: 1
        def fact(x), do: x * fact(x - 1)

        @spec of_fact(u8) :: u32
        def of_fact(x), do: fact(x) + 1

        @spec named(u8) :: u8
        def named(x), do: if(Enum.at(@names, x) == :a, do: 1, else: 0)

        @spec safe(u8) :: u8
        def safe(x) do
          div(100, x)
        rescue
          ArithmeticError -> 0
        end

        @spec plus(u8, u8) :: u9
        def plus(x, y \\\\ 1), do: x + y

        @spec again(u8) :: u9
        def again(x), do: x + @k
        @k 2

        @spec fine(u8) :: u9
        def fine(x), do: x + @k
      end
      """, dir)

    assert mod.digits(12345) == 5
    assert mod.fact(5) == 120
    assert mod.of_fact(5) == 121
    assert mod.named(0) == 1
    assert mod.safe(0) == 0
    assert mod.plus(1) == 2
    assert mod.again(1) == 2
    assert mod.fine(1) == 3
    for f <- ~w(digits fact of_fact named safe plus again), do: assert(printed =~ "not a circuit: DefSpecNot.#{f} (line ", f <> ": " <> printed)
    refute printed =~ "fine"
    assert Path.wildcard(Path.join(dir, "*.sig")) |> Enum.map(&Path.basename/1) == ["def_spec_not_fine.sig"]
    purge(mod)
  end

  test "one that is placed, or used by one placed, stops the compile" do
    source = fn placed ->
      """
      defmodule DefSpecBad do
        use EHLS
        @spec fact(u8) :: u32
        def fact(x), do: if(x == 0, do: 1, else: x * fact(x - 1))

        @spec via(u8) :: u32
        def via(x), do: fact(x)

        #{placed}
      end
      """
    end

    assert error(source.("@spec d(stream(u8)) :: stream(u32)\ndefinstance d(samples), do: samples |> map(&via/1)")) =~ "source.ex:4: fact: it calls itself"
    assert error(source.("@spec h(u8) :: u32\ndef h(x), do: fact(x)\n@spec d(stream(u8)) :: stream(u32)\ndefinstance d(samples), do: samples |> map(&h/1)")) =~ "source.ex:4: fact: it calls itself"
  end

  test "one placed with a type of its @spec that EHLS does not have: the error names it" do
    assert error("""
           defmodule DefSpecOther do
             use EHLS
             @type word :: {u8, integer}
             @spec f(word) :: u8
             def f({a, _}), do: a
             @spec d(stream(word)) :: stream(u8)
             definstance d(samples), do: samples |> map(&f/1)
           end
           """) =~ "its @spec has integer, not a type of EHLS"
  end

  test "one @spec and one arity to a circuit" do
    # (one that nothing here calls is Elixir's only)
    [{m, _}] =
      Code.compile_string("""
      defmodule DefSpecHelper do
        use EHLS
        @spec f(u8) :: u8
        def f(x), do: x
        @spec f(u8, u8) :: u8
        def f(x, y), do: x + y
        @spec d(stream(u8)) :: stream(u8)
        definstance d(samples), on: :cpu do
          map(samples, &f/1)
        end
      end
      """)

    assert {m.d([3]), m.f(1, 2)} == {[3], 3}

    assert error("""
           defmodule DefSpecTwo do
             use EHLS
             @spec f(u8) :: u8
             def f(x), do: x
             @spec f(u8, u8) :: u8
             def f(x, y), do: x + y
             @spec g(u8) :: u8
             def g(x), do: f(x, x)
             @spec d(stream(u8)) :: stream(u8)
             definstance d(samples), do: samples |> map(&f/1) |> map(&g/1)
           end
           """) =~ "f/1 and f/2 both have EHLS's types"

    assert error("""
           defmodule DefSpecTwo do
             use EHLS
             @spec f(u8) :: u8
             @spec f(u16) :: u16
             def f(x), do: x
             @spec d(stream(u16)) :: stream(u16)
             definstance d(samples), do: samples |> map(&f/1)
           end
           """) =~ "one @spec for all the clauses of f"

    assert error("""
           defmodule DefSpecTwo do
             use EHLS
             @spec f(u8) :: u8
             def f(x), do: x
             @spec f(u8, u8) :: u8
             def f(x, y), do: x + y
             @spec g(u8) :: u8
             def g(x), do: f(x, x)
             @spec d(stream(u8)) :: stream(u8)
             definstance d(samples), do: samples |> map(&f/1) |> map(&g/1)
           end
           """) =~ "f/1 and f/2 both have EHLS's types"
  end

  test "a module's own type of one of the names is kept" do
    debug = Code.get_compiler_option(:debug_info)
    Code.put_compiler_option(:debug_info, true)
    on_exit(fn -> Code.put_compiler_option(:debug_info, debug) end)

    [{mod, bin}] =
      Code.compile_string("""
      defmodule DefSpecTypes do
        use EHLS
        @type u8 :: 0..99
        @type pair :: {u8, tuple(s4, 2)}
        @spec f(u8) :: s4
        def f(x), do: signed(x, 4)
      end
      """)

    {:ok, types} = Code.Typespec.fetch_types(bin)
    assert Enum.sort(for {_, {n, _, _}} <- types, do: n) == [:pair, :s4, :tuple, :u8]
    purge(mod)
  end

  @tag :tmp_dir
  test "the functions stay as Elixir compiled them", %{tmp_dir: dir} do
    source = """
    defmodule DefSpecBase do
      defmacro __using__(_) do
        quote do
          @spec step(u8) :: u8
          def step(x), do: x + 1
          defoverridable step: 1
        end
      end
    end

    defmodule DefSpecOne do
      use EHLS
      @k 1
      @spec add(u8) :: u9
      def add(x), do: x + @k
      @spec slow(u8) :: u8
      def slow(x), do: x |> Integer.digits() |> length()
    end

    defmodule DefSpecKept do
      use EHLS
      use DefSpecBase
      @k 5

      @spec step(u8) :: u8
      def step(x), do: x + 100

      # over its type: not cut here, and a mismatch where it is simulated
      @spec narrow(u16) :: u2
      def narrow(x), do: x

      @spec digits(u16) :: u2
      def digits(x), do: x |> Integer.digits() |> length()

      @spec zero(u8) :: u8
      def zero(_), do: 0

      @spec both(u8) :: u8
      def both(x) when hd(x) == 1 when x == 3, do: 7
      def both(_), do: 8

      # a state, and a function of the name with one argument
      @spec keep(u8, u8) :: {[u8], u8}
      def keep(x, s), do: {[s], x}
      def keep(what), do: {:mine, what}

      # names of EHLS's own that are the module's
      @spec told(u8) :: u8
      def told(x), do: broadcast(x, :topic)
      def broadcast(x, _), do: x

      @spec even?(u8) :: u1
      def even?(x), do: x &&& 1

      # one name as circuits
      @spec ok?(u8) :: u1
      def ok?(x), do: x &&& 1
      @spec ok!(u8) :: u8
      def ok!(x), do: x

      @spec pair(u8) :: u8
      def pair(x), do: x
      @spec pair(u8, u8) :: u8
      def pair(x, y), do: x + y

      # another module's: one with an attribute of the same name, and one that is no circuit
      @spec far(u8) :: u10
      def far(x), do: DefSpecOne.add(x) + @k
      @spec far_slow(u8) :: u8
      def far_slow(x), do: DefSpecOne.slow(x)
      @spec near(u8) :: u8
      def near(x), do: far_slow(x)

      @spec kept(stream(u8)) :: stream(u8)
      definstance kept(xs), do: xs |> transform(0, &keep/2) |> map(&step/1) |> map(&zero/1)
    end
    """

    # the same with and without circuits made
    for dir <- [nil, dir] do
      {mod, printed} = if dir, do: compile(source, dir), else: with_io(fn -> Code.compile_string(source) |> List.last() |> elem(0) end)
      assert mod.step(1) == 101
      assert mod.narrow(300) == 300
      assert mod.digits(12345) == 5
      assert mod.zero(9) == 0
      assert {mod.both(3), mod.both(4)} == {7, 8}
      assert mod.keep(1, 2) == {[2], 1}
      assert mod.keep(:zero) == {:mine, :zero}
      assert mod.told(4) == 4
      assert mod.even?(3) == 1
      assert mod.pair(1, 2) == 3
      assert mod.far(1) == 7
      assert {mod.far_slow(100), mod.near(100)} == {3, 3}
      # (without a directory for them no circuits are tried)
      for f <- ~w(digits told ok! pair far far_slow near), dir != nil, do: assert(printed =~ "not a circuit: DefSpecKept.#{f} (", f <> ": " <> printed)
      for f <- ~w(step narrow zero keep even? ok?), do: refute(printed =~ "DefSpecKept.#{f} (")
      Enum.each([mod, DefSpecOne, DefSpecBase], &purge/1)
    end

    assert File.read!(Path.join(dir, "def_spec_kept_step.mlir")) =~ "100"
  end

  @tag :tmp_dir
  test "what an unplaced def uses stops nothing", %{tmp_dir: dir} do
    source = """
    defmodule DefSpecA do
      use EHLS
      @k 1
      @spec one(u8) :: u9
      def one(x), do: x + @k
      @spec slow(u8) :: u8
      def slow(x), do: x |> Integer.digits() |> length()
    end

    defmodule DefSpecB do
      use EHLS
      @k 2
      @spec two(u8) :: u9
      def two(x), do: x + @k
      @spec reset(u8) :: u8
      def reset(_), do: 0
    end

    # DefSpecA's @k is only that of a function not placed; DefSpecB's reset is not used
    defmodule DefSpecC do
      use EHLS
      @spec one_more(u8) :: u10
      def one_more(x), do: DefSpecA.one(x) + 1
      @spec far(u8) :: u8
      def far(x), do: DefSpecA.slow(x)
      @spec digits(u16) :: u8
      def digits(x), do: x |> Integer.digits() |> length()
      # (a variable of a function's name)
      @spec next(u9) :: u10
      def next(x) do
        digits = x + 1
        digits
      end
      def reset(x), do: {:reset, x}
      @spec d(stream(u8)) :: stream(u10)
      definstance d(xs), do: xs |> map(&DefSpecB.two/1) |> map(&next/1)
    end
    """

    {mod, printed} = compile(source, dir)
    assert {mod.one_more(1), mod.far(100), mod.digits(1000), mod.reset(1)} == {3, 3, 4, {:reset, 1}}
    for f <- ~w(one_more far digits), do: assert(printed =~ "not a circuit: DefSpecC.#{f} (", f <> ": " <> printed)
    assert File.read!(Path.join(dir, "def_spec_c_two.mlir")) =~ "constant 2"
    refute File.exists?(Path.join(dir, "def_spec_c_reset.sig"))
    Enum.each([mod, DefSpecA, DefSpecB], &purge/1)
  end

  test "an unplaced def's call beside an import of the same module" do
    source = """
    defmodule DefSpecImp do
      use EHLS
      @spec clip(u9) :: u8
      def clip(x), do: x
      @spec half(u8) :: u8
      def half(x), do: x >>> 1
    end

    defmodule DefSpecImports do
      use EHLS
      import DefSpecImp, only: [half: 1]
      @spec top(u9) :: u8
      def top(x), do: DefSpecImp.clip(x)
      @spec quarter(u8) :: u8
      def quarter(x), do: DefSpecImp.half(DefSpecImp.half(x))
      def show(x), do: {:half, half(x)}
    end
    """

    mod = Code.compile_string(source) |> List.last() |> elem(0)
    assert {mod.top(300), mod.quarter(8), mod.show(8)} == {300, 2, {:half, 4}}
    Enum.each([mod, DefSpecImp], &purge/1)
  end

  # through the tasks: what they print and where they stop
  for target <- ["cpu", "circuit"] do
    @tag :tmp_dir
    if target == "circuit", do: @tag(:circt)
    test "mix ehls.compile --target #{target}: a value outside its type stops it when a result shows it", %{tmp_dir: dir} do
      source = fn body ->
        path = Path.join(dir, "over.ex")
        File.write!(path, """
        defmodule DefSpecOver do
          use EHLS
          @spec count(u16, u16) :: {[u16], u16}
          def count(x, n), do: #{body}
          @spec twice(u16) :: u17
          def twice(x), do: x * 2
          @spec digits(u16) :: u8
          def digits(x), do: x |> Integer.digits() |> length()
          @spec d(stream(u16)) :: stream(u17)
          definstance d(xs), do: xs |> transform(0, &count/2) |> map(&twice/1)
        end
        """)
        path
      end

      run = fn body ->
        System.cmd("mix", ["ehls.compile", "--target", unquote(target), "--out", Path.join(dir, "out"), source.(body)], stderr_to_stdout: true)
      end

      # (n goes on without an end, and no result depends on what a circuit cuts off)
      {log, code} = run.("{[(x + n) &&& 0xFF], n + 70_000}")
      assert code == 0, log
      assert log =~ "not a circuit: DefSpecOver.digits (line "

      {log, code} = run.("{[n], n + 70_000}")
      assert code != 0, log
      assert log =~ "outside u16", log
    end

    @tag :tmp_dir
    if target == "circuit", do: @tag(:circt)
    test "mix ehls.compile --target #{target}: a def that nothing places, a table's end, a negative state", %{tmp_dir: dir} do
      run = fn module, placed, spec ->
        path = Path.join(dir, "#{module}.ex")
        File.write!(path, """
        defmodule #{module} do
          use EHLS
          @tab [3, 5, 7, 9]
          @spec inc(u8) :: u8
          def inc(x), do: x + 1
          @spec look(u8) :: u8
          def look(x), do: Enum.at(@tab, x)
          @spec over(u8) :: u1
          def over(x), do: x > 3
          @spec item(u8) :: u8
          def item(x), do: elem({1, 2, 3}, x)
          @spec acc(s16, s16) :: {[s17], s16}
          def acc(x, s), do: {[x + s], s}
          @spec d(#{spec})
          definstance d(xs), do: xs |> #{placed}
        end
        """)

        System.cmd("mix", ["ehls.compile", "--target", unquote(target), "--vectors", "300", "--out", Path.join(dir, module), path], stderr_to_stdout: true)
      end

      # (each in a build directory of its own)
      [{fine, 0}, {look, stop}] =
        [{"DefSpecFine", "transform(-5, &acc/2)", "stream(s16)) :: stream(s17"}, {"DefSpecLook", "map(&look/1)", "stream(u8)) :: stream(u8"}]
        |> Task.async_stream(fn {m, p, s} -> run.(m, p, s) end, timeout: 60_000)
        |> Enum.map(&elem(&1, 1))

      for f <- ~w(inc look), do: assert(fine =~ ~r/not a circuit: (DefSpecFine\.|def_spec_fine_)#{f}/, fine)
      assert fine =~ "256 is outside u8"
      assert stop != 0
      assert look =~ "nil is outside u8", look

      # (a comparison is a u1)
      assert fine =~ ~r/RESULT def_spec_fine_over: .*errors=0/

      if unquote(target) == "circuit" do
        # a tool that is not there is no reason to leave a function out
        {log, code} = System.cmd("mix", ["ehls.compile", "--out", Path.join(dir, "none"), Path.join(dir, "DefSpecFine.ex")],
          stderr_to_stdout: true, env: [{"CIRCT_BIN", dir}])
        assert code != 0, log

        {log, code} = System.cmd("mix", ["ehls.sim", "--out", Path.join(dir, "sim"), Path.join(dir, "DefSpecFine.ex")], stderr_to_stdout: true)
        assert code == 0 and log =~ "errors=0", log
      end
    end
  end

  test "a boolean and an integer compared, which the circuit's one bit would take for equal (#121)" do
    module = fn name, body -> "defmodule Bool#{name} do\n  use EHLS\n#{body}\nend" end
    never = "a boolean and an integer are never equal in Elixir"
    pick = "case c do\n    true -> 1\n    _ -> 0\n  end"

    dir = Path.join(System.tmp_dir!(), "ehls_bool#{System.unique_integer([:positive])}")
    System.put_env("EHLS_OUT_DIR", dir)

    try do
      assert error(module.("Bit", "  @spec f(u8) :: u8\n  def f(x) do\n  c = x &&& 1\n  #{pick}\n  end\n  @spec i(stream(u8)) :: stream(u8)\ndefinstance i(xs), do: map(xs, &f/1)")) =~ "source.ex:7: #{never}"
      assert error(module.("At", "  @on true\n  @spec f(u8) :: u8\ndef f(x) do\n  case x do\n    @on -> 1\n    _ -> 0\n  end\n  end\n  @spec i(stream(u8)) :: stream(u8)\ndefinstance i(xs), do: map(xs, &f/1)")) =~ never
      assert error(module.("One", "  @spec f(u8) :: u8\ndef f(x), do: if((x > 3) == 1, do: 1, else: 0)\n  @spec i(stream(u8)) :: stream(u8)\ndefinstance i(xs), do: map(xs, &f/1)")) =~ never

      # what is a boolean on the CPU: a comparison, given to a function too, a state that keeps one, and a level
      kept = "case s do\n    true -> {[x], x > 3}\n    _ -> {[0], x > 3}\n  end"
      ExUnit.CaptureIO.capture_io(fn ->
        assert Code.compile_string(module.("Fine", """
          @spec f(u8) :: u8
          def f(x) do
            c = x > 3 and not (x == 9)
            #{pick}
          end
          @spec g(u8, u1) :: {[u8], u1}
          def g(x, s) do
            #{kept}
          end
          @spec i(stream(u8)) :: stream(u8)
          definstance i(xs), do: transform(xs, 0, &g/2)
          @spec over(u8) :: u1
          def over(a), do: a > 3
          @spec on(u8) :: u1
          definstance on(a), do: over(a)
          @spec gate(u8, u1) :: u8
          def gate(x, c), do: if(c == true, do: x, else: 0)
          @spec gated(stream(u8)) :: stream(u8)
          definstance gated(xs), do: map(xs, &gate(&1, on(:value)))
          # what one function gives is the next one's element
          @spec sign({u1, u8}) :: s9
          def sign({c, x}), do: if(c == true, do: -x, else: x)
          @spec flagged(u8) :: {u1, u8}
          def flagged(x), do: {x > 3, x}
          @spec bit(u1) :: u8
          def bit(c) do
            #{pick}
          end
          @spec chained(stream(u8)) :: stream(u8)
          definstance chained(xs), do: xs |> map(&over/1) |> map(&bit/1)
          @spec paired(stream(u8)) :: stream(s9)
          definstance paired(xs), do: xs |> map(&flagged/1) |> map(&sign/1)
        """)) != []
      end)
    after
      System.delete_env("EHLS_OUT_DIR")
      File.rm_rf!(dir)
    end
  end

  test "a stage or a function of another module that is not there says why (#126)" do
    Code.compile_string("defmodule ThereEHLS do\n  use EHLS\n  @spec inc(u8) :: u8\ndef inc(x), do: x + 1\nend")

    for on <- [:fpga, :cpu],
        {stage, why} <- [{"NotThere.chain()", "there is no module NotThere"}, {"Enum.sort()", "Enum is no module with use EHLS"},
                         {"map(&NotThere.f/1)", "&NotThere.f/1 is no function of a circuit: there is no module NotThere"},
                         {"ThereEHLS.chain(1)", "ThereEHLS has no stream function (of a stream(t)) chain/2"},
                         {"map(&ThereEHLS.f/1)", "ThereEHLS has no function with a @spec of EHLS's types, f/1"}] do
      source = "defmodule NotThere#{System.unique_integer([:positive])} do\n  use EHLS\n  @spec f(u8) :: u8\ndef f(x), do: x\n  @spec i(stream(u8)) :: stream(u8)\n  definstance i(xs), on: #{inspect(on)} do\n    xs |> map(&f/1) |> #{stage}\n  end\nend"
      message = error(source)
      assert message =~ "source.ex:" and message =~ why, message
    end
  end

  test "an error in a function brought in from another module has that module's file (#126)" do
    dir = Path.join(System.tmp_dir!(), "ehls_from#{System.unique_integer([:positive])}")
    Code.compile_string("defmodule FromThere do\n  use EHLS\n\n  @spec size(u8) :: u8\n  def size(x), do: String.length(x)\nend", "there.ex")
    System.put_env("EHLS_OUT_DIR", dir)

    try do
      assert error("defmodule FromHere do\n  use EHLS\n  @spec i(stream(u8)) :: stream(u8)\ndefinstance i(xs), do: map(xs, &FromThere.size/1)\nend") =~ "there.ex:5: unsupported expression"
    after
      System.delete_env("EHLS_OUT_DIR")
      File.rm_rf!(dir)
    end
  end
end
