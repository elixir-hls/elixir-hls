defmodule FakeLevel do
  @moduledoc false
  # a runtime backend's level_start / peek, as a circuit that computes after `delay` peeks
  # (:never: never; :stopped: the instance is stopped)
  import Bitwise

  def reset(f, delay), do: Process.put(:fake_level, %{f: f, delay: delay, issued: 0, done: 0, result: [], writes: [], left: 0, next: nil})
  def writes, do: Process.get(:fake_level).writes |> Enum.reverse()

  def level_start(level, pipe, words) do
    st = Process.get(:fake_level)

    if st.delay == :stopped do
      :stopped
    else
      {a, b} = st.f.(words)
      result = for v <- [a, b], w <- [v &&& 0xFFFFFFFF, v >>> 32 &&& 0xFFFFFFFF], do: w
      left = if st.delay == :never, do: :infinity, else: st.delay
      Process.put(:fake_level, %{st | issued: st.issued + 1, writes: [{level, pipe, words} | st.writes], next: result, left: left})
      st.issued + 1
    end
  end

  def peek(_peek, n) do
    st = Process.get(:fake_level)

    st =
      cond do
        st.left == :infinity -> st
        st.left <= 1 and st.next != nil -> %{st | done: st.issued, result: st.next, left: 0}
        true -> %{st | left: st.left - 1}
      end

    Process.put(:fake_level, st)
    words = [st.done | st.result]
    words ++ List.duplicate(0, n - length(words))
  end
end

defmodule EHLSTest do
  use ExUnit.Case
  import Bitwise

  @tmp Path.expand("../_build/test_out", __DIR__)

  # the cases compiled with EHLS_OUT_DIR set: their MLIR / .sig files and their CPU functions
  setup_all do
    File.rm_rf!(@tmp)
    System.put_env("EHLS_OUT_DIR", Path.join(@tmp, "hw"))
    Code.require_file("cases/def_cases.ex", __DIR__)
    Code.require_file("cases/def_mem_cases.ex", __DIR__)
    System.delete_env("EHLS_OUT_DIR")
    :ok
  end

  test "a call in a definstance is the same as the pipe, as in Elixir" do
    norm = fn src -> src |> Code.string_to_quoted!() |> EHLS.Pipeline.normalize() |> Macro.to_string() end
    assert norm.("f(words)") == "words |> f()"
    assert norm.("g(f(words), 3)") == "words |> f() |> g(3)"
    assert norm.("f(ticks(1000))") == "ticks(1000) |> f()"
    assert norm.("g(words |> f())") == "words |> f() |> g()"
    # what is not a stream as the first argument stays
    for src <- ["ticks(1000)", "transform(0, &f/2)", "transform({0, 0, 0}, &f/2)", "map(&f/1)", "sample(:button0)", "transform(@init, &f/2)"],
        do: assert(norm.(src) == src)

    pipeline = fn body ->
      mod = "CallFormCase#{System.unique_integer([:positive])}"
      hw = Path.join(@tmp, "callform_#{mod}")
      File.rm_rf!(hw)

      with_env(%{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}, fn ->
        Code.compile_string("""
        defmodule #{mod} do
          use EHLS
          import EHLS.Stream
          @spec g(u32) :: u32
          def g(x) do
            x + 1
          end
          @spec h(u32) :: u16
          def h(x) do
            x
          end
          @spec gh(stream(u32)) :: stream(u16)
          def gh(x) do
            x |> map(&g/1) |> map(&h/1)
          end
          @spec i(stream(u32)) :: stream(u16)
          definstance i(words) do
            #{body}
          end
        end
        """)
      end)

      p = Path.wildcard(Path.join(hw, "*.pipeline")) |> hd() |> File.read!() |> JSON.decode!()
      # the same but for the module's name in the kernels'
      p |> Map.take(["stages", "links", "input", "input_type", "output_type"]) |> JSON.encode!() |> String.replace(~r/call_form_case\d+_/, "")
    end

    piped = pipeline.("words |> map(&g/1) |> map(&h/1)")
    assert pipeline.("words |> gh()") == piped
    assert pipeline.("gh(words)") == piped
    assert pipeline.("words |> map(&g/1) |> map(&h/1)") == piped
  end

  test "without a runtime backend an instance can be called from its module, and the call says where it runs" do
    mod = "NoRuntimeCase#{System.unique_integer([:positive])}"

    [{m, _}] =
      Code.compile_string("""
      defmodule #{mod} do
        use EHLS
        @spec g(u32) :: u32
        def g(x) do
          x + 1
        end
        @spec g_hw(stream(u32)) :: stream(u32)
        definstance g_hw(words) do
          words |> map(&g/1)
        end
        def start, do: g_hw([1, 2])
      end
      """)

    assert m.g([1, 2] |> hd()) == 2
    assert_raise ArgumentError, ~r/g_hw: an instance runs on a board/, fn -> m.start() end
    assert_raise ArgumentError, ~r/mix ehls.sim/, fn -> m.g_hw(:out, 4) end
    assert_raise ArgumentError, ~r/runs on a board/, fn -> m.g_hw(:request, :out, 4) end
  end

  test "at the CPU each scalar takes 1, 2, 4 or 8 bytes, a tuple left to right" do
    for {spec, bytes} <- [
          {{8, false}, 1},
          {{1, false}, 1},
          {{16, true}, 2},
          {{18, true}, 4},
          {{32, false}, 4},
          {{48, false}, 8},
          {{:tuple, [{16, true}, {16, true}]}, 4},
          {{:tuple, [{18, true}, {20, true}]}, 8},
          {{:tuple, [{8, false}, {16, true}]}, 3},
          {{:list, 3, {8, false}}, 1},
          {:any, 4},
          {nil, 4}
        ],
        do: assert(EHLS.packed_size(spec) == bytes)
  end

  test "a function writes MLIR and a signature per kernel" do
    hw = Path.join(@tmp, "hw")
    assert File.exists?(Path.join(hw, "def_cases_mix.mlir"))
    sig = Path.join(hw, "def_cases_mix.sig") |> File.read!() |> JSON.decode!()
    assert sig["arg"] == "u32" and sig["ret"] == "u32" and sig["state"] == []
    assert File.read!(Path.join(hw, "def_cases_mix.mlir")) =~ "func.func @def_cases_mix"
  end

  test "a function with a tuple in its state steps on the CPU as written" do
    {y, {1, hist}} = DefMemCases.fir4(1, {0, Tuple.duplicate(0, 8)})
    assert y == [1] and elem(hist, 0) == 1

    {_, {1, hist}} = DefMemCases.pairs4(-3, {0, Tuple.duplicate(0, 8)})
    assert elem(hist, 0) == -3
    {_, {1, 1, hist}} = DefMemCases.audio_fir(5, {0, 0, Tuple.duplicate(0, 256)})
    assert elem(hist, 0) == 5
  end

  test "block package options become JSON maps" do
    assert EHLS.Blocks.json_options(pins: [dout: "j5:7"]) == %{"pins" => %{"dout" => "j5:7"}}
    assert EHLS.Blocks.json_options([]) == []
  end

  test "the index module names the runtime backend's module, any backend's (#264)" do
    out = Path.join(@tmp, "hw_kernels_runtime")
    hw = Path.join(out, "hw")
    File.rm_rf!(out)
    File.mkdir_p!(hw)
    pipeline = %{"module" => "M", "name" => "p", "index" => 0, "ends" => [], "stages" => []}
    File.write!(Path.join(hw, "kernels.json"), "[]")
    File.write!(Path.join(hw, "pipelines.json"), JSON.encode!([pipeline]))
    erl = Path.join([out, "gen", "hw_kernels.erl"])

    for {write, module} <- [
          {fn -> EHLS.TestRuntime.generate(out) end, :hwstream},
          {fn -> EHLS.Runtime.write_indices(out, Some.Runtime) end, Some.Runtime}
        ] do
      assert write.() == :ok
      assert {:ok, :hw_kernels, beam} = :compile.file(String.to_charlist(erl), [:binary])
      {:module, :hw_kernels} = :code.load_binary(:hw_kernels, ~c"hw_kernels", beam)
      assert :hw_kernels.runtime() == module
      assert :hw_kernels.pipeline(:"M.p") == 0
    end
  after
    :code.purge(:hw_kernels)
    :code.delete(:hw_kernels)
    :code.purge(:hw_kernels)
  end

  test "the backends come from the environment: generic device, no SoC, no runtime by default" do
    assert EHLS.Backend.check!() == {EHLS.Device.Generic, nil, nil}
    assert EHLS.runtime() == nil and EHLS.Blocks.defaults() == [EHLS.Blocks.Own]
    # CPU only: no hardware clauses
    assert_raise ArithmeticError, fn -> DefCases.mix(<<1, 0, 0, 0>>) end

    with_env(%{"EHLS_DEVICE" => "gowin_gw5a", "EHLS_SOC" => "litex", "EHLS_RUNTIME" => "EHLS.TestRuntime"}, fn ->
      assert EHLS.Backend.check!() == {EHLS.Device.GowinGW5A, EHLS.SoC.LiteX, EHLS.TestRuntime}
      assert EHLS.runtime() == :hwstream
      assert EHLS.Blocks.defaults() == [EHLS.Blocks.Own, EHLS.SoC.LiteX.Blocks]
    end)

    # this runtime needs the LiteX SoC
    with_env(%{"EHLS_RUNTIME" => "EHLS.TestRuntime"}, fn ->
      assert_raise ArgumentError, ~r/needs a SoC backend/, fn -> EHLS.Backend.check!() end
    end)

    # its package depends on this one: not there yet while this one is compiled for a board's first build
    with_env(%{"EHLS_SOC" => "litex", "EHLS_RUNTIME" => "EHLS.NotCompiledYet"}, fn ->
      assert {_, EHLS.SoC.LiteX, EHLS.NotCompiledYet} = EHLS.Backend.check!()
    end)

    with_env(%{"EHLS_SOC" => "nope"}, fn ->
      assert_raise ArgumentError, ~r/EHLS_SOC=nope/, fn -> EHLS.Backend.soc() end
    end)
  end

  test "a block package for another SoC backend stops the compile" do
    defmodule OtherSoCBlocks do
      @behaviour EHLS.Blocks
      def soc, do: :other
      def blocks, do: %{}
      def peripherals, do: []
      def gateware, do: "x"
    end

    assert EHLS.Blocks.check_soc!([OtherSoCBlocks]) == :ok

    with_env(%{"EHLS_SOC" => "litex"}, fn ->
      assert_raise ArgumentError, ~r/for the SoC backend :other/, fn -> EHLS.Blocks.check_soc!([OtherSoCBlocks]) end
      assert EHLS.Blocks.check_soc!([EHLS.SoC.LiteX.Blocks]) == :ok
    end)
  end

  test "with a runtime backend, a function stays one: a binary is no call of a circuit" do
    with_env(%{"EHLS_SOC" => "litex", "EHLS_RUNTIME" => "EHLS.TestRuntime"}, fn ->
      Code.compile_string("""
      defmodule RuntimeCase do
        use EHLS
        @spec inc(u32) :: u32
        def inc(x) do
          x + 1
        end
      end
      """)
    end)

    assert RuntimeCase.inc(1) == 2
    assert_raise ArithmeticError, fn -> RuntimeCase.inc(<<1, 0, 0, 0>>) end
  end

  test "with a runtime backend, an instance in and out of tuples of 3 and 4 values compiles (#111)" do
    with_env(%{"EHLS_SOC" => "litex", "EHLS_RUNTIME" => "EHLS.TestRuntime"}, fn ->
      Code.compile_string("""
      defmodule RuntimeTupleCase do
        use EHLS
        @spec spread({u8, u8, u8}) :: {u9, u8, u8, u8}
        def spread(x) do
          {a, b, c} = x
          {a + 1, b, c, a}
        end
        @spec i(stream({u8, u8, u8})) :: stream({u9, u8, u8, u8})
        definstance i(x) do
          x |> map(&spread/1)
        end
      end
      """)
    end)

    assert function_exported?(RuntimeTupleCase, :i, 2)
  end

  describe "errors" do
    defp compile_error(source, env \\ %{"EHLS_SOC" => "litex"}) do
      source = placed(source)

      with_env(env, fn ->
        try do
          Code.compile_string(source, "errors.ex")
          flunk("compiled: #{source}")
        rescue
          e in CompileError -> Exception.message(e)
        end
      end)
    end

    # (a function no instance places need not be a circuit)
    defp placed(source) do
      with false <- source =~ "definstance", [_, f, args] <- Regex.run(~r/def (\w+)\((.*)\) do/, source) do
        stage = if args =~ ",", do: "transform(xs, 0, &#{f}/2)", else: "map(xs, &#{f}/1)"
        [_, types, ret] = Regex.run(~r/@spec #{f}\((.*)\) :: (.*)/, source)
        {takes, gives} = if args =~ ",", do: {"u8", "u8"}, else: {types, ret}
        String.replace(source, ~r/end\n\z/, "  @spec i(stream(#{takes})) :: stream(#{gives})\n  definstance i(xs), do: #{stage}\nend\n")
      else
        _ -> source
      end
    end

    defp hw_env, do: %{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => Path.join(@tmp, "errors")}

    test "at the line of the expression that cannot become a circuit" do
      message =
        compile_error(
          """
          defmodule ErrorCase1 do
            use EHLS
            @spec f(u32) :: u32
            def f(x) do
              y = x + 1
              rem(y, 3)
            end
          end
          """,
          hw_env()
        )

      assert message =~ "errors.ex:6:"
      assert message =~ "cannot call rem/2"
    end

    test "a value over 64 bits stops the compile at its line, whatever makes it (#71)" do
      message =
        compile_error(
          """
          defmodule WideCase1 do
            use EHLS
            @spec unused_wide(u55) :: u22
            def unused_wide(x) do
              _v1 = (x - x) <<< 14
              x + 1
            end
          end
          """,
          hw_env()
        )

      assert message =~ "errors.ex:5:"
      assert message =~ "intermediate value wider than 64 bits"
    end

    test "a shift left by a value whose result may pass 64 bits stops the compile, with the amount to narrow (#257)" do
      message =
        compile_error(
          """
          defmodule WideShiftCase1 do
            use EHLS
            @spec f({u10, u6}) :: u16
            def f(p) do
              {x, k} = p
              (x <<< k) &&& 0xFFFF
            end
          end
          """,
          hw_env()
        )

      assert message =~ "errors.ex:6:"
      assert message =~ "<<< by a value of 6 bits makes a value of 73 bits, wider than 64: narrow the amount (k &&& 31)"
    end

    test "the amount suggested for a shift left by a value is the widest that fits; none for a 64-bit value (#257)" do
      for {x, k, expected} <- [{"u33", "u6", "narrow the amount (k &&& 31)"}, {"u64", "u2", "narrow the value shifted"}] do
        message =
          compile_error(
            """
            defmodule WideShiftCase2 do
              use EHLS
              @spec f({#{x}, #{k}}) :: u16
              def f(p) do
                {x, k} = p
                (x <<< k) &&& 0xFFFF
              end
            end
            """,
            hw_env()
          )

        assert message =~ expected
      end
    end

    test "an output list longer than its type, at its function" do
      message =
        compile_error(
          """
          defmodule ListErrorCase1 do
            use EHLS
            @spec f(u8, u8) :: {list(u8, 2), u8}
            def f(x, n) do
              ys = if x > 3, do: [x, x + 1], else: [x]
              {ys ++ [n], n + 1}
            end
          end
          """,
          hw_env()
        )

      assert message =~ "errors.ex:4:"
      assert message =~ "may have 3 elements (each of its parts counted at its longest), its type list(_, 2) at most 2"

      assert compile_error("""
             defmodule ListErrorCase2 do
               use EHLS
               @spec f(u8, u8) :: {list(u8, 0), u8}
               def f(x, n) do
                 {[x], n}
               end
             end
             """) =~ "the bound is an integer from 1 to 64"
    end

    test "at the line of the stage" do
      message =
        compile_error("""
        defmodule ErrorCase2 do
          use EHLS
          @spec f(u32) :: u32
          def f(x) do
            x
          end
          definstance i do
            ticks(10)
            |> map(&f/1)
            |> nope()
            |> hold(:v)
          end
        end
        """)

      assert message =~ "errors.ex:10:"
      assert message =~ "nope is neither"

      message =
        compile_error("""
        defmodule ErrorCase3 do
          use EHLS
          @spec f(u32) :: u32
          def f(x) do
            x
          end
          definstance i do
            ticks(10)
            |> hold(:v)
            |> map(&f/1)
          end
        end
        """)

      assert message =~ "errors.ex:10:"
      assert message =~ "gives a level"
    end

    test "at the definition when it is about all of it" do
      message =
        compile_error("""
        defmodule ErrorCase4 do
          use EHLS

          definstance i, buffer: -1 do
            ticks(10)
          end
        end
        """)

      assert message =~ "errors.ex:4:"
    end
  end

  describe "a function calling another" do
    defp calling(source, env \\ %{}) do
      mod = "CallCase#{System.unique_integer([:positive])}"

      with_env(env, fn ->
        Code.compile_string("""
        defmodule #{mod} do
          use EHLS
          #{source}
        end
        """, "calls.ex")
      end)

      Module.concat([mod])
    end

    test "in the circuit, the callee's body with its own names" do
      hw = Path.join(@tmp, "calls")
      File.rm_rf!(hw)

      calling(
        """
        @t [1, 2, 3, 4]
        @spec look(u2, u8) :: u8
        def look(i, x) do
          y = Enum.at(@t, i)
          y + x
        end
        @spec twice(u8) :: u8
        def twice(x) do
          y = look(x, x)
          y = look(x, y)
          y
        end
        """,
        %{"EHLS_OUT_DIR" => hw}
      )

      [sig] = Path.wildcard(Path.join(hw, "*twice.sig"))
      # the callee's table came along
      assert JSON.decode!(File.read!(sig))["space"]["regions"] |> Enum.map(& &1["name"]) == ["t"]
      # several arguments: no kernel of its own
      assert Path.wildcard(Path.join(hw, "*look.sig")) == []
    end

    test "what cannot be called stops the compile" do
      for {source, msg} <- [
            {"@spec f(u8) :: u8\ndef f(x) do\nf(x)\nend", ~r/calls.ex:\d+: f: it calls itself/},
            {"@spec s(u8, u8) :: {[u8], u8}\ndef s(x, n) do\n{[x], n}\nend\n@spec f(u8) :: u8\ndef f(x) do\ns(x, x)\nend",
             ~r/f: s gives {\[y\], next_state}, a list: {\[y\], s} = s\(x, x\), then y/},
            {"@spec a(u8, u8) :: u8\ndef a(x, y) do\nx + y\nend\n@spec f(u8) :: u8\ndef f(x) do\na(x)\nend", ~r/a takes 2 argument/},
            {"@spec a(u8, u8) :: u8\ndef a(x, y) do\nx + y\nend\ndefinstance i do\nticks(1) |> map(&a/2) |> run()\nend",
             ~r/a takes 2 arguments: transform\(init, &a\/2\)/}
          ] do
        source = if source =~ "definstance", do: source, else: source <> "\n@spec i(stream(u8)) :: stream(u8)\ndefinstance i(xs), do: map(xs, &f/1)"
        assert_raise CompileError, msg, fn -> calling(source, %{"EHLS_SOC" => "litex"}) end
      end
    end
  end

  describe "case, cond, clauses and wide values" do
    defp syntax(source, env \\ %{}) do
      mod = "SyntaxCase#{System.unique_integer([:positive])}"

      with_env(env, fn ->
        Code.compile_string("""
        defmodule #{mod} do
          use EHLS
          #{source}
        end
        """, "syntax.ex")
      end)

      Module.concat([mod])
    end

    test "several clauses on the CPU, a callee defined below its caller" do
      m =
        syntax("""
        @spec f(u8) :: u8
        def f(x) do
          g(x) + 1
        end
        @spec g(u8) :: u8
        def g(0) do
          200
        end
        def g(x) when x < 16 do
          x * 2
        end
        def g(x) do
          x >>> 1
        end
        """)

      assert m.g(0) == 200 and m.g(3) == 6 and m.g(32) == 16
      assert m.f(0) == 201
    end

    test "integer module attributes in nested case patterns and clause heads" do
      hw = Path.join(@tmp, "attribute_patterns")

      source = """
        @high_bit 1 <<< 23

        @spec next_leds(u1, u1, u32) :: u32
        def next_leds(move_left, move_right, leds) do
          case {move_left, {move_right, leds}} do
            {0, {1, @high_bit}} -> 1
            {0, {1, _}} -> leds <<< 1
            _ -> leds
          end
        end

        @spec next_leds_by_clause(u1, u1, u32) :: u32
        def next_leds_by_clause(0, 1, @high_bit) do
          1
        end

        def next_leds_by_clause(0, 1, leds) do
          leds <<< 1
        end

        def next_leds_by_clause(_left, _right, leds) do
          leds
        end

        @spec step(u32) :: u32
        def step(leds) do
          next_leds(0, 1, leds) + next_leds_by_clause(0, 1, leds)
        end
      """

      m = syntax(source, %{"EHLS_OUT_DIR" => hw})

      for function <- [:next_leds, :next_leds_by_clause] do
        assert apply(m, function, [0, 1, 1 <<< 23]) == 1
        assert apply(m, function, [0, 1, 2]) == 4
        assert apply(m, function, [1, 1, 1 <<< 23]) == 1 <<< 23
      end

      [mlir] = Path.wildcard(Path.join(hw, "*_step.mlir"))
      assert File.read!(mlir) =~ "arith.constant 8388608"
    end

    test "boolean and tuple module attributes in patterns" do
      source = """
        @on true
        @origin {5, 0}
        @k 7

        @spec pick(u8, u8) :: u8
        def pick(x, _y) do
          case x == 5 do
            @on -> 1
            _ -> 0
          end
        end

        @spec at_origin({u8, u8}) :: u8
        def at_origin(@origin) do
          1
        end

        def at_origin(_p) do
          0
        end

        @spec last(u8) :: u8
        def last(@k) do
          1
        end

        def last(_x) do
          0
        end

        # one argument: a circuit of its own, with every pattern above in it
        @spec step({u8, u8}) :: u8
        def step({x, y}) do
          pick(x, y) + at_origin({x, y}) + last(x)
        end
      """

      hw = Path.join(@tmp, "attribute_patterns2")
      File.rm_rf!(hw)
      m = syntax(source, %{"EHLS_OUT_DIR" => hw})

      assert {m.pick(5, 0), m.pick(4, 0)} == {1, 0}
      assert {m.at_origin({5, 0}), m.at_origin({5, 1})} == {1, 0}
      assert {m.last(7), m.last(5)} == {1, 0}
      assert {m.step({5, 0}), m.step({7, 1}), m.step({5, 1})} == {2, 1, 1}

      [mlir] = Path.wildcard(Path.join(hw, "*_step.mlir"))
      mlir = File.read!(mlir)
      # @on: x == 5 compared with true; @origin: 5 and 0; @k: 7
      assert mlir =~ "arith.constant true"
      assert mlir =~ ~r/arith.cmpi eq, %v\d+, %v\d+ : i1/
      assert mlir =~ ~r/arith.constant 7 : i8/
    end

    # the function placed: one no instance places need not be a circuit
    defp mapped(source, stage \\ "map(xs, &f/1)"), do: source <> "\n@spec i(stream(u32)) :: stream(u32)\ndefinstance i(xs), do: #{stage}"

    test "a pattern's attribute that is not an integer, a boolean or a tuple of them stops the compile at its line" do
      for {source, msg} <- [
            {"@k [1]\n@spec f(u8) :: u8\ndef f(x) do\ncase x do\n@k -> 1\n_ -> 0\nend\nend", ~r/syntax.ex:7: a pattern cannot match @k \(\[1\]\)/}
          ] do
        assert_raise CompileError, msg, fn -> syntax(mapped(source)) end
      end
    end

    test "a circuit needs a value for every input" do
      hw = %{"EHLS_OUT_DIR" => Path.join(@tmp, "syntax")}

      for {source, msg} <- [
            {"@spec f(u8) :: u8\ndef f(x) do\ncase x do\n0 -> 1\n1 -> 2\nend\nend", ~r/syntax.ex:7: case: the last clause must match everything/},
            {"@spec f(u8) :: u8\ndef f(x) do\ncond do\nx > 1 -> 1\nend\nend", ~r/cond: the last clause must be true/},
            {"@spec g(u8) :: u8\ndef g(0) do\n1\nend\n@spec g(u8) :: u8\ndef g(1) do\n2\nend\n@spec f(u8) :: u8\ndef f(x), do: g(x)", ~r/the last clause must match everything/},
            {"@spec f(u8) :: u8\ndef f(x) do\ncase x do\n[] -> 1\n_ -> 2\nend\nend", ~r/cannot match \[\]/}
          ] do
        assert_raise CompileError, msg, fn -> syntax(mapped(source), hw) end
      end
    end

    test "what cannot be merged or called stops the compile" do
      for {source, msg} <- [
            {"@spec f(u8) :: u8\ndef f(x) do\ng(x)\nend\n@spec g(u8) :: u8\ndef g(x) do\nf(x)\nend", ~r/it calls itself, through/},
            {"@spec f(u8, tuple(u8, 4)) :: {[u8], tuple(u8, 4)}\ndef f(x, m) when x > 1 do\n{[x], m}\nend", ~r/a function with a tuple\(t, n\) in its state has one clause/},
            {"@spec f(u8, u8, u40) :: {[u8], u8}\ndef f(x, n, p) do\nif x > p, do: {[x], n}, else: {[], n}\nend", ~r/a level is up to 32 bits/}
          ] do
        assert_raise CompileError, msg, fn -> syntax(mapped(source, if(source =~ "def f(x)", do: "map(xs, &f/1)", else: "transform(xs, 0, &f/2)"))) end
      end
    end

    test "a kernel with a value over 32 bits has 64-bit ports" do
      hw = Path.join(@tmp, "wide")
      File.rm_rf!(hw)

      m =
        syntax(
          """
          @spec mul48(u24, u24) :: u48
          def mul48(a, b) do
            a * b
          end
          @spec wider(u40) :: u40
          def wider(x) do
            x + 1 &&& 0xFF_FFFF_FFFF
          end
          @spec k(u32) :: u32
          def k(x) do
            wider(mul48(x, 1000)) >>> 8
          end
          """,
          %{"EHLS_OUT_DIR" => hw}
        )

      assert m.wider(0xFF_FFFF_FFFF) == 0
      assert m.k(0xFFFFFF) == Bitwise.bsr(0xFFFFFF * 1000 + 1, 8)
      # mul48 takes two arguments, so only other functions call it; wider and k are kernels
      lanes = for f <- Path.wildcard(Path.join(hw, "*.sig")), into: %{}, do: (sig = JSON.decode!(File.read!(f)); {sig["function"], sig["lane"]})
      assert lanes == %{"wider" => 64, "k" => 32}
      [mlir] = Path.wildcard(Path.join(hw, "*_wider.mlir"))
      assert File.read!(mlir) =~ "%arg0: i64"
    end
  end

  describe "types at the links" do
    defp linked(body, spec \\ "stream(u8)) :: stream(u8)") do
      mod = "LinkCase#{System.unique_integer([:positive])}"

      with_env(%{"EHLS_SOC" => "litex"}, fn ->
        Code.compile_string("""
        defmodule #{mod} do
          use EHLS
          @spec wide(u32) :: u32
          def wide(x) do
            x
          end
          @spec small(u8) :: u8
          def small(x) do
            x
          end
          @spec u16f(u16) :: u16
          def u16f(x) do
            x
          end
          @spec s16f(s16) :: s16
          def s16f(x) do
            x
          end
          @spec pair({u8, u8}) :: {u8, u8}
          def pair(x) do
            x
          end
          @spec pair16({u16, s16}) :: {u16, s16}
          def pair16(x) do
            x
          end
          @spec low(u32) :: u8
          def low(x) do
            x
          end
          @spec i(#{spec}
          definstance i(x) do
            #{body}
          end
        end
        """, "links.ex")
      end)
    end

    test "widening that keeps the value goes" do
      assert EHLS.Pipeline.widens?({8, false}, {16, false})
      assert EHLS.Pipeline.widens?({8, false}, {9, true})
      assert EHLS.Pipeline.widens?({16, true}, {18, true})
      refute EHLS.Pipeline.widens?({8, false}, {8, true})
      refute EHLS.Pipeline.widens?({8, true}, {16, false})
      refute EHLS.Pipeline.widens?({16, false}, {8, false})
      assert EHLS.Pipeline.widens?({:tuple, [{8, false}, {8, false}]}, {:tuple, [{16, false}, {16, true}]})
      refute EHLS.Pipeline.widens?({:tuple, [{8, false}]}, {8, false})

      for {body, spec} <- [{"x |> map(&small/1) |> map(&u16f/1)", "stream(u8)) :: stream(u16)"}, {"x |> map(&small/1) |> map(&s16f/1)", "stream(u8)) :: stream(s16)"},
                           {"x |> map(&pair/1) |> map(&pair16/1)", "stream({u8, u8})) :: stream({u16, s16})"}, {"x |> map(&wide/1) |> map(&low/1)", "stream(u32)) :: stream(u8)"},
                           {"x |> map(&wide/1) |> hold(:v)", "stream(u32)) :: :ok"}, {"x |> map(&small/1) |> run()", "stream(u8)) :: :ok"},
                           # and at the instance's ends
                           {"x |> map(&wide/1) |> map(&low/1)", "stream(u8)) :: stream(u32)"}, {"x |> map(&s16f/1)", "stream(u8)) :: stream(s18)"}] do
        assert [{_, _}] = linked(body, spec)
      end
    end

    test "what would change a value stops the compile, at the consumer's line" do
      for {body, msg} <- [
            {"x\n|> map(&wide/1)\n|> map(&small/1)", ~r/links.ex:\d+: definstance: wide gives u32 and small takes u8, which would change the value/},
            {"x |> map(&s16f/1) |> map(&u16f/1)", ~r/s16f gives s16 and u16f takes u16/},
            {"x |> map(&wide/1)", ~r/its @spec says `:: stream\(u8\)`, and its functions give stream\(u32\), which would change the value/},
            {"x |> map(&s16f/1) |> map(&wide/1)", ~r/s16f gives s16 and wide takes u32/},
            {"x |> map(&pair/1) |> map(&small/1)", ~r/pair gives \{u8, u8\} and small takes u8/},
            {"x |> map(&small/1) |> map(&pair/1)", ~r/small gives u8 and pair takes \{u8, u8\}/}
          ] do
        assert_raise CompileError, msg, fn -> linked(body) end
      end
    end

    test "latest(n) gives what comes in: its type, its values' widths; on the CPU every element" do
      hw = Path.join(@tmp, "latest")
      File.rm_rf!(hw)

      with_env(%{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}, fn ->
        Code.compile_string("""
        defmodule LatestCase do
          use EHLS
          @spec pair(u8) :: {u9, s8}
          def pair(x) do
            {x + 1, -x}
          end
          @spec wide({u16, s16}) :: s17
          def wide(p) do
            {a, b} = p
            a + b
          end
          @spec i(stream(u8)) :: stream(s17)
          definstance i(x) do
            x |> map(&pair/1) |> latest(480) |> map(&wide/1)
          end
        end
        """, "latest.ex")
      end)

      p = Path.wildcard(Path.join(hw, "*.pipeline")) |> hd() |> File.read!() |> JSON.decode!()
      assert [_, %{"block" => "latest", "args" => [480], "fields" => [[9, false], [8, true]]}, _] = p["stages"]
      assert [%{"type" => ["u9", "s8"]}, %{"type" => ["u9", "s8"]}] = p["links"]

      # on the CPU every element passes
      Code.compile_string("""
      defmodule LatestCPUCase do
        use EHLS
        @spec pair(u8) :: {u9, s8}
        def pair(x) do
          {x + 1, -x}
        end
        @spec wide({u16, s16}) :: s17
        def wide(p) do
          {a, b} = p
          a + b
        end
        @spec i(stream(u8)) :: stream(s17)
        definstance i(x), on: :cpu do
          x |> map(&pair/1) |> latest(480) |> map(&wide/1)
        end
      end
      """, "latest_cpu.ex")

      assert LatestCPUCase.i([1, 2, 3]) == [1, 1, 1]

      # first in a pipe: after a join it takes the join's type; on the CPU it goes there too
      hw2 = Path.join(@tmp, "latest_join")
      File.rm_rf!(hw2)

      source = fn mod, place ->
        """
        defmodule #{mod} do
          use EHLS
          @spec mix(u8, u8) :: {u9, s8}
          def mix(a, b) do
            {a + b, -a}
          end
          @spec wide({u16, s16}) :: s17
          def wide(p) do
            {a, b} = p
            a + b
          end
          @spec i(stream(u8), stream(u8)) :: stream(s17)
          definstance i(a, b)#{place} do
            zip_with(a, b, &mix/2) |> latest(4) |> map(&wide/1)
          end
        end
        """
      end

      with_env(%{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw2}, fn -> Code.compile_string(source.("LatestJoinCase", ""), "latest_join.ex") end)
      p = Path.wildcard(Path.join(hw2, "*.pipeline")) |> hd() |> File.read!() |> JSON.decode!()
      assert %{"fields" => [[9, false], [8, true]]} = Enum.find(p["stages"], &(&1["block"] == "latest"))

      Code.compile_string(source.("LatestJoinCPUCase", ", on: :cpu"), "latest_join_cpu.ex")
      assert LatestJoinCPUCase.i([1, 2], [3, 4]) == [3, 4]

      # first after the instance's input: the type of the @spec
      hw4 = Path.join(@tmp, "latest_first")
      File.rm_rf!(hw4)

      with_env(%{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw4}, fn ->
        Code.compile_string("""
        defmodule LatestCase4 do
          use EHLS
          @spec half(u12) :: u11
          def half(x) do
            x >>> 1
          end
          @spec i(stream(u12)) :: stream(u11)
          definstance i(x) do
            x |> latest(4) |> map(&half/1)
          end
        end
        """, "latest4.ex")
      end)

      p = Path.wildcard(Path.join(hw4, "*.pipeline")) |> hd() |> File.read!() |> JSON.decode!()
      assert %{"fields" => [[12, false]]} = Enum.find(p["stages"], &(&1["block"] == "latest"))

      # what comes out of it goes on as what came in: a type it would change stops the compile
      assert_raise CompileError, ~r/latest gives \{u9, s8\} and narrow takes \{u8, s8\}/, fn ->
        with_env(%{"EHLS_SOC" => "litex"}, fn ->
          Code.compile_string("""
          defmodule LatestCase2 do
            use EHLS
            @spec pair(u8) :: {u9, s8}
            def pair(x) do
              {x + 1, -x}
            end
            @spec narrow({u8, s8}) :: u8
            def narrow(p) do
              {a, _} = p
              a
            end
            @spec i(stream(u8)) :: stream(u8)
            definstance i(x) do
              x |> map(&pair/1) |> latest(4) |> map(&narrow/1)
            end
          end
          """, "latest2.ex")
        end)
      end

      assert_raise CompileError, ~r/latest\(n\), the elements of a frame/, fn ->
        with_env(%{"EHLS_SOC" => "litex"}, fn ->
          Code.compile_string("""
          defmodule LatestCase3 do
            use EHLS
            @spec pair(u8) :: u8
            def pair(x) do
              x
            end
            @spec i(stream(u8)) :: stream(u32)
            definstance i(x) do
              x |> map(&pair/1) |> latest(0)
            end
          end
          """, "latest3.ex")
        end)
      end
    end

    test "the description has the types" do
      hw = Path.join(@tmp, "linktypes")
      File.rm_rf!(hw)

      with_env(%{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}, fn ->
        Code.compile_string("""
        defmodule LinkTypesCase do
          use EHLS
          @spec small(u8) :: u8
          def small(x) do
            x
          end
          @spec s(u16) :: s18
          def s(x) do
            x
          end
          @spec i(stream(u8)) :: stream(s18)
          definstance i(x) do
            x |> map(&small/1) |> map(&s/1)
          end
        end
        """)
      end)

      p = Path.wildcard(Path.join(hw, "*.pipeline")) |> hd() |> File.read!() |> JSON.decode!()
      assert [%{"type" => "u8"}] = p["links"]
      assert [%{"type" => "u8"}] = p["inputs"]
      assert p["output_type"] == "s18"
    end
  end

  describe "stream functions of another module (#105)" do
    @remote_lib """
    defmodule RemoteLib do
      use EHLS
      import EHLS.Stream
      @taps [1, 2, 3, 4]
      @shift 1
      @spec tap(u8, {u2, tuple(u8, 4)}, u8) :: {[u16], {u2, tuple(u8, 4)}}
      def tap(x, {pos, h}, k) do
        {[(elem(h, pos) * Enum.at(@taps, pos) + k) >>> @shift], {pos + 1 &&& 3, put_elem(h, pos, x)}}
      end
      @spec odd?(u16) :: u1
      def odd?(x) do
        x &&& 1
      end
      @spec chain(stream(u8), u8) :: stream(u16)
      def chain(x, k) do
        x |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &tap(&1, &2, k)) |> filter(&odd?/1)
      end
      @spec own(stream(u8)) :: stream(u16)
      definstance own(x), on: :cpu do
        x |> chain(3)
      end
    end
    """

    test "Mod.chain(...) places Mod's stages here: as Mod's own instance, its kernels made here" do
      hw = Path.join(@tmp, "remote")
      File.rm_rf!(hw)

      with_env(%{"EHLS_OUT_DIR" => hw}, fn ->
        Code.compile_string(@remote_lib <> """
        defmodule RemoteUser do
          use EHLS
          @spec double(u16) :: u17
          def double(x) do
            x * 2
          end
          @spec mine(stream(u8)) :: stream(u17)
          definstance mine(x), on: :cpu do
            x |> RemoteLib.chain(3) |> map(&double/1)
          end
        end
        """, "remote.ex")
      end)

      xs = Enum.to_list(1..40)
      assert RemoteUser.mine(xs) == Enum.map(RemoteLib.own(xs), &(&1 * 2))
      assert RemoteLib.own(xs) != []
      # the stages' kernels, made in the module that places them
      names = hw |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".mlir"))
      assert Enum.any?(names, &String.starts_with?(&1, "remote_user_tap__m_h"))
    end

    test "a name both here and in the other module stops the compile" do
      assert_raise CompileError, ~r/RemoteLib2's functions used here come with its other ones, and RemoteUser2 has tap too/, fn ->
        Code.compile_string(String.replace(@remote_lib, "RemoteLib", "RemoteLib2") <> """
        defmodule RemoteUser2 do
          use EHLS
          @spec tap(u8) :: u8
          def tap(x) do
            x
          end
          @spec mine(stream(u8)) :: stream(u16)
          definstance mine(x), on: :cpu do
            x |> RemoteLib2.chain(3)
          end
        end
        """, "remote2.ex")
      end
    end
  end

  describe "functions of another module (#181)" do
    test "&Mod.f/n placed in a definstance, Mod.f(x) called in a function: as Mod's own" do
      with_env(%{"EHLS_OUT_DIR" => Path.join(@tmp, "remote3")}, fn ->
        Code.compile_string(String.replace(@remote_lib, "RemoteLib", "RemoteLib3") <> """
        defmodule RemoteUser3 do
          use EHLS
          @spec plus_odd(u16) :: u17
          def plus_odd(x) do
            x + RemoteLib3.odd?(x)
          end
          @spec mine(stream(u8)) :: stream(u17)
          definstance mine(x), on: :cpu do
            x |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &RemoteLib3.tap(&1, &2, 3)) |> filter(&RemoteLib3.odd?/1)
            |> map(&plus_odd/1)
          end
        end
        """, "remote3.ex")
      end)

      # (each instance once: an instance on the CPU keeps its state from one call to the next)
      xs = Enum.to_list(1..40)
      expected = Enum.map(RemoteLib3.own(xs), &(&1 + 1))
      assert expected != []
      assert RemoteUser3.mine(xs) == expected
    end

    test "on the FPGA: another module's step placed, and called in a function, make the circuits of local ones" do
      hw = Path.join(@tmp, "remote_fpga")
      File.rm_rf!(hw)

      funs = """
        @spec inc(u8) :: u8
        def inc(x) do
          x + 1
        end
        @spec step(u8, u8) :: {[u8], u8}
        def step(x, s) do
          {[s], inc(x) + s}
        end
      """

      package = fn name, user ->
        """
        defmodule #{name} do
          @behaviour EHLS.Blocks
          def soc, do: :litex
          def gateware, do: "#{String.downcase(name)}"
          def blocks, do: %{}
          def peripherals, do: []
          def circuits, do: [#{user}]
          def endpoints(_), do: %{a: {:register, :w, 8}, b: {:register, :r, 8}, c: {:register, :r, 8}}
        end
        """
      end

      with_env(%{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}, fn ->
        Code.compile_string("""
        defmodule RemoteStep do
          use EHLS
        #{funs}
        end
        #{package.("RemoteStepPkg", "RemoteStepUser")}
        defmodule RemoteStepUser do
          use EHLS, blocks: [RemoteStepPkg]
          @spec outer(u8, u8) :: {[u8], u8}
          def outer(x, s) do
            {[s], RemoteStep.inc(x) * s}
          end
          definstance x, on: :fpga do
            input(:a) |> to_clocked(:sys) |> transform(0, &RemoteStep.step/2) |> output(:b)
          end
          definstance y, on: :fpga do
            input(:a) |> to_clocked(:sys) |> transform(0, &outer/2) |> output(:c)
          end
        end
        #{package.("LocalStepPkg", "LocalStepUser")}
        defmodule LocalStepUser do
          use EHLS, blocks: [LocalStepPkg]
        #{funs}
          @spec outer(u8, u8) :: {[u8], u8}
          def outer(x, s) do
            {[s], inc(x) * s}
          end
          definstance x, on: :fpga do
            input(:a) |> to_clocked(:sys) |> transform(0, &step/2) |> output(:b)
          end
          definstance y, on: :fpga do
            input(:a) |> to_clocked(:sys) |> transform(0, &outer/2) |> output(:c)
          end
        end
        """, "remote_fpga.ex")
      end)

      circuits = fn prefix ->
        for f <- Path.wildcard(Path.join(hw, "#{prefix}_*.comb.mlir")) |> Enum.sort(),
            do: f |> File.read!() |> String.replace(prefix, "M")
      end

      remote = circuits.("remote_step_user")
      assert length(remote) == 2
      assert remote == circuits.("local_step_user")
    end

    @provider """
    defmodule PROVIDER do
      use EHLS
      @shift 1
      @spec pick(u8) :: u8
      def pick(0) do
        7
      end
      def pick(x) do
        (x + 1) >>> @shift
      end
      def pick(x, y), do: x + y
      @spec own(stream(u8)) :: stream(u8)
      definstance own(x), on: :cpu do
        x |> map(&pick/1)
      end
    end
    """

    defp provider(name), do: String.replace(@provider, "PROVIDER", name)

    test "a function of several clauses, through an alias that is later bound again" do
      Code.compile_string(provider("Provider5") <> """
      defmodule RemoteUser5 do
        use EHLS
        alias Provider5, as: Steps
        @spec mine(stream(u8)) :: stream(u8)
        definstance mine(x), on: :cpu do
          x |> map(&Steps.pick/1)
        end
        alias Enum, as: Steps
      end
      """, "remote5.ex")

      xs = [0, 1, 4, 9]
      expected = Provider5.own(xs)
      assert expected == [7, 1, 2, 5]
      assert RemoteUser5.mine(xs) == expected
    end

    test "only a function of a circuit of the arity written: &Mod.f/2 of a def without a @spec is not f/1" do
      assert_raise CompileError, ~r/&Provider6.pick\/1 is no function of a circuit/, fn ->
        Code.compile_string(provider("Provider6") <> """
        defmodule RemoteUser6 do
          use EHLS
          @spec mine(stream(u8)) :: stream(u8)
          definstance mine(x), on: :cpu do
            x |> map(&Provider6.pick/2)
          end
        end
        """, "remote6.ex")
      end
    end

    test "an attribute set to nil here is one of another value" do
      assert_raise CompileError, ~r/Provider7's functions read @shift, which RemoteUser7 has of another value/, fn ->
        Code.compile_string(provider("Provider7") <> """
        defmodule RemoteUser7 do
          use EHLS
          @shift nil
          @spec mine(stream(u8)) :: stream(u8)
          definstance mine(x), on: :cpu do
            x |> map(&Provider7.pick/1)
          end
        end
        """, "remote7.ex")
      end
    end

    test "a plain function here of a name brought in stops the compile" do
      assert_raise CompileError, ~r/Provider8's functions used here come with its other ones, and RemoteUser8 has pick too/, fn ->
        Code.compile_string(provider("Provider8") <> """
        defmodule RemoteUser8 do
          use EHLS
          def pick(x), do: x + 11
          @spec mine(stream(u8)) :: stream(u8)
          definstance mine(x), on: :cpu do
            x |> map(&Provider8.pick/1)
          end
        end
        """, "remote8.ex")
      end
    end

    test "an attribute nil in the module brought in is a value" do
      assert_raise CompileError, ~r/NilFlag's functions read @flag, which NilFlagUser has of another value/, fn ->
        Code.compile_string("""
        defmodule NilFlag do
          use EHLS
          @flag nil
          @spec f(u8) :: u8
          def f(x) do
            if @flag, do: x + 1, else: x + 2
          end
        end
        defmodule NilFlagUser do
          use EHLS
          @flag true
          @spec mine(stream(u8)) :: stream(u8)
          definstance mine(x), on: :cpu do
            x |> map(&NilFlag.f/1)
          end
        end
        """, "nilflag.ex")
      end
    end

    test "a piped call of a plain function is not taken for the function of one argument less" do
      Code.compile_string(provider("Provider9") <> """
      defmodule RemoteUser9 do
        use EHLS
        @spec plain(u8) :: u8
        def plain(x) do
          x |> Provider9.pick(2)
        end
        @spec mine(stream(u8)) :: stream(u8)
        definstance mine(x), on: :cpu do
          x |> map(&Provider9.pick/1)
        end
      end
      """, "remote9.ex")

      # (on the CPU a function runs as Elixir: Provider9's plain pick/2)
      assert RemoteUser9.plain(5) == 7
      assert RemoteUser9.mine([4]) == [2]
    end

    test "two modules defining one name differently stop the compile" do
      assert_raise CompileError, ~r/pick comes from two modules whose functions are used here/, fn ->
        Code.compile_string(provider("Provider10") <> String.replace(provider("Provider11"), "x + 1", "x + 3") <> """
        defmodule RemoteUser10 do
          use EHLS
          @spec mine(stream(u8)) :: stream(u8)
          definstance mine(x), on: :cpu do
            x |> map(&Provider10.pick/1) |> map(&Provider11.pick/1)
          end
        end
        """, "remote10.ex")
      end
    end

    test "resolved where written: a plain module's call stays its own when the alias later names an EHLS module" do
      Code.compile_string("""
      defmodule PlainSteps do
        def f(x), do: x + 100
      end
      defmodule EhlsSteps do
        use EHLS
        @spec f(u8) :: u8
        def f(x) do
          x + 1
        end
      end
      defmodule LateAlias do
        use EHLS
        alias PlainSteps, as: Steps
        @spec g(u8) :: u8
        def g(x) do
          Steps.f(x)
        end
        alias EhlsSteps, as: Steps
        @spec h(u8) :: u8
        def h(x) do
          Steps.f(x)
        end
      end
      """, "late_alias.ex")

      assert LateAlias.g(3) == 103
      assert LateAlias.h(3) == 4
    end

    test "a division of another module's call is no capture" do
      Code.compile_string("""
      defmodule TenProvider do
        use EHLS
        @spec ten(u8) :: u8
        def ten(x) do
          x
        end
        def ten(), do: 10
      end
      defmodule Divides do
        use EHLS
        @spec h(u8) :: u8
        def h(x) do
          x + trunc(TenProvider.ten() / 1)
        end
      end
      """, "divides.ex")

      assert Divides.h(1) == 11
    end

    test "the same definition from two modules, on other lines, is one" do
      Code.compile_string("""
      defmodule SameA do
        use EHLS
        @spec f(u8) :: u8
        def f(x) do
          x + 1
        end
      end
      defmodule SameB do
        use EHLS


        @spec f(u8) :: u8
        def f(x) do
          x + 1
        end
      end
      defmodule SameUser do
        use EHLS
        @spec mine(stream(u8)) :: stream(u8)
        definstance mine(x), on: :cpu do
          x |> map(&SameA.f/1) |> map(&SameB.f/1)
        end
      end
      """, "same.ex")

      assert SameUser.mine([1]) == [3]
    end

    test "an attribute 1.0 here is not the 1 of the module brought in" do
      assert_raise CompileError, ~r/IntAttr's functions read @v, which IntAttrUser has of another value/, fn ->
        Code.compile_string("""
        defmodule IntAttr do
          use EHLS
          @v 1
          @spec f(u8) :: u8
          def f(x) do
            x + @v
          end
        end
        defmodule IntAttrUser do
          use EHLS
          @v 1.0
          @spec mine(stream(u8)) :: stream(u8)
          definstance mine(x), on: :cpu do
            x |> map(&IntAttr.f/1)
          end
        end
        """, "intattr.ex")
      end
    end

    test "a module of this one's, defined above: &__MODULE__.Mod.f/1" do
      Code.compile_string("""
      defmodule Outer do
        use EHLS
        defmodule Inner do
          use EHLS
          @spec f(u8) :: u8
          def f(x) do
            x + 1
          end
        end
        @spec mine(stream(u8)) :: stream(u8)
        definstance mine(x), on: :cpu do
          x |> map(&__MODULE__.Inner.f/1)
        end
      end
      """, "outer.ex")

      assert Outer.mine([1]) == [2]
    end

    test "the same step with a tuple state from two modules is one function" do
      Code.compile_string("""
      defmodule TupleA do
        use EHLS
        @spec step(u8, tuple(u8, 2)) :: {[u8], tuple(u8, 2)}
        def step(x, {a, b}) do
          {[a + b], {b, x}}
        end
      end
      defmodule TupleB do
        use EHLS

        @spec step(u8, tuple(u8, 2)) :: {[u8], tuple(u8, 2)}
        def step(x, {a, b}) do
          {[a + b], {b, x}}
        end
      end
      defmodule TupleUser do
        use EHLS
        @spec mine(stream(u8)) :: stream(u8)
        definstance mine(x), on: :cpu do
          x |> transform({0, 0}, &TupleA.step/2) |> transform({0, 0}, &TupleB.step/2)
        end
      end
      """, "tuples.ex")

      assert length(TupleUser.mine([1, 2, 3, 4, 5])) == 5
    end

    test "definitions that differ in a literal's type, 1 and 1.0, are two" do
      assert_raise CompileError, ~r/f comes from two modules whose functions are used here/, fn ->
        Code.compile_string("""
        defmodule LitA do
          use EHLS
          @spec f(u8) :: u8
          def f(x) do
            if is_integer(1), do: x + 1, else: x + 2
          end
        end
        defmodule LitB do
          use EHLS
          @spec f(u8) :: u8
          def f(x) do
            if is_integer(1.0), do: x + 1, else: x + 2
          end
        end
        defmodule LitUser do
          use EHLS
          @spec mine(stream(u8)) :: stream(u8)
          definstance mine(x), on: :cpu do
            x |> map(&LitA.f/1) |> map(&LitB.f/1)
          end
        end
        """, "lits.ex")
      end
    end

    test "a name with __ is kept for the circuits EHLS makes" do
      assert_raise CompileError, ~r/a name with __ is kept for the circuits EHLS makes/, fn ->
        Code.compile_string("""
        defmodule Reserved do
          use EHLS
          @spec step__s(u8) :: u8
          def step__s(x) do
            x
          end
          @spec i(stream(u8)) :: stream(u8)
          definstance i(xs), do: map(xs, &step__s/1)
        end
        """, "reserved.ex")
      end
    end

    test "two functions whose circuits would have one name stop the compile" do
      assert_raise CompileError, ~r/pick\? and pick! would make circuits of one name/, fn ->
        Code.compile_string("""
        defmodule NamesA do
          use EHLS
          @spec pick?(u8) :: u8
          def pick?(x) do
            x
          end
        end
        defmodule NamesB do
          use EHLS
          @spec pick!(u8) :: u8
          def pick!(x) do
            x + 1
          end
        end
        defmodule NamesUser do
          use EHLS
          @spec mine(stream(u8)) :: stream(u8)
          definstance mine(x), on: :cpu do
            x |> map(&NamesA.pick?/1) |> map(&NamesB.pick!/1)
          end
        end
        """, "names.ex")
      end
    end

    test "a captured function's name both here and in its module stops the compile" do
      assert_raise CompileError, ~r/RemoteLib4's functions used here come with its other ones, and RemoteUser4 has odd\? too/, fn ->
        Code.compile_string(String.replace(@remote_lib, "RemoteLib", "RemoteLib4") <> """
        defmodule RemoteUser4 do
          use EHLS
          @spec odd?(u16) :: u1
          def odd?(x) do
            x &&& 1
          end
          @spec mine(stream(u16)) :: stream(u1)
          definstance mine(x), on: :cpu do
            x |> map(&RemoteLib4.odd?/1)
          end
        end
        """, "remote4.ex")
      end
    end
  end

  describe "stream functions" do
    defp streams(source, env \\ %{"EHLS_SOC" => "litex"}) do
      mod = "StreamCase#{System.unique_integer([:positive])}"

      with_env(env, fn ->
        Code.compile_string("""
        defmodule #{mod} do
          use EHLS
          import EHLS.Stream
          @spec double(s16) :: s18
          def double(x) do
            x * 2
          end
          @spec sum(s16, s32) :: {[s32], s32}
          def sum(x, s) do
            {[s + x], s + x}
          end
          @spec scaled(s16, u8) :: s32
          def scaled(x, k) do
            x * k
          end
          @spec every2(s16, u1) :: {[s16], u1}
          def every2(x, on) do
            if on == 1, do: {[x], 0}, else: {[], 1}
          end
          @spec upto3(s16, u2) :: {list(s16, 3), u2}
          def upto3(x, n) do
            {if(n == 0, do: [], else: if(n == 1, do: [x], else: [x, -x | if(n == 3, do: [n], else: [])])), n + 1 &&& 3}
          end
          @spec avg(tuple(s16, 2)) :: s18
          def avg(w) do
            elem(w, 0) + elem(w, 1)
          end
          @spec tup(s16) :: {s16, s16}
          def tup(x) do
            {x, -x}
          end
          #{source}
        end
        """, "streams.ex")
      end)

      Module.concat([mod])
    end

    test "on the CPU: a list in, a list out, from the initial state each call" do
      m =
        streams("""
        @spec doubled(stream(s16)) :: stream(s18)
        def doubled(x) do
          x |> map(&double/1)
        end
        @spec running(stream(s16)) :: stream(s32)
        def running(x) do
          x |> transform(0, &sum/2)
        end
        @spec from_ten(stream(s16)) :: stream(s32)
        def from_ten(x) do
          x |> transform(10, &sum/2)
        end
        @spec with_level(stream(s16), u8) :: stream(s32)
        def with_level(x, k) do
          x |> map(&scaled(&1, k))
        end
        @spec halves(stream(s16)) :: stream(s16)
        def halves(x) do
          x |> transform(0, &every2/2)
        end
        @spec windowed(stream(s16)) :: stream(s18)
        def windowed(x) do
          x |> chunk_every(2, 2, :discard) |> map(&avg/1)
        end
        @spec nested(stream(s16)) :: stream(s32)
        def nested(x) do
          x |> halves() |> running()
        end
        @spec tuples(stream(s16)) :: stream({s16, s16})
        def tuples(x) do
          x |> map(&tup/1)
        end
        @spec lists(stream(s16)) :: stream(s32)
        def lists(x) do
          x |> transform(0, &upto3/2) |> transform(0, &sum/2)
        end
        """)

      assert Enum.to_list(m.doubled([1, -2, 3])) == [2, -4, 6]
      assert Enum.to_list(m.doubled([])) == []
      assert Enum.to_list(m.running([1, 2, 3])) == [1, 3, 6]
      assert Enum.to_list(m.running([1, 2, 3])) == [1, 3, 6]
      assert Enum.to_list(m.from_ten([1, 2])) == [11, 13]
      assert Enum.to_list(m.with_level([1, 2], 3)) == [3, 6]
      assert Enum.to_list(m.halves([1, 2, 3, 4, 5])) == [2, 4]
      assert Enum.to_list(m.windowed([1, 2, 3, 4])) == [3, 7]
      assert Enum.to_list(m.nested([1, 2, 3, 4])) == [2, 6]
      assert Enum.to_list(m.tuples([1, -2])) == [{1, -1}, {-2, 2}]
      # an output list: none, one, two, three elements (2, 3 -3, 4 -4 3), then none again; their running sum
      assert Enum.to_list(m.lists([1, 2, 3, 4, 5])) == [2, 5, 2, 6, 2, 5]
    end

    test "in an instance: its stages in place, one circuit per use" do
      hw = Path.join(@tmp, "streamfn")
      File.rm_rf!(hw)

      streams(
        """
        @spec running(stream(s16)) :: stream(s32)
        def running(x) do
          x |> transform(0, &sum/2)
        end
        @spec windowed(stream(s16)) :: stream(s18)
        def windowed(x) do
          x |> chunk_every(2, 2, :discard) |> map(&avg/1)
        end
        @spec a(stream(s16)) :: :ok
        definstance a(x) do
          x |> running() |> run()
        end
        definstance b do
          ticks(10) |> map(&low16/1) |> windowed() |> map(&widen/1) |> map(&windowed2/1) |> run()
        end
        @spec low16(u32) :: s16
        def low16(x) do
          x
        end
        @spec widen(s18) :: s16
        def widen(x) do
          x
        end
        @spec windowed2(s16) :: s16
        def windowed2(x) do
          x
        end
        @spec twice(stream(s16)) :: stream(s32)
        definstance twice(x) do
          x |> running() |> map(&low/1) |> running()
        end
        @spec low(s32) :: s16
        def low(x) do
          x
        end
        """,
        %{"EHLS_SOC" => "litex", "EHLS_RUNTIME" => "EHLS.TestRuntime", "EHLS_OUT_DIR" => hw}
      )

      priv = :code.priv_dir(:elixir_hls) |> to_string()
      {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), hw])
      pipes = Path.join(hw, "pipelines.json") |> File.read!() |> JSON.decode!() |> Map.new(&{&1["name"], &1})
      names = fn p -> for st <- pipes[p]["stages"], do: st["kernel"] || st["block"] end
      assert [_, "run"] = names.("a")
      assert length(names.("b")) == 6
      [k1, _, k2] = names.("twice")
      assert k1 == k2 and k1 =~ "sum"

    end

    test "what cannot be stops the compile" do
      for {source, msg} <- [
            {"@spec f(stream(s16)) :: stream(s16)\ndef f(x) do\nx\nend\n@spec i(stream(s16)) :: :ok\ndefinstance i(y) do\ny |> f() |> run()\nend", ~r/nothing happens to x/},
            {"@spec f(stream(s16)) :: stream(s16)\ndef f(x) do\nx |> map(&double/1)\nend\n@spec i(stream(s16)) :: :ok\ndefinstance i(y) do\ny |> f() |> run()\nend", ~r/gives s16 and its last stage gives s18/},
            {"@spec f(stream(s32)) :: stream(s32)\ndef f(x) do\nx |> map(&double/1)\nend\n@spec i(stream(s32)) :: :ok\ndefinstance i(y) do\ny |> f() |> run()\nend", ~r/takes s32 and its first stage takes s16/},
            {"@spec f(stream(s16)) :: stream(s18)\ndef f(x) do\nx |> map(&double/1)\nend\ndefinstance i do\nticks(1) |> f() |> run()\nend", ~r/ticks gives u32 and f|ticks gives u32 and double takes s16/},
            {"@spec f(stream(s16)) :: stream(s18)\ndef f(x) do\nx |> map(&double/1)\nend\n@spec g(s16) :: s16\ndef g(x) do\nf(x)\nend\n@spec i(stream(s16)) :: :ok\ndefinstance i(y) do\ny |> map(&g/1) |> run()\nend", ~r/cannot call f/},
            {"@spec f(stream(s16)) :: stream(s18)\ndef f(x) do\nx |> map(&double/1)\nend\n@spec i(stream(u8)) :: :ok\ndefinstance i(y) do\ny |> f(1) |> run()\nend", ~r/takes its stream from the stage before it/}
          ] do
        assert_raise CompileError, msg, fn -> streams(source) end
      end
    end
  end

  describe "an instance's CPU ends" do
    defp instance(source, env \\ %{"EHLS_SOC" => "litex"}) do
      mod = "EndCase#{System.unique_integer([:positive])}"

      with_env(env, fn ->
        Code.compile_string("""
        defmodule #{mod} do
          use EHLS
          @spec gray(u32) :: u16
          def gray(x) do
            x + 1
          end
          @spec two({u32, u32}) :: u32
          def two(x) do
            {a, b} = x
            a + b
          end
          @spec every_other(u32, u1) :: {[u32], u1}
          def every_other(x, on) do
            if on == 1, do: {[x], 0}, else: {[], 1}
          end
          @spec fir(tuple(s16, 4)) :: s16
          def fir(w) do
            elem(w, 0) + elem(w, 3)
          end
          #{source}
        end
        """)
      end)

      Module.concat([mod])
    end

    defp description(source) do
      hw = Path.join(@tmp, "ends_#{System.unique_integer([:positive])}")
      File.rm_rf!(hw)
      instance(source, %{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw})
      priv = :code.priv_dir(:elixir_hls) |> to_string()
      {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), hw])
      Path.join(hw, "pipelines.json") |> File.read!() |> JSON.decode!()
    end

    test "the argument is the input, a stream at the end the output" do
      [both, sink, source, closed] =
        description("""
        @spec a_both(stream(u32)) :: stream(u16)
        definstance a_both(pixels), buffer: 64 do
          pixels |> map(&gray/1)
        end
        @spec b_sink(stream(u32)) :: :ok
        definstance b_sink(samples) do
          samples |> map(&gray/1) |> hold(:v)
        end
        definstance c_source, overflow: :drop do
          ticks(10) |> map(&gray/1)
        end
        definstance d_closed do
          ticks(10) |> map(&gray/1) |> run()
        end
        """)

      assert [%{"name" => "pixels", "to" => 0, "port" => 0}] = both["inputs"]
      assert both["output"] == %{"buffer" => 64, "overflow" => "wait"}
      assert both["ends"] == [%{"name" => "pixels", "dir" => "in", "index" => 0}, %{"name" => "out", "dir" => "out", "index" => 1}]
      assert [%{"name" => "samples"}] = sink["inputs"]
      assert sink["output"] == nil
      assert [%{"name" => "samples", "index" => 2}] = sink["ends"]
      assert source["inputs"] == [] and source["output"]["overflow"] == "drop"
      assert [%{"name" => "out", "index" => 3}] = source["ends"]
      assert closed["inputs"] == [] and closed["output"] == nil and closed["ends"] == []
    end

    test "the calls exist as the instance's ends say" do
      m =
        instance(
          """
          @spec both(stream(u32)) :: stream(u16)
          definstance both(x) do
            x |> map(&gray/1)
          end
          @spec sink(stream(u32)) :: :ok
          definstance sink(x) do
            x |> map(&gray/1) |> hold(:v)
          end
          definstance src do
            ticks(10) |> map(&gray/1)
          end
          definstance closed do
            ticks(10) |> map(&gray/1) |> run()
          end
          """,
          %{"EHLS_SOC" => "litex", "EHLS_RUNTIME" => "EHLS.TestRuntime"}
        )

      f = fn name, args -> function_exported?(m, name, args) end
      assert f.(:both, 1) and f.(:both, 2) and f.(:both, 3)
      assert_raise FunctionClauseError, fn -> m.closed(<<>>) end
      assert_raise FunctionClauseError, fn -> m.closed(:out, 4) end
      assert_raise FunctionClauseError, fn -> m.closed(:in, <<>>) end
      assert_raise FunctionClauseError, fn -> m.src(<<>>) end
      assert_raise FunctionClauseError, fn -> m.src(:in, <<>>) end
      assert_raise FunctionClauseError, fn -> m.sink(:out, 4) end
      assert_raise FunctionClauseError, fn -> m.sink(:request, :out, 4) end
    end

    test "what cannot work stops the compile" do
      for {source, msg} <- [
            {"@spec gray(stream({u32, u32})) :: stream(u32)\ndefinstance gray(x) do\nx |> map(&two/1)\nend", ~r/a function of this module has that name/},
            {"@spec out(stream(u32)) :: stream(u16)\ndefinstance out(out) do\nout |> map(&gray/1)\nend", ~r/cannot be called out/},
            {"@spec f(stream(u32), stream(u32)) :: stream(u16)\ndefinstance f(a, b) do\na |> map(&gray/1)\nend", ~r/nothing happens to b/},
            {"@spec f(stream(u32)) :: stream(u16)\ndefinstance f(x) do\nticks(10) |> map(&gray/1)\nend", ~r/nothing happens to x/},
            {"@spec f(stream(u32)) :: stream(u16)\ndefinstance f(x) do\nx\nend", ~r/nothing happens to x/},
            {"@spec f(stream(u32)) :: stream(u16)\ndefinstance f(x) do\nx |> ticks(10)\nend", ~r/ticks takes nothing/},
            {"definstance f do\nmap(&gray/1)\nend", ~r/gray takes a stream, and nothing comes before it/},
            {"definstance f, buffer: -1 do\nticks(1)\nend", ~r/number of elements/},
            {"definstance f, buffer: 8 do\nticks(1) |> run()\nend", ~r/is about a result/},
            {"definstance f, overflow: :maybe do\nticks(1)\nend", ~r/:wait or :drop/},
            {"definstance f, nope: 1 do\nticks(1)\nend", ~r/unknown option nope/}
          ] do
        assert_raise CompileError, msg, fn -> instance(source) end
      end

      assert_raise CompileError, ~r/a function of this module has that name/, fn ->
        with_env(%{"EHLS_SOC" => "litex"}, fn ->
          Code.compile_string("""
          defmodule NameClashCase do
            use EHLS
            @spec g(u32) :: u32
            def g(x) do
              x
            end
            @spec h(stream(u32)) :: stream(u32)
            definstance h(x) do
              x |> map(&g/1)
            end
            @spec h(u32) :: u32
            def h(x) do
              x
            end
          end
          """)
        end)
      end
    end

    test "a size follows from the rates when the stages say them" do
      chain = fn s -> Code.string_to_quoted!(s) end
      rates = %{g: {1, 1}, two: {1, 2}, e: nil}
      windows = %{fir: %{etype: {:s16, [], nil}, ret: {:s16, [], nil}}}
      rate = &EHLS.Pipeline.rate(chain.(&1), rates, windows, %{hold: {:level, 1, "x"}, blk: {:block, 0, "x"}})
      assert rate.("map(&g/1) |> g()") == {1, 1}
      assert rate.("g() |> map(&two/1)") == {1, 2}
      assert rate.("chunk_every(4, 4, :discard) |> map(&fir/1)") == {1, 4}
      # overlapping chunks begin after the first four: not known across calls
      assert rate.("chunk_every(4, 1, :discard) |> map(&fir/1)") == nil
      # chunks apart: one output per step
      assert rate.("chunk_every(4, 6, :discard) |> map(&fir/1)") == {1, 6}
      assert rate.("g() |> transform(0, &e/2)") == nil
      assert rate.("g() |> blk()") == nil
      assert EHLS.__out_size__([], <<0::96>>, 4, 1) == 3
      assert EHLS.__out_size__([], [1, 2, 3], 4, 2) == 6
      assert EHLS.__out_size__([out: 20], <<0::128>>, 4, nil) == 20
      assert EHLS.__out_size__([], <<0::72>>, 3, 1) == 3
      assert_raise ArgumentError, fn -> EHLS.__out_size__([], <<0::24>>, 2, 1) end
      assert_raise ErlangError, ~r/out_size_needed/, fn -> EHLS.__out_size__([], <<0::32>>, 4, nil) end
    end

    # what the driver does, for the code on the CPU
    defmodule FakeRuntime do
      def pipe_enable(_p, _on), do: :ok

      def end_send(_e, _p, _name, :busy_in, _bin), do: :busy
      def end_send(_e, _p, _name, :stopped_in, _bin), do: :stopped
      def end_send(_e, _p, _name, :silent, _bin), do: :ok

      def end_send(_e, _p, name, tag, _bin) do
        send(self(), {name, tag, :sent})
        :ok
      end

      def end_request(_e, _p, name, :out, n) do
        send(self(), {name, :out, :binary.copy(<<7>>, n)})
        :ok
      end

      def end_cancel(e) do
        send(self(), {:cancelled, e})
        :ok
      end
    end

    test "a call waits for its messages and raises what went wrong" do
      rt = FakeRuntime
      assert EHLS.__in__(rt, 0, 1, :f, :x, <<0::32>>, 4, []) == :ok
      assert EHLS.__out__(rt, 0, 2, :f, 2, 4, []) == <<7, 7, 7, 7, 7, 7, 7, 7>>
      assert EHLS.__out__(rt, 0, 2, :f, 3, 1, []) == <<7, 7, 7>>
      assert EHLS.__both__(rt, 0, 1, 2, :f, :x, <<0::32>>, 4, 1, 4, []) == <<7, 7, 7, 7>>
      assert EHLS.__send__(rt, 0, 1, :f, :busy_in, <<0::32>>, 4) == {:error, :busy}
      # nothing to move: answered at once, without the hardware
      assert EHLS.__send__(nil, 0, 1, :f, :x, <<>>, 4) == :ok
      assert_received {:f, :x, :sent}
      assert EHLS.__request__(nil, 0, 2, :f, 0, 4) == :ok
      assert_received {:f, :out, <<>>}
      assert_raise ErlangError, ~r/busy/, fn -> EHLS.__in__(rt, 0, 1, :f, :busy_in, <<0::32>>, 4, []) end
      assert_raise ErlangError, ~r/stopped/, fn -> EHLS.__in__(rt, 0, 1, :f, :stopped_in, <<0::32>>, 4, []) end
      assert_raise ArgumentError, fn -> EHLS.__in__(rt, 0, 1, :f, :x, <<0, 0>>, 4, []) end
      assert_raise ArgumentError, fn -> EHLS.__request__(rt, 0, 2, :f, -1, 4) end

      # the input refused: the output asked for just before is cancelled
      assert_raise ErlangError, ~r/busy/, fn -> EHLS.__both__(rt, 0, 1, 2, :g, :busy_in, <<0::32>>, 4, 1, 4, []) end
      assert_received {:cancelled, 2}
      refute_received {:g, :out, _}

      # a timeout cancels, and nothing of it stays for the next call
      assert_raise ErlangError, ~r/timeout/, fn -> EHLS.__in__(rt, 0, 1, :h, :silent, <<0::32>>, 4, timeout: 1) end
      assert_received {:cancelled, 1}
    end
  end

  describe "lists at the CPU ends" do
    test "pack and unpack: the packed format, values wrapped to their type, tuples as tuples" do
      for {type, values, bin} <- [
            {:u8, [0, 255, 256, -1], <<0, 255, 0, 255>>},
            {:s16, [-1, 32767, 32768], <<255, 255, 255, 127, 0, 128>>},
            {:s18, [-1, 131_071, 131_072], <<255, 255, 255, 255, 255, 255, 1, 0, 0, 0, 254, 255>>},
            {:u32, [0xDEADBEEF], <<0xEF, 0xBE, 0xAD, 0xDE>>},
            {:u64, [0xFFFF_FFFF_FFFF_FFFF], :binary.copy(<<255>>, 8)},
            {:s64, [-2], <<254>> <> :binary.copy(<<255>>, 7)},
            {{:u8, :s16}, [{1, -2}], <<1, 254, 255>>},
            {{:u1, {:s18, :u20}}, [{3, {-1, 1}}], <<1, 255, 255, 255, 255, 1, 0, 0, 0>>}
          ] do
        assert EHLS.pack(values, type) == bin
      end

      assert EHLS.unpack(<<255, 255, 255, 127, 0, 128>>, :s16) == [-1, 32767, -32768]
      assert EHLS.unpack(:binary.copy(<<255>>, 8), :u64) == [0xFFFF_FFFF_FFFF_FFFF]
      assert EHLS.unpack(<<1, 254, 255, 2, 0, 128>>, {:u8, :s16}) == [{1, -2}, {2, -32768}]
      # the circuit may leave the upper bits of a scalar as it likes: only its own bits are read
      assert EHLS.unpack(<<255, 255, 3, 0>>, :s18) == [-1]
      assert EHLS.unpack(<<>>, :u8) == []
      assert EHLS.pack([], {:u8, :u8}) == <<>>

      assert_raise ArgumentError, fn -> EHLS.unpack(<<1, 2>>, {:u8, :s16}) end
      assert_raise ArgumentError, fn -> EHLS.pack([{1, 2, 3}], {:u8, :s16}) end
      assert_raise ArgumentError, fn -> EHLS.pack([:a], :u8) end
      assert_raise ArgumentError, fn -> EHLS.pack([1 | 2], :u8) end

      # a type is written as in endpoints/1; as a number, bits negative when signed, it was before 0.4.0
      for {type, message} <- [{-16, "a type is written :s16, not -16"}, {{:s8, 8}, "a type is written :u8, not 8"}, {:u65, ":u65 is no type of an element"},
                              {:s0, ":s0 is no type"}, {:unsigned, ":unsigned is no type"}, {:u08, ":u08 is no type"}, {nil, "nil is no type"}, {"s16", "\"s16\" is no type"}] do
        for call <- [fn -> EHLS.pack([], type) end, fn -> EHLS.unpack(<<>>, type) end, fn -> EHLS.Memory.load(<<1>>, type) end],
            do: assert(Exception.message(assert_raise(ArgumentError, call)) =~ message)
      end

      assert EHLS.layout({:tuple, [{8, false}, {:tuple, [{18, true}]}]}) == {8, {-18}}
      assert EHLS.layout(:any) == 32
    end

    test "an instance takes a list and gives a list; a binary gives a binary; as: says otherwise" do
      Code.compile_string("""
      # the runtime: an end gives back what was sent to it (an identity circuit)
      defmodule :hwstream do
        def pipe_enable(_p, _on), do: :ok
        def end_cancel(_e), do: :ok
        def pack(list, layout), do: EHLS.Packing.pack(list, layout)
        def unpack(bin, layout), do: EHLS.Packing.unpack(bin, layout)

        # (:feed: what a circuit has to give, as much of it for each request; it waits where that is not there)
        def end_request(e, p, name, tag, bytes) do
          case Process.get(:feed) do
            nil ->
              echo(e, p, name, tag, bytes)

            feed ->
              Process.put(:asked, [bytes | Process.get(:asked, [])])
              {answer, answers} = List.pop_at(Process.get(:answers, []), 0, :ok)
              Process.put(:answers, answers)
              with :ok <- answer, <<now::binary-size(bytes), rest::binary>> <- feed do
                Process.put(:feed, rest)
                send(self(), {name, tag, now})
              end
              answer
          end
        end

        defp echo(_e, _p, name, tag, bytes) do
          case Process.get(:sent) do
            nil -> Process.put(:wanted, {name, tag, bytes})
            bin -> send(self(), {name, tag, binary_part(bin, 0, bytes)})
          end
          :ok
        end

        def end_send(_e, _p, name, tag, bin) do
          send(self(), {name, tag, :sent})
          case Process.delete(:wanted) do
            {n, t, bytes} -> send(self(), {n, t, binary_part(bin, 0, bytes)})
            nil -> Process.put(:sent, bin)
          end
          :ok
        end

        # one element without DMA: full once three are in
        def end_push(_e, _p, words) do
          pushed = Process.get(:pushed, [])
          if length(pushed) == 3, do: :full, else: (Process.put(:pushed, pushed ++ [words]); :ok)
        end
      end

      defmodule :hw_kernels do
        def pipeline(_), do: 0
        def cpu_end(_, _), do: 0
        def cpu_ends(_), do: [0]
      end
      """)

      with_env(%{"EHLS_SOC" => "litex", "EHLS_RUNTIME" => "EHLS.TestRuntime"}, fn ->
        Code.compile_string("""
        defmodule ListEndsCase do
          use EHLS
          @spec same(s16) :: s16
          def same(x) do
            x
          end
          @spec swap({u8, s16}) :: {u8, s16}
          def swap(x) do
            x
          end
          @spec s(stream(s16)) :: stream(s16)
          definstance s(x) do
            x |> map(&same/1)
          end
          @spec t(stream({u8, s16})) :: stream({u8, s16})
          definstance t(x) do
            x |> map(&swap/1)
          end
          @spec sink(stream(s16)) :: :ok
          definstance sink(x) do
            x |> map(&same/1) |> run()
          end
          @spec total(u8, u16) :: u16
          def total(x, acc), do: x + acc
          @spec sum(list(u8)) :: u16
          def sum(xs), do: Enum.reduce(xs, 0, &total/2)
          @spec product(list({u8, s16}, 4), list(u8)) :: u16
          def product(a, b), do: Enum.zip_reduce(b, a, 0, fn x, {y, _}, acc -> acc + x * y end)
          @spec sums(stream(list(u8))) :: stream(u16)
          definstance sums(xs), do: xs |> map(&sum/1)
          @spec products(stream(list(u8)), stream(list({u8, s16}, 4))) :: stream(u16)
          definstance products(b, a), do: zip_with(a, b, &product/2)
          @spec one(u8) :: u8
          def one(x), do: x
          @spec both(u8, u16) :: u17
          def both(x, y), do: x + y
          @spec beside(stream(list(u8)), stream(u8)) :: stream(u17)
          definstance beside(xs, ys), do: zip_with(ys |> map(&one/1), xs |> map(&sum/1), &both/2)
          @spec piece({u8, u8, u8}) :: u8
          def piece({x, _, _}), do: x
          @spec pieces(stream({u8, u8, u8})) :: stream(list(u8, 2))
          definstance pieces(xs), do: xs |> map(&piece/1) |> chunk_every(2)
          @spec low(list(u32)) :: list(u8)
          def low(xs), do: Enum.map(xs, &(&1 &&& 255))
          @spec lows(stream(list(u32))) :: stream(list(u8))
          definstance lows(xs), do: xs |> map(&low/1)
          @spec larger(u8, u8) :: u8
          def larger(x, y), do: max(x, y)
          @spec scaled(list(u32), list(u8, 4)) :: list(u8)
          def scaled(xs, ws) do
            most = Enum.reduce(ws, 0, &larger/2)
            Enum.map(xs, &(&1 + most &&& 255))
          end
          @spec scales(stream(list(u32)), stream(list(u8, 4))) :: stream(list(u8))
          definstance scales(xs, ws), do: zip_with(xs, ws, &scaled/2)
          @spec lows_of(stream(list(u32))) :: stream(u8)
          definstance lows_of(xs), do: xs |> map(&low/1) |> concat()
          # lists as long as the values say
          @spec up_to(u8) :: list(u8)
          def up_to(n), do: for(i <- 1..n//1, do: i)
          @spec in_twos(list(u8)) :: list(u8)
          def in_twos(xs), do: xs |> Enum.chunk_every(2) |> Enum.map(fn part -> Enum.reduce(part, 0, &larger/2) end)
          @spec made(stream(u8)) :: stream(list(u8))
          definstance made(ns), do: ns |> map(&up_to/1)
          @spec twos(stream(list(u32))) :: stream(list(u8))
          definstance twos(xs), do: xs |> map(&low/1) |> map(&in_twos/1)
          @spec piece_twos(stream({u8, u8, u8})) :: stream(list(u8))
          definstance piece_twos(xs), do: xs |> map(&piece/1) |> chunk_every(3) |> map(&in_twos/1)
          @spec scaled_twos(stream(list(u32)), stream(list(u8, 4))) :: stream(list(u8))
          definstance scaled_twos(xs, ws), do: zip_with(xs, ws, &scaled/2) |> map(&in_twos/1)
          @spec cut(stream(u8)) :: stream(u16)
          definstance cut(xs), do: xs |> map(&one/1) |> chunk_every(3) |> map(&sum/1)
          @spec made_all(stream(u8)) :: stream(u8)
          definstance made_all(ns), do: ns |> map(&up_to/1) |> concat()
          # called as the functions they place
          @spec one_sum(list(u8)) :: u16
          definstance one_sum(xs), do: sum(xs)
          @spec one_low(list(u32)) :: list(u8)
          definstance one_low(xs), do: low(xs)
          @spec one_made(u8) :: list(u8)
          definstance one_made(n), do: up_to(n)
          @spec one_scaled_twos(list(u32), list(u8, 4)) :: list(u8)
          definstance one_scaled_twos(xs, ws), do: in_twos(scaled(xs, ws))
        end
        """)
      end)

      run = fn f ->
        Process.delete(:sent)
        Process.delete(:wanted)
        f.()
      end

      assert run.(fn -> ListEndsCase.s([1, -2, 70000]) end) == [1, -2, 4464]
      assert run.(fn -> ListEndsCase.s(<<1, 0, 254, 255>>) end) == <<1, 0, 254, 255>>
      assert run.(fn -> ListEndsCase.s([1, -2], as: :binary) end) == <<1, 0, 254, 255>>
      assert run.(fn -> ListEndsCase.s(<<1, 0, 254, 255>>, as: :list) end) == [1, -2]
      assert run.(fn -> ListEndsCase.s([]) end) == []
      assert run.(fn -> ListEndsCase.t([{1, -2}, {255, 32767}]) end) == [{1, -2}, {255, 32767}]
      assert run.(fn -> ListEndsCase.sink([1, 2]) end) == :ok
      assert run.(fn -> ListEndsCase.s(:in, [5, -5]) end) == :ok
      assert Process.get(:sent) == <<5, 0, 251, 255>>
      assert ListEndsCase.s(:out, 2, as: :list) == [5, -5]
      assert ListEndsCase.s(:out, 1) == <<5, 0>>
      assert run.(fn -> ListEndsCase.s(:send, :x, [7]) end) == :ok
      assert_received {:s, :x, :sent}
      # one element: its packed bytes as 32-bit words, little-endian
      assert ListEndsCase.s(:send, :x, -2) == :ok
      assert ListEndsCase.t(:send, :x, {1, -2}) == :ok
      assert ListEndsCase.s(:send, :x, 70000) == :ok
      assert ListEndsCase.s(:send, :x, 1) == {:error, :full}
      assert Process.get(:pushed) == [[0xFFFE], [0xFFFE01], [4464]]
      refute_received {:s, :x, :sent}
      # an input of lists: each its length, in as many elements as that takes, and its elements
      assert run.(fn -> ListEndsCase.sums([[1, 2], [], [3]], out: 3) end) |> length() == 3
      assert run.(fn -> ListEndsCase.sums(:in, [[1, 2], [], [3]]) end) == :ok
      assert Process.get(:sent) == <<2, 0, 0, 0, 1, 2, 0, 0, 0, 0, 1, 0, 0, 0, 3>>
      assert run.(fn -> ListEndsCase.sums(:send, :xs, [[9]]) end) == :ok
      assert Process.get(:sent) == <<1, 0, 0, 0, 9>>
      # (the instance's arguments in their order, whichever goes to the circuit first)
      assert run.(fn -> ListEndsCase.products(:send, :a, [[{1, -2}], []]) end) == :ok
      assert Process.get(:sent) == <<1, 0, 0, 0, 0, 0, 1, 254, 255, 0, 0, 0, 0, 0, 0>>
      assert [_] = run.(fn -> ListEndsCase.products([[5, 6, 7]], [[{1, 2}, {3, 4}]], out: 1) end)
      assert Process.get(:sent) == <<2, 0, 0, 0, 0, 0, 1, 2, 0, 3, 4, 0>>
      # as many lists of each, and what comes out said
      assert_raise ArgumentError, fn -> run.(fn -> ListEndsCase.products([[5]], [[{1, 2}], [{3, 4}]], out: 1) end) end
      assert_raise ErlangError, ~r/out_size_needed/, fn -> run.(fn -> ListEndsCase.beside([[1, 2, 3], [4, 5]], [10, 20]) end) end
      assert [_, _] = run.(fn -> ListEndsCase.beside([[1, 2, 3], [4, 5]], [10, 20], out: 2) end)
      # an output of lists: {x, some, last} from the circuit
      assert run.(fn -> ListEndsCase.pieces([{7, 1, 0}, {8, 1, 1}, {9, 1, 0}]) end) == [[7, 8]]
      # (what was over goes with the next call)
      assert Process.get(:sent) == nil
      assert run.(fn -> ListEndsCase.pieces([]) end) == []
      assert run.(fn -> ListEndsCase.pieces([{10, 1, 1}, {11, 1, 0}, {12, 1, 1}], as: :binary) end) == [<<9, 10>>, <<11, 12>>]
      assert run.(fn -> ListEndsCase.pieces(<<7, 1, 0>>) end) == []
      assert run.(fn -> ListEndsCase.pieces(:in, <<8, 1, 1>>) end) == :ok
      assert Process.get(:sent) == <<7, 1, 0, 8, 1, 1>>
      assert ListEndsCase.pieces(:out, 2, as: :list) == [[7, 8]]
      assert run.(fn -> ListEndsCase.pieces([{1, 1, 0}]) end) == []
      ListEndsCase.pieces(:stop)
      ListEndsCase.pieces(:start)
      assert run.(fn -> ListEndsCase.pieces([{2, 1, 0}, {3, 1, 1}]) end) == [[2, 3]]
      # (the caller's `out:` stops within a list)
      assert_raise ErlangError, ~r/list_not_ended/, fn -> run.(fn -> ListEndsCase.pieces([{7, 1, 0}], out: 1) end) end
      ListEndsCase.pieces(:stop)
      ListEndsCase.pieces(:start)
      assert_raise ArgumentError, ~r/concat\(\)/, fn -> ListEndsCase.pieces(:request, :out, 3) end
      # (as many as went in, which the call knows; not after concat())
      assert_raise ErlangError, ~r/list_not_ended/, fn -> run.(fn -> ListEndsCase.lows([List.duplicate(0, 257)]) end) end
      assert_raise ErlangError, ~r/list_not_ended/, fn -> run.(fn -> ListEndsCase.scales([List.duplicate(0, 257)], [[1]]) end) end
      assert_raise ErlangError, ~r/out_size_needed/, fn -> run.(fn -> ListEndsCase.lows_of([[1]]) end) end

      # lists of lengths the call does not know: as many elements asked for as lists have not ended, until all have, and never more
      fed = fn lists, f ->
        Process.put(:feed, EHLS.pack(EHLS.__lists__(lists, 0, 8, EHLS.Packing), {:u8, :u1, :u1}))
        Process.put(:asked, [])
        out = run.(f)
        # (and nothing left for the next call)
        assert Process.get(:feed) == ""
        {out, Process.get(:asked) |> Enum.reverse() |> Enum.map(&div(&1, 3))}
      end

      lists = [[1, 2, 3], [], [1, 2], []]
      assert fed.(lists, fn -> ListEndsCase.made([3, 0, 2, 0]) end) == {lists, [4, 2, 1]}
      assert fed.(lists, fn -> ListEndsCase.made(<<3, 0, 2, 0>>) end) == {[<<1, 2, 3>>, "", <<1, 2>>, ""], [4, 2, 1]}
      assert fed.(lists, fn -> ListEndsCase.made([3, 0, 2, 0], out: 7) end) == {lists, [7]}
      assert fed.([], fn -> ListEndsCase.made([]) end) == {[], []}
      assert fed.([[]], fn -> ListEndsCase.made([0], timeout: :infinity) end) == {[[]], [1]}
      long = Enum.to_list(1..200)
      assert {[^long], ones} = fed.([long], fn -> ListEndsCase.made([200]) end)
      assert ones == List.duplicate(1, 200)
      assert fed.([[2, 3], []], fn -> ListEndsCase.twos([[1, 2, 3], []]) end) == {[[2, 3], []], [2, 1]}
      assert fed.([[2, 3], []], fn -> ListEndsCase.scaled_twos([[1, 2, 3], []], [[1], [2]]) end) == {[[2, 3], []], [2, 1]}
      # (a list for every three values)
      assert fed.([[2, 3], [5, 6]], fn -> ListEndsCase.piece_twos(for(i <- 1..6, do: {i, 0, 0})) end) == {[[2, 3], [5, 6]], [2, 1, 1]}
      # one list in, one result out
      assert fed.([[1, 2, 3]], fn -> ListEndsCase.one_low([257, 258, 259]) end) == {[1, 2, 3], [3]}
      assert Process.get(:sent) == <<3::little-32, 257::little-32, 258::little-32, 259::little-32>>
      assert fed.([[]], fn -> ListEndsCase.one_low([]) end) == {[], [1]}
      assert fed.([[1, 2, 3]], fn -> ListEndsCase.one_low([1, 2, 3], as: :binary) end) == {<<1, 2, 3>>, [3]}
      assert fed.([[1, 2]], fn -> ListEndsCase.one_low(<<1::little-32, 2::little-32>>) end) == {[1, 2], [2]}
      assert fed.([[1, 2, 3]], fn -> ListEndsCase.one_made(3) end) == {[1, 2, 3], [1, 1, 1]}
      assert Process.get(:sent) == <<3>>
      assert fed.([[1, 2, 3]], fn -> ListEndsCase.one_made(3, out: 3) end) == {[1, 2, 3], [3]}
      assert fed.([[2, 3]], fn -> ListEndsCase.one_scaled_twos([1, 2, 3], [1]) end) == {[2, 3], [1, 1]}
      Process.put(:feed, <<6, 0>>)
      assert run.(fn -> ListEndsCase.one_sum([1, 2, 3]) end) == 6
      assert Process.get(:sent) == <<3::little-32, 1, 2, 3>>
      Process.put(:feed, <<0, 0>>)
      assert run.(fn -> ListEndsCase.one_sum([], as: :binary) end) == 0
      assert Process.get(:feed) == ""
      Process.delete(:sent)
      # (one value more: a list goes in once it can be whole)
      assert fed.([[2, 3]], fn -> ListEndsCase.piece_twos(for(i <- 1..5, do: {i, 0, 0})) end) == {[[2, 3]], [1, 1]}
      assert Process.get(:sent) == <<1, 0, 0, 2, 0, 0, 3, 0, 0>>
      assert fed.([[5, 6]], fn -> ListEndsCase.piece_twos([{6, 0, 0}]) end) == {[[5, 6]], [1, 1]}
      assert Process.get(:sent) == <<4, 0, 0, 5, 0, 0, 6, 0, 0>>
      # what comes of them is a value: all goes in, and the call counts
      Process.put(:feed, <<6, 0>>)
      assert run.(fn -> ListEndsCase.cut([1, 2, 3, 4, 5]) end) == [6]
      assert Process.get(:sent) == <<1, 2, 3, 4, 5>>
      Process.put(:feed, <<19, 0>>)
      assert run.(fn -> ListEndsCase.cut([10]) end) == [19]
      assert run.(fn -> ListEndsCase.cut([20, 30]) end) == []
      Process.delete(:sent)
      # an element that does not come: nothing of the call reaches the next one
      Process.put(:feed, <<1, 1, 0>>)
      assert_raise ErlangError, ~r/timeout/, fn -> ListEndsCase.made([3], timeout: 20) end
      refute_received {:made, _, _}
      # stopped by another process between two requests
      Process.put(:feed, <<1, 1, 0>>)
      Process.put(:answers, [:ok, :stopped])
      assert_raise ErlangError, ~r/stopped/, fn -> ListEndsCase.made([3]) end
      refute_received {:made, _, _}
      Process.delete(:feed)
      assert_raise ErlangError, ~r/out_size_needed/, fn -> run.(fn -> ListEndsCase.made_all([3]) end) end
      for bad <- [[1, 2], <<1, 1, 1>>, [[1], 2]], do: assert_raise(ArgumentError, fn -> run.(fn -> ListEndsCase.sums(:in, bad) end) end)
      assert_raise ArgumentError, fn -> run.(fn -> ListEndsCase.s([1], as: :words) end) end
      assert_raise ArgumentError, fn -> run.(fn -> ListEndsCase.t([{1, 2, 3}]) end) end
    after
      for m <- [:hwstream, :hw_kernels, ListEndsCase] do
        :code.purge(m)
        :code.delete(m)
      end
    end
  end

  test "levels and state belong to the stage: a kernel in two pipelines has two of each" do
    hw = Path.join(@tmp, "instances")
    File.rm_rf!(hw)
    System.put_env("EHLS_OUT_DIR", hw)
    System.put_env("EHLS_SOC", "litex")

    try do
      Code.compile_string("""
      defmodule InstancesCase do
        use EHLS
        @spec scale(u32, u8) :: u32
        def scale(x, k) do
          x * k
        end
        @spec count(u32, u32, u8) :: {[u32], u32}
        def count(_x, n, step) do
          {[n], n + step}
        end
        definstance a do
          ticks(10) |> map(&scale(&1, k_a(:value))) |> transform(0, &count(&1, &2, 1)) |> hold(:v)
        end
        definstance b do
          ticks(10) |> map(&scale(&1, k_b(:value))) |> transform(0, &count(&1, &2, k_a(:value))) |> hold(:v)
        end
        @spec k_a(u8) :: u8
        definstance k_a(v), initial: 2 do
          v
        end
        @spec k_b(u8) :: u8
        definstance k_b(v), initial: 5 do
          v
        end
      end
      """)
    after
      System.delete_env("EHLS_OUT_DIR")
      System.delete_env("EHLS_SOC")
    end

    priv = :code.priv_dir(:elixir_hls) |> to_string()
    {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), hw])
    [a, b, _, _] = Path.join(hw, "pipelines.json") |> File.read!() |> JSON.decode!()

    args = for p <- [a, b], i <- 1..2, do: Enum.at(p["stages"], i)["args"]

    assert [
             [%{"name" => "hw__lv1", "from" => "InstancesCase.k_a", "default" => 2}],
             # an integer is in the kernel made for it, count__s_c1; a level is wired in, count__s_l
             [],
             [%{"name" => "hw__lv1", "from" => "InstancesCase.k_b", "default" => 5}],
             [%{"name" => "hw__lv1", "from" => "InstancesCase.k_a", "default" => 2}]
           ] = args

    # on the CPU it is the plain function: the element, the state, the level
    assert InstancesCase.count(7, 10, 3) == {[10], 13}

    peeks = for p <- [a, b], st <- p["stages"], st["peek"] != nil, do: st["peek"]
    assert peeks == [0, 1]
    assert a["links"] == for(i <- 0..2, do: %{"from" => i, "to" => i + 1, "kind" => "stream", "type" => "u32"})
  end

  test "what the CPU reads as a whole is numbered one by one, whatever its words: the circuit picks it by its place" do
    hw = Path.join(@tmp, "peeks")
    File.rm_rf!(hw)

    with_env(%{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}, fn ->
      Code.compile_string("""
      defmodule PeeksCase do
        use EHLS
        @spec two(u32, {u32, u32}) :: {u32, {u32, u32}}
        def two(_x, s) do
          {a, b} = s
          {a, {b, a + 1}}
        end
        definstance p do
          {:ok, s} = EHLS.Agent.start_link({0, 0}, name: PeeksCase.S)
          ticks(10) |> EHLS.Agent.get_and_update(s, &two/2) |> hold(:v)
        end
        @spec k_hw(u8) :: u8
        definstance k_hw(v) do
          v
        end
      end
      """)
    end)

    priv = :code.priv_dir(:elixir_hls) |> to_string()
    {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), hw])
    [k, p] = Path.join(hw, "pipelines.json") |> File.read!() |> JSON.decode!()
    assert [%{"peek" => 0, "state_words" => 2}, %{"peek" => 1, "state_words" => 1}] = Enum.slice(p["stages"], 1..2)
    assert %{"peek" => 2, "peek_words" => 2} = k["level"]
  end

  describe "transform: a stage with a state" do
    defp stateful(body, name \\ "StateCase#{System.unique_integer([:positive])}") do
      hw = Path.join(@tmp, "state_#{System.unique_integer([:positive])}")
      File.rm_rf!(hw)

      with_env(%{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}, fn ->
        Code.compile_string("""
        defmodule #{name} do
          use EHLS
          @spec count(u32, u16) :: {[u32], u16}
          def count(_x, n) do
            {[n], n + 1}
          end
          @spec tally(u32, u16) :: {u32, u16}
          def tally(_x, n) do
            {n, n + 1}
          end
          @spec pair(u32, {u8, s8}) :: {u32, {u8, s8}}
          def pair(x, st) do
            {a, b} = st
            {x + a, {a + 1, b - 1}}
          end
          @spec plain(u32) :: u32
          def plain(x) do
            x + 1
          end
          #{body}
        end
        """)
      end)

      priv = :code.priv_dir(:elixir_hls) |> to_string()
      {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), hw])
      Path.join(hw, "pipelines.json") |> File.read!() |> JSON.decode!()
    end

    test "the initial value is the stage's; only the state of an agent with a name is read" do
      [p] =
        stateful("""
        definstance i do
          {:ok, first} = EHLS.Agent.start_link(7, name: StateCase.First)
          {:ok, second} = EHLS.Agent.start_link({1, -1}, name: StateCase.Second)
          ticks(10)
          |> EHLS.Agent.get_and_update(first, &tally/2)
          |> transform(9, &count/2)
          |> EHLS.Agent.get_and_update(second, &pair/2)
          |> run()
        end
        """)

      [a, b, c, d, _] = p["stages"]
      assert a["block"] == "ticks"
      assert b["init"] == [7] and b["state_name"] == "first" and b["peek"] == 0
      assert c["init"] == [9] and c["state_name"] == nil and c["peek"] == nil
      assert d["init"] == [1, 0xFFFFFFFF] and d["state_name"] == "second" and d["peek"] == 1
    end

    test "the same function twice is two states" do
      [p] =
        stateful("""
        definstance i do
          ticks(10) |> transform(0, &count/2) |> transform(5, &count/2) |> run()
        end
        """)

      [_, a, b, _] = p["stages"]
      assert a["kernel"] == b["kernel"]
      assert {a["init"], b["init"]} == {[0], [5]}
      assert {a["peek"], b["peek"]} == {nil, nil}
    end

    test "on the CPU a function with a state is a plain function: the element and the state in, the output and the next state out" do
      m = Module.concat([:"StepCase"])
      stateful("", "StepCase")
      assert m.count(1, 41) == {[41], 42}
      refute function_exported?(m, :count, 1)
      assert Enum.flat_map_reduce([1, 2], 7, &m.count/2) == {[7, 8], 9}
    end

    test "what hides a state stops the compile" do
      for {source, msg} <- [
            {"definstance i do\nticks(1) |> map(&count/2) |> run()\nend", ~r/count takes 2 arguments: transform\(init, &count\/2\)/},
            {"definstance i do\nticks(1) |> count() |> run()\nend", ~r/count takes a value, one element of the stream/},
            {"definstance i do\nticks(1) |> transform(0, &plain/1) |> run()\nend", ~r/plain has no state: map/},
            {"definstance i do\nticks(1) |> transform(&count/2) |> run()\nend", ~r/transform\(init, &f\/2\)/},
            {"definstance i do\nticks(1) |> transform(0, &count/2, name: :a) |> run()\nend", ~r/no option name: .* hold\(:level\)/},
            {"definstance i do\nticks(1) |> transform({0, 0}, &count/2) |> run()\nend", ~r/initial state/},
            {"definstance i do\nticks(1) |> transform(0, &pair/2) |> run()\nend", ~r/pair gives a list of its outputs and the next state, .*pair\(...\) :: {\[u32\], {u8, s8}}/},
            {"definstance i do\nticks(1) |> transform(init(), &count/2) |> run()\nend", ~r/initial state/}
          ] do
        assert_raise CompileError, msg, fn -> stateful(source) end
      end
    end

    test "chunks are a state and a memory: written with transform it gives the same words" do
      m = Module.concat([:"WindowByHand"])

      with_env(%{"EHLS_SOC" => "litex"}, fn ->
        Code.compile_string("""
        defmodule WindowByHand do
          use EHLS
          @taps [1, -2, 3, 4]

          @spec fir(tuple(s16, 4)) :: s32
          def fir(w) do
            Enum.sum(for k <- 0..3, do: elem(w, k) * Enum.at(@taps, k))
          end

          # the first chunk once four have come (cnt 3), then every second: the next chunk has two already
          @spec fir_by_hand(s16, {u2, u2, tuple(s16, 4)}) :: {[s32], {u2, u2, tuple(s16, 4)}}
          def fir_by_hand(x, {pos, cnt, hist}) do
            out =
              if cnt == 3 do
                acc =
                  for k <- 0..2, reduce: x * Enum.at(@taps, 3) do
                    acc -> acc + elem(hist, (pos - 3 + k) &&& 3) * Enum.at(@taps, k)
                  end

                {[acc], 2}
              else
                {[], cnt + 1}
              end

            {y, cnt2} = out
            {y, {pos + 1 &&& 3, cnt2, put_elem(hist, pos, x)}}
          end

          @spec low(u32) :: s16
          def low(x) do
            signed(x, 16)
          end

          definstance by_window do
            ticks(10) |> map(&low/1) |> chunk_every(4, 2, :discard) |> map(&fir/1) |> run()
          end

          definstance by_hand do
            ticks(10) |> map(&low/1) |> transform({0, 0, Tuple.duplicate(0, 4)}, &fir_by_hand/2) |> run()
          end
        end
        """)
      end)

      xs = for i <- 1..64, do: rem(i * 7919, 65_536) - 32_768
      {w, _} = EHLS.run_cpu(&m.fir_c4_s2/2, xs, m.fir_c4_s2(:zero))
      {h, _} = EHLS.run_cpu(&m.fir_by_hand/2, xs, {0, 0, Tuple.duplicate(0, 4)})
      assert length(w) == 31 and w == h
      # as Elixir: the chunks of Stream.chunk_every, each a tuple, through the function
      assert w == xs |> Stream.chunk_every(4, 2, :discard) |> Enum.map(&m.fir(List.to_tuple(&1)))
    end
  end

  describe "instances of levels" do
    defp levels(source, env) do
      mod = "LevelCase#{System.unique_integer([:positive])}"

      with_env(env, fn ->
        Code.compile_string("""
        defmodule #{mod} do
          use EHLS
          import EHLS.Stream
          @spec gain_of(u4) :: u9
          def gain_of(volume) do
            volume * 32
          end
          @spec mix2(s16, s16) :: s17
          def mix2(a, b) do
            a + b
          end
          @spec step(u8, u8) :: {[u8], u8}
          def step(x, n) do
            {[x + n], n + 1}
          end
          #{source}
        end
        """)
      end)

      Module.concat([mod])
    end

    test "the description: one kernel of the body, the initial result cut to its type" do
      hw = Path.join(@tmp, "levels_#{System.unique_integer([:positive])}")
      File.rm_rf!(hw)

      m =
        levels(
          """
          @spec k_hw(u9) :: u9
          definstance k_hw(v), initial: 600 do
            v
          end
          @spec gain_hw(u4) :: u9
          definstance gain_hw(volume) do
            gain_of(volume)
          end
          @spec pair_hw(u8, s40) :: {s40, u8}
          definstance pair_hw(a, b), initial: {1, -1} do
            {b, a}
          end
          @spec mix_hw(s16, s16) :: s17
          definstance mix_hw(a, b) do
            mix2(a, b)
          end
          """,
          %{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}
        )

      priv = :code.priv_dir(:elixir_hls) |> to_string()
      {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), hw])
      ps = Path.join(hw, "pipelines.json") |> File.read!() |> JSON.decode!() |> Map.new(&{&1["name"], &1})
      ks = Path.join(hw, "kernels.json") |> File.read!() |> JSON.decode!() |> Map.new(&{&1["function"], &1})

      # 600 cut to u9; a tuple of the result: 1 the s40, -1 the u8 (255)
      assert %{"args" => ["v"], "arg_types" => ["u9"], "ret" => "u9", "initial" => [88]} = ps["k_hw"]["level"]
      assert ps["gain_hw"]["level"]["initial"] == [0]
      assert %{"ret" => ["s40", "u8"], "initial" => [1, 0xFF]} = ps["pair_hw"]["level"]
      assert [%{"kernel" => kernel}] = ps["pair_hw"]["stages"]
      assert ks["pair_hw__level"]["kernel"] == kernel and ks["pair_hw__level"]["arg"] == ["u8", "s40"]
      assert ks["pair_hw__level"]["lane"] == 64

      # a number each for the writes, and one for reading the count and the result together: a word
      # of count, then a word per value (two for 64-bit ports)
      levels = for n <- ~w(gain_hw k_hw mix_hw pair_hw), do: Map.take(ps[n]["level"], ["index", "peek", "peek_words"])

      assert levels == [
               %{"index" => 0, "peek" => 0, "peek_words" => 2},
               %{"index" => 1, "peek" => 1, "peek_words" => 2},
               %{"index" => 2, "peek" => 2, "peek_words" => 2},
               %{"index" => 3, "peek" => 3, "peek_words" => 5}
             ]

      # the kernel is a function on the CPU too
      assert m.pair_hw__level({300, -2}) == {-2, 44}
      assert m.mix_hw__level({-30000, -30000}) == -60000
    end

    test "what cannot be stops the compile" do
      for {source, msg} <- [
            {"@spec a(u8, stream(u8)) :: u8\ndefinstance a(v, w) do\nv\nend", ~r/streams beside values or lists: an instance has the one or the other/},
            {"definstance a(v :: u8) do\nv + 1\nend", ~r/the types of its arguments are in its @spec, as those of a def:\n\n    @spec a\(u8\) ::/},
            {"definstance a(v) do\ngain_of(v)\nend", ~r/a @spec says what it takes and gives:\n\n    @spec a\(u4\) :: u9\n/},
            {"@spec a(u8) :: u8\ndefinstance a(v), buffer: 4 do\nv\nend", ~r/unknown option buffer/},
            {"@spec a(u8) :: u8\ndefinstance a(v), initial: :x do\nv\nend", ~r/initial: :x is not a value of the result's type/},
            {"@spec a(u8, u8) :: {u8, u8}\ndefinstance a(v, w), initial: 3 do\n{v, w}\nend", ~r/initial: 3 is not a value/},
            {"@spec a(u8) :: u8\ndefinstance a(v), initial: x do\nv\nend", ~r/initial: is a literal/},
            {"@spec a(u8) :: s17\ndefinstance a(v) do\nmix2(v)\nend", ~r/mix2 takes 2 argument/},
            {"@spec gain_of(u4) :: u4\ndefinstance gain_of(v) do\nv\nend", ~r/a function of this module has that name/},
            {"@spec a(u4) :: u4\ndefinstance a(out) do\nout\nend", ~r/cannot be called out/},
            {"@spec a :: u4\ndefinstance a do\nticks(10) |> run()\nend", ~r/has no @spec: take it away/},
            {"@spec a(u4) :: u4\n@spec a(u8) :: u8\ndefinstance a(v) do\nv\nend", ~r/one @spec for an instance/},
            {"@spec a(u4, u4) :: u4\ndefinstance a(v) do\nv\nend", ~r/it has 1 argument\(s\), and its @spec 2/},
            {"@spec a(u4) :: stream(u4)\ndefinstance a(v) do\nv\nend", ~r/an instance of values gives a value or a list/},
            {"@spec a(stream(u4)) :: u4\ndefinstance a(v) do\nv |> map(&gain_of/1)\nend", ~r/an instance of streams gives a stream/},
            {"@spec a(integer) :: u4\ndefinstance a(v) do\nv\nend", ~r/its @spec has integer, not a type of EHLS/}
          ] do
        assert_raise CompileError, msg, fn -> levels(source, %{"EHLS_SOC" => "litex"}) end
      end
    end

    test "without a runtime backend the calls say where the instance runs" do
      m = levels("@spec mix_hw(s16, s16) :: s17\ndefinstance mix_hw(a, b) do\nmix2(a, b)\nend", %{"EHLS_SOC" => "litex"})
      assert_raise ArgumentError, ~r/runs on a board/, fn -> m.mix_hw(1, 2) end
      assert_raise ArgumentError, ~r/runs on a board/, fn -> m.mix_hw(1, 2, wait: false) end
      assert_raise ArgumentError, ~r/runs on a board/, fn -> m.mix_hw(:value) end
    end

    test "with a runtime backend: the calls of a level instance" do
      m =
        levels("@spec mix_hw(s16, s16) :: s17\ndefinstance mix_hw(a, b) do\nmix2(a, b)\nend", %{"EHLS_SOC" => "litex", "EHLS_RUNTIME" => "EHLS.TestRuntime"})

      for {f, n} <- [mix_hw: 1, mix_hw: 2, mix_hw: 3], do: assert(function_exported?(m, f, n))
      assert_raise FunctionClauseError, fn -> m.mix_hw(1, 2, 3) end
    end

    test "a level wired into a function placed in a stream: a kernel of one argument, its param from the level" do
      hw = Path.join(@tmp, "wires_#{System.unique_integer([:positive])}")
      File.rm_rf!(hw)

      m =
        levels(
          """
          @spec scale(s16, u9) :: s16
          def scale(x, k) do
            x * k
          end
          @spec offset(s8, s16) :: s16
          def offset(b, x) do
            x + b
          end
          @spec k_hw(u9) :: u9
          definstance k_hw(v), initial: 3 do
            v
          end
          @spec b_hw(s8) :: s8
          definstance b_hw(v), initial: -5 do
            v
          end
          @spec player(stream(s16)) :: stream(s16)
          definstance player(samples) do
            samples |> map(&scale(&1, k_hw(:value))) |> map(&offset(b_hw(:value), &1)) |> map(&offset(-2, &1)) |> map(&scale(&1, Other.k_hw(:value)))
          end
          """,
          %{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}
        )

      [player] = for p <- Path.wildcard(Path.join(hw, "*.pipeline")), p = p |> File.read!() |> JSON.decode!(), p["name"] == "player", do: p
      names = for st <- player["stages"], do: st["kernel"] |> String.split("_case") |> List.last() |> String.replace(~r/^\d+_/, "")
      assert names == ["scale__x_l", "offset__x_l", "offset__x_cm2", "scale__x_l"]
      mod = inspect(m)

      assert Enum.map(player["stages"], & &1["wires"]) == [
               [%{"arg" => "hw__lv1", "from" => "#{mod}.k_hw", "type" => "u9"}],
               [%{"arg" => "hw__lv1", "from" => "#{mod}.b_hw", "type" => "s8"}],
               [],
               [%{"arg" => "hw__lv1", "from" => "Other.k_hw", "type" => "u9"}]
             ]

      # the CPU function of the kernel: the stream, then the levels; at first the level's initial: value
      assert m.scale__x_l(-4, 3) == -12 and m.offset__x_l(10, -5) == 5 and m.offset__x_cm2(7) == 5

      # put together: Other.k_hw is not in this build
      priv = :code.priv_dir(:elixir_hls) |> to_string()
      assert {msg, 1} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), hw], stderr_to_stdout: true)
      assert msg =~ "Other.k_hw is no instance of levels of this build"
    end

    test "a pin's level wired into a function placed in a stream: EHLS.GPIO.read(:pin)" do
      hw = Path.join(@tmp, "pins_#{System.unique_integer([:positive])}")
      File.rm_rf!(hw)
      mod = "PinCase#{System.unique_integer([:positive])}"

      source = fn pin ->
        """
        defmodule #{mod}#{pin} do
          use EHLS, blocks: [{EHLS.GPIO, in: [sw: "j5:4"], out: [led: "j5:3"]}]
          @spec scale(s16, u9) :: s16
          def scale(x, k) do
            x * k
          end
          @spec follower(stream(s16)) :: stream(s16)
          definstance follower(samples) do
            samples |> map(&scale(&1, EHLS.GPIO.read(:sw))) |> map(&scale(&1, EHLS.GPIO.read(:#{pin})))
          end
        end
        """
      end

      with_env(%{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}, fn -> Code.compile_string(source.("led")) end)
      priv = :code.priv_dir(:elixir_hls) |> to_string()
      {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), hw])
      [p] = Path.join(hw, "pipelines.json") |> File.read!() |> JSON.decode!()
      assert for(st <- p["stages"], do: Enum.map(st["args"], &Map.take(&1, ["pin", "type", "default"]))) ==
               [[%{"pin" => "sw", "type" => "u9", "default" => 0}], [%{"pin" => "led", "type" => "u9", "default" => 0}]]

      # a pin not declared in the build: when the circuits are put together
      hw2 = hw <> "_nopin"
      with_env(%{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw2}, fn -> Code.compile_string(source.("door")) end)
      assert {msg, 1} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), hw2], stderr_to_stdout: true)
      assert msg =~ "no pin door (EHLS.GPIO) in this build"
    end

    test "a stream function takes levels after its stream: on the CPU values, where it is placed their sources" do
      hw = Path.join(@tmp, "sfl_#{System.unique_integer([:positive])}")
      File.rm_rf!(hw)

      m =
        levels(
          """
          @spec smooth(s16) :: s16
          def smooth(x) do
            x >>> 1
          end
          @spec scale(s16, u9) :: s16
          def scale(x, k) do
            x * k
          end
          @spec louder(stream(s16), u9) :: stream(s16)
          def louder(x, k) do
            x |> map(&smooth/1) |> map(&scale(&1, k))
          end
          @spec twice(stream(s16), u8, u8) :: stream(s16)
          def twice(x, a, b) do
            x |> louder(a) |> map(&scale(&1, b))
          end
          @spec k_hw(u9) :: u9
          definstance k_hw(v), initial: 3 do
            v
          end
          @spec player(stream(s16)) :: stream(s16)
          definstance player(samples) do
            louder(samples, k_hw(:value))
          end
          @spec two(stream(s16)) :: stream(s16)
          definstance two(samples) do
            samples |> twice(k_hw(:value), 2)
          end
          """,
          %{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}
        )

      # on the CPU a level is a value, the same for the whole list
      assert Enum.to_list(m.louder([100, -7, 3], 5)) == [250, -20, 5]
      assert Enum.to_list(m.twice([100, -7], 4, 2)) == [400, -32]

      ps = for p <- Path.wildcard(Path.join(hw, "*.pipeline")), p = p |> File.read!() |> JSON.decode!(), into: %{}, do: {p["name"], p}
      wires = fn name -> for st <- ps[name]["stages"], do: for(w <- st["wires"] || [], do: w["from"]) end
      mod = inspect(m)
      assert wires.("player") == [[], ["#{mod}.k_hw"]]
      assert wires.("two") == [[], ["#{mod}.k_hw"], []]
    end

    test "a stream function's levels: what cannot be stops the compile" do
      for {source, msg} <- [
            {"@spec f(stream(s16), u16) :: stream(s16)\ndef f(x, k) do\nx |> map(&scale(&1, k))\nend", ~r/k is u16 and scale's k is u9/},
            {"@spec f(stream(s16), u40) :: stream(s16)\ndef f(x, k) do\nx |> map(&scale(&1, k))\nend", ~r/a level argument k is one value up to 32 bits/}
          ] do
        assert_raise CompileError, msg, fn ->
          levels("@spec scale(s16, u9) :: s16\ndef scale(x, k) do\nx * k\nend\n" <> source <> "\n@spec i(stream(s16)) :: stream(s16)\ndefinstance i(x), do: x |> f(3)", %{"EHLS_SOC" => "litex"})
        end
      end
    end

    test "what cannot be wired stops the compile" do
      defs = """
      @spec scale(s16, u9) :: s16
      def scale(x, k) do
        x * k
      end
      @spec k_hw(u9) :: u9
      definstance k_hw(v) do
        v
      end
      @spec w_hw(u16) :: u16
      definstance w_hw(v) do
        v
      end
      @spec t_hw(u4, u4) :: {u4, u4}
      definstance t_hw(a, b) do
        {a, b}
      end
      @spec neg(s16, s1) :: s16
      def neg(x, s) do
        x * s
      end
      @spec louder(stream(s16), u9) :: stream(s16)
      def louder(x, k) do
        x |> map(&scale(&1, k))
      end
      """

      for {body, msg} <- [
            {"x |> map(&scale(&1, 3 + 4))", ~r/an argument besides the stream is an integer or a level/},
            {"x |> map(&scale(&1, w_hw(:value)))", ~r/w_hw gives u16 and scale's k is u9, which would change the value/},
            {"x |> map(&scale(&1, t_hw(:value)))", ~r/t_hw gives \{u4, u4\}, a tuple/},
            {"x |> map(&scale(&1, nope(:value)))", ~r/nope is not an instance of levels/},
            {"x |> map(&scale(&1, &1))", ~r/takes the stream as &1, once/},
            {"x |> map(&scale(3, k_hw(:value)))", ~r/takes the stream as &1, once/},
            {"x |> map(&scale(&1, k_hw(:value), 1))", ~r/scale takes 2 argument\(s\), got 3/},
            {"x |> map(&scale(&1, EHLS.GPIO.read(\"sw\")))", ~r/EHLS.GPIO.read takes a pin's name, an atom/},
            {"x |> map(&neg(&1, EHLS.GPIO.read(:sw)))", ~r/a pin gives u1 and neg's s is s1, which would change the value/},
            {"x |> louder(w_hw(:value))", ~r/w_hw gives u16 and scale's k is u9/},
            {"x |> louder()", ~r/the stream function louder takes its stream from the stage before it, and 1 level/},
            {"x |> louder(1, 2)", ~r/the stream function louder takes its stream from the stage before it, and 1 level/}
          ] do
        assert_raise CompileError, msg, fn ->
          levels(defs <> "@spec i(stream(u32)) :: stream(u32)\ndefinstance i(x) do\n#{body}\nend", %{"EHLS_SOC" => "litex"})
        end
      end
    end

    # a runtime that is a circuit computing at once (FakeLevel below)
    test "a call writes the words, waits for its own start's result, and builds it" do
      info = {{4, 9}, 64, [{8, false}, {40, true}], [{40, true}, {8, false}], {:tuple, [{40, true}, {8, false}]}}
      FakeLevel.reset(fn [a, 0, lo, hi] -> {lo ||| hi <<< 32, a} end, 2)

      # words of 64-bit ports, low first; values wrapped to their types
      assert EHLS.__level_call__(FakeLevel, 0, info, [300, -2], []) == {-2, 44}
      assert FakeLevel.writes() == [{4, 0, [44, 0, 0xFFFFFFFE, 0xFFFFFFFF]}]
      assert EHLS.__level_value__(FakeLevel, info) == {-2, 44}

      # the result held is the one of this start: the earlier ones do not count
      assert EHLS.__level_call__(FakeLevel, 0, info, [1, 5], wait: false) == :ok
      assert EHLS.__level_call__(FakeLevel, 0, info, [2, 6], []) == {6, 2}

      FakeLevel.reset(fn _ -> {0, 0} end, :never)
      assert catch_error(EHLS.__level_call__(FakeLevel, 0, info, [1, 1], timeout: 20)) == :timeout
      FakeLevel.reset(fn _ -> {0, 0} end, :stopped)
      assert catch_error(EHLS.__level_call__(FakeLevel, 0, info, [1, 1], [])) == :stopped
      assert_raise ArgumentError, fn -> EHLS.__level_call__(FakeLevel, 0, info, [1, {1, 2}], []) end
    end
  end

  describe "two streams into one function: zip_with" do
    defp joins(source, env) do
      mod = "JoinCase#{System.unique_integer([:positive])}"

      with_env(env, fn ->
        Code.compile_string("""
        defmodule #{mod} do
          use EHLS
          @spec mix(s16, s16) :: s17
          def mix(a, b) do
            a + b
          end
          @spec half(s17) :: s16
          def half(x) do
            x >>> 1
          end
          @spec neg(s16) :: s16
          def neg(x) do
            -x
          end
          @spec count(s16, u8) :: {u8, u8}
          def count(_x, n) do
            {n, n + 1}
          end
          @spec wide(s16) :: s32
          def wide(x) do
            x
          end
          @spec low16(u32) :: s16
          def low16(x) do
            x
          end
          #{source}
        end
        """)
      end)

      Module.concat([mod])
    end

    test "a join block, then a kernel of the pair; the second stream through its own pipe into the join" do
      hw = Path.join(@tmp, "joins_#{System.unique_integer([:positive])}")
      File.rm_rf!(hw)

      m =
        joins(
          """
          @spec mixer(stream(s16), stream(s16)) :: stream(s16)
          definstance mixer(left, right) do
            zip_with(left, right, &mix/2) |> map(&half/1)
          end
          @spec mixer2(stream(s16), stream(s16)) :: stream(s16)
          definstance mixer2(left, right) do
            zip_with(left |> map(&neg/1), right |> map(&neg/1), &mix/2) |> map(&half/1)
          end
          """,
          %{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}
        )

      priv = :code.priv_dir(:elixir_hls) |> to_string()
      {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), hw])
      [a, b] = Path.join(hw, "pipelines.json") |> File.read!() |> JSON.decode!()
      short = fn st -> (st["kernel"] && st["kernel"] |> String.split("_case") |> List.last() |> String.replace(~r/^\d+_/, "")) || st["block"] end

      assert Enum.map(a["stages"], short) == ["hw__zip", "mix__zip", "half"]
      assert hd(a["stages"])["args"] == [32, 1, 1] and hd(a["stages"])["fields"] == [[16, true], [16, true]]
      assert a["inputs"] == [%{"name" => "left", "type" => "s16", "to" => 0, "port" => 0}, %{"name" => "right", "type" => "s16", "to" => 0, "port" => 1}]
      assert Enum.map(a["ends"], & &1["name"]) == ["left", "right", "out"] and a["output_from"] == 2

      # the call form: each stream's pipe, then the join, its kernel, and what follows
      assert Enum.map(b["stages"], short) == ["neg", "neg", "hw__zip", "mix__zip", "half"]
      assert Enum.map(b["links"], &Map.take(&1, ["from", "to", "port"])) == [
               %{"from" => 2, "to" => 3}, %{"from" => 0, "to" => 2, "port" => 0}, %{"from" => 1, "to" => 2, "port" => 1}, %{"from" => 3, "to" => 4, "port" => 0}
             ]
      assert [%{"name" => "left", "to" => 0}, %{"name" => "right", "to" => 1, "port" => 0}] = b["inputs"]
      assert b["output_from"] == 4

      # the kernel of the pair is a function on the CPU too
      assert m.mix__zip({30000, 30000}) == 60000
    end

    test "a join anywhere: in the middle of a pipe, and joins inside joins" do
      hw = Path.join(@tmp, "joins_#{System.unique_integer([:positive])}")
      File.rm_rf!(hw)

      joins(
        """
        @spec mid(stream(s16), stream(s16)) :: stream(s16)
        definstance mid(left, right) do
          left |> map(&neg/1) |> zip_with(right, &mix/2) |> map(&half/1)
        end
        @spec three(stream(s16), stream(s16), stream(s16)) :: stream(s16)
        definstance three(a, b, c) do
          a |> zip_with(b, &mix/2) |> map(&half/1) |> zip_with(c |> map(&neg/1), &mix/2) |> map(&half/1)
        end
        @spec src(stream(s16)) :: :ok
        definstance src(right) do
          ticks(10) |> map(&low16/1) |> zip_with(right, &mix/2) |> map(&half/1) |> run()
        end
        """,
        %{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}
      )

      priv = :code.priv_dir(:elixir_hls) |> to_string()
      {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), hw])
      ps = Path.join(hw, "pipelines.json") |> File.read!() |> JSON.decode!() |> Map.new(&{&1["name"], &1})
      short = fn st -> (st["kernel"] && st["kernel"] |> String.split("_case") |> List.last() |> String.replace(~r/^\d+_/, "")) || st["block"] end
      edges = fn p -> p["links"] |> Enum.map(&{&1["from"], &1["to"], &1["port"] || 0}) |> Enum.sort() end

      mid = ps["mid"]
      assert Enum.map(mid["stages"], short) == ["neg", "hw__zip", "mix__zip", "half"]
      assert edges.(mid) == [{0, 1, 0}, {1, 2, 0}, {2, 3, 0}]
      assert [%{"name" => "left", "to" => 0}, %{"name" => "right", "to" => 1, "port" => 1}] = mid["inputs"]

      # (a, b) joined, halved, joined with c
      three = ps["three"]
      assert Enum.map(three["stages"], short) == ["hw__zip", "mix__zip", "half", "neg", "hw__zip", "mix__zip", "half"]
      assert edges.(three) == [{0, 1, 0}, {1, 2, 0}, {2, 4, 0}, {3, 4, 1}, {4, 5, 0}, {5, 6, 0}]
      assert Enum.map(three["inputs"], &{&1["name"], &1["to"], &1["port"]}) == [{"a", 0, 0}, {"b", 0, 1}, {"c", 3, 0}]
      assert three["output_from"] == 6 and Enum.map(three["ends"], & &1["name"]) == ["a", "b", "c", "out"]

      # a source joined with an argument
      assert Enum.map(ps["src"]["stages"], short) == ["ticks", "low16", "hw__zip", "mix__zip", "half", "run"]
      assert [%{"name" => "right", "to" => 2, "port" => 1}] = ps["src"]["inputs"]
    end

    test "a stream bound and used twice is a fork; a statement before the last ends in a sink" do
      hw = Path.join(@tmp, "forks_#{System.unique_integer([:positive])}")
      File.rm_rf!(hw)

      joins(
        """
        @spec tapped(stream(s16)) :: stream(s16)
        definstance tapped(x) do
          y = x |> map(&neg/1)
          y |> map(&neg/1) |> hold(:last)
          y |> map(&neg/1) |> map(&neg/1)
        end
        @spec again(stream(s16)) :: stream(s16)
        definstance again(x) do
          y = x |> map(&neg/1)
          y |> zip_with(y |> map(&neg/1), &mix/2) |> map(&half/1)
        end
        @spec once(stream(s16)) :: stream(s16)
        definstance once(x) do
          y = x |> map(&neg/1)
          y |> map(&neg/1)
        end
        # streams named as the functions
        @spec named(stream(s16)) :: stream(s16)
        definstance named(x) do
          neg = map(x, &neg/1)
          half = zip_with(neg, map(neg, &neg/1), &mix/2)
          map(half, &half/1)
        end
        """,
        %{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}
      )

      priv = :code.priv_dir(:elixir_hls) |> to_string()
      {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), hw])
      ps = Path.join(hw, "pipelines.json") |> File.read!() |> JSON.decode!() |> Map.new(&{&1["name"], &1})
      short = fn st -> (st["kernel"] && st["kernel"] |> String.split("_case") |> List.last() |> String.replace(~r/^\d+_/, "")) || st["block"] end
      edges = fn p -> p["links"] |> Enum.map(&{&1["from"], &1["from_port"] || 0, &1["to"], &1["port"] || 0}) |> Enum.sort() end

      # y, a fork of two, a branch into a sink, a branch to the CPU
      tap = ps["tapped"]
      assert Enum.map(tap["stages"], short) == ["neg", "hw__fork", "neg", "hold", "neg", "neg"]
      assert Enum.at(tap["stages"], 1)["args"] == [32, 1, 2]
      assert edges.(tap) == [{0, 0, 1, 0}, {1, 0, 2, 0}, {1, 1, 4, 0}, {2, 0, 3, 0}, {4, 0, 5, 0}]
      assert tap["output_from"] == 5 and tap["output_port"] == nil

      # a fork joined again
      again = ps["again"]
      assert Enum.map(again["stages"], short) == ["neg", "hw__fork", "neg", "hw__zip", "mix__zip", "half"]
      assert edges.(again) == [{0, 0, 1, 0}, {1, 0, 3, 0}, {1, 1, 2, 0}, {2, 0, 3, 1}, {3, 0, 4, 0}, {4, 0, 5, 0}]

      # a function's name is no use of the stream named so
      assert Enum.map(ps["named"]["stages"], short) == ["neg", "hw__fork", "neg", "hw__zip", "mix__zip", "half"]
      assert Enum.at(ps["named"]["stages"], 1)["args"] == [32, 1, 2]

      # used once: no fork
      assert Enum.map(ps["once"]["stages"], short) == ["neg", "neg"]
    end

    test "with a runtime backend: f(a, b) with two lists, :send per input" do
      m = joins("@spec mixer(stream(s16), stream(s16)) :: stream(s17)\ndefinstance mixer(left, right) do\nzip_with(left, right, &mix/2)\nend", %{"EHLS_SOC" => "litex", "EHLS_RUNTIME" => "EHLS.TestRuntime"})
      for n <- [2, 3], do: assert(function_exported?(m, :mixer, n))
      assert_raise FunctionClauseError, fn -> m.mixer(:in, [1]) end
    end

    test "what cannot be stops the compile" do
      for {source, msg} <- [
            {"@spec i(stream(s16), stream(s16)) :: stream(s17)\ndefinstance i(a, b) do\nzip_with(a, b, &mix(&1, &2))\nend", ~r/zip_with\(a, b, &f\/2\)/},
            {"@spec i(stream(u32), stream(u32)) :: stream(u32)\ndefinstance i(a, b) do\nzip_with(a, b, &nope/2)\nend", ~r/nope is no function of two arguments/},
            {"@spec i(stream(u32), stream(u32)) :: stream(u32)\ndefinstance i(a, b) do\nzip_with(a, b, &half/2)\nend", ~r/zip_with takes a function of two arguments, half has 1/},
            {"@spec i(stream(s16), stream(u32)) :: stream(s17)\ndefinstance i(a, b) do\nzip_with(a, a, &mix/2)\nend", ~r/nothing happens to b/},
            {"@spec i(stream(s16)) :: stream(s17)\ndefinstance i(a) do\nzip_with(a |> map(&neg/1), a |> map(&low16/1), &mix/2)\nend", ~r/a is stream\(s16\) in its @spec, and low16 takes u32, which would change the value/},
            {"@spec i(stream(s16), stream(u32)) :: stream(s17)\ndefinstance i(a, b) do\nzip_with(a, c, &mix/2)\nend", ~r/c is no argument of i/},
            {"@spec i(stream(s16), stream(u32)) :: stream(s17)\ndefinstance i(a, b) do\nzip_with(a, b |> map(&count/1), &mix/2)\nend", ~r/count takes 2 arguments/},
            {"@spec i(stream(s16)) :: stream(s17)\ndefinstance i(a) do\ny = a |> map(&neg/1)\ny |> map(&neg/1)\ny |> map(&neg/1)\nend", ~r/a stream nobody takes/},
            {"@spec i(stream(s16)) :: stream(s17)\ndefinstance i(a) do\ny = a |> map(&neg/1)\na |> map(&neg/1)\nend", ~r/nothing happens to y/},
            {"@spec i(stream(s16)) :: stream(s17)\ndefinstance i(a) do\ny = a\ny |> map(&neg/1)\nend", ~r/y = an argument: use the argument/},
            {"@spec i(stream(s16)) :: stream(s17)\ndefinstance i(a) do\na = a |> map(&neg/1)\na |> map(&neg/1)\nend", ~r/a is an argument already/},
            {"@spec i(stream(s16)) :: stream(s17)\ndefinstance i(a) do\n{y, z} = a |> map(&neg/1)\ny\nend", ~r/a stream is named by a variable/},
            {"@spec i(stream(s16)) :: stream(s17)\ndefinstance i(a) do\ny |> map(&neg/1)\nend", ~r/y is no argument of i and no stream bound before/},
            {"@spec i(stream(s16), stream(s16)) :: stream(s17)\ndefinstance i(a, b) do\nzip_with(a, b |> map(&wide/1), &mix/2)\nend", ~r/wide gives s32 and mix's second argument is s16, which would change the value/}
          ] do
        assert_raise CompileError, msg, fn -> joins(source, %{"EHLS_SOC" => "litex"}) end
      end
    end
  end

  describe "an instance called inside an instance" do
    defp calls_manifest(source) do
      hw = Path.join(@tmp, "calls_#{System.unique_integer([:positive])}")
      File.rm_rf!(hw)

      with_env(%{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}, fn ->
        Code.compile_string("""
        defmodule CallOther#{Path.basename(hw)} do
          use EHLS
          @spec neg(s16) :: s16
          def neg(x) do
            -x
          end
          @spec fir_hw(stream(s16)) :: stream(s16)
          definstance fir_hw(x) do
            x |> map(&neg/1)
          end
        end
        defmodule CallCase#{Path.basename(hw)} do
          use EHLS
          alias CallOther#{Path.basename(hw)}, as: Other
          @spec dbl(s16) :: s16
          def dbl(x) do
            x * 2
          end
          @spec wide(s16) :: s32
          def wide(x) do
            x
          end
          @spec inner(stream(s16)) :: stream(s16)
          definstance inner(x) do
            x |> map(&dbl/1)
          end
          #{source}
        end
        """)
      end)

      priv = :code.priv_dir(:elixir_hls) |> to_string()
      {msg, status} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), hw], stderr_to_stdout: true)
      {status, msg, if(status == 0, do: Path.join(hw, "pipelines.json") |> File.read!() |> JSON.decode!() |> Map.new(&{&1["name"], &1}))}
    end

    test "wired: the callee's input and output are no CPU ends" do
      {0, _, ps} = calls_manifest("@spec outer(stream(s16)) :: stream(s16)\ndefinstance outer(s) do\ns |> map(&dbl/1) |> inner() |> Other.fir_hw() |> map(&dbl/1)\nend")
      outer = ps["outer"]
      assert [%{"call" => _, "in_type" => "s16", "out_type" => "s16"}, %{"in_type" => "s16", "out_type" => "s16", "gives_to" => "s16"}] =
               Enum.filter(outer["stages"], &Map.has_key?(&1, "call"))

      assert Enum.map(outer["ends"], & &1["name"]) == ["s", "out"]
      assert ps["inner"]["wired"] == %{"in" => ["x"], "out" => true} and ps["inner"]["ends"] == []
      assert ps["fir_hw"]["ends"] == []
    end

    test "called in a branch: said to it, and to what it calls" do
      branch = &(&1["wired"]["branch"])
      {0, _, ps} = calls_manifest("@spec outer(stream(s16)) :: stream(s16)\ndefinstance outer(s) do\ny = s |> map(&dbl/1)\nzip_with(y, y |> map(&dbl/1) |> middle(), &plus/2)\nend\n@spec middle(stream(s16)) :: stream(s16)\ndefinstance middle(s), do: s |> map(&dbl/1) |> inner() |> map(&dbl/1)\n@spec plus(s16, s16) :: s16\ndef plus(a, b), do: signed(a + b, 16)")
      assert branch.(ps["middle"]) and branch.(ps["inner"])
      # (after the join, or with no fork)
      {0, _, ps} = calls_manifest("@spec outer(stream(s16)) :: stream(s16)\ndefinstance outer(s) do\ny = s |> map(&dbl/1)\nzip_with(y, y |> map(&dbl/1), &plus/2) |> inner() |> map(&dbl/1)\nend\n@spec plus(s16, s16) :: s16\ndef plus(a, b), do: signed(a + b, 16)")
      assert ps["inner"]["wired"] == %{"in" => ["x"], "out" => true}
    end

    test "a call as a statement: the callee's output stays its own" do
      {0, _, ps} = calls_manifest("@spec outer(stream(s16)) :: stream(s16)\ndefinstance outer(s) do\ny = s |> map(&dbl/1)\ny |> inner()\ny |> map(&dbl/1)\nend")
      assert ps["inner"]["wired"] == %{"in" => ["x"]} and Enum.map(ps["inner"]["ends"], & &1["name"]) == ["out"]
    end

    test "what cannot be stops putting the circuits together, or the compile" do
      for {source, msg} <- [
            {"@spec a(stream(s16)) :: stream(s16)\ndefinstance a(s) do\ns |> map(&dbl/1) |> inner() |> map(&dbl/1)\nend\n@spec b(stream(s16)) :: stream(s16)\ndefinstance b(s) do\ns |> map(&dbl/1) |> inner() |> map(&dbl/1)\nend", "is called in"},
            {"@spec a(stream(s16)) :: stream(s16)\ndefinstance a(s) do\ns |> map(&wide/1) |> inner() |> map(&dbl/1)\nend", "s32 goes into"},
            {"@spec a(stream(s16)) :: stream(s16)\ndefinstance a(s) do\ns |> map(&dbl/1) |> Nope.f() |> map(&dbl/1)\nend", "Nope.f is no instance of this build"},
            {"definstance a do\nOther.fir_hw() |> map(&dbl/1)\nend", "takes a stream, and none goes in"}
          ] do
        assert {1, out, _} = calls_manifest(source)
        assert out =~ msg
      end

      assert_raise CompileError, ~r/it ends in inner, an instance/, fn -> calls_manifest("@spec a(stream(s16)) :: stream(s16)\ndefinstance a(s) do\ns |> map(&dbl/1) |> inner()\nend") end
      assert_raise CompileError, ~r/s goes straight into inner, an instance/, fn -> calls_manifest("@spec a(stream(s16)) :: stream(s16)\ndefinstance a(s) do\ns |> inner() |> map(&dbl/1)\nend") end
      assert_raise CompileError, ~r/it calls itself/, fn -> calls_manifest("@spec a(stream(s16)) :: stream(s16)\ndefinstance a(s) do\ns |> a() |> map(&dbl/1)\nend") end
    end
  end

  describe "events: EHLS.PubSub.broadcast(topic) and EHLS.PubSub.subscribe(topic)" do
    defp events_manifest(source) do
      hw = Path.join(@tmp, "events_#{System.unique_integer([:positive])}")
      File.rm_rf!(hw)

      with_env(%{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}, fn ->
        Code.compile_string("""
        defmodule EventsCase#{Path.basename(hw)} do
          use EHLS
          @spec count(u32, u16) :: {[u16], u16}
          def count(_x, n) do
            {[n + 1], n + 1}
          end
          @spec neg(s16) :: s16
          def neg(x) do
            -x
          end
          @spec wide(u32) :: u40
          def wide(x) do
            x
          end
          #{source}
        end
        """)
      end)

      priv = :code.priv_dir(:elixir_hls) |> to_string()
      {msg, status} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), hw], stderr_to_stdout: true)

      if status == 0,
        do: {0, Path.join(hw, "topics.json") |> File.read!() |> JSON.decode!(), Path.join(hw, "pipelines.json") |> File.read!() |> JSON.decode!()},
        else: {status, msg, nil}
    end

    test "each element of what goes into EHLS.PubSub.broadcast(topic) an event; topics numbered by name, typed" do
      {0, topics, ps} =
        events_manifest("""
        definstance presses do
          ticks(10) |> transform(0, &count/2) |> EHLS.PubSub.broadcast(:presses)
        end
        @spec both(stream(s16)) :: stream(s16)
        definstance both(x) do
          y = x |> map(&neg/1)
          y |> EHLS.PubSub.broadcast(:negated)
          y |> map(&neg/1)
        end
        """)

      assert topics == [%{"name" => "negated", "id" => 0, "type" => "s16"}, %{"name" => "presses", "id" => 1, "type" => "u16"}]
      ids = for p <- ps, st <- p["stages"], st["block"] == "broadcast", do: {hd(st["args"]), st["topic_id"]}
      assert Enum.sort(ids) == [{"negated", 0}, {"presses", 1}]
      # a sink: the instance ending in broadcast has no output to the CPU
      assert Enum.find(ps, &(&1["name"] == "presses"))["output"] == nil
    end

    test "what cannot be stops the compile, or putting the circuits together" do
      assert {1, msg, _} = events_manifest("definstance a do\nticks(10) |> map(&wide/1) |> EHLS.PubSub.broadcast(:w)\nend")
      assert msg =~ "an event is one value up to 32 bits"

      assert {1, msg, _} =
               events_manifest("definstance a do\nticks(10) |> transform(0, &count/2) |> EHLS.PubSub.broadcast(:t)\nend\n@spec b(stream(s16)) :: :ok\ndefinstance b(x) do\nx |> map(&neg/1) |> EHLS.PubSub.broadcast(:t)\nend")

      assert msg =~ "one type per topic"
      assert_raise CompileError, ~r/broadcast\(topic\), a topic as an atom/, fn -> events_manifest("definstance a do\nticks(10) |> EHLS.PubSub.broadcast(1)\nend") end
    end

    test "EHLS.PubSub.subscribe(topic) in an instance: a source of the topic's events, typed when the circuits are put together" do
      {0, _topics, ps} =
        events_manifest("""
        definstance ticker do
          ticks(10) |> transform(0, &count/2) |> EHLS.PubSub.broadcast(:presses)
        end
        definstance doubler do
          EHLS.PubSub.subscribe(:presses) |> map(&dbl/1) |> EHLS.PubSub.broadcast(:doubled)
        end
        definstance last do
          EHLS.PubSub.subscribe(:presses) |> map(&dbl/1) |> hold(:v)
        end
        definstance to_cpu, overflow: :drop do
          EHLS.PubSub.subscribe(:doubled) |> map(&dbl/1)
        end
        @spec dbl(u32) :: u32
        def dbl(x) do
          x * 2
        end
        """)

      subs = for p <- ps, st <- p["stages"], st["block"] == "subscribe", do: {p["name"], hd(st["args"]), st["type"], st["gives_to"]}
      assert Enum.sort(subs) == [{"doubler", "presses", "u16", "u32"}, {"last", "presses", "u16", "u32"}, {"to_cpu", "doubled", "u32", "u32"}]
    end

    test "EHLS.PubSub.subscribe(topic): what cannot be stops the compile, or putting the circuits together" do
      assert {1, msg, _} = events_manifest("definstance a do\nEHLS.PubSub.subscribe(:nobody) |> map(&neg/1) |> run()\nend")
      assert msg =~ "nothing in this build publishes nobody"

      assert {1, msg, _} =
               events_manifest("definstance p do\nticks(10) |> transform(0, &count/2) |> EHLS.PubSub.broadcast(:t)\nend\ndefinstance a do\nEHLS.PubSub.subscribe(:t) |> map(&neg/1) |> run()\nend")

      assert msg =~ "EHLS.PubSub.subscribe(t) gives u16, taken as s16: that would change the value"
      assert_raise CompileError, ~r/its source cannot wait/, fn -> events_manifest("definstance a do\nEHLS.PubSub.subscribe(:t) |> map(&neg/1)\nend") end
      assert_raise CompileError, ~r/whose type is known only when the circuits are put together/, fn ->
        events_manifest("definstance a, overflow: :drop do\nEHLS.PubSub.subscribe(:t)\nend")
      end
    end

    test "filter(&f/1) keeps what f says yes to, as Enum.filter; changes(k_hw(:value)) gives each change" do
      hw = Path.join(@tmp, "filter_#{System.unique_integer([:positive])}")
      File.rm_rf!(hw)
      mod = "FilterCase#{System.unique_integer([:positive])}"

      with_env(%{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw}, fn ->
        Code.compile_string("""
        defmodule #{mod} do
          use EHLS
          import EHLS.Stream
          @spec big?(s16) :: u1
          def big?(x) do
            if x > 100, do: 1, else: 0
          end
          @spec neg(s16) :: s16
          def neg(x) do
            -x
          end
          @spec bigs(stream(s16)) :: stream(s16)
          def bigs(x) do
            x |> filter(&big?/1) |> map(&neg/1)
          end
          @spec k_hw(u16) :: u16
          definstance k_hw(k) do
            k
          end
          definstance watcher do
            y = changes(k_hw(:value))
            y |> EHLS.PubSub.broadcast(:k)
            y |> filter(&small/1) |> EHLS.PubSub.broadcast(:small)
          end
          @spec small(u16) :: u1
          def small(x) do
            if x < 10, do: 1, else: 0
          end
        end
        """)
      end)

      m = Module.concat([mod])
      assert Enum.to_list(m.bigs([5, 200, -3, 101, 100])) == [-200, -101]

      priv = :code.priv_dir(:elixir_hls) |> to_string()
      {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), hw])
      [w] = for p <- Path.join(hw, "pipelines.json") |> File.read!() |> JSON.decode!(), p["name"] == "watcher", do: p
      assert [%{"block" => "hw__changes", "from" => from, "type" => "u16"} | _] = w["stages"]
      assert from == "#{mod}.k_hw"
      assert Enum.any?(w["stages"], &(&1["kernel"] && String.ends_with?(&1["kernel"], "small__filter")))

      for {source, msg} <- [
            {"definstance a do\nchanges(nope(:value)) |> EHLS.PubSub.broadcast(:x)\nend", ~r/nope is no instance of values/},
            {"@spec a(stream(s16)) :: stream(s16)\ndefinstance a(x) do\nx |> filter(&neg/2)\nend", ~r/filter\(&f\/1\)/},
            {"@spec a(stream(u32)) :: stream(u32)\ndefinstance a(x) do\nx |> filter(&nope/1)\nend", ~r/nope is no function of the module/}
          ] do
        assert_raise CompileError, msg, fn ->
          with_env(%{"EHLS_SOC" => "litex"}, fn ->
            Code.compile_string("defmodule F#{System.unique_integer([:positive])} do\nuse EHLS\n@spec neg(s16) :: s16\ndef neg(x) do\n-x\nend\n#{source}\nend")
          end)
        end
      end
    end

    test "without a runtime backend subscribing says where events come from" do
      assert_raise ArgumentError, ~r/events come from a board/, fn -> EHLS.PubSub.subscribe(:presses) end
    end

    test "active: and timestamps: go to the runtime as a count and a flag" do
      Code.compile_string("""
      defmodule :hw_kernels do
        def runtime, do: :hw_events_stub
        def topic(:presses), do: {3, 16, false}
      end

      defmodule :hw_events_stub do
        def event_subscribe(id, topic, bits, signed, pid, active, stamps) do
          send(pid, {:subscribed, id, topic, bits, signed, active, stamps})
          :ok
        end
      end
      """)

      assert EHLS.PubSub.subscribe(:presses) == :ok
      assert_received {:subscribed, 3, :presses, 16, false, -1, false}
      EHLS.PubSub.subscribe(:presses, active: :once, timestamps: true)
      assert_received {:subscribed, 3, :presses, 16, false, 1, true}
      EHLS.PubSub.subscribe(:presses, active: 5)
      assert_received {:subscribed, 3, :presses, 16, false, 5, false}
      assert_raise ArgumentError, ~r/active: true, :once or a positive integer/, fn -> EHLS.PubSub.subscribe(:presses, active: 0) end
      assert_raise ArgumentError, ~r/timestamps: true or false/, fn -> EHLS.PubSub.subscribe(:presses, timestamps: :yes) end
    after
      for m <- [:hw_kernels, :hw_events_stub] do
        :code.purge(m)
        :code.delete(m)
      end
    end
  end

  defp with_env(vars, fun) do
    old = Map.new(vars, fn {k, _} -> {k, System.get_env(k)} end)
    Enum.each(vars, fn {k, v} -> System.put_env(k, v) end)

    try do
      fun.()
    after
      Enum.each(old, fn {k, v} -> if v, do: System.put_env(k, v), else: System.delete_env(k) end)
    end
  end

  test "a range's bounds: constants, going up, and from 0 for a loop" do
    for {body, message} <- [
          {"for(k <- -3..3, reduce: 0, do: (acc -> acc + x * k))", "a loop counts from 0"},
          {"for(k <- -5..-2, reduce: 0, do: (acc -> acc + x * k))", "a loop counts from 0"},
          {"Enum.reduce(3..@n, 0, fn k, s -> s + x * k end)", "3..1 is empty or goes down"},
          {"Enum.reduce(0..x, 0, fn k, s -> s + k end)", "its bounds are constants"}
        ] do
      out = Path.join(@tmp, "bounds")

      with_env(%{"EHLS_OUT_DIR" => out}, fn ->
        e = assert_raise CompileError, fn ->
          Code.compile_string("defmodule BadBounds do\n use EHLS\n @n 1\n @spec f(u8) :: s32\ndef f(x) do\n #{body}\n end\n @spec i(stream(u8)) :: stream(s32)\ndefinstance i(xs), do: map(xs, &f/1)\nend")
        end

        assert Exception.message(e) =~ message
      end)
    end
  end

  @tag :circt
  @tag timeout: :infinity
  test "every case matches its Elixir function in simulation (CIRCT, iverilog)" do
    out = Path.join(@tmp, "circt")
    cases = Enum.map(["cases/def_cases.ex", "cases/def_mem_cases.ex", "cases/def_call_cases.ex", "cases/def_syntax_cases.ex"], &Path.expand(&1, __DIR__))
    Mix.Tasks.Ehls.Compile.run(["--out", out | cases])
    assert File.exists?(Path.join([out, "hw", "kernels.json"]))

    # a tuple's second value gets the edge values too, not only random ones
    xs =
      for line <- File.read!(Path.join([out, "hw", "def_call_cases_swap.vec"])) |> String.split("\n"),
          [x | _] <- [String.split(line)], x != "R",
          do: x |> String.split(",") |> Enum.map(&String.to_integer(&1, 16))

    assert length(xs) == 2 * 11 + 2000
    for e <- [0, 0x8000, 0xFFFF, 0x7FFFFFFF, 0x80000000], do: assert(Enum.any?(xs, &match?([_, ^e], &1)))
  end

  describe "instances in simulation" do
    defp sim_broken(hw, name, first, last, change) do
      path = Path.join(hw, "pipelines.json")
      saved = File.read!(path)
      pipelines = JSON.decode!(saved)
      pi = Enum.find_index(pipelines, &(&1["name"] == name))
      File.write!(path, JSON.encode!(List.update_at(pipelines, pi, change)))

      try do
        Mix.Tasks.Ehls.Sim.simulate(hw, pi, first, last)
      after
        File.write!(path, saved)
      end
    end

    @tag :circt
    @tag timeout: :infinity
    test "each piece matches its Elixir functions, and a changed circuit does not" do
      out = Path.join(@tmp, "sim")
      hw = Path.join(out, "hw")

      with_env(%{"EHLS_SOC" => "litex"}, fn ->
        Mix.Tasks.Ehls.Sim.run(["--out", out, "--vectors", "200", Path.expand("cases/instance_cases.ex", __DIR__)])
      end)

      stage = fn i, f -> fn p -> Map.update!(p, "stages", &List.update_at(&1, i, f)) end end
      for {name, last, change} <- [
            {"from_seven", 1, stage.(0, &Map.put(&1, "init", [8]))},
            {"from_seven", 1, stage.(1, &Map.put(&1, "init", [101]))},
            {"signs", 2, stage.(1, &Map.put(&1, "init", [0]))},
            {"sum_hw", 0, &put_in(&1, ["level", "initial"], [8])},
            # the level as the stage takes it: another value is another result
            {"stepped", 3, stage.(3, fn st -> Map.update!(st, "args", fn [prm] -> [%{prm | "default" => -6}] end) end)},
            {"wide_hw", 0, &put_in(&1, ["level", "initial"], [2, 0xFF])}
          ] do
        assert Enum.any?(sim_broken(hw, name, 0, last, change), &String.starts_with?(&1, "MISMATCH")), "#{name} was not caught"
      end

      [%{"init" => [3]}] =
        for p <- Path.join(hw, "pipelines.json") |> File.read!() |> JSON.decode!(), p["name"] == "between", do: Enum.at(p["stages"], 1)
    end
  end
end
