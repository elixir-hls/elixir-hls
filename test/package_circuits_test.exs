# a SoC backend of the build's own (EHLS_SOC=<module>), not one elixir-hls knows: its names are reserved too
defmodule PackageCircuitsCustomSoC.Blocks do
  def soc, do: :custom_soc
  def gateware, do: "custom_gw"
  def blocks, do: %{custom_source: {:source, 0}}
  def types, do: %{custom_source: {nil, :u8}}
  def peripherals, do: []
end

defmodule PackageCircuitsCustomSoC do
  @behaviour EHLS.SoC
  def name, do: :custom_soc
  def blocks, do: [PackageCircuitsCustomSoC.Blocks]
end

defmodule EHLS.PackageCircuitsTest do
  # A block package whose gateware is its own definstances (EHLS.Blocks circuits/0, endpoints/1)
  use ExUnit.Case

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_package_circuits_#{System.unique_integer([:positive])}")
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

  # the package, its circuits and an application using it, each from a file (the circuits' source is found
  # by their module); n tells the modules of one test from another's
  defp package(dir, endpoints \\ nil) do
    n = System.unique_integer([:positive])
    pkg = "PkgCircuits#{n}"

    endpoints =
      endpoints ||
        """
        %{limit: {:register, :w, 8, written: :limit_written},
          shown: {:register, :r, 8},
          wrote: {:register, :r, 1},
          limits: {:source, :u8, buffer: 4}}
        """

    write!(dir, "pkg.ex", """
    defmodule #{pkg} do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "pkg#{n}"
      #{unless endpoints =~ "def blocks", do: "def blocks, do: %{limits: {:source, 0}}"}
      #{unless endpoints =~ "def types", do: "def types, do: %{limits: {nil, :u8}}"}
      #{unless endpoints =~ "def peripherals", do: "def peripherals, do: []"}
      def circuits, do: [#{pkg}.Circuits]
      def endpoints(_options), do: #{endpoints}
    end
    """)

    write!(dir, "circuits.ex", """
    defmodule #{pkg}.Circuits do
      use EHLS, blocks: [#{pkg}]

      definstance limits, on: :fpga do
        input(:limit) |> output(:shown)
        input(:limit_written) |> output(:wrote)
        input(:limit) |> to_event(on: :change) |> output(:limits)
      end
    end
    """)

    {pkg, "pkg#{n}"}
  end

  defp app(dir, pkg) do
    write!(dir, "app.ex", """
    defmodule #{pkg}.App do
      use EHLS, blocks: [#{pkg}]
    end
    """)
  end

  defp write!(dir, name, text) do
    path = Path.join(dir, name)
    File.write!(path, text)
    path
  end

  defp compile!(dir, names), do: Enum.each(names, &Code.compile_file(Path.join(dir, &1)))

  defp read_json!(path), do: path |> File.read!() |> JSON.decode!()

  test "the application's description has the circuits, the endpoints, the registers and the ports", %{dir: dir, out: out} do
    {pkg, gw} = package(dir)
    app(dir, pkg)
    compile!(dir, ["pkg.ex", "circuits.ex", "app.ex"])

    # the application's entry names the circuits' sources; the circuits' own entry does not look for them
    entries = for f <- Path.wildcard(Path.join(out, "*.packages")), e <- read_json!(f), e["gateware"] == gw, into: %{}, do: {Path.basename(f), e}
    assert [own_file, app_file] = entries |> Map.keys() |> Enum.sort_by(&String.contains?(&1, "app"))
    assert app_file =~ "app.packages" and own_file =~ "circuits.packages"
    entry = entries[app_file]

    assert entry["circuits"] == [%{"module" => "#{pkg}.Circuits", "own" => false}]
    assert entries[own_file]["circuits"] == [%{"module" => "#{pkg}.Circuits", "own" => true}]
    assert entries[own_file]["endpoints"] == entry["endpoints"]

    assert entry["registers"] == [
             %{"name" => "limit", "mode" => "w"},
             %{"name" => "shown", "mode" => "r"},
             %{"name" => "wrote", "mode" => "r"}
           ]

    assert %{"name" => "limits", "kind" => "source", "fields" => [[8, false]], "buffer" => 4, "ready" => nil} in entry["endpoints"]
    assert %{"name" => "limit", "kind" => "register", "mode" => "w", "width" => 8, "written" => "limit_written"} in entry["endpoints"]
    assert entry["level_ports"]["limit_written"] == %{"direction" => "in", "width" => 1, "ports" => ["limit_written"], "clock" => "sys", "event" => true}

    # the circuits' wiring: registers as endpoints of the package, the source a tap of its name
    [wiring] = for f <- Path.wildcard(Path.join(out, "*.wiring")), do: read_json!(f)
    assert Enum.any?(wiring["outputs"], &(&1["ports"] == [%{"provider" => gw, "name" => "shown"}]))
    assert Enum.any?(wiring["taps"], &(&1["name"] == "#{gw}.limits"))
  end

  # #189: without a SoC backend in the build (a plain mix compile of an application), the package's circuits see the
  # built-in blocks of the backend the package is for; a module using no such package does not
  test "a package's circuits see its SoC backend's blocks without EHLS_SOC", %{dir: dir, out: out} do
    System.delete_env("EHLS_SOC")
    {pkg, gw} = package(dir)

    write!(dir, "circuits.ex", """
    defmodule #{pkg}.Circuits do
      use EHLS, blocks: [#{pkg}]

      @spec low({u1, u32}) :: u8
      def low({_valid, w}), do: w &&& 0xFF

      definstance limits, on: :fpga do
        ticks(1000) |> to_clocked(:sys, type: :u32, initial: 0) |> low() |> output(:shown)
        input(:limit) |> to_event(on: :change) |> output(:limits)
      end
    end
    """)

    compile!(dir, ["pkg.ex", "circuits.ex"])
    [wiring] = for f <- Path.wildcard(Path.join(out, "*.wiring")), do: read_json!(f)
    assert Enum.any?(wiring["outputs"], &(&1["ports"] == [%{"provider" => gw, "name" => "shown"}]))

    write!(dir, "plain.ex", """
    defmodule #{pkg}.Plain do
      use EHLS

      definstance counts, on: :fpga do
        ticks(1000) |> map(&low/1)
      end

      @spec low(u32) :: u8
      def low(w), do: w &&& 0xFF
    end
    """)

    error = assert_raise CompileError, fn -> compile!(dir, ["plain.ex"]) end
    assert Exception.message(error) =~ "ticks is neither"
  end

  # #189: names of the backend a module may end up with are taken whether or not the build names it; a build that
  # says it has no SoC backend gets no built-in blocks from its packages either
  test "without EHLS_SOC the backends' names stay reserved, and EHLS_SOC=none has no built-in blocks", %{dir: dir} do
    System.delete_env("EHLS_SOC")

    for {endpoints, message} <- [
          {"%{run: {:source, :u8, buffer: 4}, limits: {:source, :u8, buffer: 4}}\n  def blocks, do: %{limits: {:source, 0}, run: {:source, 0}}",
           "a name of a built-in block or stage"},
          {"%{limits: {:source, :u8, buffer: 4}}\n  def gateware, do: \"hls_litex_blocks\"", "is a built-in package's"}
        ] do
      sub = Path.join(dir, "case#{System.unique_integer([:positive])}")
      File.mkdir_p!(sub)
      {pkg, _} = package(sub, endpoints)
      pkg_file = Path.join(sub, "pkg.ex")
      if endpoints =~ "def gateware", do: File.write!(pkg_file, String.replace(File.read!(pkg_file), ~r/  def gateware, do: "pkg\d+"\n/, ""))
      error =
        try do
          compile!(sub, ["pkg.ex", "circuits.ex"])
          nil
        rescue
          e -> e
        end

      assert error && Exception.message(error) =~ message, "#{pkg}: #{inspect(error)}"
    end

    # a backend the build names by its module: its names too
    System.put_env("EHLS_SOC", "PackageCircuitsCustomSoC")

    for {endpoints, message} <- [
          {"%{custom_source: {:source, :u8, buffer: 4}, limits: {:source, :u8, buffer: 4}}\n  def blocks, do: %{limits: {:source, 0}, custom_source: {:source, 0}}",
           "a name of a built-in block or stage"},
          {"%{limits: {:source, :u8, buffer: 4}}\n  def gateware, do: \"custom_gw\"", "is a built-in package's"}
        ] do
      sub = Path.join(dir, "custom#{System.unique_integer([:positive])}")
      File.mkdir_p!(sub)
      {pkg, _} = package(sub, endpoints)
      pkg_file = Path.join(sub, "pkg.ex")
      text = File.read!(pkg_file) |> String.replace("def soc, do: :litex", "def soc, do: :custom_soc")
      text = if endpoints =~ "def gateware", do: String.replace(text, ~r/  def gateware, do: "pkg\d+"\n/, ""), else: text
      File.write!(pkg_file, text)

      error =
        try do
          compile!(sub, ["pkg.ex", "circuits.ex"])
          nil
        rescue
          e -> e
        end

      assert error && Exception.message(error) =~ message, "#{pkg}: #{inspect(error)}"
    end

    # a backend the build names: another backend's names stay free
    sub = Path.join(dir, "free")
    File.mkdir_p!(sub)
    {pkg, _} =
      package(sub, """
      %{limit: {:register, :w, 8, written: :limit_written}, shown: {:register, :r, 8}, wrote: {:register, :r, 1},
        limits: {:source, :u8, buffer: 4}}
        def gateware, do: "hls_litex_blocks"
      """)

    pkg_file = Path.join(sub, "pkg.ex")
    text = File.read!(pkg_file) |> String.replace("def soc, do: :litex", "def soc, do: :custom_soc")
    File.write!(pkg_file, String.replace(text, ~r/  def gateware, do: "pkg\d+"\n/, ""))
    compile!(sub, ["pkg.ex", "circuits.ex"])

    System.put_env("EHLS_SOC", "none")
    {pkg, _} = package(dir)

    write!(dir, "circuits.ex", """
    defmodule #{pkg}.Circuits do
      use EHLS, blocks: [#{pkg}]

      definstance counts, on: :fpga do
        ticks(1000) |> map(&low/1)
      end

      @spec low(u32) :: u8
      def low(w), do: w &&& 0xFF
    end
    """)

    error = assert_raise CompileError, fn -> compile!(dir, ["pkg.ex", "circuits.ex"]) end
    assert Exception.message(error) =~ "ticks is neither"
  end

  test "endpoints/1 that cannot be built stop the compile", %{dir: dir} do
    for {endpoints, message} <- [
          {"%{a: {:register, :x, 8}}", "a register is :r or :w"},
          {"%{a: {:register, :w, 33}}", "1 to 32 bits"},
          {"%{a: {:register, :r, 8, written: :b}}", "written: names the event of a written register"},
          {"%{a: {:register, :w, 8, written: :a}}", "a name used twice"},
          {"%{a: {:source, :u8, buffer: 4}}", "the block :limits of blocks/0 has no source or sink endpoint"},
          {"%{limits: {:sink, :u8}}", "a sink endpoint is a block {:sink, 0} (no argument: its circuit has the initial value), blocks/0 says {:source, 0}"},
          {"%{limits: {:source, :u8, buffer: 4}}\n  def blocks, do: %{limits: {:sink, 0}}", "a source endpoint is a block {:source, 0}, blocks/0 says {:sink, 0}"},
          {"%{limits: {:source, :u8, buffer: 3}}", "a power of two"},
          {"%{hold: {:source, :u8, buffer: 4}, limits: {:source, :u8, buffer: 4}}\n  def blocks, do: %{limits: {:source, 0}, hold: {:source, 0}}",
           "a name of a built-in block or stage"},
          {"%{hw__changes: {:source, :u8, buffer: 4}, limits: {:source, :u8, buffer: 4}}\n  def blocks, do: %{limits: {:source, 0}, hw__changes: {:source, 0}}",
           "a name of a built-in block or stage"},
          {"%{transform: {:source, :u8, buffer: 4}, limits: {:source, :u8, buffer: 4}}\n  def blocks, do: %{limits: {:source, 0}, transform: {:source, 0}}",
           "a name of a built-in block or stage"},
          {"%{limits: {:source, :u64, buffer: 4}}", "up to 32 bits"},
          {"%{a: :wire}", "{:register, :r | :w, width"},
          {"%{limits: {:source, :u8, buffer: 4}, \"can't\": {:register, :r, 8}}", "is a lowercase identifier"},
          {"%{limits: {:source, :u8, buffer: 4}, nil: {:register, :r, 8}}", "is a lowercase identifier"},
          {"%{limits: {:source, :u8, buffer: 4}, shown: {:register, :r, 8}}\n  def level_ports(_), do: %{shown: %{direction: :out, width: 16, ports: [:shown]}}",
           "has its ends in endpoints/1, not level_ports/1"},
          {"%{limits: {:source, :u8, buffer: 4}}\n  def waits, do: [:limits]", "waits with ready: in endpoints/1; waits/0 is []"},
          {"%{limits: {:source, :u8, buffer: 4}}\n  def peripherals, do: [:lcd]", "no peripherals yet; peripherals/0 is []"},
          {"%{limit: {:register, :w, 8}}", "the block :limits of blocks/0 has no source or sink endpoint"},
          {"%{limits: {:source, :u16, buffer: 4}}", "the source is {nil, :u8} in types/0, its endpoint gives :u16"},
          {"%{limits: {:source, :u8, buffer: 4}, a: {:register, :w, 8, written: false}}", "written: names the event"},
          {"%{limits: {:source, :u8, buffer: 4}}\n  def registers, do: %{limit: :w}", "of registers/0 is no register of endpoints/1"}
        ] do
      sub = Path.join(dir, "e#{System.unique_integer([:positive])}")
      File.mkdir_p!(sub)
      {pkg, _} = package(sub, endpoints)
      app(sub, pkg)
      compile!(sub, ["pkg.ex"])

      error = assert_raise CompileError, fn -> compile!(sub, ["app.ex"]) end
      assert Exception.message(error) =~ message, "#{endpoints}: #{Exception.message(error)}"
    end
  end

  test "a source takes events of its type, once", %{dir: dir} do
    {pkg, _} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])

    for {body, message} <- [
          {"input(:limit) |> output(:limits)", "takes an event (to_event)"},
          {"input(:limit_written) |> to_event(on: :rising) |> output(:limits)", "takes events of u8, got u1"},
          {"""
           input(:limit) |> to_event(on: :change) |> output(:limits)
           input(:limit) |> to_event(on: :change) |> output(:limits)
           """, "already driven"},
          {"input(:limit) |> output([:shown, :limits])", "is a source of its package"},
          {"input(:limits) |> output(:shown)", "is a source of its package"}
        ] do
      file = write!(dir, "c#{System.unique_integer([:positive])}.ex", """
      defmodule #{pkg}.Other#{System.unique_integer([:positive])} do
        use EHLS, blocks: [#{pkg}]
        definstance x, on: :fpga do
          #{body}
        end
      end
      """)

      error = assert_raise CompileError, fn -> Code.compile_file(file) end
      assert Exception.message(error) =~ message, "#{body}: #{Exception.message(error)}"
    end
  end

  test "a clocked signal into a source with when:, a register named written", %{dir: dir, out: out} do
    {pkg, gw} =
      package(dir, """
      %{limit: {:register, :w, 8, written: :limit_written},
        written: {:register, :r, 1},
        aux_reset: {:register, :w, 1},
        shown: {:register, :r, 8},
        wrote: {:register, :r, 1},
        limits: {:source, :u8, buffer: 4}}
      """)

    write!(dir, "circuits.ex", """
    defmodule #{pkg}.Circuits do
      use EHLS, blocks: [#{pkg}]

      @spec big(u8) :: u1
      def big(x) do
        if x > 100, do: 1, else: 0
      end

      definstance limits, on: :fpga do
        input(:limit) |> output(:shown)
        input(:limit_written) |> output(:written)
        input(:limit_written) |> output(:wrote)
        input(:limit) |> to_clocked(:sys) |> output(:limits, when: &big/1)
      end
    end
    """)

    app(dir, pkg)
    compile!(dir, ["pkg.ex", "circuits.ex", "app.ex"])
    [wiring] = for f <- Path.wildcard(Path.join(out, "*.wiring")), do: read_json!(f)
    assert [%{"condition" => _}] = Enum.filter(wiring["taps"], &(&1["name"] == "#{gw}.limits"))

    write!(dir, "bad.ex", """
    defmodule #{pkg}.Bad do
      use EHLS, blocks: [#{pkg}]
      definstance x, on: :fpga do
        input(:limit) |> output(:shown, when: &big/1)
      end
    end
    """)

    error = assert_raise CompileError, fn -> compile!(dir, ["bad.ex"]) end
    assert Exception.message(error) =~ "takes no options"

    # a register the CPU reads takes a value of :sys
    write!(dir, "aux.ex", """
    defmodule #{pkg}.Aux do
      use EHLS, blocks: [#{pkg}]
      definstance x, on: :fpga do
        clock_domain(:aux, clock: :limit_written, reset: :aux_reset)
        input(:limit, clock: :aux) |> output(:shown)
      end
    end
    """)

    error = assert_raise CompileError, fn -> compile!(dir, ["aux.ex"]) end
    assert Exception.message(error) =~ "input :limit is in :sys; cross it to :aux with cdc"

    write!(dir, "aux2.ex", """
    defmodule #{pkg}.Aux2 do
      use EHLS, blocks: [#{pkg}]
      definstance x, on: :fpga do
        clock_domain(:aux, clock: :limit_written, reset: :aux_reset)
        input(:limit) |> to_clocked(:sys) |> cdc(:aux, mode: :snapshot) |> output(:shown)
      end
    end
    """)

    error = assert_raise CompileError, fn -> compile!(dir, ["aux2.ex"]) end
    assert Exception.message(error) =~ "is read in :sys; cross the value with cdc"

    # and synchronized: a pin as it is cannot go to it
    write!(dir, "pin.ex", """
    defmodule #{pkg}.Pin do
      use EHLS, blocks: [#{pkg}, {EHLS.GPIO, in: [p: "j5:0"]}]
      definstance x, on: :fpga do
        input(:p) |> output(:wrote)
      end
    end
    """)

    error = assert_raise CompileError, fn -> compile!(dir, ["pin.ex"]) end
    assert Exception.message(error) =~ "synchronize the value with sync(:sys)"

    # also inside nested endpoint lists
    for {body, message} <- [
          {"clock_domain(:aux, clock: :limit_written, reset: :aux_reset)\n    input([[:limit]], clock: :aux) |> output([[:shown]])",
           "input :limit is in :sys"},
          {"input(:p) |> output([[:wrote]])", "synchronize the value with sync(:sys)"}
        ] do
      name = "nested#{System.unique_integer([:positive])}"
      write!(dir, name <> ".ex", """
      defmodule #{pkg}.N#{name} do
        use EHLS, blocks: [#{pkg}, {EHLS.GPIO, in: [p: "j5:0"]}]
        definstance x, on: :fpga do
          #{body}
        end
      end
      """)

      error = assert_raise CompileError, fn -> compile!(dir, [name <> ".ex"]) end
      assert Exception.message(error) =~ message
    end
  end

  test "a pipeline takes a tuple source field by field", %{dir: dir, out: out} do
    {pkg, gw} = package(dir, "%{pair: {:source, {:u8, :u8}, buffer: 4}, limit: {:register, :w, 8}, other: {:register, :w, 8}}")

    File.write!(
      Path.join(dir, "pkg.ex"),
      File.read!(Path.join(dir, "pkg.ex"))
      |> String.replace("%{limits: {:source, 0}}", "%{pair: {:source, 0}}")
      |> String.replace("%{limits: {nil, :u8}}", "%{pair: {nil, {:u8, :u8}}}")
    )

    write!(dir, "bad.ex", """
    defmodule #{pkg}.Bad do
      use EHLS, blocks: [#{pkg}]

      definstance pairs, on: :fpga do
        input(:limit) |> to_event(on: :change) |> output(:pair)
      end
    end
    """)

    write!(dir, "circuits.ex", """
    defmodule #{pkg}.Circuits do
      use EHLS, blocks: [#{pkg}]

      definstance pairs, on: :fpga do
        {input(:limit), input(:other)} |> to_event(on: :change) |> output(:pair)
      end
    end
    """)

    write!(dir, "app.ex", """
    defmodule #{pkg}.App do
      use EHLS, blocks: [#{pkg}]
      definstance run, on: :fpga, overflow: :drop, buffer: 16 do
        pair()
      end
    end
    """)

    compile!(dir, ["pkg.ex", "circuits.ex"])
    # (a u8 event: refused, the source takes {u8, u8})
    error = assert_raise CompileError, fn -> compile!(dir, ["bad.ex"]) end
    assert Exception.message(error) =~ "takes events of {u8, u8}, got u8"

    compile!(dir, ["app.ex"])
    [pipeline] = for f <- Path.wildcard(Path.join(out, "*.pipeline")), do: read_json!(f)
    assert [%{"block" => "pair", "gateware" => ^gw, "fields" => [[8, false], [8, false]]}] = pipeline["stages"]
  end

  test "a package, an application and the circuits after it, in one file", %{dir: dir} do
    n = System.unique_integer([:positive])

    write!(dir, "one.ex", """
    defmodule One#{n} do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "one#{n}"
      def blocks, do: %{}
      def peripherals, do: []
      def circuits, do: [One#{n}.Circuits]
      def endpoints(_), do: %{a: {:register, :w, 1}, b: {:register, :r, 1}}
    end

    defmodule One#{n}.App do
      use EHLS, blocks: [One#{n}]
    end

    defmodule One#{n}.Circuits do
      use EHLS, blocks: [One#{n}]
      definstance x, on: :fpga do
        input(:a) |> output(:b)
      end
    end
    """)

    assert {_, 0} = System.cmd("elixirc", ["-pa", Path.dirname(:code.which(EHLS)), "-o", dir, Path.join(dir, "one.ex")], stderr_to_stdout: true)
  end

  test "EHLS_OUT_MODULES: only the circuit modules of a file write", %{dir: dir, out: out} do
    {pkg, _} = package(dir)
    File.write!(Path.join(dir, "circuits.ex"), File.read!(Path.join(dir, "circuits.ex")) <> """

    defmodule #{pkg}.Unlisted do
      use EHLS, blocks: [#{pkg}]
      definstance other, on: :fpga do
        input(:limit_written) |> output(:wrote)
      end
    end
    """)

    System.put_env("EHLS_OUT_MODULES", "#{pkg}.Circuits")
    on_exit(fn -> System.delete_env("EHLS_OUT_MODULES") end)
    compile!(dir, ["pkg.ex", "circuits.ex"])

    names = for f <- Path.wildcard(Path.join(out, "*.wiring")), do: read_json!(f)["name"]
    assert names == ["#{pkg}.Circuits.limits"]
    assert [_] = Path.wildcard(Path.join(out, "*.packages"))
  end

  defp manifest(out) do
    priv = to_string(:code.priv_dir(:elixir_hls))
    System.cmd("python3", [Path.join(priv, "gen_manifest.py"), out], stderr_to_stdout: true)
  end

  test "the circuits and the application see the same endpoints, a source one driver", %{dir: dir, out: out} do
    # the endpoints depend on the options: the application gives others than the circuits were built with
    {pkg, _} =
      package(dir, """
      %{limit: {:register, :w, Keyword.get(options, :width, 8), written: :limit_written},
        shown: {:register, :r, Keyword.get(options, :width, 8)},
        wrote: {:register, :r, 1},
        limits: {:source, :u8, buffer: 4}}
      """)

    File.write!(Path.join(dir, "pkg.ex"), String.replace(File.read!(Path.join(dir, "pkg.ex")), "def endpoints(_options)", "def endpoints(options)"))
    write!(dir, "app.ex", """
    defmodule #{pkg}.App do
      use EHLS, blocks: [{#{pkg}, width: 16}]
    end
    """)

    compile!(dir, ["pkg.ex", "circuits.ex", "app.ex"])
    assert {log, status} = manifest(out)
    assert status != 0 and log =~ "its endpoints differ", log

    # the same options: then a second circuit driving the source is refused
    File.rm!(Path.join(out, "#{Macro.underscore(pkg)}_app.packages" |> String.replace("/", "_")))
    write!(dir, "other.ex", """
    defmodule #{pkg}.Other do
      use EHLS, blocks: [#{pkg}]
      definstance again, on: :fpga do
        input(:limit) |> to_event(on: :change) |> output(:limits)
      end
    end
    """)

    compile!(dir, ["other.ex"])
    assert {log, status} = manifest(out)
    assert status != 0 and log =~ "two circuits output to the source", log
  end

  # (Migen and LiteX: the job that installs test/requirements.txt)
  @tag :circt
  test "the SoC backend joins them: registers as CSRs, the written event, the source's FIFO", %{dir: dir, out: out} do
    {pkg, gw} = package(dir)
    app(dir, pkg)
    compile!(dir, ["pkg.ex", "circuits.ex", "app.ex"])
    priv = to_string(:code.priv_dir(:elixir_hls))
    assert {_, 0} = System.cmd("python3", [Path.join(priv, "gen_manifest.py"), out], stderr_to_stdout: true)
    script = Path.expand("sim_package_circuits.py", __DIR__)
    {log, status} = System.cmd("python3", [script, out, gw], stderr_to_stdout: true)
    assert status == 0, log
    assert log =~ "sim_package_circuits: passed"
  end
end
