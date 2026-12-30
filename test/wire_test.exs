defmodule EHLS.WireTest do
  # A package's wires (EHLS.Blocks endpoints/1, {:wire, width}): its own definstances joined in the same cycle, both
  # ways, on one clock; a loop through wires needs a register
  use ExUnit.Case

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_wire_#{System.unique_integer([:positive])}")
    out = Path.join(dir, "hw")
    File.mkdir_p!(out)
    previous = for name <- ["EHLS_OUT_DIR", "EHLS_SOC"], into: %{}, do: {name, System.get_env(name)}
    System.put_env(%{"EHLS_OUT_DIR" => out, "EHLS_SOC" => "litex"})
    conflict = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    on_exit(fn ->
      Code.put_compiler_option(:ignore_module_conflict, conflict)

      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      File.rm_rf!(dir)
    end)

    {:ok, dir: dir, out: out}
  end

  # the package: an asker and an answerer, joined both ways by two wires, in :sys and again on a pin's clock. The
  # asker offers its count k (output: :comb, from its state) and counts on when ack is 1; the answerer's ack
  # (registered) is 1 in the cycle after it saw a new k. So k is 0, 0, 1, 1, 2, 2, ... from the reset: a register
  # more on either wire would make it every three cycles.
  @default """
    definstance asker, on: :fpga do
      input(:ack) |> to_clocked(:sys) |> transform(0, &ask/2, output: :comb) |> output(:k)
    end

    definstance answerer, on: :fpga do
      input(:k) |> to_clocked(:sys) |> transform(255, &answer/2) |> output([:ack, :seen])
    end

    definstance fast_asker, on: :fpga do
      clock_domain(:fast, clock: :fclk, reset: :frst)
      input(:fack, clock: :fast) |> to_clocked(:fast) |> transform(0, &ask/2, output: :comb) |> output(:fk)
    end

    definstance fast_answerer, on: :fpga do
      clock_domain(:fast, clock: :fclk, reset: :frst)
      input(:fk, clock: :fast) |> to_clocked(:fast) |> transform(255, &answer/2) |> output([:fack, :fseen])
    end
  """

  defp package(dir, circuits \\ @default, functions \\ "") do
    n = System.unique_integer([:positive])
    pkg = "Wires#{n}"

    File.write!(Path.join(dir, "pkg.ex"), """
    defmodule #{pkg} do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "wires#{n}"
      def blocks, do: %{}
      def peripherals, do: []
      def circuits, do: [#{pkg}.Circuits]

      def endpoints(_),
        do: %{k: {:wire, 8}, ack: {:wire, 1}, seen: {:wire, 8}, fk: {:wire, 8}, fack: {:wire, 1}, fseen: {:wire, 8},
              shown: {:register, :r, 8}}
    end
    """)

    File.write!(Path.join(dir, "circuits.ex"), """
    defmodule #{pkg}.Circuits do
      use EHLS, blocks: [#{pkg}, {EHLS.GPIO, in: [fclk: "j5:0", frst: "j5:1", pin: "j5:2"]}]

      @spec ask(u1, u8) :: {[u8], u8}
      def ask(ack, k) do
        if ack == 1, do: {[k], k + 1}, else: {[k], k}
      end

      # (the same, its output from ack in the same cycle)
      @spec ask_now(u1, u8) :: {[u8], u8}
      def ask_now(ack, k) do
        if ack == 1, do: {[k + 1], k + 1}, else: {[k], k}
      end

      # (the first field of its input, the other unused)
      @spec first({u8, u8}, u8) :: {[u8], u8}
      def first({a, _b}, s) do
        {[a], s}
      end

      @spec answer(u8, u8) :: {[{u1, u8}], u8}
      def answer(k, seen) do
        if k != seen, do: {[{1, seen}], k}, else: {[{0, seen}], k}
      end

    #{functions}
    #{circuits}
    end
    """)

    {pkg, "wires#{n}"}
  end

  defp compile!(dir, names), do: Enum.each(names, &Code.compile_file(Path.join(dir, &1)))
  defp read_json!(path), do: path |> File.read!() |> JSON.decode!()

  defp manifest(out) do
    priv = to_string(:code.priv_dir(:elixir_hls))
    System.cmd("python3", [Path.join(priv, "gen_manifest.py"), out], stderr_to_stdout: true)
  end

  test "a wire: an endpoint of the package, driven by one definstance, read in another in the same cycle",
       %{dir: dir, out: out} do
    {pkg, gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])

    [entry | _] = for f <- Path.wildcard(Path.join(out, "*.packages")), e <- read_json!(f), e["gateware"] == gw, do: e
    assert %{"name" => "k", "kind" => "wire", "width" => 8} in entry["endpoints"]

    wirings = for f <- Path.wildcard(Path.join(out, "*.wiring")), into: %{}, do: (w = read_json!(f); {w["name"], w})
    # (each wire of an output: the wires it is from in the same cycle) the asker's k from its state alone (output:
    # :comb, but ask/2 gives k from the state), the answerer's ack registered
    assert [%{"through" => [[]], "domain" => "sys"}] = wirings["#{pkg}.Circuits.asker"]["outputs"]
    assert [%{"through" => [[], []], "domain" => "sys"}] = wirings["#{pkg}.Circuits.answerer"]["outputs"]
    assert [%{"through" => [[]], "domain" => "fast"}] = wirings["#{pkg}.Circuits.fast_asker"]["outputs"]
    assert {_, 0} = manifest(out)
  end

  test "a loop is judged by the steps' logic: a field from the state breaks it", %{dir: dir, out: out} do
    # both with output: :comb: the answerer's ack from k in the same cycle, but k from the asker's state (ask/2), its
    # seen from its own state
    {pkg, _gw} = package(dir, """
      definstance asker, on: :fpga do
        input(:ack) |> to_clocked(:sys) |> transform(0, &ask/2, output: :comb) |> output(:k)
      end

      definstance answerer, on: :fpga do
        {input(:k), input(:seen)} |> to_clocked(:sys) |> answer_both() |> transform(255, &answer/2, output: :comb)
        |> output([:ack, :seen])
      end
    """, """
      @spec answer_both({u8, u8}) :: u8
      def answer_both({k, _}) do
        k
      end
    """)

    compile!(dir, ["pkg.ex", "circuits.ex"])
    wirings = for f <- Path.wildcard(Path.join(out, "*.wiring")), into: %{}, do: (w = read_json!(f); {w["name"], w})
    # (ack from k, through a function of both that gives k alone; seen from the state alone)
    assert [%{"through" => [[%{"name" => "k"}], []]}] = wirings["#{pkg}.Circuits.answerer"]["outputs"]
    assert {_, 0} = manifest(out)
  end

  test "the manifest: a wire read is driven, on its driver's clock, and a loop has a register", %{dir: dir, out: out} do
    for {circuits, message} <- [
          # (the answerer's ack from k in the same cycle too)
          {"""
             definstance asker, on: :fpga do
               input(:ack) |> to_clocked(:sys) |> transform(0, &ask/2, output: :comb) |> output(:k)
             end

             definstance answerer, on: :fpga do
               input(:k) |> to_clocked(:sys) |> transform(255, &answer/2, output: :comb) |> output([:ack, :seen])
             end
           """, :ok},
          # (seen from k alone in the same cycle, though the step takes seen too; k from seen through a register)
          {"""
             definstance asker, on: :fpga do
               {input(:seen), input(:seen)} |> to_clocked(:sys) |> transform(0, &first/2) |> output(:k)
             end

             definstance mixer, on: :fpga do
               {input(:k), input(:seen)} |> to_clocked(:sys) |> transform(0, &first/2, output: :comb) |> output(:seen)
             end
           """, :ok},
          # (the asker's k from ack in the same cycle too)
          {"""
             definstance asker, on: :fpga do
               input(:ack) |> to_clocked(:sys) |> transform(0, &ask_now/2, output: :comb) |> output(:k)
             end

             definstance answerer, on: :fpga do
               input(:k) |> to_clocked(:sys) |> transform(255, &answer/2, output: :comb) |> output([:ack, :seen])
             end
           """, ~r/the wires (k -> ack -> k|ack -> k -> ack) of wires\d+ make a loop in one cycle; put a register in it/},
          # (one definstance alone: its own wire)
          {"""
             definstance answerer, on: :fpga do
               input(:ack) |> to_clocked(:sys) |> output(:ack)
             end
           """, ~r/the wires ack -> ack of wires\d+ make a loop in one cycle/},
          {"""
             definstance asker, on: :fpga do
               input(:ack) |> to_clocked(:sys) |> transform(0, &ask/2, output: :comb) |> output(:k)
             end
           """, ~r/Circuits.asker reads the wire ack of wires\d+, but no circuit drives it/},
          {"""
             definstance asker, on: :fpga do
               input(:ack) |> to_clocked(:sys) |> transform(0, &ask/2, output: :comb) |> output(:k)
             end

             definstance answerer, on: :fpga do
               clock_domain(:fast, clock: :fclk, reset: :frst)
               input(:k, clock: :fast) |> to_clocked(:fast) |> transform(255, &answer/2) |> output([:fack, :fseen])
             end
           """, ~r/the wire k of wires\d+ is driven on the clock sys \(.*asker\), read on fclk \(.*answerer\)/}
        ] do
      File.rm_rf!(out)
      File.mkdir_p!(out)
      {_pkg, _gw} = package(dir, circuits)
      compile!(dir, ["pkg.ex", "circuits.ex"])
      {log, status} = manifest(out)

      if message == :ok,
        do: assert(status == 0, log),
        else: assert(status != 0 and log =~ message, log)
    end
  end

  test "a wire is the package's own; its driver gives a clocked signal", %{dir: dir} do
    {pkg, _gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])

    # another module, not one of the package's circuits
    File.write!(Path.join(dir, "app.ex"), """
    defmodule #{pkg}.App do
      use EHLS, blocks: [#{pkg}]
      definstance looks, on: :fpga do
        input(:k) |> output(:shown)
      end
    end
    """)

    error = assert_raise CompileError, fn -> compile!(dir, ["app.ex"]) end
    assert Exception.message(error) =~ "unknown endpoint :k"

    # a pin's level, not synchronized: no clocked signal
    package(dir, """
      definstance asker, on: :fpga do
        input(:pin) |> output(:ack)
      end
    """)

    Code.compile_file(Path.join(dir, "pkg.ex"))
    error = assert_raise CompileError, fn -> compile!(dir, ["circuits.ex"]) end
    assert Exception.message(error) =~ "output :ack drives a wire: give it a clocked signal"
  end

  test "a step's outputs: the arguments each comes from, by its logic" do
    lanes = fn body ->
      {mlir, _} = EHLS.MLIR.function("step", [{:a, {1, false}}, {:s, {8, false}}], {:tuple, [{8, false}, {8, false}]},
                                     body, [], 64, :comb)
      EHLS.MLIR.lane_inputs(mlir)
    end

    # (a select of one value either way, written twice: that value)
    assert lanes.(quote(do: if(a == 1, do: {s, s + 1}, else: {s, s}))) == [MapSet.new([1]), MapSet.new([0, 1])]
    assert lanes.(quote(do: if(a == 1, do: {s + 1, s}, else: {s, s}))) == [MapSet.new([0, 1]), MapSet.new([1])]
    assert lanes.(quote(do: {s, a})) == [MapSet.new([1]), MapSet.new([0])]
    assert lanes.(quote(do: {7, s})) == [MapSet.new(), MapSet.new([1])]
    # (not one block of SSA lines: not known)
    assert EHLS.MLIR.lane_inputs("hw.module @m(in %arg0: i1, out value0 : i1) {\n  %v = foo.bar %arg0 {x} : i1\n  hw.output %v : i1\n}\n") == nil
  end

  test "a wire is no clock or reset", %{dir: dir} do
    package(dir, """
      definstance asker, on: :fpga do
        clock_domain(:fast, clock: :fclk, reset: [:ack])
        input(:fack, clock: :fast) |> to_clocked(:fast) |> transform(0, &ask/2, output: :comb) |> output(:fk)
      end
    """)

    Code.compile_file(Path.join(dir, "pkg.ex"))
    error = assert_raise CompileError, fn -> compile!(dir, ["circuits.ex"]) end
    assert Exception.message(error) =~ ":ack is a wire of its package, a level in its circuits' cycle; not a reset"
  end

  test "a wire is 1 to 64 bits" do
    defmodule BadWire do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "bad_wire"
      def blocks, do: %{}
      def peripherals, do: []
      def circuits, do: []
      def endpoints(_), do: %{w: {:wire, 0}}
    end

    error = assert_raise ArgumentError, fn -> EHLS.Blocks.describe(BadWire, [], __ENV__) end
    assert Exception.message(error) =~ "w: a wire is 1 to 64 bits, got 0"
  end

  # (Migen, LiteX and Icarus: the job that installs test/requirements.txt)
  @tag :circt
  test "the SoC backend: two steps joined both ways in the same cycle, in :sys and on a pin's clock", %{dir: dir, out: out} do
    {_pkg, gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])
    priv = to_string(:code.priv_dir(:elixir_hls))
    assert {_, 0} = manifest(out)

    for mlir <- Path.wildcard(Path.join(out, "*.comb.mlir")) do
      assert {_, 0} = System.cmd("bash", [Path.join(priv, "compile_comb.sh"), mlir, String.replace_suffix(mlir, ".mlir", ".sv")],
                                 stderr_to_stdout: true)
    end

    script = Path.expand("sim_wires.py", __DIR__)
    {log, status} = System.cmd("python3", [script, out, gw], stderr_to_stdout: true)
    assert status == 0, log
    assert log =~ "sim_wires: passed"
  end
end
