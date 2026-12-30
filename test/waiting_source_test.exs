defmodule EHLS.WaitingSourceTest do
  # A package's source that waits (EHLS.Blocks endpoints/1, ready:): its circuits read whether it takes a word and
  # hold the word until it does; in :sys or in another clock domain (its FIFO crosses to :sys)
  use ExUnit.Case

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_waiting_source_#{System.unique_integer([:positive])}")
    out = Path.join(dir, "hw")
    File.mkdir_p!(out)
    previous = for name <- ["EHLS_OUT_DIR", "EHLS_SOC"], into: %{}, do: {name, System.get_env(name)}
    System.put_env(%{"EHLS_OUT_DIR" => out, "EHLS_SOC" => "litex"})

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      File.rm_rf!(dir)
    end)

    {:ok, dir: dir, out: out}
  end

  # the package: two waiting sources of a count, one in :sys, one on the clock of a pin; the circuits offer the
  # count (valid) until it is taken (ready), then the next
  defp package(dir, circuits \\ nil) do
    n = System.unique_integer([:positive])
    pkg = "WaitingSource#{n}"

    File.write!(Path.join(dir, "pkg.ex"), """
    defmodule #{pkg} do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "waiting#{n}"
      def blocks, do: %{near: {:source, 0}, far: {:source, 0}}
      def types, do: %{near: {nil, :u16}, far: {nil, :u16}}
      def peripherals, do: []
      def circuits, do: [#{pkg}.Circuits]

      def endpoints(_),
        do: %{near: {:source, :u16, buffer: 4, ready: :near_ready}, far: {:source, :u16, buffer: 8, ready: :far_ready}}
    end
    """)

    File.write!(Path.join(dir, "circuits.ex"), """
    defmodule #{pkg}.Circuits do
      use EHLS, blocks: [#{pkg}, {EHLS.GPIO, in: [fclk: "j5:0", frst: "j5:1", ngo: "j5:2", fgo: "j5:3"]}]

      # the count, offered (valid 1) from the reset on (also while in it: the source takes nothing then) and held
      # until it is taken
      @spec produce(u1, {u1, u16}) :: {[{u1, u16}], {u1, u16}}
      def produce(ready, {valid, k}) do
        if valid == 1 and ready == 1, do: {[{valid, k}], {1, k + 1}}, else: {[{valid, k}], {1, k}}
      end

      # (the same, with one input more, unused)
      @spec produce2({u1, u1}, {u1, u16}) :: {[{u1, u16}], {u1, u16}}
      def produce2({ready, _}, {valid, k}) do
        produce(ready, {valid, k})
      end

      # the same while go is 1; with go 0 it offers nothing new (the one offered is still held until it is taken)
      @spec produce_go({u1, u1}, {u1, u16}) :: {[{u1, u16}], {u1, u16}}
      def produce_go({ready, go}, {valid, k}) do
        cond do
          valid == 1 and ready == 0 -> {[{valid, k}], {1, k}}
          valid == 1 -> {[{valid, k}], {go, k + 1}}
          true -> {[{valid, k}], {go, k}}
        end
      end

      @spec valid({u1, u16}) :: u1
      def valid({v, _}) do
        v
      end

      @spec count({u1, u16}) :: u16
      def count({_, k}) do
        k
      end

    #{circuits || """
      definstance near, on: :fpga do
        offer = {input(:near_ready), input(:ngo) |> sync(:sys)} |> to_clocked(:sys) |> transform({1, 0}, &produce_go/2, output: :comb)
        offer |> count() |> output(:near, when: offer |> valid())
      end

      definstance far, on: :fpga do
        clock_domain(:fast, clock: :fclk, reset: :frst)
        offer = {input(:far_ready, clock: :fast), input(:fgo, clock: :fast)} |> to_clocked(:fast)
                # (its state through the reset: the source takes nothing then, it holds its word)
                |> transform({1, 0}, &produce_go/2, output: :comb, reset: false)
        offer |> count() |> output(:far, when: offer |> valid())
      end
    """}
    end
    """)

    File.write!(Path.join(dir, "app.ex"), """
    defmodule #{pkg}.App do
      use EHLS, blocks: [#{pkg}]
      # (a waiting source: the stream to the CPU needs no overflow: :drop)
      definstance near_words, on: :fpga do
        near()
      end
    end
    """)

    {pkg, "waiting#{n}"}
  end

  defp compile!(dir, names), do: Enum.each(names, &Code.compile_file(Path.join(dir, &1)))
  defp read_json!(path), do: path |> File.read!() |> JSON.decode!()

  test "a waiting source: its ready in the domain of its output, its FIFO across clocks, a stream without drop", %{dir: dir, out: out} do
    {pkg, gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex", "app.ex"])

    [entry | _] = for f <- Path.wildcard(Path.join(out, "*.packages")), e <- read_json!(f), e["gateware"] == gw, do: e
    assert Enum.any?(entry["endpoints"], &match?(%{"name" => "far", "kind" => "source", "buffer" => 8, "ready" => "far_ready"}, &1))

    wirings = for f <- Path.wildcard(Path.join(out, "*.wiring")), into: %{}, do: (w = read_json!(f); {w["name"], w})
    far = wirings["#{pkg}.Circuits.far"]
    near = wirings["#{pkg}.Circuits.near"]
    assert [%{"name" => far_tap, "domain" => "fast", "condition" => _}] = far["taps"]
    assert far_tap == "#{gw}.far"
    assert [%{"condition" => _} = near_tap] = near["taps"]
    refute Map.has_key?(near_tap, "domain")
    assert Enum.any?(far["nodes"], &match?(%{"op" => "input", "domain" => "fast", "ports" => [%{"name" => "far_ready"}]}, &1))
  end

  test "the ready is read where the source is output, by the package's own circuits", %{dir: dir} do
    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)
    on_exit(fn -> Code.put_compiler_option(:ignore_module_conflict, previous) end)
    for {circuits, message} <- [
          # in another domain than the output's
          {"""
             definstance far, on: :fpga do
               clock_domain(:fast, clock: :fclk, reset: :frst)
               ready = input(:far_ready) |> to_clocked(:sys) |> cdc(:fast, mode: :bit)
               offer = ready |> transform({0, 0}, &produce/2, output: :comb)
               offer |> count() |> output(:far, when: offer |> valid())
             end
           """, "input(:far_ready) is read in :sys, the source :far is output in :fast"},
          # where it is not output
          {"""
             definstance near, on: :fpga do
               offer = input(:near_ready) |> to_clocked(:sys) |> transform({0, 0}, &produce/2, output: :comb)
               offer |> count() |> output(:far, when: offer |> valid())
             end
           """, "the source :far waits (ready: :far_ready): read input(:far_ready) where it is output"},
          # in a definstance that does not output it
          {"""
             definstance near, on: :fpga do
               offer = input(:near_ready) |> to_clocked(:sys) |> transform({0, 0}, &produce/2, output: :comb)
               offer |> count() |> output(:near, when: offer |> valid())
             end

             definstance far, on: :fpga do
               offer = {input(:far_ready), input(:near_ready)} |> to_clocked(:sys) |> transform({0, 0}, &produce2/2, output: :comb)
               offer |> count() |> output(:far, when: offer |> valid())
             end
           """, "the ready: of the source :near: read it in the definstance that outputs to :near"},
          # an event cannot wait
          {"""
             definstance near, on: :fpga do
               offer = input(:near_ready) |> to_clocked(:sys) |> transform({0, 0}, &produce/2, output: :comb)
               offer |> count() |> to_event(on: :change) |> output(:near)
             end
           """, "a source that waits (ready: :near_ready), takes a clocked signal with when:"},
          # no clock
          {"""
             definstance near, on: :fpga do
               clock_domain(:odd, clock: :near_ready)
               offer = input(:near_ready) |> to_clocked(:sys) |> transform({0, 0}, &produce/2, output: :comb)
               offer |> count() |> output(:near, when: offer |> valid())
             end
           """, ":near_ready is the ready: of a source, a level of its FIFO; not a clock"},
          # (nor in a list)
          {"""
             definstance far, on: :fpga do
               clock_domain(:fast, clock: :fclk, reset: [:far_ready])
               offer = input(:far_ready, clock: :fast) |> to_clocked(:fast) |> transform({0, 0}, &produce/2, output: :comb)
               offer |> count() |> output(:far, when: offer |> valid())
             end
           """, ":far_ready is the ready: of a source, a level of its FIFO; not a reset"},
          # the condition: a u1 of the same clock
          {"""
             definstance near, on: :fpga do
               offer = input(:near_ready) |> to_clocked(:sys) |> transform({0, 0}, &produce/2, output: :comb)
               offer |> count() |> output(:near, when: offer |> count())
             end
           """, "when: a &predicate/1 or a u1 clocked signal of :sys, got u16"}
        ] do
      {_pkg, _} = package(dir, circuits)
      Code.compile_file(Path.join(dir, "pkg.ex"))
      error = assert_raise CompileError, fn -> Code.compile_file(Path.join(dir, "circuits.ex")) end
      assert Exception.message(error) =~ message, circuits
    end

    # the application does not read it
    {pkg, _} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])

    File.write!(Path.join(dir, "other.ex"), """
    defmodule #{pkg}.Other do
      use EHLS, blocks: [#{pkg}]
      definstance x, on: :fpga do
        input(:near_ready) |> output(:whatever)
      end
    end
    """)

    error = assert_raise CompileError, fn -> compile!(dir, ["other.ex"]) end
    assert Exception.message(error) =~ "is the ready: of the source :near"
  end

  test "a source that waits goes to one pipeline; it waits as its own package's block", %{dir: dir, out: out} do
    {pkg, gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex", "app.ex"])

    # (the module's endpoints: the source's, with the package's gateware)
    ports = %{near: %{source: %{ready: :near_ready}, ports: [%{provider: gw, name: :near}]}}
    package = Module.concat([pkg])
    assert EHLS.Blocks.waits?([package], :near, ports)
    # a source of that name from another package (a later one names the block): not this one's ready:
    refute EHLS.Blocks.waits?([package], :near, put_in(ports.near.ports, [%{provider: "other", name: :near}]))

    File.write!(Path.join(dir, "app2.ex"), """
    defmodule #{pkg}.App2 do
      use EHLS, blocks: [#{pkg}]
      definstance near_again, on: :fpga do
        near()
      end
    end
    """)

    compile!(dir, ["app2.ex"])
    priv = to_string(:code.priv_dir(:elixir_hls))
    {log, status} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), out], stderr_to_stdout: true)
    assert status != 0 and log =~ "two pipelines take the source near of #{gw}", log
  end

  test "ready: names a new level", %{dir: dir} do
    # (the package compiled again, each time with other endpoints)
    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)
    on_exit(fn -> Code.put_compiler_option(:ignore_module_conflict, previous) end)
    {pkg, _} = package(dir)
    text = File.read!(Path.join(dir, "pkg.ex"))

    for {from, to, message} <- [
          {"ready: :near_ready}, far:", "ready: \"x\"}, far:", "ready: names the level"},
          {"ready: :far_ready}", "ready: :near}", "a name used twice"},
          {"buffer: 4, ready: :near_ready", "buffer: 4, ready: :near_ready, more: 1", "(buffer:, ready:)"}
        ] do
      File.write!(Path.join(dir, "pkg.ex"), String.replace(text, from, to))
      Code.compile_file(Path.join(dir, "pkg.ex"))
      error = assert_raise CompileError, fn -> compile!(dir, ["circuits.ex"]) end
      assert Exception.message(error) =~ message
    end

    _ = pkg
  end

  # (Migen, LiteX and Icarus: the job that installs test/requirements.txt)
  @tag :circt
  test "the SoC backend: nothing lost, held while not ready, dropped while stopped, at clock ratios", %{dir: dir, out: out} do
    {_pkg, gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex", "app.ex"])
    priv = to_string(:code.priv_dir(:elixir_hls))
    assert {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), out], stderr_to_stdout: true)

    # the circuits' steps and conditions, by CIRCT
    for mlir <- Path.wildcard(Path.join(out, "*.comb.mlir")) do
      assert {_, 0} = System.cmd("bash", [Path.join(priv, "compile_comb.sh"), mlir, String.replace_suffix(mlir, ".mlir", ".sv")],
                                 stderr_to_stdout: true)
    end

    script = Path.expand("sim_waiting_source.py", __DIR__)
    {log, status} = System.cmd("python3", [script, out, gw], stderr_to_stdout: true)
    assert status == 0, log
    assert log =~ "sim_waiting_source: passed"
  end
end
