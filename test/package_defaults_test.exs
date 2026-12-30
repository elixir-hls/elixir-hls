defmodule EHLS.PackageDefaultsTest do
  # a block package by its endpoints/1 alone (use EHLS.Blocks), against the same one with everything written
  use ExUnit.Case

  setup do
    previous = for name <- ["EHLS_OUT_DIR", "EHLS_SOC"], into: %{}, do: {name, System.get_env(name)}
    dir = Path.join(System.tmp_dir!(), "ehls_package_defaults_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    System.put_env("EHLS_SOC", "litex")

    on_exit(fn ->
      for {name, v} <- previous, do: if(v, do: System.put_env(name, v), else: System.delete_env(name))
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir, n: System.unique_integer([:positive])}
  end

  @endpoints """
    # (limits only where the options ask for it, of the type they say)
    def endpoints(options) do
      %{limit: {:register, :w, 8}, seen: {:register, :r, 8}, lamp: {:sink, :u8}, led: {:pins, :out, options[:pin] || "j5:1"}}
      |> Map.merge(if(options[:limits], do: %{limits: {:source, options[:limits], buffer: 16}}, else: %{}))
    end
  """

  defp written(n) do
    """
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "defaults#{n}_lamp"
      def peripherals, do: []
      def blocks, do: %{lamp: {:sink, 0}, limits: {:source, 0}}
      def types, do: %{lamp: {:u8, nil}, limits: {nil, :u16}}
      def circuits, do: [Defaults#{n}.Lamp.Circuits]
    """
  end

  # the module and its package, circuits and application compiled: every file written for the SoC
  defp build(dir, n, name, head) do
    out = Path.join(dir, name)
    File.mkdir_p!(out)
    System.put_env("EHLS_OUT_DIR", out)
    pkg = "Defaults#{n}.Lamp"
    use_it = "use EHLS, blocks: [{#{pkg}, limits: :u16, pin: \"j5:2\"}]"
    file = Path.join(dir, "all.ex")

    File.write!(file, """
    defmodule #{pkg} do
    #{head}
    #{@endpoints}
    end

    defmodule #{pkg}.Circuits do
      #{use_it}
      @spec low(u8) :: u1
      def low(x), do: x &&& 1
      @spec wide(u8) :: u16
      def wide(x), do: x * 257
      definstance drive, on: :fpga do
        input(:lamp) |> to_value(initial: 3) |> low() |> output(:led)
        input(:lamp) |> to_value(initial: 3) |> output(:seen)
        input(:limit) |> wide() |> to_event(on: :change) |> output(:limits)
      end
    end

    defmodule Defaults#{n}.App do
      #{use_it}
      @spec next(u8) :: u8
      def next(x), do: x + 1 &&& 0xFF
      @spec show(stream(u8)) :: :ok
      definstance show(xs), on: :fpga, do: xs |> map(&next/1) |> lamp()
      @spec half(u16) :: u16
      def half(x), do: x >>> 1
      definstance halves(), on: :fpga, overflow: :drop, do: limits() |> map(&half/1)
    end
    """)

    ExUnit.CaptureIO.capture_io(:stderr, fn -> Code.compile_file(file) end)
    # (the lines of the source aside)
    for f <- File.ls!(out), into: %{}, do: {f, Path.join(out, f) |> File.read!() |> String.replace(~r/"line":\d+|all\.ex:\d+(:\d+)?/, "")}
  end

  test "the same package, and the same circuits, with options its endpoints depend on", %{dir: dir, n: n} do
    whole = build(dir, n, "whole", written(n))
    short = build(dir, n, "short", "  use EHLS.Blocks")
    assert map_size(short) > 5
    assert Map.keys(short) == Map.keys(whole)
    for {f, text} <- short, do: assert({f, text} == {f, whole[f]})
  end

  defmodule Ends do
    use EHLS.Blocks
    def endpoints(o), do: if(o[:wide], do: %{a: {:source, :u32, buffer: 4}}, else: %{b: {:sink, {:u8, :s16}}, c: {:wire, 1}})
  end

  defmodule Checked do
    use EHLS.Blocks
    @impl true
    def gateware, do: "other"
    @impl true
    def circuits, do: [EHLS.PackageDefaultsTest.A, EHLS.PackageDefaultsTest.B]
    @impl true
    def options(o), do: %{type: Keyword.fetch!(o, :type)}
    @impl true
    def endpoints(%{type: type}), do: %{in: {:sink, type}}
  end

  # in its SoC backend's form: no circuits of its own
  defmodule Python do
    use EHLS.Blocks
    def blocks, do: %{beep: {:sink, 0}}
  end

  test "what is not written" do
    assert {Ends.soc(), Ends.peripherals(), Ends.gateware(), Ends.circuits()} == {:litex, [], "ehls_package_defaults_test_ends", [Ends.Circuits]}
    assert EHLS.Blocks.used(Ends) == {Ends, %{b: {:sink, 0}}, %{b: {{:u8, :s16}, nil}}}
    assert EHLS.Blocks.used(Ends, wide: true) == {Ends, %{a: {:source, 0}}, %{a: {nil, :u32}}}
  end

  test "what is written stands; endpoints/1 gets what options/1 makes" do
    assert {Checked.gateware(), length(Checked.circuits())} == {"other", 2}
    assert EHLS.Blocks.used(Checked, type: :u8) == {Checked, %{in: {:sink, 0}}, %{in: {:u8, nil}}}
    assert Python.gateware() == "ehls_package_defaults_test_python"
    refute function_exported?(Python, :circuits, 0)
    assert EHLS.Blocks.used(Python) == {Python, %{beep: {:sink, 0}}, %{}}
    assert %{gateware: "ehls_package_defaults_test_python"} = d = EHLS.Blocks.describe(Python, [])
    refute Map.has_key?(d, :circuits)
  end

  test "a package that says nothing, and an endpoint that is no atom" do
    error = assert_raise CompileError, fn -> Code.compile_string("defmodule EHLS.PackageDefaultsTest.Nothing do\nuse EHLS.Blocks\ndef endpoints, do: %{}\nend") end
    assert Exception.message(error) =~ "a block package has endpoints/1"

    defmodule Named do
      use EHLS.Blocks
      def endpoints(_), do: %{"in" => {:sink, :u8}}
    end

    error = assert_raise ArgumentError, fn -> EHLS.Blocks.describe(Named, []) end
    assert Exception.message(error) =~ "endpoints/1: an endpoint's name is an atom, got \"in\""
  end

  test "the built-in ones" do
    assert {EHLS.GPIO.soc(), EHLS.GPIO.gateware(), EHLS.GPIO.peripherals()} == {:litex, "ehls_gpio", []}
    assert {EHLS.Blocks.Own.soc(), EHLS.Blocks.Own.gateware()} == {nil, "hw__internal"}
  end
end
