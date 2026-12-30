defmodule NIFModuleTestOther do
  # not placed: called from the C as a call-out
  def twice(x), do: x * 2
end

defmodule EHLS.NIFModuleTest do
  # use EHLS, on: :nif (EHLS.NIF.Module): the module as written without a runtime, its callbacks wrapped with one, and its
  # C and report from the .beam. The C against its Elixir runs in host AtomVM (ehls_atomvm/test/host_atomvm.sh).
  use ExUnit.Case, async: false

  @rt %{"EHLS_RUNTIME" => "EHLS.TestRuntime", "EHLS_SOC" => "litex", "EHLS_DEVICE" => "gowin_gw5a"}

  @src """
  defmodule NAME do
    use GenServer
    use EHLS, on: :nif

    @impl true
    def init(n), do: {:ok, %{count: n}}

    @impl true
    def handle_call({:add, x}, _from, s) when is_integer(x), do: {:reply, s.count + x, %{s | count: s.count + x}}
    def handle_call({:out, x}, _from, s), do: {:reply, NIFModuleTestOther.twice(x), s}
    def handle_call({:fn, x}, _from, s), do: {:reply, Enum.map([x], fn y -> y end), s}
    def handle_call({:either, x}, _from, s) when is_integer(x) when is_atom(x), do: {:reply, :either, s}

    defp unused(x), do: x
    def keep(x), do: unused(x)
  end
  """

  defp compile(name, env \\ %{}) do
    with_env(env, fn ->
      src = String.replace(@src, "NAME", inspect(name))
      # the .beam's Core Erlang (EHLS.NIF.Module.Gen) comes from its debug_info
      old = Code.get_compiler_option(:debug_info)
      Code.put_compiler_option(:debug_info, true)

      try do
        Code.compile_string(src, "native_#{name}.ex")
      after
        Code.put_compiler_option(:debug_info, old)
      end
    end)
  end

  test "without a runtime the module is as written" do
    [{mod, _}] = compile(NIFModuleTestPlain)
    assert {:reply, 5, %{count: 5}} = mod.handle_call({:add, 3}, self(), %{count: 2})
    refute function_exported?(mod, :__ehls_local__, 2)
    refute function_exported?(mod, :__ehls_beam_handle_call, 3)
  end

  test "with a runtime the callbacks run their C, their Elixir renamed, every function reachable by a call-out" do
    [{mod, _}] = compile(NIFModuleTestWrapped, @rt)
    assert function_exported?(mod, :__ehls_beam_handle_call, 3) and function_exported?(mod, :__ehls_beam_init, 1)
    # the renamed Elixir as written, guards kept
    assert {:reply, 5, %{count: 5}} = mod.__ehls_beam_handle_call({:add, 3}, self(), %{count: 2})
    assert_raise FunctionClauseError, fn -> mod.__ehls_beam_handle_call({:add, :x}, self(), %{count: 2}) end
    assert {:reply, :either, _} = mod.__ehls_beam_handle_call({:either, :a}, self(), %{})
    assert_raise FunctionClauseError, fn -> mod.__ehls_beam_handle_call({:either, "s"}, self(), %{}) end
    # a private function through __ehls_local__
    assert mod.__ehls_local__(:unused, [7]) == 7
    assert mod.__ehls_local__(:__ehls_beam_init, [4]) == {:ok, %{count: 4}}
    # the wrapper goes to the runtime's NIF; without it (here, or at compile time) it runs the Elixir
    assert mod.handle_call({:add, 1}, self(), %{count: 0}) == {:reply, 1, %{count: 1}}
    assert mod.keep(3) == 3
  end

  test "on: other than :nif, :beam, :cpu stops the compile" do
    assert_raise CompileError, ~r/:nif, :beam or :cpu/, fn ->
      Code.compile_string("defmodule NIFModuleTestBad do\n use EHLS, on: :fpga\nend")
    end
  end

  @tag :tmp_dir
  test "mix ehls.compile --target cpu: the C from the .beam and the call-out report", %{tmp_dir: dir} do
    [{mod, bin}] = compile(NIFModuleTestGen, @rt)
    File.write!(Path.join(dir, "#{mod}.beam"), bin)
    File.write!(Path.join(dir, "NIFModuleTestGen.nif_module"), JSON.encode!(%{module: Atom.to_string(mod)}))

    assert [{^mod, lines}] = EHLS.NIF.Module.Gen.generate(dir, dir)
    c = File.read!(Path.join(dir, "ehls_nif_module.c"))
    assert c =~ "ehls_nif_module_entries[]" and c =~ "ehls_nif_module_slice_us = 2000"
    # the entries: the callbacks (as renamed) and the exported functions
    assert c =~ ~s("\\xB" "handle_call")
    report = Enum.join(lines, "\n")
    assert report =~ ~r/functions as C/
    assert report =~ "a call-out (NIFModuleTestOther.twice/1)"
    assert report =~ "this clause runs in the BEAM (a fn)"
    assert File.read!(Path.join(dir, "NIFModuleTestGen.callouts")) =~ "NIFModuleTestOther.twice/1"

    # none placed: no C
    File.rm!(Path.join(dir, "NIFModuleTestGen.nif_module"))
    assert EHLS.NIF.Module.Gen.generate(dir, dir) == []
    refute File.exists?(Path.join(dir, "ehls_nif_module.c"))
  end

  @tag :tmp_dir
  test "mix ehls.compile --target cpu: a module without its own slice runs 2 ms; no build-wide slice", %{tmp_dir: dir} do
    src = Path.join(dir, "slice_mod.ex")
    File.write!(src, "defmodule NIFModuleTestSlice do\n  use EHLS, on: :nif\n  def twice(x), do: x * 2\nend\n")
    out = Path.join(dir, "out")
    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Compile.run(["--target", "cpu", "--out", out, src]) end)
    assert File.read!(Path.join([out, "cpu", "ehls_nif_module.c"])) =~ "ehls_nif_module_slice_us = 2000"

    assert_raise Mix.Error, ~r/--nif-slice-ms: not an option/, fn ->
      Mix.Tasks.Ehls.Compile.run(["--target", "cpu", "--out", out, "--nif-slice-ms", "50", src])
    end
  end

  @tag :tmp_dir
  test "a local call of a NIF's stub in a reached module is the runtime's NIF, not C", %{tmp_dir: dir} do
    src = """
    defmodule NIFModuleTestStubLib do
      # reached, not placed (as an Erlang module with NIFs): go_nif/1 is the runtime's
      def go(x), do: go_nif(x) + check(x)
      def go_nif(_x), do: :erlang.nif_error(:not_loaded)
      # nif_error on one branch only: an ordinary function, C
      defp check(x), do: if(x > 0, do: x, else: :erlang.nif_error(:bad))
    end

    defmodule NIFModuleTestStubUser do
      use EHLS, on: :nif
      def run(x), do: NIFModuleTestStubLib.go(x)
      # a placed module's own stub: not wrapped, not an entry
      def own_nif(_x), do: :erlang.nif_error(:not_loaded)
    end
    """

    mods =
      with_env(@rt, fn ->
        old = Code.get_compiler_option(:debug_info)
        Code.put_compiler_option(:debug_info, true)

        try do
          Code.compile_string(src, "native_stub.ex")
        after
          Code.put_compiler_option(:debug_info, old)
        end
      end)

    for {mod, bin} <- mods, do: File.write!(Path.join(dir, "#{mod}.beam"), bin)
    File.write!(Path.join(dir, "NIFModuleTestStubUser.nif_module"), JSON.encode!(%{module: "Elixir.NIFModuleTestStubUser"}))
    assert [_ | _] = EHLS.NIF.Module.Gen.generate(dir, dir)
    c = File.read!(Path.join(dir, "ehls_nif_module.c"))
    assert c =~ "/* NIFModuleTestStubLib.go/1 */"
    assert c =~ "Elixir.NIFModuleTestStubLib:go_nif/1"
    refute c =~ "/* NIFModuleTestStubLib.go_nif/1 */"
    assert c =~ "/* NIFModuleTestStubLib.check/1 */"
    refute c =~ "own_nif"
  end

  @tag :tmp_dir
  test "use EHLS, on: :nif, slice_ms: the runs entered at the module take its own slice", %{tmp_dir: dir} do
    src = Path.join(dir, "own_slice.ex")

    File.write!(src, """
    defmodule NIFModuleTestOwnSlice do
      use EHLS, on: :nif, slice_ms: 20
      def twice(x), do: x * 2
    end

    defmodule NIFModuleTestNoSlice do
      use EHLS, on: :nif
      def thrice(x), do: x * 3
    end
    """)

    out = Path.join(dir, "out")
    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Compile.run(["--target", "cpu", "--out", out, src]) end)
    c = File.read!(Path.join([out, "cpu", "ehls_nif_module.c"]))
    # the declared module's entries carry 20 ms; the other's 0 (the default, 2 ms)
    assert c =~ ~r/\{ \d+, \d+, 1, f_\d+, F\d+_SIZE, 20000 \}/
    assert c =~ ~r/\{ \d+, \d+, 1, f_\d+, F\d+_SIZE, 0 \}/
    assert c =~ "ehls_nif_module_slice_us = 2000"
    assert File.read!(Path.join([out, "cpu", "NIFModuleTestOwnSlice.callouts"])) =~ "NIFModuleTestOwnSlice (its slice 20 ms):"
  end

  test "use EHLS, slice_ms: is 1 to 1000" do
    assert_raise CompileError, fn ->
      Code.compile_string("defmodule NIFModuleTestBadSlice do\n  use EHLS, on: :nif, slice_ms: 0\nend", "bad_slice.ex")
    end
  end

  @reach """
  defmodule NIFModuleTestReach do
    # not placed, in the build: reached, so C; go/1 calls a private function that must run in the BEAM (a fn), so it
    # runs there too (called by its name)
    def twice(x), do: x * 2
    def go(x), do: helper(x)
    defp helper(x), do: Enum.map([x], fn y -> y end)
    def unused(x), do: x
    # a function of this name, not the dispatcher of a placed module: go/1 is called by its name
    def __ehls_local__(_name, _args), do: :wrong
  end

  defmodule NIFModuleTestTarget do
    # loaded only through NIFModuleTestBridge, after the call on a module held in a term was seen
    def touch, do: :ok
    def work, do: 42
  end

  defmodule NIFModuleTestBridge do
    def touch, do: NIFModuleTestTarget.touch()
  end

  defmodule NIFModuleTestReacher do
    use GenServer
    use EHLS, on: :nif

    @impl true
    def init(n), do: {:ok, n}

    @impl true
    def handle_call(x, _from, s),
      do: {:reply, {NIFModuleTestReach.twice(x), NIFModuleTestReach.go(x), NIFModuleTestBridge.touch(), s.work()}, s}
  end
  """

  @tag :tmp_dir
  test "what a placed module reaches in the build is C; on: :beam keeps a module out", %{tmp_dir: dir} do
    mods =
      with_env(@rt, fn ->
        old = Code.get_compiler_option(:debug_info)
        Code.put_compiler_option(:debug_info, true)

        try do
          Code.compile_string(@reach, "reach.ex")
        after
          Code.put_compiler_option(:debug_info, old)
        end
      end)

    for {m, bin} <- mods, do: File.write!(Path.join(dir, "#{m}.beam"), bin)
    marker = fn m, on -> File.write!(Path.join(dir, "#{inspect(m)}.nif_module"), JSON.encode!(%{module: Atom.to_string(m), on: on})) end
    marker.(NIFModuleTestReacher, "nif")

    out = EHLS.NIF.Module.Gen.generate(dir, dir)
    assert [{NIFModuleTestReacher, placed} | _] = out
    refute Enum.join(placed, "\n") =~ "a call-out (NIFModuleTestReach"
    # s.work(): NIFModuleTestTarget, loaded later in the walk, is one of its candidates (C, not listed)
    refute Enum.join(placed, "\n") =~ "?.work/0"
    assert {NIFModuleTestTarget, _} = List.keyfind(out, NIFModuleTestTarget, 0)
    [summary | lines] = elem(List.keyfind(out, NIFModuleTestReach, 0), 1)
    # twice/1 and go/1 (in the BEAM), helper/1 (in the BEAM); unused/1 not reached
    assert summary =~ "NIFModuleTestReach (reached): 1 functions as C, 2 in the BEAM"
    assert Enum.any?(lines, &(&1 =~ "go/1: runs in the BEAM (it calls a private function that runs in the BEAM)"))
    c = File.read!(Path.join(dir, "ehls_nif_module.c"))
    refute c =~ "\"unused\""
    # go/1 in the BEAM by its name (erlang:apply), not through the module's own __ehls_local__
    assert c =~ ~s("\\x5" "apply")

    # kept in the BEAM: a call-out again
    marker.(NIFModuleTestReach, "beam")
    assert [{NIFModuleTestReacher, placed} | _] = EHLS.NIF.Module.Gen.generate(dir, dir)
    assert Enum.join(placed, "\n") =~ "a call-out (NIFModuleTestReach.twice/1)"
  end

  @regs_packages [
    %{"module" => "PkgA", "gateware" => "pa", "registers" => [%{"name" => "stat", "index" => 0}, %{"name" => "cmd", "index" => 1}]},
    %{"module" => "PkgB", "gateware" => "pb", "registers" => [%{"name" => "stat", "index" => 2}]}
  ]

  defp regs_compile(dir, src, packages) do
    if packages, do: (File.mkdir_p!(Path.join(dir, "hw")); File.write!(Path.join([dir, "hw", "packages.json"]), JSON.encode!(packages)))
    file = Path.join(dir, "regs.ex")
    File.write!(file, src)

    with_env(@rt, fn ->
      ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Compile.run(["--target", "cpu", "--out", dir, "--vectors", "10", file]) end)
    end)
  end

  @regs_src """
  defmodule NIFModuleTestRegs do
    use EHLS, on: :nif
    @compile {:no_warn_undefined, :hw_kernels}

    def a_stat, do: :hw_kernels.reg(:pa, :stat)
    def b_stat, do: :hw_kernels.reg(:pb, :stat)
    def by_name(p, n), do: :hw_kernels.reg(p, n)
  end
  """

  @tag :tmp_dir
  test "a register's number from the build's packages: literal names a number, names in terms a lookup in the C (#250)",
       %{tmp_dir: dir} do
    out = regs_compile(dir, @regs_src, @regs_packages)
    assert out =~ ~r/NIFModuleTestRegs: \d+ functions as C, 0 in the BEAM; registers: 2 by number, 1 looked up in the C/
    assert out =~ "by_name/2: :hw_kernels.reg/2 on names in terms: looked up in the C"
    c = File.read!(Path.join(dir, "cpu/ehls_nif_module.c"))
    # the same name in two packages: two numbers; no call of hw_kernels:reg/2 left
    assert c =~ "= term_from_int(0);"
    assert c =~ "= term_from_int(2);"
    refute c =~ "hw_kernels"
    assert c =~ "ehls_reg_number("
    # the table keyed by both names (atoms of the C), and the contract with ehls_regs.h of the same map
    assert length(Regex.scan(~r/^  \{ \d+, \d+, [012] \},$/m, c)) == 3
    id = EHLS.NIF.Module.Gen.regs(Path.join(dir, "cpu")).id
    assert c =~ "#define EHLS_NIF_MODULE_REGS_MAP 0x#{id}u"
    assert c =~ "#if !defined(EHLS_REGS_MAP) || EHLS_REGS_MAP != EHLS_NIF_MODULE_REGS_MAP"
    assert c =~ "no_register"
  end

  @tag :tmp_dir
  test "a register name the build does not have stops the build at its line (#250)", %{tmp_dir: dir} do
    src = String.replace(@regs_src, ":hw_kernels.reg(:pb, :stat)", ":hw_kernels.reg(:pb, :cmd)")
    e = assert_raise CompileError, fn -> regs_compile(dir, src, @regs_packages) end
    assert Exception.message(e) =~ ":hw_kernels.reg(:pb, :cmd): no such register"
    assert Exception.message(e) =~ "regs.ex:6"
  end

  @tag :tmp_dir
  test "a literal register name that is not an atom stops the build too (#250)", %{tmp_dir: dir} do
    src = String.replace(@regs_src, ":hw_kernels.reg(:pb, :stat)", ":hw_kernels.reg(:pb, 42)")
    e = assert_raise CompileError, fn -> regs_compile(dir, src, @regs_packages) end
    assert Exception.message(e) =~ ":hw_kernels.reg(:pb, 42): no such register"
  end

  @tag :tmp_dir
  test "a build without registers: a lookup by names in terms finds none (#250)", %{tmp_dir: dir} do
    out = regs_compile(dir, String.replace(@regs_src, ~r/  def [ab]_stat.*\n/, ""), [%{"module" => "PkgC", "gateware" => "pc"}])
    assert out =~ "registers: 0 by number, 1 looked up in the C"
    c = File.read!(Path.join(dir, "cpu/ehls_nif_module.c"))
    refute c =~ "ehls_reg_names"
    assert c =~ "return -1;"
  end

  @tag :tmp_dir
  test "without the build's packages the registers are looked up as before (#250)", %{tmp_dir: dir} do
    out = regs_compile(dir, @regs_src, nil)
    refute out =~ "registers:"
    c = File.read!(Path.join(dir, "cpu/ehls_nif_module.c"))
    assert c =~ "hw_kernels:reg/2"
    refute c =~ "EHLS_NIF_MODULE_REGS_MAP"
  end

  @direct """
  defmodule NIFModuleTestDev do
    use GenServer
    use EHLS, on: :nif, direct: true

    def start_link(opts \\\\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

    def call(req) do
      if Process.whereis(__MODULE__) == nil, do: GenServer.start(__MODULE__, 0, name: __MODULE__)
      GenServer.call(__MODULE__, req, :infinity)
    end

    def other(req), do: GenServer.call(__MODULE__, req)
    def down(n) when n > 0, do: down(n - 1)
    def down(0), do: :done
    defp via(n), do: down(n)
    def go(n), do: via(n)

    @impl true
    def init(n), do: {:ok, n}

    @impl true
    def handle_call(req, _from, s), do: {:reply, {req, s}, s + 1}
  end

  defmodule NIFModuleTestCaller do
    use EHLS, on: :nif
    def run(x), do: dev().call({:x, x})
    defp dev, do: NIFModuleTestDev
  end
  """

  test "with a runtime: a bitstring's size/unit not renamed, a default argument calling a public function kept" do
    src = """
    defmodule NIFModuleTestSpecs do
      use EHLS, on: :nif
      def size(x), do: x + 1
      def unit(x), do: x
      def parse(<<a::size(8), b::size(4)-unit(2), _::binary>>), do: {a, b, size(a)}
      def build(n), do: <<n::size(size(7))>>
      def call(req, t \\\\ timeout()), do: {req, t}
      def timeout, do: 5000
      # a capture of a wrapped function: its Elixir too
      def sizes(l), do: Enum.map(l, &size/1)
      # a stub whose body is a block: not wrapped (as Lower leaves it out)
      def stubby(_x) do
        _ = 1
        :erlang.nif_error(:not_loaded)
      end
    end
    """

    [{mod, bin}] =
      with_env(@rt, fn ->
        old = Code.get_compiler_option(:debug_info)
        Code.put_compiler_option(:debug_info, true)

        try do
          Code.compile_string(src, "specs.ex")
        after
          Code.put_compiler_option(:debug_info, old)
        end
      end)

    {:ok, {_, [debug_info: {:debug_info_v1, backend, data}]}} = :beam_lib.chunks(bin, [:debug_info])
    {:ok, %{definitions: defs}} = backend.debug_info(:elixir_v1, mod, data, [])
    {_, _, _, [{_, _, _, sizes}]} = List.keyfind(defs, {:__ehls_beam_sizes, 1}, 0)
    assert Macro.to_string(sizes) =~ "&__ehls_beam_size/1"
    assert mod.sizes([1, 2]) == [2, 3]
    refute function_exported?(mod, :__ehls_beam_stubby, 1)
    # without the runtime's NIF the wrappers run the Elixir
    assert mod.parse(<<1, 0x30, 9>>) == {1, 48, 2}
    assert mod.build(3) == <<3>>
    assert mod.call(:x) == {:x, 5000}
  end

  test "with a runtime a placed module's public functions run their C, their Elixir renamed calling Elixir" do
    src = String.replace(@direct, "NIFModuleTestDev", "NIFModuleTestWrapDev") |> String.replace("NIFModuleTestCaller", "NIFModuleTestWrapCaller")
    mods = with_env(@rt, fn -> Code.compile_string(src, "direct.ex") end)
    dev = NIFModuleTestWrapDev
    assert {^dev, _} = List.keyfind(mods, dev, 0)
    for f <- [:__ehls_beam_call, :__ehls_beam_down, :__ehls_beam_go, :__ehls_beam_start_link], do: assert(function_exported?(dev, f, 1))
    # the default argument's clause stays (it calls the wrapper); child_spec/1 (use GenServer) is not wrapped
    refute function_exported?(dev, :__ehls_beam_start_link, 0)
    refute function_exported?(dev, :__ehls_beam_child_spec, 1)
    # the renamed Elixir calls the renamed Elixir, the private function between too: no NIF here
    assert dev.__ehls_beam_down(3) == :done
    assert dev.__ehls_beam_go(3) == :done
    # the wrapper without the runtime NIF (here): the Elixir
    assert apply(dev, :down, [1]) == :done
  end

  @tag :tmp_dir
  test "mix ehls.compile --target cpu: a placed caller's GenServer.call on a placed server is a direct call", %{tmp_dir: dir} do
    mods =
      with_env(@rt, fn ->
        old = Code.get_compiler_option(:debug_info)
        Code.put_compiler_option(:debug_info, true)

        try do
          Code.compile_string(@direct, "direct.ex")
        after
          Code.put_compiler_option(:debug_info, old)
        end
      end)

    for {m, bin} <- mods do
      File.write!(Path.join(dir, "#{m}.beam"), bin)
      File.write!(Path.join(dir, "#{inspect(m)}.nif_module"), JSON.encode!(%{module: Atom.to_string(m), on: "nif", direct: m == NIFModuleTestDev}))
    end

    out = EHLS.NIF.Module.Gen.generate(dir, dir)
    dev = Enum.join(elem(List.keyfind(out, NIFModuleTestDev, 0), 1), "\n")
    # call/1's GenServer.call with :infinity: direct; other/1's (a timeout of 5000): by message; Process.whereis: native
    assert dev =~ "call/1: GenServer.call(NIFModuleTestDev, _, :infinity) as a direct call of its handle_call/3"
    assert dev =~ "other/1: a call-out (GenServer.call/2)"
    refute dev =~ "Process.whereis"
    # the caller reaches the server's call/1 (a module held in a term) as C
    refute Enum.join(elem(List.keyfind(out, NIFModuleTestCaller, 0), 1), "\n") =~ "call/1"
    c = File.read!(Path.join(dir, "ehls_nif_module.c"))
    # the server's state held by the runtime: one store, its callbacks through their adapters; the wrapped functions
    # are entries
    assert c =~ "struct ehls_store ehls_nif_module_stores[1];"
    assert c =~ "ehls_direct_begin(r, &ehls_nif_module_stores[0]"
    assert c =~ "ehls_cb_begin(r, &ehls_nif_module_stores[0], ehls_nif_module_atoms[2], 1, fo, 3)"
    assert c =~ "ehls_cb_begin(r, &ehls_nif_module_stores[0], ehls_nif_module_atoms[2], 0, fo, 1)"
    assert c =~ ~s("\\x3" "run")
  end

  @tag :tmp_dir
  defp gen_direct(dir, src, file) do
    mods =
      with_env(@rt, fn ->
        old = Code.get_compiler_option(:debug_info)
        Code.put_compiler_option(:debug_info, true)

        try do
          Code.compile_string(src, file)
        after
          Code.put_compiler_option(:debug_info, old)
        end
      end)

    # (the markers as `mix ehls.compile` writes them)
    for {m, bin} <- mods do
      File.write!(Path.join(dir, "#{m}.beam"), bin)
      direct = String.contains?(src, "defmodule #{inspect(m)} do\n  use GenServer\n  use EHLS, on: :nif, direct: true")
      File.write!(Path.join(dir, "#{inspect(m)}.nif_module"), JSON.encode!(%{module: Atom.to_string(m), on: "nif", direct: direct}))
    end

    EHLS.NIF.Module.Gen.generate(dir, dir)
  end

  defp late(dev, caller, direct) do
    @direct
    |> String.replace("NIFModuleTestDev", dev)
    |> String.replace("NIFModuleTestCaller", caller)
    |> then(fn s -> if direct, do: s, else: String.replace(s, "on: :nif, direct: true", "on: :nif") end)
    |> String.replace(
      "def handle_call(req, _from, s), do: {:reply, {req, s}, s + 1}",
      """
      def handle_call(:later, from, s), do: later(from, s)
      def handle_call({:watch, p}, _from, s), do: {:reply, Process.monitor(p), s}
      def handle_call(req, _from, s), do: {:reply, {req, s}, s + 1}
      defp later(from, s), do: (GenServer.reply(from, s); {:noreply, s})
      """
    )
  end

  @tag :tmp_dir
  test "mix ehls.compile --target cpu: a server not declared direct: true is called by message", %{tmp_dir: dir} do
    out = gen_direct(dir, late("NIFModuleTestLateDev", "NIFModuleTestLateCaller", false), "late.ex")
    dev = Enum.join(elem(List.keyfind(out, NIFModuleTestLateDev, 0), 1), "\n")
    assert dev =~ "call/1: GenServer.call(NIFModuleTestLateDev, _, :infinity) by message (not use EHLS, on: :nif, direct: true)"
    refute dev =~ "as a direct call"
    refute File.read!(Path.join(dir, "ehls_nif_module.c")) =~ "ehls_direct_begin("
  end

  @tag :tmp_dir
  test "mix ehls.compile --target cpu: a server declared direct: true whose handle_call/3 needs its process stops the build",
       %{tmp_dir: dir} do
    e =
      assert_raise ArgumentError, fn ->
        gen_direct(dir, late("NIFModuleTestLate2Dev", "NIFModuleTestLate2Caller", true), "late2.ex")
      end

    assert e.message =~ "NIFModuleTestLate2Dev (use EHLS, on: :nif, direct: true): its handle_call/3 uses"
    assert e.message =~ "GenServer.reply/2"
    assert e.message =~ "monitor/2"
    assert e.message =~ "{:noreply, ...}"
  end

  test "use EHLS, direct: is a boolean" do
    assert_raise CompileError, fn ->
      Code.compile_string("defmodule NIFModuleTestBadDirect do\n  use EHLS, on: :nif, direct: :yes\nend", "bad.ex")
    end
  end

  @tag :tmp_dir
  test "a function with a @spec of EHLS's types, the module's own or one it reaches, is what its circuit computes (#247, #392)", %{tmp_dir: dir} do
    src = Path.join(dir, "typed.ex")

    File.write!(src, """
    defmodule NIFModuleTestTyped do
      use EHLS

      @spec step({u8, s16}, {u32, u1}) :: {{s17, u9}, u33}
      def step({a, b}, {c, d}), do: {{b - 1, a + 1}, c + d}

      @spec next(u8) :: u8
      def next(x), do: x + 1

      @spec first(u8, u8) :: u8
      def first(x, _y), do: x

      @spec wide(u64, u8) :: u64
      def wide(x, y), do: x ||| y

      @spec plain(integer, integer) :: integer
      def plain(x, y), do: x + y
    end

    defmodule NIFModuleTestTypedUser do
      use EHLS, on: :nif
      alias NIFModuleTestTyped, as: T

      @spec own(u8, u8) :: u8
      def own(x, y), do: (x ||| y) &&& 0x7F

      def go(p, q, x), do: {T.step(p, q), T.next(x), T.first(x, nil), own(x, 1), T.plain(x, 1)}
      def big(x), do: T.wide(x, 1)
    end
    """)

    out =
      with_env(@rt, fn ->
        ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Compile.run(["--target", "cpu", "--out", dir, "--vectors", "50", src]) end)
      end)

    # step, next, first and own as typed C, checked against their Elixir; wide stays term-level (a u64), and says why
    assert out =~ ~r/NIFModuleTestTyped \(reached\): 5 functions as C \(3 typed\)/
    assert out =~ ~r/NIFModuleTestTypedUser: 5 functions as C \(1 typed\)/
    assert length(Regex.scan(~r/^RESULT nif_module_test_typed_\w+: vectors=\d+ errors=0 \(typed C\)/m, out)) == 4
    assert out =~ "wide/2: term-level C, not typed (a u64 value"
    refute out =~ "plain/2: term-level C"
    # where the C cuts a value and Elixir does not
    assert out =~ "The first: NIFModuleTestTyped.next/1 gives 256: 256 is outside u8"
    c = File.read!(Path.join(dir, "cpu/ehls_nif_module.c"))
    assert c =~ ~r/static void nif_module_test_typed_step__c2_[0-9a-f]{8}_step\(/
    assert c =~ ~r/nif_module_test_typed_step__c2_[0-9a-f]{8}_step\(a\[0\], a\[1\], a\[2\], a\[3\], rr\);/
    # first's _y is not checked: read where it is an integer, else 0
    assert c =~ "a[1] = ehls_int64_of(SL(fo, 2), &x) ? ((uint64_t) x & 0xFFULL) : 0;"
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
end
