defmodule EHLS.CdcCommandTest do
  # The crossings a controller on another clock needs, from a package's registers (docs/circuit_examples.md, "Clock
  # domain crossing"): a command from the CPU as one event with its register, its answer back, a word kept by the circuit
  # as a snapshot, a status bit
  use ExUnit.Case

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_cdc_command_#{System.unique_integer([:positive])}")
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

  test "a command crosses as one event with its register, its answer and the circuit's words come back", %{dir: dir, out: out} do
    n = System.unique_integer([:positive])

    File.write!(Path.join(dir, "control.ex"), """
    defmodule CdcCommand#{n} do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "cdc_command#{n}"
      def blocks, do: %{}
      def peripherals, do: []
      def circuits, do: [CdcCommand#{n}.Circuits]

      def endpoints(_),
        do: %{xfer_cmd: {:register, :w, 32, written: :xfer_go}, xfer_stat: {:register, :r, 32},
              bulk_ctrl: {:register, :w, 32}, bulk_pkts: {:register, :r, 32}, armed: {:register, :r, 1}}
    end

    defmodule CdcCommand#{n}.Circuits do
      use EHLS, blocks: [CdcCommand#{n}, {EHLS.GPIO, in: [uclk: "j5:0", urst: "j5:1"]}]

      # a command where it occurs and was written; the answer (held while idle) counts the commands in its top
      # byte, so equal answers are still changes
      @spec engine({u1, {u1, u32}}, {u8, u32}) :: {[u32], {u8, u32}}
      def engine({occurs, {go, cmd}}, {n, last}) do
        if occurs == 1 and go == 1 do
          answer = ((n + 1) <<< 24) ||| (cmd &&& 0xFFFFFF)
          {[answer], {n + 1, answer}}
        else
          {[last], {n, last}}
        end
      end

      @spec count(u32, u32) :: {[u32], u32}
      def count(on, n) do
        {[n], n + (on &&& 1)}
      end

      definstance control, on: :fpga do
        clock_domain(:ulpi, clock: :uclk, reset: :urst)

        input(:bulk_ctrl) |> to_clocked(:sys) |> cdc(:ulpi, mode: :snapshot)
        |> transform(0, &count/2) |> cdc(:sys, mode: :snapshot) |> output(:bulk_pkts)

        input(:urst, clock: :ulpi) |> to_clocked(:ulpi) |> cdc(:sys, mode: :bit) |> output(:armed)

        {input(:xfer_go), input(:xfer_cmd)}
        |> to_clocked(:sys)
        |> to_event(on: :change)
        |> cdc(:ulpi, mode: :fifo, buffer: 4, overflow: :drop)
        |> to_clocked(:ulpi, initial: 0)
        |> transform({0, 0}, &engine/2)
        |> to_event(on: :change)
        |> cdc(:sys, mode: :fifo, buffer: 4, overflow: :drop)
        |> to_value(initial: 0)
        |> output(:xfer_stat)
      end
    end
    """)

    [{circuits, _} | _] = Code.compile_file(Path.join(dir, "control.ex")) |> Enum.filter(fn {m, _} -> String.ends_with?(inspect(m), "Circuits") end)

    # the answer: the count and the command, held while idle
    assert {[0x01000007], {1, 0x01000007}} = circuits.engine({1, {1, 7}}, {0, 0})
    assert {[0x01000007], {1, 0x01000007}} = circuits.engine({1, {0, 7}}, {1, 0x01000007})
    assert {[0x02000007], {2, 0x02000007}} = circuits.engine({1, {1, 7}}, {1, 0x01000007})
    [wiring] = Path.wildcard(Path.join(out, "*_control.wiring"))
    nodes = JSON.decode!(File.read!(wiring))["nodes"]
    crossings =
      for %{"op" => op} = q <- nodes, op in ["cdc_queue", "cdc_snapshot"], do: {op, q["from"], q["domain"]}

    assert Enum.sort(crossings) ==
             Enum.sort([{"cdc_snapshot", "sys", "ulpi"}, {"cdc_snapshot", "ulpi", "sys"},
                        {"cdc_queue", "sys", "ulpi"}, {"cdc_queue", "ulpi", "sys"}])
    assert Enum.all?(nodes, &(&1["op"] != "cdc_queue" or &1["event"] == true))

    assert Enum.any?(nodes, &match?(%{"op" => "cdc_bit", "domain" => "sys"}, &1))
    # the command event carries the pulse and the whole register: 33 bits
    assert Enum.any?(nodes, &match?(%{"op" => "cdc_queue", "domain" => "ulpi", "event" => true, "width" => 33}, &1))
  end
end
