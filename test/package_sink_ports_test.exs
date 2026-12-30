defmodule EHLS.PackageSinkPortsTest do
  # A block package written in elixir-hls with a sink (an application's pipeline ends in it, its values events of the
  # package's circuits) and ports (levels between the package's circuits and the application's)
  use ExUnit.Case

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_package_sink_#{System.unique_integer([:positive])}")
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

  @endpoints """
  %{leds: {:sink, :u64},
    start: {:port, :in, 1},
    lamp: {:port, :out, 1},
    mirror: {:port, :in, 64},
    button: {:register, :w, 1},
    lit: {:register, :r, 1},
    new: {:port, :in, 1},
    now: {:port, :in, 64}}
  """

  @circuits """
  input(:button) |> output(:start)
  input(:lamp) |> output(:lit)
  input(:leds) |> to_value(initial: 5) |> output(:mirror)
  input(:leds) |> to_clocked(:sys, initial: 9) |> output([:new, :now])
  """

  @app """
  @spec count(u32, u16) :: {[u16], u16}
  def count(_t, n) do
    {[n + 1], n + 1}
  end

  definstance show do
    ticks(1000) |> transform(0, &count/2) |> leds()
  end

  definstance lamp, on: :fpga do
    input(:start) |> output(:lamp)
  end
  """

  # the package, its circuits and an application using it, each from a file
  defp package(dir, opts \\ []) do
    n = System.unique_integer([:positive])
    pkg = "PkgSink#{n}"

    write!(dir, "pkg.ex", """
    defmodule #{pkg} do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "pkg#{n}"
      def blocks, do: #{opts[:blocks] || "%{leds: {:sink, 0}}"}
      def types, do: #{opts[:types] || "%{leds: {:u64, nil}}"}
      def peripherals, do: []
      def circuits, do: [#{pkg}.Circuits]
      def endpoints(_options), do: #{opts[:endpoints] || @endpoints}
    end
    """)

    write!(dir, "circuits.ex", """
    defmodule #{pkg}.Circuits do
      use EHLS, blocks: [#{pkg}]
      #{opts[:functions]}

      definstance panel, on: :fpga do
        #{opts[:circuits] || @circuits}
      end
    end
    """)

    write!(dir, "app.ex", """
    defmodule #{pkg}.App do
      use EHLS, blocks: [#{pkg}]
      #{opts[:app] || @app}
    end
    """)

    {pkg, "pkg#{n}"}
  end

  defp write!(dir, name, text), do: File.write!(Path.join(dir, name), text)
  defp compile!(dir, names), do: Enum.each(names, &Code.compile_file(Path.join(dir, &1)))
  defp read_json!(path), do: path |> File.read!() |> JSON.decode!()

  defp manifest(out) do
    priv = to_string(:code.priv_dir(:elixir_hls))
    System.cmd("python3", [Path.join(priv, "gen_manifest.py"), out], stderr_to_stdout: true)
  end

  test "the description: the sink and the ports, each side wired its way", %{dir: dir, out: out} do
    {_pkg, gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex", "app.ex"])

    [entry | _] = for f <- Path.wildcard(Path.join(out, "*app.packages")), e <- read_json!(f), e["gateware"] == gw, do: e
    assert %{"name" => "leds", "kind" => "sink", "fields" => [[64, false]]} in entry["endpoints"]
    assert %{"name" => "start", "kind" => "port", "mode" => "in", "width" => 1} in entry["endpoints"]
    assert entry["level_ports"]["lamp"] == %{"direction" => "out", "width" => 1, "ports" => ["lamp"], "clock" => "sys", "wire" => true}
    assert entry["level_ports"]["leds"]["sink"] == [64, false]

    # the circuits drive start and read lamp; the application the other way round
    wirings = for f <- Path.wildcard(Path.join(out, "*.wiring")), into: %{}, do: {Path.basename(f), read_json!(f)}
    {_, own} = Enum.find(wirings, fn {f, _} -> f =~ "circuits" end)
    {_, app} = Enum.find(wirings, fn {f, _} -> f =~ "app" end)
    assert Enum.any?(own["outputs"], &(&1["ports"] == [%{"provider" => gw, "name" => "start"}]))
    assert Enum.any?(app["outputs"], &(&1["ports"] == [%{"provider" => gw, "name" => "lamp"}]))

    # the application's pipeline ends in the package's sink
    [pl] = for f <- Path.wildcard(Path.join(out, "*.pipeline")), do: read_json!(f)
    assert %{"block" => "leds", "args" => [], "gateware" => ^gw} = List.last(pl["stages"])
    assert {_, 0} = manifest(out)
  end

  test "each side uses the sink and the ports its way only", %{dir: dir} do
    for {opts, message} <- [
          {[app: "definstance x, on: :fpga do\n input(:leds) |> output(:lamp)\nend"], ~r/:leds is a sink of its package/},
          {[app: "definstance x, on: :fpga do\n input(:button) |> output(:start)\nend"], ~r/endpoint :start is an in here/},
          {[circuits: "input(:lamp) |> output(:lamp)"], ~r/endpoint :lamp is an in here/},
          {[circuits: "input(:start) |> output(:lit)"], ~r/endpoint :start is an out here/},
          {[app: @app |> String.replace("leds()", "leds(5)")],
           ~r/leds takes 0 argument\(s\): end the pipeline in \|> leds\(\)\. The initial value is in the package's circuit, input\(:leds\) \|> to_value\(initial: \.\.\.\)/},
          {[circuits: "input(:leds) |> output(:mirror)"], ~r/:leds is a sink, an event each time a value arrives: input\(:leds\) \|> to_value\(initial: \.\.\.\) holds the last/},
          {[circuits: "input(:leds) |> to_value() |> output(:mirror)"], ~r/:leds is a sink, an event each time/},
          {[circuits: "{input(:leds), input(:button)} |> to_clocked(:sys) |> output([:mirror, :start])"], ~r/:leds is a sink, an event each time/},
          {[endpoints: @endpoints |> String.replace("}}", "}, stop: {:sink, :u1}, clk: {:clock, \"j5:2\", 100.0}}"),
            blocks: "%{leds: {:sink, 0}, stop: {:sink, 0}}", types: "%{leds: {:u64, nil}, stop: {:u1, nil}}",
            circuits: "clock_domain :b, clock: :clk, reset: :stop\ninput(:lit) |> output(:start)"],
           ~r/:stop is a sink, events, no level; not a reset \(a level of the application's is a port/},
          {[circuits: "input([:leds, :button]) |> output([:mirror, :start])"], ~r/its own circuits take its values, events, with input\(:leds\) alone/},
          {[circuits: "input(:leds) |> to_value(initial: 18446744073709551616) |> output(:mirror)"], ~r/initial must fit in u64/},
          {[circuits: "input(:leds) |> to_value(initial: -1) |> output(:mirror)"], ~r/initial must fit in u64/},
          {[app: @app |> String.replace("ticks(1000) |> transform(0, &count/2) |> leds()", "zip_with(ticks(10) |> leds(), ticks(10), &add/2)") |> Kernel.<>("\n@spec add(u32, u32) :: u32\ndef add(a, b) do\n a + b\nend")],
           ~r/leds is a sink: it gives no stream/},
          {[app: @app |> String.replace("ticks(1000) |> transform(0, &count/2) |> leds()", "y = ticks(1000) |> transform(0, &count/2) |> leds()\n y |> leds()")],
           ~r/y = \.\.\. ends in leds, a sink/}
        ] do
      {_pkg, _} = package(dir, opts)
      compile!(dir, ["pkg.ex"])
      unless opts[:circuits], do: compile!(dir, ["circuits.ex"])
      error = assert_raise CompileError, fn -> compile!(dir, if(opts[:circuits], do: ["circuits.ex"], else: ["app.ex"])) end
      assert Exception.message(error) =~ message
    end
  end

  test "endpoints/1 checks the sink and the ports", %{dir: dir} do
    for {opts, message} <- [
          {[endpoints: "%{leds: {:sink, :u64}, lamp: {:port, :both, 1}}"], ~r/a port is :in .* or :out/},
          {[endpoints: "%{leds: {:sink, :u64}, lamp: {:port, :out, 65}}"], ~r/a port is 1 to 64 bits/},
          {[endpoints: "%{leds: {:sink, :u32}}"], ~r/the sink is {:u64, nil} in types\/0, its endpoint takes :u32/},
          {[endpoints: "%{leds: {:sink, :u128}}", types: "%{leds: {:u128, nil}}"], ~r/up to 64 bits/},
          {[endpoints: "%{leds: {:sink, {}}}", types: "%{leds: {{}, nil}}"], ~r/one field at least/},
          {[endpoints: "%{leds: {:sink, {:u8, :any}}}", types: "%{leds: {{:u8, :any}, nil}}"], ~r/one field at least, each of 1 to 32 bits/},
          {[blocks: "%{leds: {:source, 0}}"], ~r/a sink endpoint is a block \{:sink, 0\} .*, blocks\/0 says \{:source, 0\}/},
          {[blocks: "%{leds: {:sink, 0}, more: {:sink, 0}}"], ~r/the block :more of blocks\/0 has no source or sink endpoint/}
        ] do
      {_pkg, _} = package(dir, opts)
      compile!(dir, ["pkg.ex"])
      error = assert_raise CompileError, fn -> compile!(dir, ["circuits.ex"]) end
      assert Exception.message(error) =~ message
    end
  end

  test "the type in the circuits is the one of endpoints/1: signed, tuples in tuples", %{dir: dir, out: out} do
    for {type, steps, state, initial, width} <- [
          {"s16", "ticks(10) |> transform(0, &made/2)", "s16", "-2", 16},
          {"{u8, {s16, u1}}", "ticks(10) |> transform({0, {0, 0}}, &made/2)", "{u8, {s16, u1}}", "{3, {-2, 1}}", 25}
        ] do
      atoms = type |> Code.string_to_quoted!() |> Macro.prewalk(fn {n, _, nil} -> n; a -> a end) |> Macro.to_string()

      {_pkg, _} =
        package(dir,
          endpoints: "%{leds: {:sink, #{atoms}}, seen: {:port, :in, #{width}}}",
          types: "%{leds: {#{atoms}, nil}}",
          functions: "@spec same(#{type}) :: #{type}\ndef same(v), do: v",
          circuits: "input(:leds) |> to_value(initial: #{initial}) |> same() |> bits() |> output(:seen)"
            |> String.replace(" |> bits()", if(type == "s16", do: " |> unsigned()", else: "")),
          app: "@spec made(u32, #{state}) :: {[#{type}], #{state}}\ndef made(_t, s), do: {[s], s}\ndefinstance show, on: :fpga, do: #{steps} |> leds()"
        )

      if type == "s16",
        do: File.write!(Path.join(dir, "circuits.ex"), String.replace(File.read!(Path.join(dir, "circuits.ex")), "def same(v), do: v", "def same(v), do: v\n@spec unsigned(s16) :: u16\ndef unsigned(v), do: v &&& 0xFFFF"))

      File.rm_rf!(out)
      File.mkdir_p!(out)
      compile!(dir, ["pkg.ex", "circuits.ex", "app.ex"])
      [own] = for f <- Path.wildcard(Path.join(out, "*circuits*.wiring")), do: read_json!(f)
      [hold] = for %{"op" => "event_hold"} = node <- own["nodes"], do: node
      # (-2 of s16 is 0xFFFE)
      assert hold["initial"] == if(type == "s16", do: 0xFFFE, else: 3 + Bitwise.bsl(0xFFFE, 8) + Bitwise.bsl(1, 24))
    end
  end

  test "the values as a stream of the package's own pipeline, and in another clock domain", %{dir: dir, out: out} do
    {_pkg, _} =
      package(dir,
        endpoints: "%{leds: {:sink, :u16}, clk: {:pins, :in, \"j5:1\"}, bit: {:clock, \"j5:2\", 100.0}, seen: {:pins, :out, \"j5:3\"}}",
        types: "%{leds: {:u16, nil}}",
        functions: "@spec low(u16) :: u1\ndef low(v), do: v &&& 1\n@spec inc(u16) :: u16\ndef inc(v), do: v + 1 &&& 0xFFFF\n" <>
          "definstance words, on: :fpga do\n input(:leds) |> to_stream(buffer: 16, overflow: :drop) |> map(&inc/1) |> run()\nend",
        circuits: "clock_domain :b, clock: :bit, reset: :clk\ninput(:leds) |> cdc(:b, mode: :fifo, buffer: 4, overflow: :drop) |> to_value(initial: 1) |> low() |> output(:seen)",
        app: "@spec count(u32, u16) :: {[u16], u16}\ndef count(_t, n), do: {[n + 1 &&& 0xFFFF], n + 1 &&& 0xFFFF}\ndefinstance show, on: :fpga, do: ticks(1000) |> transform(0, &count/2) |> leds()"
      )

    compile!(dir, ["pkg.ex", "circuits.ex", "app.ex"])
    wirings = for f <- Path.wildcard(Path.join(out, "*circuits*.wiring")), do: read_json!(f)
    assert length(wirings) == 2
    for w <- wirings, do: assert(%{"op" => "input", "event" => true} = hd(w["nodes"]))
  end

  test "one pipeline ends in a sink", %{dir: dir, out: out} do
    {_pkg, _} = package(dir, app: @app <> "\ndefinstance again do\n ticks(10) |> transform(0, &count/2) |> leds()\nend\n")
    compile!(dir, ["pkg.ex", "circuits.ex", "app.ex"])
    assert {log, status} = manifest(out)
    assert status != 0 and log =~ "two pipelines end in the sink leds", log
  end

  # (Migen and LiteX: the job that installs test/requirements.txt)
  @tag :circt
  test "the SoC backend: the sink's values as events, equal ones too; the ports join both sides", %{dir: dir, out: out} do
    {_pkg, gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex", "app.ex"])
    assert {_, 0} = manifest(out)
    script = Path.expand("sim_package_sink_ports.py", __DIR__)
    {log, status} = System.cmd("python3", [script, out, gw], stderr_to_stdout: true)
    assert status == 0, log
    assert log =~ "sim_package_sink_ports: passed"
  end
end
