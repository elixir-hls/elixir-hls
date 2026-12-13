defmodule EHLS.PackageSinkPortsTest do
  # A block package written in elixir-hls with a sink (the value an application's pipeline ends in, read by the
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
    lit: {:register, :r, 1}}
  """

  @circuits """
  input(:button) |> output(:start)
  input(:lamp) |> output(:lit)
  input(:leds) |> output(:mirror)
  """

  @app """
  defhls count(_t :: u32, n :: u16) :: {u16, u16} do
    {n + 1, n + 1}
  end

  definstance show do
    ticks(1000) |> transform(0, &count/2) |> leds(5)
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
      def blocks, do: #{opts[:blocks] || "%{leds: {:sink, 1}}"}
      def types, do: #{opts[:types] || "%{leds: {:u64, nil}}"}
      def peripherals, do: []
      def circuits, do: [#{pkg}.Circuits]
      def endpoints(_options), do: #{opts[:endpoints] || @endpoints}
    end
    """)

    write!(dir, "circuits.ex", """
    defmodule #{pkg}.Circuits do
      use EHLS, blocks: [#{pkg}]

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
    assert entry["level_ports"]["leds"]["sink"] == %{"fields" => [[64, false]], "tuple" => false}

    # the circuits drive start and read lamp; the application the other way round
    wirings = for f <- Path.wildcard(Path.join(out, "*.wiring")), into: %{}, do: {Path.basename(f), read_json!(f)}
    {_, own} = Enum.find(wirings, fn {f, _} -> f =~ "circuits" end)
    {_, app} = Enum.find(wirings, fn {f, _} -> f =~ "app" end)
    assert Enum.any?(own["outputs"], &(&1["ports"] == [%{"provider" => gw, "name" => "start"}]))
    assert Enum.any?(app["outputs"], &(&1["ports"] == [%{"provider" => gw, "name" => "lamp"}]))

    # the application's pipeline ends in the package's sink, its argument the initial value
    [pl] = for f <- Path.wildcard(Path.join(out, "*.pipeline")), do: read_json!(f)
    assert %{"block" => "leds", "args" => [5], "gateware" => ^gw} = List.last(pl["stages"])
    assert {_, 0} = manifest(out)
  end

  test "each side uses the sink and the ports its way only", %{dir: dir} do
    for {opts, message} <- [
          {[app: "definstance x, on: :fpga do\n input(:leds) |> output(:lamp)\nend"], ~r/:leds is a sink of its package/},
          {[app: "definstance x, on: :fpga do\n input(:button) |> output(:start)\nend"], ~r/endpoint :start is an in here/},
          {[circuits: "input(:lamp) |> output(:lamp)"], ~r/endpoint :lamp is an in here/},
          {[circuits: "input(:start) |> output(:lit)"], ~r/endpoint :start is an out here/},
          {[app: @app |> String.replace("leds(5)", "leds(18446744073709551616)")], ~r/leds\(18446744073709551616\): the initial value is u64/},
          {[app: @app |> String.replace("leds(5)", "leds(-1)")], ~r/leds\(-1\): the initial value is u64/},
          {[app: @app |> String.replace("ticks(1000) |> transform(0, &count/2) |> leds(5)", "zip_with(ticks(10) |> leds(0), ticks(10), &add/2)") |> Kernel.<>("\ndefhls add(a :: u32, b :: u32) :: u32 do\n a + b\nend")],
           ~r/leds is a sink: it gives no stream/},
          {[app: @app |> String.replace("ticks(1000) |> transform(0, &count/2) |> leds(5)", "y = ticks(1000) |> transform(0, &count/2) |> leds(5)\n y |> leds(1)")],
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
          {[endpoints: "%{leds: {:sink, :u32}}"], ~r/the sink takes :u64 in types\/0, its endpoint :u32/},
          {[endpoints: "%{leds: {:sink, :u128}}", types: "%{leds: {:u128, nil}}"], ~r/up to 64 bits/},
          {[endpoints: "%{leds: {:sink, {}}}", types: "%{leds: {{}, nil}}"], ~r/one field at least/},
          {[endpoints: "%{leds: {:sink, {:u8, :any}}}", types: "%{leds: {{:u8, :any}, nil}}"], ~r/one field at least, each of 1 to 32 bits/},
          {[blocks: "%{leds: {:source, 0}}"], ~r/a sink endpoint is a block of the package's blocks\/0 of kind \{:sink, 1\}/},
          {[blocks: "%{leds: {:sink, 1}, more: {:sink, 1}}"], ~r/the block :more of blocks\/0 has no source or sink endpoint/}
        ] do
      {_pkg, _} = package(dir, opts)
      compile!(dir, ["pkg.ex"])
      error = assert_raise CompileError, fn -> compile!(dir, ["circuits.ex"]) end
      assert Exception.message(error) =~ message
    end
  end

  test "a signed sink takes a negative initial value; a tuple's is 0", %{dir: dir} do
    {_pkg, _} =
      package(dir,
        endpoints: "%{leds: {:sink, :s64}}",
        types: "%{leds: {:s64, nil}}",
        circuits: "input(:leds) |> output(:leds_seen)",
        app: "defhls count(_t :: u32, n :: s16) :: {s16, s16} do\n {n - 1, n - 1}\nend\ndefinstance show do\n ticks(1000) |> transform(0, &count/2) |> leds(-1)\nend"
      )

    File.write!(Path.join(dir, "pkg.ex"), String.replace(File.read!(Path.join(dir, "pkg.ex")), "%{leds: {:sink, :s64}}", "%{leds: {:sink, :s64}, leds_seen: {:port, :in, 64}}"))
    compile!(dir, ["pkg.ex", "circuits.ex", "app.ex"])

    {_pkg, _} =
      package(dir,
        endpoints: "%{leds: {:sink, {:u8, :u8}}}",
        types: "%{leds: {{:u8, :u8}, nil}}",
        circuits: "input(:button) |> output(:button)",
        app: "defhls pair(_t :: u32, n :: u8) :: {{u8, u8}, u8} do\n {{n, n}, n + 1}\nend\ndefinstance show do\n ticks(1000) |> transform(0, &pair/2) |> leds(3)\nend"
      )

    File.write!(Path.join(dir, "pkg.ex"), String.replace(File.read!(Path.join(dir, "pkg.ex")), "%{leds: {:sink, {:u8, :u8}}}", "%{leds: {:sink, {:u8, :u8}}, button: {:port, :in, 1}}"))
    compile!(dir, ["pkg.ex"])
    error = assert_raise CompileError, fn -> compile!(dir, ["app.ex"]) end
    assert Exception.message(error) =~ "its argument is the value held before the first (an integer; 0 for a tuple)"
  end

  test "one pipeline ends in a sink", %{dir: dir, out: out} do
    {_pkg, _} = package(dir, app: @app <> "\ndefinstance again do\n ticks(10) |> transform(0, &count/2) |> leds(1)\nend\n")
    compile!(dir, ["pkg.ex", "circuits.ex", "app.ex"])
    assert {log, status} = manifest(out)
    assert status != 0 and log =~ "two pipelines end in the sink leds", log
  end

  # (Migen and LiteX: the job that installs test/requirements.txt)
  @tag :circt
  test "the SoC backend: the sink holds the last value, the ports join both sides", %{dir: dir, out: out} do
    {_pkg, gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex", "app.ex"])
    assert {_, 0} = manifest(out)
    script = Path.expand("sim_package_sink_ports.py", __DIR__)
    {log, status} = System.cmd("python3", [script, out, gw], stderr_to_stdout: true)
    assert status == 0, log
    assert log =~ "sim_package_sink_ports: passed"
  end
end
