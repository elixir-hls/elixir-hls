defmodule EHLS.BuildTest do
  # the Mix tasks' parts (EHLS.Build, EHLS.Machine, EHLS.Flash) with a target that only records what it is asked
  use ExUnit.Case, async: false

  defmodule FakeTarget do
    @behaviour EHLS.Target
    def name, do: :fake
    def settings, do: [%{key: :uart_port, env: "EHLS_FAKE_PORT", doc: "a port", find: fn -> "/dev/found" end}]
    def steps(_), do: []
    def flash_images(p), do: %{vm: Path.join(p.build, "vm.bin"), lib: Path.join(p.build, "lib.avm")}
    def run_needs, do: [:vm, :lib]
    def flash(_, parts, _), do: send(self(), {:flashed, parts}) && :ok
    def run(_, _), do: :ok
  end

  setup do
    root = Path.join(System.tmp_dir!(), "ehls_build_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    cache = Path.join(root, "cache")
    System.put_env("EHLS_CACHE_DIR", cache)
    System.put_env("EHLS_USER_CONFIG", Path.join(root, "user_config.exs"))

    on_exit(fn ->
      File.rm_rf!(root)
      for v <- ~w(EHLS_CACHE_DIR EHLS_USER_CONFIG EHLS_FAKE_PORT), do: System.delete_env(v)
      Application.delete_env(:elixir_hls, :uart_port)
    end)

    project = %EHLS.Project{
      app: :demo,
      root: root,
      build: Path.join(root, "build"),
      start: Demo,
      config: [],
      target: FakeTarget
    }

    Mix.shell(Mix.Shell.Process)
    {:ok, project: project, root: root}
  end

  defp step(root, name, inputs, out) do
    %{
      name: name,
      inputs: inputs,
      exclude: [~r/sim_/],
      outputs: [out],
      run: fn ->
        send(self(), {:ran, name})
        File.mkdir_p!(Path.dirname(Path.join(root, out)))
        # the output: what the inputs say, so a later step sees a change only when this one's output changes
        text = for(g <- inputs, f <- Path.wildcard(Path.join(root, g)), do: File.read!(f)) |> Enum.join()
        File.write!(Path.join(root, out), String.upcase(text))
      end
    }
  end

  defp ran do
    receive do
      {:ran, n} -> [n | ran()]
    after
      0 -> []
    end
  end

  test "a step runs when its inputs change; a later step only when what it reads changes", %{project: p, root: root} do
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/a.ex"), "a")
    steps = [step(root, :kernels, ["lib/*.ex"], "build/hw/k.json"), step(root, :soc, ["build/hw/*"], "build/soc.bin")]

    assert EHLS.Build.run(p, steps) == [:kernels, :soc]
    assert ran() == [:kernels, :soc]

    # nothing changed
    assert EHLS.Build.run(p, steps) == []

    # the first step's output the same: the second is up to date (as the SoC after a change of the CPU's code)
    File.write!(Path.join(root, "lib/a.ex"), "A")
    assert EHLS.Build.run(p, steps) == [:kernels]

    # an excluded file changes nothing
    File.write!(Path.join(root, "build/hw/sim_x"), "random")
    assert EHLS.Build.run(p, steps) == []

    # a real change reaches both
    File.write!(Path.join(root, "lib/a.ex"), "b")
    assert EHLS.Build.run(p, steps) == [:kernels, :soc]

    # an output gone
    File.rm!(Path.join(root, "build/soc.bin"))
    assert EHLS.Build.reason(p, Enum.at(steps, 1)) == "build/soc.bin missing"
    assert EHLS.Build.run(p, steps) == [:soc]
  end

  test "the block options: an input of the steps, and EHLS_BLOCK_OPTIONS for their compiles", %{project: p, root: root} do
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/a.ex"), "a")
    steps = [step(root, :kernels, ["lib/*.ex"], "build/hw/k.json")]
    saved = System.get_env("EHLS_BLOCK_OPTIONS")
    System.delete_env("EHLS_BLOCK_OPTIONS")

    try do
      assert EHLS.Build.run(p, steps) == [:kernels]
      # none: the hash as before, so nothing runs again
      assert EHLS.Build.run(p, steps) == []

      Application.put_env(:elixir_hls, :block_options, [{EHLS.GPIO, out: [l: "x:9"]}])
      assert EHLS.Build.run(p, steps) == [:kernels]
      assert {"EHLS_BLOCK_OPTIONS", v} = EHLS.Blocks.options_env()
      assert v |> Base.decode64!() |> :erlang.binary_to_term() == [{EHLS.GPIO, out: [l: "x:9"]}]
      assert EHLS.Build.run(p, steps) == []
      # the build leaves the VM's environment as it was: the options go to the steps' commands only
      assert System.get_env("EHLS_BLOCK_OPTIONS") == nil
      out = Path.join(root, "seen")
      EHLS.Build.cmd!("sh", ["-c", ~s(printf %s "$EHLS_BLOCK_OPTIONS" > "#{out}")])
      assert File.read!(out) == v
    after
      Application.delete_env(:elixir_hls, :block_options)
      if saved, do: System.put_env("EHLS_BLOCK_OPTIONS", saved), else: System.delete_env("EHLS_BLOCK_OPTIONS")
    end
  end

  test "--only, --force and --dry-run", %{project: p, root: root} do
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/a.ex"), "a")
    steps = [step(root, :kernels, ["lib/*.ex"], "build/hw/k.json"), step(root, :soc, ["build/hw/*"], "build/soc.bin")]

    assert EHLS.Build.run(p, steps, dry_run: true) == [:kernels, :soc]
    assert ran() == []
    assert EHLS.Build.run(p, steps, only: [:kernels]) == [:kernels]
    assert EHLS.Build.run(p, steps, dry_run: true) == [:soc]
    EHLS.Build.run(p, steps)
    assert EHLS.Build.run(p, steps, only: [:soc], force: true) == [:soc]
    assert_raise Mix.Error, ~r/no step pack/, fn -> EHLS.Build.run(p, steps, only: [:pack]) end
  end

  test "a step that makes no output stops the build", %{project: p} do
    s = %{name: :bad, outputs: ["build/none"], run: fn -> :ok end}
    assert_raise Mix.Error, ~r/bad: ran but did not make build\/none/, fn -> EHLS.Build.run(p, [s]) end
  end

  test "a machine's setting: the environment, the config, the user's config, found", %{project: p, root: root} do
    assert EHLS.Machine.get(p, :uart_port) == "/dev/found"
    File.write!(Path.join(root, "user_config.exs"), ~s(import Config\nconfig :elixir_hls, uart_port: "/dev/user"\n))
    assert EHLS.Machine.get(p, :uart_port) == "/dev/user"
    Application.put_env(:elixir_hls, :uart_port, "/dev/config")
    assert EHLS.Machine.get(p, :uart_port) == "/dev/config"
    System.put_env("EHLS_FAKE_PORT", "/dev/env")
    assert EHLS.Machine.lookup(Enum.find(EHLS.Machine.settings(p), &(&1.key == :uart_port))) == {"/dev/env", :env}
    assert {"EHLS_FAKE_PORT", "/dev/env"} in EHLS.Machine.env(p)
  end

  test "a setting not set says where it looked", %{project: p} do
    defmodule NoFind do
      def name, do: :nofind
      def settings, do: [%{key: :nothing_here, env: "EHLS_NOTHING_HERE", doc: "nothing", find: nil}]
    end

    assert_raise Mix.Error, ~r/EHLS_NOTHING_HERE is not set: nothing.*config\/local.exs/s, fn ->
      EHLS.Machine.get!(%{p | target: NoFind}, :nothing_here)
    end
  end

  defmodule BuildOnlyTarget do
    @behaviour EHLS.Target
    def name, do: :build_only
    def settings, do: []
    def steps(_project), do: []
  end

  test "a target without run and flash: the tasks say so (#266)", %{project: project} do
    p = %{project | target: BuildOnlyTarget}

    for {f, a, task} <- [{:run, 2, "mix ehls.run"}, {:flash, 3, "mix ehls.flash"}] do
      assert_raise Mix.Error, ~r/^#{task}: the target :build_only does not put the application on the board itself/, fn ->
        EHLS.Target.require!(p, f, a, task)
      end

      assert EHLS.Target.require!(%{p | target: FakeTarget}, f, a, task) == nil
    end
  end

  defmodule Runtime do
    @behaviour EHLS.Runtime
    def name, do: :test
    def module, do: :test_runtime
    def socs, do: [:litex]
    def generate(_), do: :ok
  end

  defmodule BoardTarget do
    @behaviour EHLS.Target
    def name, do: :board
    def settings, do: []
    def steps(_project), do: []
    def backends, do: [soc: EHLS.SoC.LiteX, runtime: Runtime]
  end

  describe "the board's backends (#285)" do
    setup do
      kept = for v <- ~w(EHLS_DEVICE EHLS_SOC EHLS_RUNTIME), do: {v, System.get_env(v)}
      for {v, _} <- kept, do: System.delete_env(v)
      Application.put_env(:elixir_hls, :target, BoardTarget)
      host = Mix.target()

      on_exit(fn ->
        for {v, x} <- kept, do: if(x, do: System.put_env(v, x), else: System.delete_env(v))
        for k <- [:target, :runtime], do: Application.delete_env(:elixir_hls, k)
        Mix.target(host)
      end)
    end

    test "are used where Mix compiles for a board, not on the host" do
      assert {EHLS.Backend.soc(), EHLS.Backend.runtime(), EHLS.runtime()} == {nil, nil, nil}
      Mix.target(:board)
      assert {EHLS.Backend.soc(), EHLS.Backend.runtime(), EHLS.runtime()} == {EHLS.SoC.LiteX, Runtime, :test_runtime}
      assert EHLS.Backend.device() == EHLS.Device.Generic
    end

    # Mix compiles a dependency as a project of its own: its dependencies need not have the board (here: none does)
    test "are none, not an error, in a project that does not know the board" do
      Mix.target(:board)

      for choice <- [:board, Not.Compiled.Yet] do
        Application.put_env(:elixir_hls, :target, choice)
        assert {EHLS.Backend.soc(), EHLS.Backend.runtime()} == {nil, nil}
      end
    end

    test "come after the environment and the config" do
      Mix.target(:board)
      Application.put_env(:elixir_hls, :runtime, EHLS.TestRuntime)
      assert EHLS.Backend.runtime() == EHLS.TestRuntime
      Application.put_env(:elixir_hls, :runtime, nil)
      assert EHLS.Backend.runtime() == nil
      System.put_env("EHLS_SOC", "none")
      assert EHLS.Backend.soc() == nil
    end

    test "are a build step's environment on the host too" do
      name = inspect(Runtime)

      assert EHLS.Backend.env(BoardTarget) ==
               [{"EHLS_DEVICE", "none"}, {"EHLS_RUNTIME", name}, {"EHLS_SOC", "EHLS.SoC.LiteX"}]

      assert {"EHLS_RUNTIME", "none"} in EHLS.Backend.env(BuildOnlyTarget)
      System.put_env("EHLS_RUNTIME", "EHLS.TestRuntime")
      assert {"EHLS_RUNTIME", "EHLS.TestRuntime"} in EHLS.Backend.env(BoardTarget)
    end
  end

  test "the block packages, each after those it depends on; the config's as they are", %{project: p} do
    tree = %{a: [:c, :other], b: [], c: [:b]}
    assert EHLS.Project.in_order([:a, :b, :c], tree, []) == [:b, :c, :a]
    assert EHLS.Project.blocks(%{p | config: [blocks: [:x, :a]]}) == [:x, :a]
  end

  defmodule SetupTarget do
    @behaviour EHLS.Target
    def name, do: :setup_fake
    def settings, do: []
    def steps(_), do: []
    def flash_images(_), do: %{}
    def run_needs, do: []
    def flash(_, _, _), do: :ok
    def run(_, _), do: :ok
    def setup(_, opts), do: send(self(), {:setup, opts}) && :ok
  end

  test "mix ehls.setup: the target's setup, with --force; a target without one has nothing to set up",
       %{project: p} do
    Mix.Tasks.Ehls.Setup.setup(%{p | target: SetupTarget}, [])
    assert_received {:setup, [force: false]}
    Mix.Tasks.Ehls.Setup.setup(%{p | target: SetupTarget}, ["--force"])
    assert_received {:setup, [force: true]}

    Mix.Tasks.Ehls.Setup.setup(p, [])
    assert_received {:mix_shell, :info, ["the target :fake has nothing to set up"]}
  end

  test "--start: another module's start/0 than the configured one", %{project: p} do
    assert EHLS.Project.with_start(p, nil).start == Demo
    assert EHLS.Project.with_start(p, "Demo.Scripted").start == Demo.Scripted
    assert EHLS.Project.with_start(p, "Elixir.FMDemo").start == FMDemo
    assert_raise Mix.Error, ~r/not a module's name/, fn -> EHLS.Project.with_start(p, "fm_demo") end
  end

  test "mix ehls.clean: build/ removed, then nothing to remove", %{project: p, root: root} do
    File.mkdir_p!(Path.join(p.build, ".ehls"))
    File.write!(Path.join([p.build, ".ehls", "soc.sha256"]), "x")
    File.write!(Path.join(root, "keep"), "x")
    Mix.Tasks.Ehls.Clean.clean(p)
    refute File.exists?(p.build)
    assert File.exists?(Path.join(root, "keep"))
    assert_received {:mix_shell, :info, ["removed " <> _]}
    Mix.Tasks.Ehls.Clean.clean(p)
    assert_received {:mix_shell, :info, ["nothing to remove" <> _]}
  end

  test "the user's cache: EHLS_CACHE_DIR, else the platform's", %{root: root} do
    assert EHLS.Machine.cache_dir() == Path.join(root, "cache")
    System.delete_env("EHLS_CACHE_DIR")
    assert EHLS.Machine.cache_dir() == :filename.basedir(:user_cache, ~c"ehls") |> to_string()
  end

  test "the flash's record: only what differs is written", %{project: p} do
    File.mkdir_p!(p.build)
    File.write!(Path.join(p.build, "vm.bin"), "vm1")
    File.write!(Path.join(p.build, "lib.avm"), "lib1")

    assert EHLS.Flash.stale(p, [:vm, :lib]) == [:vm, :lib]
    EHLS.Flash.write!(p, [:vm, :lib])
    assert_received {:flashed, [:vm, :lib]}
    assert EHLS.Flash.stale(p, [:vm, :lib]) == []

    # another AtomVM (another SoC): only it
    File.write!(Path.join(p.build, "vm.bin"), "vm2")
    assert EHLS.Flash.stale(p, [:vm, :lib]) == [:vm]

    # another board (another port) holds nothing known
    System.put_env("EHLS_FAKE_PORT", "/dev/other")
    assert EHLS.Flash.stale(p, [:vm, :lib]) == [:vm, :lib]
    System.delete_env("EHLS_FAKE_PORT")

    EHLS.Flash.forget(p)
    assert EHLS.Flash.stale(p, [:vm, :lib]) == [:vm, :lib]
  end
end
