defmodule EHLS.SamePinTest do
  # two packages on one pin stop mix ehls.compile (priv/gen_manifest.py), not first the SoC build
  use ExUnit.Case, async: true

  # its circuits' ends
  defmodule Lamp do
    use EHLS.Blocks

    def endpoints(_),
      do: %{power: {:pins, :out, "j5:1"}, spare: {:pins, :out, "X"}, bus: {:bus, ["j4:0", "j4:1"], enable: :oe}, clk: {:clock, "j4:2", 20}, dx: {:pads, [p: "j4:3", n: "j4:4"]}}

    # (pads go to a Verilog module; which file it is does not matter here)
    def verilog(_) do
      source = Path.join(to_string(:code.priv_dir(:elixir_hls)), "verilog/hls_level_adapter.v")
      %{phy: %{module: "phy", sources: [source], ports: %{p: {:inout, {:pads, :dx, :p}}, n: {:inout, {:pads, :dx, :n}}}}}
    end
  end

  # a package in Python: its pins are in its options
  defmodule Sound do
    use EHLS.Blocks
    def blocks, do: %{play: {:sink, 0}}
    def options(o), do: %{pins: if(Keyword.keyword?(o[:pins]), do: Map.new(o[:pins]), else: o[:pins])}
  end

  defp compile(packages) do
    hw = Path.join(System.tmp_dir!(), "ehls_same_pin_#{System.unique_integer([:positive])}")
    File.mkdir_p!(hw)
    on_exit(fn -> File.rm_rf!(hw) end)

    # (each in a module of its own)
    for {{package, options}, i} <- Enum.with_index(packages),
        do: File.write!(Path.join(hw, "m#{i}.packages"), JSON.encode!([EHLS.Blocks.describe(package, options)]))

    {log, status} = System.cmd("python3", [Path.join(to_string(:code.priv_dir(:elixir_hls)), "gen_manifest.py"), hw], stderr_to_stdout: true)
    {status, log}
  end

  test "pins of their own" do
    assert {0, _} = compile([{Lamp, []}, {Sound, pins: [dout: "j5:2", cs: "j5:3 j5:4", nc: "X", nc2: "X"]}, {EHLS.GPIO, out: [relay: "j5:5"]}])
    # (one package in two modules)
    assert {0, _} = compile([{Lamp, []}, {Lamp, []}])
  end

  test "the same pin: every one, with the packages and the names" do
    assert {1, log} = compile([{Lamp, []}, {Sound, pins: [dout: "j5:1", cs: "j5:3 j4:1", nc: "X"]}, {EHLS.GPIO, out: [relay: "j5:1"], in: [door: "j4:4"], inout: [sda: "j4:2"]}])
    assert log =~ "packages on the same pin"
    assert log =~ "j5:1: power of EHLS.SamePinTest.Lamp and dout of EHLS.SamePinTest.Sound and relay of EHLS.GPIO\n"
    assert log =~ "j4:1: bus of EHLS.SamePinTest.Lamp and cs of EHLS.SamePinTest.Sound\n"
    assert log =~ "j4:2: clk of EHLS.SamePinTest.Lamp and sda of EHLS.GPIO\n"
    assert log =~ "j4:4: dx.n of EHLS.SamePinTest.Lamp and door of EHLS.GPIO\n"
    refute log =~ "j5:3:"
    refute log =~ "X:"
    # (pins without names)
    assert {1, log} = compile([{Lamp, []}, {Sound, pins: ["j5:0", "j5:1"]}])
    assert log =~ "j5:1: power of EHLS.SamePinTest.Lamp and pins of EHLS.SamePinTest.Sound\n"
  end
end
