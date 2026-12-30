defmodule EHLS.WiringTest do
  use ExUnit.Case

  @gpio """
  use EHLS, blocks: [{EHLS.GPIO,
    in: [a: "j5:0", b: "j5:1", clk: "j5:5", reset: "j5:6"],
    out: [x: "j5:2", y: "j5:3", z: "j5:4", w: "j5:7", q: "j6:0"],
    groups: [bus: [:a, :b], out_bus: [:x, :y]]}]
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_wiring_#{System.unique_integer([:positive])}")
    env = %{"EHLS_OUT_DIR" => dir, "EHLS_SOC" => "litex"}
    previous = Map.new(env, fn {name, _} -> {name, System.get_env(name)} end)
    System.put_env(env)

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  defp fixture(body) do
    name = "WiringFixture#{System.unique_integer([:positive])}"
    Code.compile_string("defmodule #{name} do\n#{@gpio}\n#{body}\nend")
  end

  # the state's registers as declared (EHLS.Range narrows them otherwise): for the packing of the declared fields
  defp declared_widths do
    System.put_env("EHLS_NARROW_STATE", "0")
    on_exit(fn -> System.delete_env("EHLS_NARROW_STATE") end)
  end

  defp manifest(dir) do
    script = Path.join(to_string(:code.priv_dir(:elixir_hls)), "gen_manifest.py")
    System.cmd("python3", [script, dir], stderr_to_stdout: true)
  end

  test "emits a combinational pin bus and explicitly registered value stages", %{dir: dir} do
    fixture("""
    @spec invert(u1) :: u1
    def invert(bit) do
      if bit == 0, do: 1, else: 0
    end

    @spec inverter(u1) :: u1
    definstance inverter(bit), on: :fpga do
      invert(bit)
    end

    definstance panel, on: :fpga do
      input(:bus) |> output(:out_bus)
      input(:a) |> sync(:sys) |> inverter() |> reg(:sys, initial: 1) |> output(:z)
    end
    """)

    assert {_, 0} = manifest(dir)
    assert [level] = File.read!(Path.join(dir, "pipelines.json")) |> JSON.decode!()
    assert level["name"] == "inverter"
    assert level["level"]
    assert [circuit] = File.read!(Path.join(dir, "wirings.json")) |> JSON.decode!()
    assert Enum.map(circuit["nodes"], & &1["op"]) == ["input", "input", "sync", "comb", "reg"]
    assert [bus, _] = circuit["outputs"]
    assert Enum.map(bus["ports"], & &1["name"]) == ["x", "y"]
    assert Enum.map(hd(circuit["nodes"])["ports"], & &1["name"]) == ["a", "b"]
    assert [comb] = Path.wildcard(Path.join(dir, "*.comb.mlir"))
    assert File.read!(comb) =~ "hw.output"
    assert [gpio] = File.read!(Path.join(dir, "packages.json")) |> JSON.decode!()
    assert gpio["level_outputs"] == ["x", "y", "z"]
    assert [_bit, "stage"] = gpio["table"]["z"]
  end

  test "lowers imported and qualified Bitwise functions in a clocked circuit", %{dir: dir} do
    fixture("""
    import Bitwise, only: [bxor: 2]
    alias Bitwise, as: Bits

    @spec step(u1, s2) :: {[u1], s2}
    def step(bit, state) do
      {[bxor(bit, 1)], Bits.bnot(state)}
    end

    definstance circuit, on: :fpga do
      input(:a) |> sync(:sys) |> transform(0, &step/2) |> output(:x)
    end
    """)

    assert [mlir] = Path.wildcard(Path.join(dir, "*.comb.mlir"))
    assert length(Regex.scan(~r/arith.xori/, File.read!(mlir))) == 2
  end

  @tag :circt
  test "emits a multiway combinational selection that Icarus can simulate", %{dir: dir} do
    fixture("""
    @spec choose(u2) :: u2
    def choose(index) do
      case index do
        0 -> 2
        1 -> 3
        2 -> 0
        _ -> 1
      end
    end

    definstance circuit, on: :fpga do
      input(:bus) |> choose() |> output(:out_bus)
    end
    """)

    assert [mlir] = Path.wildcard(Path.join(dir, "*.comb.mlir"))
    module = Path.basename(mlir, ".comb.mlir")
    rtl = Path.join(dir, "choice.sv")
    script = Path.join(to_string(:code.priv_dir(:elixir_hls)), "compile_comb.sh")
    assert {_, 0} = System.cmd("bash", [script, mlir, rtl], stderr_to_stdout: true)
    bench = Path.join(dir, "bench.sv")
    File.write!(bench, """
    module bench;
      reg [63:0] arg0 = 0;
      wire [63:0] value;
      #{module} dut(.arg0(arg0), .value(value));
      initial begin
        #1; if (value !== 2) $fatal(1);
        arg0 = 1;
        #1; if (value !== 3) $fatal(1);
        arg0 = 2;
        #1; if (value !== 0) $fatal(1);
        arg0 = 3;
        #1; if (value !== 1) $fatal(1);
      end
    endmodule
    """)
    sim = Path.join(dir, "sim")
    assert {_, 0} = System.cmd("iverilog", ["-g2012", "-s", "bench", "-o", sim, rtl, bench], stderr_to_stdout: true)
    assert {_, 0} = System.cmd("vvp", [sim], stderr_to_stdout: true)
  end

  test "records whether the wiring's registers may share flip-flops", %{dir: dir} do
    body = """
    definstance circuit, on: :fpga do
      input(:a) |> reg(:sys) |> output(:x)
    end
    """

    recorded = fn ->
      File.rm_rf!(dir)
      fixture(body)
      assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
      JSON.decode!(File.read!(wiring))["merge_registers"]
    end

    assert recorded.() == true
    Application.put_env(:elixir_hls, :merge_registers, false)

    try do
      assert recorded.() == false
      System.put_env("EHLS_MERGE_REGISTERS", "1")
      assert recorded.() == true
      System.put_env("EHLS_MERGE_REGISTERS", "no")
      assert_raise ArgumentError, ~r/EHLS_MERGE_REGISTERS=no/, fn -> EHLS.merge_registers?() end
    after
      Application.delete_env(:elixir_hls, :merge_registers)
      System.delete_env("EHLS_MERGE_REGISTERS")
    end
  end

  @tag :circt
  test "tells which output bits of a combinational module are the same bit", %{dir: dir} do
    fixture("""
    import Bitwise

    @spec step(u1, {u3, u1}) :: {[{u1, u1}], {u3, u1}}
    def step(bit, {count, last}) do
      next = count + bit
      {[{next &&& 1, last}], {next, bit}}
    end

    definstance circuit, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, 0}, &step/2) |> output(:out_bus)
    end
    """)

    assert [mlir] = Path.wildcard(Path.join(dir, "*.comb.mlir"))
    script = Path.join(to_string(:code.priv_dir(:elixir_hls)), "compile_comb.sh")
    assert {_, 0} = System.cmd("bash", [script, mlir], stderr_to_stdout: true)
    drivers = Path.rootname(mlir, ".mlir") <> ".drivers.json"
    assert %{"outputs" => [low, last, count, next_last], "rtl_sha256" => hash} = JSON.decode!(File.read!(drivers))
    sv = Path.rootname(mlir, ".mlir") <> ".sv"
    assert hash == Base.encode16(:crypto.hash(:sha256, File.read!(sv)), case: :lower)
    assert Enum.map([low, last, count, next_last], &length/1) == [64, 64, 64, 64]
    # the output's bit is the next count's lowest bit, its upper bits zero
    assert hd(low) == hd(count) and match?(["v", _, 0], hd(count))
    assert Enum.drop(low, 1) == List.duplicate([0], 63)
    # the state's `last` passes through to the output; the next `last` is the input bit
    assert hd(last) == ["in", 2, 0] and hd(next_last) == ["in", 0, 0]

    # with sharing off no table is made, and an old one is not left beside the new RTL
    assert {_, 0} = System.cmd("bash", [script, mlir], env: [{"EHLS_MERGE_REGISTERS", "0"}], stderr_to_stdout: true)
    refute File.exists?(drivers)
  end

  test "does not replace a local function named like a Bitwise function", %{dir: dir} do
    fixture("""
    import Bitwise, only: [&&&: 2]
    @spec bxor(u1, u1) :: u1
    def bxor(x, y), do: x &&& y

    @spec step(u1, u1) :: {[u1], u1}
    def step(bit, state) do
      {[bxor(bit, state)], bit}
    end

    definstance circuit, on: :fpga do
      input(:a) |> sync(:sys) |> transform(0, &step/2) |> output(:x)
    end
    """)

    assert [mlir] = Path.wildcard(Path.join(dir, "*.comb.mlir"))
    assert File.read!(mlir) =~ "arith.andi"
    refute File.read!(mlir) =~ "arith.xori"
  end

  test "lowers consecutive clocked transforms with separate state and output resets", %{dir: dir} do
    fixture("""
    @reset 2
    @spec shift(u1, u2) :: {[u1], u2}
    def shift(bit, state) do
      {[if(state == 0, do: 1, else: 0)], state + bit}
    end

    definstance circuit, on: :fpga do
      clocked = input(:a) |> sync(:sys)
      clocked
      |> transform(@reset, &shift/2, initial: 1)
      |> transform(0, &shift/2)
      |> output(:x)
    end
    """)

    assert {_, 0} = manifest(dir)
    assert [circuit] = File.read!(Path.join(dir, "wirings.json")) |> JSON.decode!()

    assert [_, %{"op" => "sync", "clock" => "sys"},
            %{"op" => "clocked_transform", "source" => 1, "initial" => 1, "state_initial" => 2},
            %{"op" => "clocked_transform", "source" => 2, "initial" => 0, "state_initial" => 0}] =
             circuit["nodes"]

    assert [%{"source" => 3}] = circuit["outputs"]
    assert [_, _] = modules = Path.wildcard(Path.join(dir, "*.comb.mlir"))

    for module <- modules do
      assert File.read!(module) =~
               "in %arg0: i64, in %arg1: i64, out value0 : i64, out value1 : i64"
    end
  end

  test "preserves the clock through registers and permits a unary transform and binding", %{dir: dir} do
    declared_widths()
    fixture("""
    @reset 2
    @spec transform(u1) :: u1
    def transform(bit) do
      bit
    end

    @spec step(u1, s3) :: {[u1], s3}
    def step(bit, state) do
      {[bit], state}
    end

    definstance circuit, on: :fpga do
      transform = input(:a) |> sync(:sys) |> transform()
      transform |> reg(:sys) |> transform(-@reset, &step/2) |> output(:x)
    end
    """)

    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    assert [_, _, %{"op" => "comb"}, %{"op" => "reg", "clock" => "sys"},
            %{"op" => "clocked_transform", "state_initial" => 6}] =
             JSON.decode!(File.read!(wiring))["nodes"]
  end

  test "identifies an out-of-range positional state reset" do
    assert_raise CompileError, ~r/initial state must fit in u2/, fn ->
      fixture("""
      @spec step(u1, u2) :: {[u1], u2}
      def step(bit, state) do
        {[bit], state}
      end

      definstance circuit, on: :fpga do
        input(:a) |> sync(:sys) |> transform(5, &step/2, initial: 1) |> output(:x)
      end
      """)
    end
  end

  test "converts clocked signals to values without registers and supports tick-triggered capture", %{dir: dir} do
    fixture("""
    definstance circuit, on: :fpga do
      clocked = input(:a) |> sync(:sys)
      clocked |> to_value() |> reg(:sys) |> output(:x)
      held = clocked |> to_value(initial: 1, on: ticks(1_000))
      changes(held, :both) |> run()
    end
    """)

    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    circuit = JSON.decode!(File.read!(wiring))
    assert [_, _, direct, register, sample, held] = circuit["nodes"]
    assert direct == %{"op" => "to_value", "source" => 1, "synchronous" => true, "width" => 1}
    refute Map.has_key?(register, "clock")
    assert %{"op" => "sample", "initial" => 1, "rate" => 1_000} = sample
    refute Map.has_key?(sample, "clock")
    assert %{"op" => "to_value", "source" => 4, "synchronous" => true} = held
    assert [%{"source" => 5}] = circuit["taps"]
  end

  test "requires an explicit clock annotation before reading a clocked value" do
    assert_raise CompileError, ~r/to_value\(\) requires a clocked signal/, fn ->
      fixture("""
      definstance circuit, on: :fpga do
        input(:a) |> sync(:sys) |> to_value() |> to_value() |> output(:x)
      end
      """)
    end
  end

  test "reports invalid to_value options at the call site" do
    for {options, description} <- [
          {"on: ticks(1_000), init: 0", "to_value accepts only on: and initial:"},
          {"on: ticks(0)", "ticks expects a positive integer rate"},
          {"initial: 0", "initial: requires on: ticks(rate) or an event; use to_value() for a direct read"},
          {"[]", "use to_value() for a direct read or pass on: ticks(rate)"},
          {"on: nil", "to_value expects on: ticks(rate)"}
        ] do
      error =
        assert_raise CompileError, fn ->
          fixture("""
          definstance circuit, on: :fpga do
            input(:a)
            |> to_value(#{options})
            |> output(:x)
          end
          """)
        end

      assert error.description == "definstance circuit: " <> description
      assert error.line == 9
    end
  end

  test "lets a local unary function keep the name to_value", %{dir: dir} do
    fixture("""
    @spec to_value(u1) :: u1
    def to_value(bit) do
      bit
    end

    definstance circuit, on: :fpga do
      input(:a) |> to_value() |> output(:x)
    end
    """)

    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    assert [_, %{"op" => "comb"}] = JSON.decode!(File.read!(wiring))["nodes"]
  end

  test "selects every matching clocked cycle with a typed predicate", %{dir: dir} do
    fixture("""
    @spec selected(u1) :: u1
    def selected(bit) do
      if bit == 1, do: 1, else: 0
    end

    definstance circuit, on: :fpga do
      input(:a)
      |> sync(:sys)
      |> to_stream(when: &selected/1, buffer: 4, overflow: :drop)
      |> run()
    end
    """)

    assert {_, 0} = manifest(dir)
    assert [wiring] = File.read!(Path.join(dir, "wirings.json")) |> JSON.decode!()
    assert [_, _, %{"op" => "comb", "source" => 1, "width" => 1}] = wiring["nodes"]
    assert [%{"name" => tap, "source" => 1, "condition" => 2}] = wiring["taps"]
    assert [pipeline] = File.read!(Path.join(dir, "pipelines.json")) |> JSON.decode!()
    assert [%{"block" => "hw__event_stream", "args" => [^tap, 4, false]} | _] = pipeline["stages"]
  end

  test "reports an oversized clocked payload before asking for a predicate" do
    assert_raise CompileError, ~r/supports scalar payloads up to 32 bits/, fn ->
      fixture("""
      @spec widen(u1) :: u48
      def widen(bit) do
        bit
      end

      definstance circuit, on: :fpga do
        input(:a) |> sync(:sys) |> widen()
        |> to_stream(buffer: 4, overflow: :drop) |> run()
      end
      """)
    end
  end

  test "rejects a predicate whose result is wider than one bit" do
    assert_raise CompileError, ~r/predicate must accept u1 and return u1/, fn ->
      fixture("""
      @spec selected(u1) :: u2
      def selected(bit) do
        bit
      end

      definstance circuit, on: :fpga do
        input(:a) |> sync(:sys)
        |> to_stream(when: &selected/1, buffer: 4, overflow: :drop) |> run()
      end
      """)
    end
  end

  test "buffers FPGA events into a stream with the scalar payload type", %{dir: dir} do
    fixture("""
    @spec widen(u1) :: u2
    def widen(bit) do
      bit + 1
    end

    @spec consume(u2) :: u2
    def consume(word) do
      word
    end

    definstance circuit, on: :fpga do
      edge = input(:a) |> sync(:sys) |> widen() |> to_event(on: :change)
      buffered = edge |> to_stream(buffer: 4, overflow: :drop)
      buffered |> map(&consume/1) |> run()
    end
    """)

    assert {_, 0} = manifest(dir)
    assert [wiring] = File.read!(Path.join(dir, "wirings.json")) |> JSON.decode!()
    assert [%{"name" => tap, "source" => 3}] = wiring["taps"]
    assert [pipeline] = File.read!(Path.join(dir, "pipelines.json")) |> JSON.decode!()
    assert [%{"block" => "hw__event_stream", "args" => [^tap, 4, false]} | _] = pipeline["stages"]
  end

  test "preserves a user-defined to_stream in a CPU pipeline" do
    fixture("""
    @spec to_stream(u32, u32) :: u32
    def to_stream(word, mask) do
      word + mask
    end

    @spec circuit(stream(u32)) :: stream(u32)
    definstance circuit(words), on: :cpu do
      words |> map(&to_stream(&1, 1))
    end
    """)
  end

  test "explains nested to_stream calls and stream inputs" do
    for {body, message} <- [
          {"zip(ticks(1_000), event |> to_stream(buffer: 2, overflow: :drop)) |> run()",
           ~r/bind the result of to_stream to a stream variable/},
          {"ticks(1_000) |> to_stream(buffer: 2, overflow: :drop) |> run()",
           ~r/to_stream requires an FPGA event source/}
        ] do
      assert_raise CompileError, message, fn ->
        fixture("""
        definstance circuit, on: :fpga do
          event = input(:a) |> sync(:sys) |> to_event(on: :change)
          #{body}
        end
        """)
      end
    end
  end

  test "requires an explicit FIFO size and overflow policy" do
    assert_raise CompileError, ~r/to_stream requires a positive buffer/, fn ->
      fixture("""
      definstance circuit, on: :fpga do
        input(:a) |> sync(:sys) |> to_event(on: :change) |> to_stream(buffer: 2) |> run()
      end
      """)
    end
  end

  test "holds the payload of a named change event", %{dir: dir} do
    fixture("""
    definstance circuit, on: :fpga do
      changed = input(:a) |> sync(:sys) |> to_event(on: :change)
      changed |> to_value(initial: 1) |> output(:x)
    end
    """)

    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    circuit = JSON.decode!(File.read!(wiring))
    assert [_, _, %{"op" => "to_event", "edge" => "change"},
            %{"op" => "event_hold", "source" => 2, "initial" => 1}] = circuit["nodes"]
  end

  test "explains how to sample a held event" do
    assert_raise CompileError, ~r/on: ticks\(rate\) requires a value; hold the event/, fn ->
      fixture("""
      definstance circuit, on: :fpga do
        input(:a)
        |> sync(:sys)
        |> to_event(on: :change)
        |> to_value(on: ticks(1_000))
        |> output(:x)
      end
      """)
    end
  end

  test "rejects asynchronous event sources and wiring events directly to GPIO" do
    for {source, message} <- [
          {"input(:a) |> to_event(on: :rising)", ~r/requires a synchronized value/},
          {"input(:a) |> sync(:sys) |> to_event(on: :falling)", ~r/an event must be converted/}
        ] do
      assert_raise CompileError, message, fn ->
        fixture("""
        definstance circuit, on: :fpga do
          #{source} |> output(:x)
        end
        """)
      end
    end
  end

  test "compiles the SPI example with a registered pin word and idle reset", %{dir: dir} do
    Code.compile_file(Path.expand("../examples/clocked_spi.ex", __DIR__))

    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    circuit = JSON.decode!(File.read!(wiring))
    assert [_, _, %{"op" => "clocked_transform", "initial" => 1,
                       "state_initial" => 16, "width" => 3}] = circuit["nodes"]
    assert [%{"source" => 2, "ports" => ports}] = circuit["outputs"]
    assert Enum.map(ports, & &1["name"]) == ["cs_n", "sck", "mosi"]
  end

  test "holds a typed stream in a GPIO value without a CPU output", %{dir: dir} do
    fixture("""
    @spec narrow(u32) :: u2
    def narrow(word) do
      word
    end

    definstance circuit, on: :fpga do
      words = ticks(1_000) |> map(&narrow/1)
      held = words |> to_value(type: :u2, initial: 3)
      held |> output(:out_bus)
    end
    """)

    assert {_, 0} = manifest(dir)
    assert [wiring] = File.read!(Path.join(dir, "wirings.json")) |> JSON.decode!()
    assert [%{"op" => "stream_hold", "name" => name, "width" => 2, "initial" => 3}] =
             wiring["nodes"]
    assert [%{"source" => 0}] = wiring["outputs"]
    assert [pipeline] = File.read!(Path.join(dir, "pipelines.json")) |> JSON.decode!()
    assert %{"block" => "hw__stream_hold", "args" => [^name]} = List.last(pipeline["stages"])
    assert pipeline["output"] == nil
  end

  test "binds a hold when its source is a level-to-stream conversion", %{dir: dir} do
    fixture("""
    definstance circuit, on: :fpga do
      held = input(:a) |> sync(:sys) |> changes(:rising) |> to_value(type: :u1)
      held |> output(:x)
    end
    """)

    assert {_, 0} = manifest(dir)
    assert [pipeline] = File.read!(Path.join(dir, "pipelines.json")) |> JSON.decode!()
    assert Enum.map(pipeline["stages"], & &1["block"]) == ["level_changes", "hw__stream_hold"]
  end

  test "holds a buffered event stream in a named value", %{dir: dir} do
    fixture("""
    definstance circuit, on: :fpga do
      event = input(:a) |> sync(:sys) |> to_event(on: :change)
      held = event |> to_stream(buffer: 2, overflow: :drop) |> to_value(type: :u1)
      held |> output(:x)
    end
    """)

    assert {_, 0} = manifest(dir)
    assert [pipeline] = File.read!(Path.join(dir, "pipelines.json")) |> JSON.decode!()
    assert Enum.map(pipeline["stages"], & &1["block"]) == ["hw__event_stream", "hw__stream_hold"]
  end

  test "rejects invalid or unconnected stream holds" do
    for {body, message} <- [
          {"EHLS.PubSub.subscribe(:topic) |> to_value(type: :u2) |> output(:out_bus)",
           ~r/requires a known input type/},
          {"ticks(1_000) |> to_value(type: :foo) |> output(:out_bus)",
           ~r/requires type: for a scalar/},
          {"held = ticks(1_000) |> to_value(type: :u32)",
           ~r/result must feed a value output or another stream conversion/},
          {"ticks(1_000) |> hw__stream_hold(:fake)", ~r/hw__stream_hold.*neither/}
        ] do
      assert_raise CompileError, message, fn ->
        fixture("definstance circuit, on: :fpga do\n#{body}\nend")
      end
    end
  end

  test "rejects a stray CPU output beside a stream hold" do
    assert_raise CompileError, ~r/a stream beside a stream conversion is unconnected/, fn ->
      fixture("""
      @spec narrow(u32) :: u2
      def narrow(word) do
        word
      end

      definstance circuit, on: :fpga do
        ticks(1_000) |> map(&narrow/1) |> to_value(type: :u2) |> output(:out_bus)
        ticks(2_000)
      end
      """)
    end
  end

  test "diagnoses typed to_value in a CPU instance" do
    assert_raise CompileError, ~r/value wiring is FPGA-only/, fn ->
      fixture("""
      @spec circuit(stream(u32)) :: stream(u32)
      definstance circuit(words), on: :cpu do
        words |> to_value(type: :u32)
      end
      """)
    end
  end

  test "registers a stream transfer as a typed valid and payload pair", %{dir: dir} do
    fixture("""
    @spec step({u1, u32}, u2) :: {[u2], u2}
    def step({valid, word}, state) do
      next = if valid == 1, do: word, else: state
      {[next], next}
    end

    definstance circuit, on: :fpga do
      accepted = ticks(1_000) |> to_clocked(:sys, type: :u32, initial: 7)
      accepted |> transform(0, &step/2) |> output(:out_bus)
    end
    """)

    assert {_, 0} = manifest(dir)
    assert [wiring] = File.read!(Path.join(dir, "wirings.json")) |> JSON.decode!()
    assert [%{"op" => "stream_hold", "mode" => "clocked", "initial" => 7},
            %{"op" => "clocked_transform", "input_fields" => [1, 32]}] = wiring["nodes"]
    assert [mlir] = Path.wildcard(Path.join(dir, "*.comb.mlir"))
    assert File.read!(mlir) =~ "in %arg0: i64, in %arg1: i64, in %arg2: i64"
  end

  test "creates an event on every accepted stream element", %{dir: dir} do
    fixture("""
    @spec low(u32) :: u2
    def low(word) do
      word
    end

    definstance circuit, on: :fpga do
      events = ticks(1_000) |> map(&low/1) |> to_event(on: :accept, type: :u2)
      events |> to_value(initial: 3) |> output(:out_bus)
    end
    """)

    assert {_, 0} = manifest(dir)
    assert [wiring] = File.read!(Path.join(dir, "wirings.json")) |> JSON.decode!()
    assert [%{"op" => "stream_hold", "mode" => "event"},
            %{"op" => "event_hold", "source" => 0, "initial" => 3}] = wiring["nodes"]
  end

  test "buffers inline stream acceptance events", %{dir: dir} do
    fixture("""
    definstance circuit, on: :fpga do
      ticks(1_000)
      |> to_event(on: :accept, type: :u32)
      |> to_stream(buffer: 4, overflow: :drop)
      |> run()
    end
    """)

    assert {_, 0} = manifest(dir)
    assert [wiring] = File.read!(Path.join(dir, "wirings.json")) |> JSON.decode!()
    assert [%{"source" => 0, "name" => tap}] = wiring["taps"]
    assert [pipeline] = File.read!(Path.join(dir, "pipelines.json")) |> JSON.decode!()
    assert [_, %{"block" => "hw__stream_hold"},
            %{"block" => "hw__event_stream", "args" => [^tap, 4, false]},
            %{"block" => "run"}] = pipeline["stages"]
  end

  test "reports invalid options and uses of stream acceptance events" do
    for {tail, message} <- [
          {"to_event(on: :accept, type: :u32, initial: 0) |> output(:x)",
           ~r/to_event\(on: :accept\) accepts only the type: option/},
          {"to_event(on: :accept, type: :u32) |> transform(0, &step/2) |> output(:x)",
           ~r/an event must be converted with to_value/}
        ] do
      assert_raise CompileError, message, fn ->
        fixture("""
        definstance circuit, on: :fpga do
          ticks(1_000) |> #{tail}
        end
        """)
      end
    end
  end

  test "rejects truncating a stream implicitly in a value hold" do
    assert_raise CompileError, ~r/u32.*u2|u2.*u32/, fn ->
      fixture("""
      definstance circuit, on: :fpga do
        ticks(1_000) |> to_value(type: :u2) |> output(:out_bus)
      end
      """)
    end
  end

  test "packs nested tuple inputs, state and output in field order", %{dir: dir} do
    declared_widths()
    fixture("""
    @spec pair(u1) :: {u1, {u1, u1}}
    def pair(bit) do
      {bit, {0, 1}}
    end

    @spec step({u1, {u1, u1}}, {s2, u1}) :: {[{u1, u1}], {s2, u1}}
    def step({a, {b, c}}, {saved, flag}) do
      {[{a, flag}], {saved + b, c}}
    end

    definstance circuit, on: :fpga do
      input(:a) |> sync(:sys) |> pair()
      |> transform({-1, 1}, &step/2, initial: {1, 0})
      |> output(:out_bus)
    end
    """)

    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    assert [_, _, %{"op" => "comb", "output_fields" => [1, 1, 1]},
            %{"op" => "clocked_transform", "input_fields" => [1, 1, 1],
              "state_fields" => [2, 1], "output_fields" => [1, 1],
              "state_initial" => 7, "initial" => 1}] = JSON.decode!(File.read!(wiring))["nodes"]
  end

  test "builds a tuple of values for a transform with a combinational output", %{dir: dir} do
    fixture("""
    @spec step({{u1, u1}, u1}, u2) :: {[{u2, u1}], u2}
    def step({{a, b}, c}, count) do
      {[{count + a, b &&& c}], count + 1}
    end

    definstance circuit, on: :fpga do
      {{input(:a) |> sync(:sys), input(:b) |> sync(:sys)}, input(:a) |> sync(:sys)}
      |> transform(0, &step/2, output: :comb, initial: {1, 0})
      |> output([:out_bus, :z])
    end
    """)

    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    nodes = JSON.decode!(File.read!(wiring))["nodes"]
    assert %{"op" => "tuple", "sources" => [1, 3], "width" => 2, "clock" => "sys"} = Enum.at(nodes, 4)
    assert %{"op" => "tuple", "sources" => [4, 6], "width" => 3, "clock" => "sys"} = Enum.at(nodes, 7)
    assert %{"op" => "clocked_transform", "output" => "comb", "input_fields" => [1, 1, 1],
             "output_fields" => [2, 1], "initial" => 1} = List.last(nodes)
  end

  test "reads an attribute named like a variable of a tuple parameter", %{dir: dir} do
    fixture("""
    @k 3

    @spec step({u1, u1}, u2) :: {[u2], u2}
    def step({k, b}, s) do
      z =
        cond do
          k == 1 -> @k
          true -> s
        end

      {[if(b == 1, do: @k, else: z)], k + b}
    end

    definstance circuit, on: :fpga do
      {input(:a) |> sync(:sys), input(:b) |> sync(:sys)} |> transform(0, &step/2) |> output(:out_bus)
    end
    """)

    assert [comb] = Path.wildcard(Path.join(dir, "*.comb.mlir"))
    assert File.read!(comb) =~ "3 : i"
  end

  test "keeps the transform output registered unless output: :comb", %{dir: dir} do
    fixture("""
    @spec step(u1, u1) :: {[u1], u1}
    def step(bit, s) do
      {[s], bit}
    end

    definstance circuit, on: :fpga do
      input(:a) |> sync(:sys) |> transform(0, &step/2, output: :reg) |> output(:z)
    end
    """)

    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    refute Map.has_key?(List.last(JSON.decode!(File.read!(wiring))["nodes"]), "output")
  end

  test "puts a transform's state outside the domain's reset with reset: false", %{dir: dir} do
    fixture("""
    @spec step(u1, u1) :: {[u1], u1}
    def step(bit, s) do
      {[s], bit}
    end

    definstance circuit, on: :fpga do
      a = input(:a) |> sync(:sys)
      a |> transform(0, &step/2, reset: false, output: :comb) |> output(:z)
      a |> transform(0, &step/2, reset: true) |> output(:y)
    end
    """)

    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    [kept, cleared] = Enum.filter(JSON.decode!(File.read!(wiring))["nodes"], &(&1["op"] == "clocked_transform"))
    assert %{"reset" => false, "output" => "comb"} = kept
    refute Map.has_key?(cleared, "reset")
  end

  test "rejects a transform reset: other than true or false" do
    error =
      assert_raise CompileError, fn ->
        fixture("""
        @spec step(u1, u1) :: {[u1], u1}
        def step(bit, s) do
          {[s], bit}
        end

        definstance circuit, on: :fpga do
          input(:a) |> sync(:sys) |> transform(0, &step/2, reset: :sys) |> output(:z)
        end
        """)
      end

    assert Exception.message(error) =~ "transform reset: is true or false, got :sys"
  end

  test "packs a clocked stream member of a tuple with its valid bit", %{dir: dir} do
    fixture("""
    @spec low(u32) :: u2
    def low(word), do: word

    @spec step({{u1, u2}, u1}, u2) :: {[u2], u2}
    def step({{valid, word}, a}, s) do
      {[s], if(valid == 1, do: word + a, else: s)}
    end

    definstance circuit, on: :fpga do
      {ticks(1_000) |> map(&low/1) |> to_clocked(:sys, type: :u2, initial: 0), input(:a) |> sync(:sys)}
      |> transform(0, &step/2)
      |> output(:out_bus)
    end
    """)

    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    assert %{"op" => "tuple", "fields" => [3, 1], "width" => 4} =
             Enum.find(JSON.decode!(File.read!(wiring))["nodes"], &(&1["op"] == "tuple"))
  end

  test "spreads a tuple over single-bit pins by its packed bits", %{dir: dir} do
    fixture("""
    definstance circuit, on: :fpga do
      {input(:bus), input(:a)} |> output([:x, :y, :z])
    end
    """)

    assert [_] = Path.wildcard(Path.join(dir, "*.wiring"))
  end

  test "cdc from an endpoint whose provider port has another name (an alias)", %{dir: dir} do
    name = "WiringAlias#{System.unique_integer([:positive])}"

    Code.compile_string("""
    defmodule #{name}.Ports do
      def soc, do: :litex
      def blocks, do: %{}
      def types, do: %{}
      def waits, do: []
      def gateware, do: "alias"

      def level_ports(_) do
        %{clk: %{direction: :in, width: 1, ports: [:clk_pin]},
          alias_pin: %{direction: :in, width: 1, ports: [:physical_pin]},
          z: %{direction: :out, width: 1, ports: [:z_pin]}}
      end
    end

    defmodule #{name} do
      use EHLS, blocks: [#{name}.Ports]

      definstance circuit, on: :fpga do
        clock_domain(:aux, clock: :clk)
        input(:alias_pin, clock: :aux) |> to_clocked(:aux) |> cdc(:sys, mode: :bit) |> output(:z)
      end
    end
    """)

    assert [_] = Path.wildcard(Path.join(dir, "*.wiring"))
  end

  test "keeps a register outside its domain's reset with reset: false", %{dir: dir} do
    fixture("""
    definstance circuit, on: :fpga do
      clock_domain(:aux, clock: :clk, reset: :reset)
      input(:a, clock: :aux) |> reg(:aux, initial: 1, reset: false) |> to_clocked(:aux)
      |> cdc(:sys, mode: :bit) |> output(:z)
      input(:b) |> sync(:sys) |> reg(:sys, initial: 1) |> output(:y)
    end
    """)

    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    [outside, inside] = Enum.filter(JSON.decode!(File.read!(wiring))["nodes"], &(&1["op"] == "reg"))
    assert %{"reset" => false, "initial" => 1} = outside
    refute Map.has_key?(inside, "reset")
  end

  test "a snapshot between domains with a reset has its own reset, from either domain (reset: true)", %{dir: dir} do
    fixture("""
    definstance circuit, on: :fpga do
      clock_domain(:aux, clock: :clk, reset: :reset)
      input(:bus, clock: :aux) |> to_clocked(:aux) |> cdc(:sys, mode: :snapshot) |> output(:out_bus)
    end
    """)

    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    assert [%{"reset" => true, "from" => "aux", "domain" => "sys"}] =
             Enum.filter(JSON.decode!(File.read!(wiring))["nodes"], &(&1["op"] == "cdc_snapshot"))
  end

  test "reports tuples across domains, endpoint lists of other widths and unknown transform outputs" do
    for {body, message} <- [
          {"""
           clock_domain(:aux, clock: :clk, reset: :reset)
           {input(:a) |> sync(:sys), input(:b, clock: :aux) |> to_clocked(:aux)} |> output(:out_bus)
           """, ~r/one clock domain/},
          {"{input(:bus), input(:a)} |> output([:z, :out_bus])", ~r/takes u1, u2 in order, got \{u2, u1\}/},
          {"input(:a) |> sync(:sys) |> transform(0, &step/2, output: :wire) |> output(:z)",
           ~r/output: is :reg or :comb/},
          {"{input(:bus), input(:a)} |> output([:out_bus, :x])", ~r/drive an endpoint once/},
          {"input(:a) |> reg(:sys, reset: :no) |> output(:z)", ~r/reg reset: is true or false/},
          {"input(:a) |> sync(:sys) |> reg(:sys, reset: false) |> output(:z)", ~r/reset: false takes a value/}
        ] do
      assert_raise CompileError, message, fn ->
        fixture("""
        @spec step(u1, u1) :: {[u1], u1}
        def step(bit, s) do
          {[s], bit}
        end

        definstance circuit, on: :fpga do
        #{body}
        end
        """)
      end
    end
  end

  @no_reset """
  @spec flip(u1, u1) :: {[u1], u1}
  def flip(a, s) do
    {[s], bxor(s, a)}
  end

  definstance circuit, on: :fpga do
    clock_domain(:aux, clock: :clk)
    clock_domain(:other, clock: :reset)
    input(:a, clock: :aux) |> to_clocked(:aux) |> reg(:aux, reset: false) |> transform(1, &flip/2)
    |> cdc(:sys, mode: :bit) |> output(:z)
    input(:b, clock: :aux) |> to_clocked(:aux) |> to_event(on: :change)
    |> cdc(:other, mode: :fifo, buffer: 4, overflow: :drop) |> to_clocked(:other, initial: 0) |> output([:w, :q])
  end
  """

  test "declares a domain without a reset", %{dir: dir} do
    fixture(@no_reset)
    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    assert %{"aux" => aux} = JSON.decode!(File.read!(wiring))["domains"]
    assert %{"clock" => %{"name" => "clk"}} = aux
    refute Map.has_key?(aux, "reset")
    assert {_, 0} = manifest(dir)

    for {body, message} <- [
          {"clock_domain(:aux, clock: :clk, reset: :clk)", ~r/unique clock_domain/},
          {"clock_domain(:aux, clock: :clk, reset: nil)", ~r/unknown endpoint nil/},
          {"clock_domain(:aux, clock: :clk)\ninput(:a, clock: :aux) |> reg(:aux, reset: false, reset: true) |> to_clocked(:aux) |> cdc(:sys, mode: :bit) |> output(:z)",
           ~r/reg reset: true, but clock domain :aux has no reset/},
          {"clock_domain(:aux, clock: :clk)\ninput(:a, clock: :aux) |> to_clocked(:aux) |> transform(1, &flip/2, reset: true) |> cdc(:sys, mode: :bit) |> output(:z)",
           ~r/transform reset: true, but clock domain :aux has no reset/},
          {"clock_domain(:aux, clock: :clk)\ninput(:a, clock: :aux) |> to_clocked(:aux) |> cdc(:sys, mode: :typo) |> output(:z)",
           ~r/cdc expects a u1 with mode: :bit/},
          {"clock_domain(:aux, clock: :clk)\ninput(:bus, clock: :aux) |> to_clocked(:aux) |> cdc(:sys, mode: :snapshot) |> output(:out_bus)",
           ~r/both domains with a reset or both without/},
          {"clock_domain(:aux, clock: :clk)\ninput(:b) |> sync(:sys) |> to_event(on: :change) |> cdc(:aux, mode: :fifo, buffer: 4, overflow: :drop) |> to_clocked(:aux) |> cdc(:sys, mode: :bit) |> output(:z)",
           ~r/both domains with a reset or both without/},
          {"clock_domain(:aux, reset: :reset)", ~r/unique clock_domain/},
          {"clock_domain(:aux, clock: :clk, reset: :bus)", ~r/unique clock_domain/}
        ] do
      assert_raise CompileError, message, fn ->
        fixture("@spec flip(u1, u1) :: {[u1], u1}\ndef flip(a, s) do\n{[s], bxor(s, a)}\nend\ndefinstance bad, on: :fpga do\n#{body}\ninput(:a) |> output(:x)\nend")
      end
    end
  end

  # (Migen, CIRCT and Icarus) the state from its initial value with no reset, kept through a reset of sys
  @tag :circt
  test "runs a domain without a reset", %{dir: dir} do
    fixture(@no_reset)
    priv = to_string(:code.priv_dir(:elixir_hls))

    for mlir <- Path.wildcard(Path.join(dir, "*.comb.mlir")) do
      assert {_, 0} = System.cmd("bash", [Path.join(priv, "compile_comb.sh"), mlir, String.replace_suffix(mlir, ".mlir", ".sv")],
                                 stderr_to_stdout: true)
    end

    {log, status} = System.cmd("python3", [Path.expand("sim_domain_no_reset.py", __DIR__), dir], stderr_to_stdout: true)
    assert status == 0, log
    assert log =~ "sim_domain_no_reset: passed"
  end

  test "declares an external domain and crosses bits, snapshots and events explicitly", %{dir: dir} do
    fixture("""
    definstance circuit, on: :fpga do
      clock_domain(:aux, clock: :clk, reset: :reset)
      data = input(:b, clock: :aux) |> to_clocked(:aux)
      data |> cdc(:sys, mode: :bit) |> output(:z)
      input(:bus, clock: :aux) |> to_clocked(:aux)
      |> cdc(:sys, mode: :snapshot) |> output(:out_bus)
      data |> to_event(on: :change) |> cdc(:sys, mode: :fifo, buffer: 4, overflow: :drop)
      |> to_clocked(:sys, initial: 1) |> output([:w, :q])
    end
    """)

    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    circuit = JSON.decode!(File.read!(wiring))
    assert %{"aux" => %{"clock" => %{"name" => "clk"}, "reset" => %{"name" => "reset"}}} =
             circuit["domains"]
    assert Enum.any?(circuit["nodes"], &match?(%{"op" => "cdc_bit", "domain" => "sys"}, &1))
    assert Enum.any?(circuit["nodes"], &match?(%{"op" => "cdc_snapshot", "from" => "aux", "width" => 2}, &1))
    assert Enum.any?(circuit["nodes"], &match?(%{"op" => "cdc_queue", "event" => true}, &1))
    assert %{"op" => "clock_event", "initial" => 1} = List.last(circuit["nodes"])
    assert {_, 0} = manifest(dir)
  end

  test "preserves tuple shape across a stream FIFO and value hold", %{dir: dir} do
    fixture("""
    @spec pair(u1) :: {u1, u1}
    def pair(bit) do
      {bit, 1}
    end

    @spec select({u1, u1}) :: u1
    def select({bit, _}) do
      bit
    end

    definstance circuit, on: :fpga do
      words = input(:a) |> sync(:sys) |> pair()
              |> to_stream(when: &select/1, buffer: 4, overflow: :drop)
      words |> to_value(type: {:u1, :u1}, initial: {0, 1}) |> output(:out_bus)
    end
    """)

    assert {_, 0} = manifest(dir)
    assert [wiring] = File.read!(Path.join(dir, "wirings.json")) |> JSON.decode!()
    assert %{"op" => "stream_hold", "fields" => [1, 1], "initial" => 2} = List.last(wiring["nodes"])
    assert [pipeline] = File.read!(Path.join(dir, "pipelines.json")) |> JSON.decode!()
    assert [%{"block" => "hw__event_stream", "fields" => [[1, false], [1, false]]},
            %{"block" => "hw__stream_hold"}] = pipeline["stages"]
  end

  test "allows explicit zero as a tuple reset", %{dir: dir} do
    fixture("""
    @spec pair(u32) :: {u1, u1}
    def pair(word) do
      {word, word}
    end

    definstance circuit, on: :fpga do
      ticks(1_000) |> map(&pair/1) |> to_event(on: :accept, type: {:u1, :u1})
      |> to_clocked(:sys, initial: 0) |> output([:x, :y, :z])
    end
    """)

    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    assert %{"op" => "clock_event", "initial" => 0} =
             List.last(JSON.decode!(File.read!(wiring))["nodes"])
  end

  test "does not let a raw GPIO input claim system clock synchronization" do
    assert_raise CompileError, ~r/input clock: :sys requires a port already synchronized to :sys/, fn ->
      fixture("""
      definstance circuit, on: :fpga do
        input(:a, clock: :sys) |> output(:x)
      end
      """)
    end
  end

  test "reports an unknown domain at the operation using it" do
    for operation <- ["input(:a, clock: :sus)",
                      "input(:a) |> to_clocked(:sus)", "input(:a) |> reg(:sus)"] do
      error =
        assert_raise CompileError, ~r/unknown clock domain :sus/, fn ->
          fixture("""
          definstance circuit, on: :fpga do
            #{operation} |> output(:x)
          end
          """)
        end

      assert error.line == 8
    end
  end

  test "converts a synchronized value without adding a register", %{dir: dir} do
    fixture("""
    definstance circuit, on: :fpga do
      input(:a) |> sync(:sys) |> to_value() |> to_clocked(:sys)
      |> to_clocked(:sys) |> output(:x)
    end
    """)

    assert [wiring] = Path.wildcard(Path.join(dir, "*.wiring"))
    assert [_, %{"op" => "sync"}, %{"op" => "to_value"},
            %{"op" => "to_clocked", "source" => 2, "clock" => "sys"}] =
             JSON.decode!(File.read!(wiring))["nodes"]
  end

  test "rejects implicit domain changes" do
    assert_raise CompileError, ~r/requires a synchronized value in that domain/, fn ->
      fixture("""
      definstance circuit, on: :fpga do
        clock_domain(:aux, clock: :a, reset: :b)
        input(:a, clock: :aux) |> to_clocked(:sys) |> output(:x)
      end
      """)
    end
  end

  test "rejects claiming an asynchronous input is a clocked signal" do
    assert_raise CompileError, ~r/requires a synchronized value/, fn ->
      fixture("""
      definstance circuit, on: :fpga do
        input(:a) |> to_clocked(:sys) |> output(:x)
      end
      """)
    end
  end

  test "shares a sampled level between a value output and a bound changes stream", %{dir: dir} do
    fixture("""
    @rate 1_000
    definstance events, on: :fpga do
      sampled = ticks(@rate) |> sample(input(:a) |> sync(:sys))
      sampled |> output(:z)
      events = sampled |> changes(:both)
      events |> run()
    end
    """)

    assert {_, 0} = manifest(dir)
    assert [wiring] = File.read!(Path.join(dir, "wirings.json")) |> JSON.decode!()
    assert [_, _, %{"op" => "sample", "rate" => 1000}] = wiring["nodes"]
    assert [%{"name" => name, "source" => 2}] = wiring["taps"]
    assert [%{"source" => 2}] = wiring["outputs"]
    assert [pipe] = File.read!(Path.join(dir, "pipelines.json")) |> JSON.decode!()

    assert [%{"block" => "level_changes", "args" => [^name, "both"]}, %{"block" => "run"}] =
             pipe["stages"]
  end

  test "passes a function-call changes source through a stream assignment", %{dir: dir} do
    fixture("""
    definstance events, on: :fpga do
      synced = input(:a) |> sync(:sys)
      y = changes(synced, :both)
      y |> run()
    end
    """)

    assert {_, 0} = manifest(dir)
    assert [pipe] = File.read!(Path.join(dir, "pipelines.json")) |> JSON.decode!()
    assert [%{"block" => "level_changes"}, %{"block" => "run"}] = pipe["stages"]
  end

  test "keeps a wired named level instance available to another instance", %{dir: dir} do
    fixture("""
    @spec keeper(u1) :: u1
    definstance keeper(bit), on: :fpga do
      bit
    end

    definstance direct, on: :fpga do
      input(:a) |> keeper() |> output(:x)
    end

    definstance watch, on: :fpga do
      changes(keeper(:value)) |> run()
    end
    """)

    assert {_, 0} = manifest(dir)
    assert [keeper, watch] = File.read!(Path.join(dir, "pipelines.json")) |> JSON.decode!()
    assert keeper["name"] == "keeper" and keeper["level"]
    assert [%{"block" => "hw__changes"}, %{"block" => "run"}] = watch["stages"]
  end

  test "rejects asynchronous edge detection, including a sample of a raw pad" do
    for expr <- [
          "changes(input(:a), :both)",
          "input(:a) |> changes(:both)",
          "changes(ticks(1_000) |> sample(input(:a)), :both)"
        ] do
      assert_raise CompileError, ~r/changes requires a synchronized level/, fn ->
        fixture("definstance bad, on: :fpga do\n (#{expr}) |> run()\nend")
      end
    end
  end

  test "rejects malformed GPIO groups with a GPIO diagnostic" do
    for groups <- [:src, [{"src", [:a]}]] do
      assert_raise ArgumentError, ~r/EHLS.GPIO: groups: expected a keyword list/, fn ->
        EHLS.GPIO.options(in: [a: "j5:0"], groups: groups)
      end
    end
  end

  test "rejects invalid widths, directions and duplicate physical output drivers", %{dir: dir} do
    assert_raise CompileError, ~r/expects u1, got u2/, fn ->
      fixture("definstance wrong, on: :fpga do\n input([:a, :b]) |> output(:x)\nend")
    end

    assert_raise CompileError, ~r/endpoint :a is not an out/, fn ->
      fixture("definstance wrong, on: :fpga do\n input(:b) |> output(:a)\nend")
    end

    fixture("""
    definstance duplicate, on: :fpga do
      input([:a, :b]) |> output(:out_bus)
      input(:a) |> output(:x)
    end
    """)

    assert {message, 1} = manifest(dir)
    assert message =~ "two stages claim x"
  end
end
