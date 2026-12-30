defmodule EHLS.StateWidthTest do
  # The registers of a clocked transform's state, narrowed to what the step can store or what of it is read
  # (EHLS.Range), against the declared widths.
  use ExUnit.Case

  @ports """
  defmodule Ports do
    def soc, do: :litex
    def blocks, do: %{}
    def types, do: %{}
    def waits, do: []
    def gateware, do: "ports"

    def level_ports(_) do
      %{command: %{direction: :in, width: 8, ports: [:command], clock: :sys},
        pins: %{direction: :out, width: PINS, ports: [:pins]}}
    end
  end
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_widths_#{System.unique_integer([:positive])}")
    env = %{"EHLS_OUT_DIR" => dir, "EHLS_SOC" => "litex", "EHLS_NARROW_STATE" => nil}
    previous = Map.new(env, fn {name, _} -> {name, System.get_env(name)} end)
    Enum.each(env, fn {name, nil} -> System.delete_env(name); {name, value} -> System.put_env(name, value) end)

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  # the module of `body` (step and its transform, its output `pins:` bits), compiled into its own directory;
  # gives the clocked transform's node
  defp transform(dir, body, opts) do
    out = Path.join(dir, "#{System.unique_integer([:positive])}")
    System.put_env("EHLS_OUT_DIR", out)
    if Keyword.get(opts, :declared), do: System.put_env("EHLS_NARROW_STATE", "0"), else: System.delete_env("EHLS_NARROW_STATE")
    name = "StateWidthFixture#{System.unique_integer([:positive])}"
    ports = @ports |> String.replace("defmodule Ports", "defmodule #{name}.Ports") |> String.replace("PINS", to_string(opts[:pins]))

    Code.compile_string("""
    #{ports}
    defmodule #{name} do
      use EHLS, blocks: [#{name}.Ports]
      import Bitwise
      #{body}
    end
    """)

    [wiring] = Path.wildcard(Path.join(out, "*.wiring"))
    node = JSON.decode!(File.read!(wiring))["nodes"] |> Enum.find(&(&1["op"] == "clocked_transform"))
    Map.put(node, "dir", out)
  end

  defp log(node), do: File.read!(Path.join(node["dir"], node["module"] <> ".state.log"))

  defp counter(reload) do
    """
    @reload #{reload}
    @spec step(u8, {u32, u1}) :: {[u1], {u32, u1}}
    def step(command, {count, _tick}) do
      start = command &&& 1

      {next, tick} =
        cond do
          count != 0 -> {count - 1, 0}
          start == 1 -> {@reload, 1}
          true -> {count, 0}
        end

      {[tick], {next, tick}}
    end

    definstance counter, on: :fpga do
      input(:command) |> to_clocked(:sys) |> transform({0, 0}, &step/2) |> output(:pins)
    end
    """
  end

  test "a counter reloaded from a build-time attribute takes the bits of the attribute", %{dir: dir} do
    assert %{"state_fields" => [18, 1], "state_width" => 19} = node = transform(dir, counter(249_999), pins: 1)
    assert log(node) =~ "field 0: u32 -> 18 bits (values 0..249999"
    assert %{"state_fields" => [5, 1]} = transform(dir, counter(16), pins: 1)
    assert %{"state_fields" => [32, 1]} = transform(dir, counter(16), pins: 1, declared: true)
  end

  test "the same source gives the same circuit description", %{dir: dir} do
    a = transform(dir, counter(1000), pins: 1) |> Map.drop(["dir", "module"])
    b = transform(dir, counter(1000), pins: 1) |> Map.drop(["dir", "module"])
    assert a == b
  end

  test "a guarded increment keeps its terminal value; an unguarded one wraps in its declared width", %{dir: dir} do
    node =
      transform(dir, """
      @spec step(u8, {u8, u16, u12}) :: {[u12], {u8, u16, u12}}
      def step(command, {bit, below, wraps}) do
        go = command &&& 1
        bit = if go == 1 and bit != 23, do: bit + 1, else: if(go == 0, do: 0, else: bit)
        below = if below < 100, do: below + 1, else: below
        {[wraps], {bit, below, wraps + 1}}
      end

      definstance counter, on: :fpga do
        input(:command) |> to_clocked(:sys) |> transform({0, 0, 0}, &step/2) |> output(:pins)
      end
      """, pins: 12)

    assert node["state_fields"] == [5, 7, 12]
    assert log(node) =~ "field 1: u16 -> 7 bits (values 0..100"
  end

  test "a shift left by a value narrows by its range, the amount's interval and the value's (#257)", %{dir: dir} do
    node =
      transform(dir, """
      @spec step(u8, {u8, u32}) :: {[u8], {u8, u32}}
      def step(command, {count, acc}) do
        count1 = if count == 5, do: 0, else: count + 1
        {[acc &&& 0xFF], {count1, (command &&& 7) <<< (count &&& 7)}}
      end

      definstance shifter, on: :fpga do
        input(:command) |> to_clocked(:sys) |> transform({0, 0}, &step/2) |> output(:pins)
      end
      """, pins: 8)

    assert node["state_fields"] == [3, 8]
    assert log(node) =~ "field 1: u32 -> 8 bits (values 0..224"
  end

  test "an address whose outputs read only low bits keeps those; one that is compared keeps all", %{dir: dir} do
    step = fn compare ->
      """
      @spec step(u8, {u32, u32}) :: {[u16], {u32, u32}}
      def step(command, {address, other}) do
        load = command &&& 1
        address = if load == 1, do: command <<< 20, else: address + 1
        other = if #{compare} == 1, do: other + 1, else: other + 3
        {[(address &&& 0x7FF) ||| ((other >>> 4 &&& 0x1F) <<< 11)], {address, other}}
      end

      definstance counter, on: :fpga do
        input(:command) |> to_clocked(:sys) |> transform({0, 0}, &step/2) |> output(:pins)
      end
      """
    end

    assert %{"state_fields" => [11, 9]} = node = transform(dir, step.("load"), pins: 16)
    assert log(node) =~ "field 0: u32 -> 11 bits (values 0..4294967295, low bits read 11)"
    assert %{"state_fields" => [32, 9]} = transform(dir, step.("if(address == 5000, do: 1, else: 0)"), pins: 16)
  end

  test "a signed field narrows while it stays non-negative, not when it can be negative", %{dir: dir} do
    node =
      transform(dir, """
      @spec step(u8, {s16, s16}) :: {[{s16, s16}], {s16, s16}}
      def step(command, {up, down}) do
        go = command &&& 1
        up = if go == 1 and up < 9, do: up + 1, else: up
        down = if go == 1 and down > -3, do: down - 1, else: down
        {[{up, down}], {up, down}}
      end

      definstance counter, on: :fpga do
        input(:command) |> to_clocked(:sys) |> transform({0, 0}, &step/2) |> output(:pins)
      end
      """, pins: 32)

    assert node["state_fields"] == [4, 16]
  end

  test "a state field nothing reads keeps one bit, its reset cut to it", %{dir: dir} do
    node =
      transform(dir, """
      @spec step(u8, {u1, u16}) :: {[u1], {u1, u16}}
      def step(command, {seen, count}) do
        {[seen], {command &&& 1, count + command}}
      end

      definstance counter, on: :fpga do
        input(:command) |> to_clocked(:sys) |> transform({1, 513}, &step/2) |> output(:pins)
      end
      """, pins: 1)

    assert %{"state_fields" => [1, 1], "state_initial" => 3} = node
  end

  test "a binding inside an expression or a condition, or a loop variable hiding one, narrows nothing", %{dir: dir} do
    for body <- [
          "_y = (x = s)\n {[x], i}",
          "if (x = s; true), do: {[x], i}, else: {[0], i}",
          "x = i\n n = if x < (x = 1), do: 128, else: 0\n {[s], n}",
          "k = i\n flag = k == 0\n n = Enum.reduce(1..1, 0, fn k, a -> if(flag, do: 128 + k, else: a) end)\n {[s], n}"
        ] do
      node =
        transform(dir, """
        @spec step(u8, u8) :: {[u8], u8}
        def step(i, s) do
          #{body}
        end

        definstance counter, on: :fpga do
          input(:command) |> to_clocked(:sys) |> transform(128, &step/2) |> output(:pins)
        end
        """, pins: 8)

      assert node["state_fields"] == [8], body
    end
  end

  test "a range with a constant expression as its bound narrows as one with integers", %{dir: dir} do
    widths =
      for {attr, range} <- [{"", "0..7"}, {"@n 8", "0..(@n - 1)"}] do
        node =
          transform(dir, """
          #{attr}
          @spec step(u8, u32) :: {[u8], u32}
          def step(x, n) do
            ones = Enum.reduce(#{range}, 0, fn i, sum -> sum + (x >>> i &&& 1) end)
            {[unsigned(ones + n, 8)], (n + 1) &&& 15}
          end

          definstance counter, on: :fpga do
            input(:command) |> to_clocked(:sys) |> transform(0, &step/2) |> output(:pins)
          end
          """, pins: 8)

        refute log(node) =~ "declared widths kept"
        node["state_fields"]
      end

    assert widths == [[4], [4]]
  end

  # Both registers in Icarus: the declared widths and the narrowed ones, one random input stream with resets,
  # every output compared on every clock.
  @tag :circt
  test "narrowed registers behave as the declared ones", %{dir: dir} do
    body = """
    @reload 37
    @type state :: {u32, u5, u32, u24, s16, s8, u16, u16}
    @spec step(u8, state) :: {[{u1, u5, u11, u1, s16, u4, u8}], state}
    def step(command, {count, bit, address, shift, level, neg, chain, copy}) do
      start = command &&& 1
      load = (command >>> 1) &&& 1
      {count, bit} =
        cond do
          count != 0 -> {count - 1, bit}
          start == 1 -> {@reload, if(bit == 23, do: 0, else: bit + 1)}
          true -> {count, bit}
        end

      address = if load == 1, do: command <<< 9, else: address + 1
      shift = (shift <<< 1) ||| ((command >>> 2) &&& 1)
      level = if start == 1 and level < 1000, do: level + 7, else: if(level > 3, do: level - 3, else: level)
      # a negative field of which only the low bits are read; one read only through another, a clock later
      {[{if(count == 0, do: 1, else: 0), bit, address &&& 0x7FF, (shift >>> 7) &&& 1, level, neg &&& 0xF, copy &&& 0xFF}],
       {count, bit, address, shift, level, neg + 3, chain + command, chain}}
    end

    definstance counter, on: :fpga do
      input(:command) |> to_clocked(:sys) |> transform({5, 0, 0, 0, 0, -100, 700, 3}, &step/2, initial: {1, 0, 0, 0, 0, 0, 0})
      |> output(:pins)
    end
    """

    narrowed = transform(dir, body, pins: 46)
    declared = transform(dir, body, pins: 46, declared: true)
    assert Enum.sum(narrowed["state_fields"]) < Enum.sum(declared["state_fields"])
    assert narrowed["state_fields"] == [6, 5, 11, 7, 10, 4, 8, 8]

    script = Path.join(to_string(:code.priv_dir(:elixir_hls)), "compile_comb.sh")

    rtl =
      for {node, tag} <- [{narrowed, "a"}, {declared, "b"}] do
        mlir = Path.join(node["dir"], node["module"] <> ".comb.mlir")
        sv = Path.join(dir, node["module"] <> ".sv")
        assert {_, 0} = System.cmd("bash", [script, mlir, sv], stderr_to_stdout: true)
        harness = Path.join(dir, "harness_#{tag}.sv")
        File.write!(harness, harness("harness_#{tag}", node))
        [sv, harness]
      end

    width = Enum.sum(narrowed["output_fields"])
    bench = Path.join(dir, "bench.sv")

    File.write!(bench, """
    module bench;
      reg clk = 0, rst = 1;
      reg [7:0] command = 0;
      wire [#{width - 1}:0] a, b;
      harness_a na(.clk(clk), .rst(rst), .command(command), .value(a));
      harness_b nb(.clk(clk), .rst(rst), .command(command), .value(b));
      integer i;
      initial begin
        for (i = 0; i < 20000; i = i + 1) begin
          command = $random;
          // a reset now and then, mid-count
          rst = (i < 2) || (i % 4999 == 0);
          #1 clk = 1;
          #1 clk = 0;
          if (a !== b) $fatal(1, "cycle %0d: narrowed %h, declared %h", i, a, b);
        end
        $finish;
      end
    endmodule
    """)

    sim = Path.join(dir, "sim")
    assert {_, 0} = System.cmd("iverilog", ["-g2012", "-s", "bench", "-o", sim, bench | List.flatten(rtl)], stderr_to_stdout: true)
    assert {out, 0} = System.cmd("vvp", [sim], stderr_to_stdout: true)
    refute out =~ "FATAL"
  end

  # the registers hls_wiring.py builds around a clocked transform: the state's fields zero-extended to the step's
  # 64-bit ports, the low bits of its next value stored; the output registered too
  defp harness(name, node) do
    state = node["state_fields"]
    outs = node["output_fields"]
    lanes = fn fields, value ->
      {lanes, _} = Enum.map_reduce(fields, 0, fn w, at -> {"{#{64 - w}'b0, #{value}[#{at + w - 1}:#{at}]}", at + w} end)
      lanes
    end

    inputs = lanes.(node["input_fields"], "command") ++ lanes.(state, "state")
    count = length(outs) + length(state)
    args = Enum.with_index(inputs, fn lane, i -> ".arg#{i}(#{lane})" end)
    results = for i <- 0..(count - 1), do: if(count == 1, do: ".value(r#{i})", else: ".value#{i}(r#{i})")
    cut = fn ws, from -> ws |> Enum.with_index(from) |> Enum.reverse() |> Enum.map_join(", ", fn {w, i} -> "r#{i}[#{w - 1}:0]" end) end

    """
    module #{name}(input clk, rst, input [7:0] command, output reg [#{Enum.sum(outs) - 1}:0] value);
      reg [#{Enum.sum(state) - 1}:0] state;
      wire [63:0] #{Enum.map_join(0..(count - 1), ", ", &"r#{&1}")};
      #{node["module"]} step(#{Enum.join(args ++ results, ", ")});
      always @(posedge clk)
        if (rst) begin
          state <= #{node["state_initial"]};
          value <= #{node["initial"]};
        end else begin
          state <= {#{cut.(state, length(outs))}};
          value <= {#{cut.(outs, 0)}};
        end
    endmodule
    """
  end
end
