defmodule EHLS.SharedMemoryTest do
  # A memory a package's circuits share with the CPU: an endpoint {:memory, mode, type, depth} (EHLS.Blocks), a part
  # of one clocked step's state (transform(..., memory: [part: endpoint]), EHLS.ClockedMemory)
  use ExUnit.Case

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_shared_memory_#{System.unique_integer([:positive])}")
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
  %{tx: {:memory, :w, :u8, 16},
    rx: {:memory, :r, :u16, 16, at: 0x40},
    go: {:register, :w, 1},
    done: {:register, :r, 1}}
  """

  # while go is 1, element i of tx plus 1 into element i of rx, i from 0 to 15, then done until go is 0
  @step """
  defhls step(go :: u1, {i, done, tx, rx} :: {u4, u1, tuple(u8, 16), tuple(u16, 16)}) ::
           {u1, {u4, u1, tuple(u8, 16), tuple(u16, 16)}} do
    if go == 1 and done == 0 do
      w = elem(tx, i)
      {0, {i + 1, if(i == 15, do: 1, else: 0), tx, put_elem(rx, i, w + 1)}}
    else
      {done, {if(go == 1, do: i, else: 0), go &&& done, tx, rx}}
    end
  end
  """

  @instance """
  definstance copy, on: :fpga do
    clock_domain(:aux, clock: :clk, reset: :rst)
    input(:go) |> cdc(:aux, mode: :bit)
    |> transform({0, 0, Tuple.duplicate(0, 16), Tuple.duplicate(0, 16)}, &step/2, memory: [tx: :tx, rx: :rx])
    |> cdc(:sys, mode: :bit) |> output(:done)
  end
  """

  defp package(dir, opts \\ []) do
    n = System.unique_integer([:positive])
    pkg = "SharedMem#{n}"
    endpoints = Keyword.get(opts, :endpoints, @endpoints)
    circuits = Keyword.get(opts, :circuits, @step <> @instance)

    write!(dir, "pkg.ex", """
    defmodule #{pkg} do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "shm#{n}"
      def blocks, do: %{}
      def peripherals, do: []
      def circuits, do: [#{pkg}.Circuits]
      def endpoints(_options), do: #{endpoints}
    end
    """)

    write!(dir, "circuits.ex", """
    defmodule #{pkg}.Circuits do
      use EHLS, blocks: [#{pkg}, {EHLS.GPIO, in: [clk: "j5:0", rst: "j5:1", gopin: "j5:2"]}]
      #{circuits}
    end
    """)

    {pkg, "shm#{n}"}
  end

  defp write!(dir, name, text), do: File.write!(Path.join(dir, name), text)
  defp compile!(dir, names), do: Enum.each(names, &Code.compile_file(Path.join(dir, &1)))
  defp read_json!(path), do: path |> File.read!() |> JSON.decode!()

  defp manifest(out) do
    priv = to_string(:code.priv_dir(:elixir_hls))
    System.cmd("python3", [Path.join(priv, "gen_manifest.py"), out], stderr_to_stdout: true)
  end

  test "the endpoints, their offsets and the step's ports in the description", %{dir: dir, out: out} do
    {_pkg, gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])

    [entry] = for f <- Path.wildcard(Path.join(out, "*.packages")), e <- read_json!(f), e["gateware"] == gw, do: e
    assert %{"name" => "tx", "kind" => "memory", "mode" => "w", "width" => 8, "signed" => false, "depth" => 16, "offset" => 0} in entry["endpoints"]
    assert %{"name" => "rx", "kind" => "memory", "mode" => "r", "width" => 16, "depth" => 16, "offset" => 0x40} =
             Enum.find(entry["endpoints"], &(&1["name"] == "rx"))

    [wiring] = for f <- Path.wildcard(Path.join(out, "*.wiring")), do: read_json!(f)
    node = Enum.find(wiring["nodes"], &(&1["op"] == "clocked_transform"))
    # tx read: an input of the step (roms), the package's memory; rx written: no read port
    assert [%{"shared" => %{"provider" => ^gw, "name" => "tx"}} = rom] = node["roms"]
    refute Map.has_key?(rom, "write")

    assert [%{"provider" => ^gw, "name" => "tx", "side" => "read", "field" => f_tx},
            %{"provider" => ^gw, "name" => "rx", "side" => "write", "field" => f_rx}] = Enum.sort_by(node["shared"], & &1["name"], :desc)

    # the state's leaves: i, done and the parts' writes {we, addr, data} (no registers: hls_wiring.py)
    assert node["state_fields"] == [4, 1, 1, 4, 8, 1, 4, 16]
    assert {f_tx, f_rx} == {2, 5}

    assert {log, 0} = manifest(out)
    [pkg_entry] = for e <- read_json!(Path.join(out, "packages.json")), e["gateware"] == gw, do: e

    assert pkg_entry["memories"] == [
             %{"name" => "rx", "mode" => "r", "offset" => 0x40, "width" => 16, "signed" => false, "depth" => 16, "bytes" => 32, "index" => 0},
             %{"name" => "tx", "mode" => "w", "offset" => 0, "width" => 8, "signed" => false, "depth" => 16, "bytes" => 16, "index" => 1}
           ], log
  end

  test "memories placed by name at the lowest free offset, aligned to their size, after the given ones", %{dir: dir, out: out} do
    {_pkg, gw} =
      package(dir,
        endpoints: """
        %{a: {:memory, :w, :u32, 4}, b: {:memory, :r, :u8, 64}, c: {:memory, :w, :u16, 4, at: 0x10}}
        """,
        circuits: ""
      )

    compile!(dir, ["pkg.ex", "circuits.ex"])

    [entry] = for f <- Path.wildcard(Path.join(out, "*.packages")), e <- read_json!(f), e["gateware"] == gw, do: e
    offsets = Map.new(entry["endpoints"], &{&1["name"], &1["offset"]})
    # c at 0x10 (8 bytes); a (16 bytes) at 0, before it, b (64 bytes) at 0x40
    assert offsets == %{"a" => 0, "b" => 0x40, "c" => 0x10}
  end

  test "endpoints that cannot be built stop the compile", %{dir: dir} do
    for {endpoints, message} <- [
          {"%{m: {:memory, :x, :u8, 16}}", ~r/a memory is :w .* or :r/},
          {"%{m: {:memory, :w, :u4, 16}}", ~r/elements are :u8, :u16, :u32/},
          {"%{m: {:memory, :w, :u8, 12}}", ~r/depth is a power of two/},
          {"%{m: {:memory, :w, :u8, 2}}", ~r/at least two elements and one 32-bit word/},
          {"%{m: {:memory, :w, :u32, 1}}", ~r/at least two elements and one 32-bit word/},
          {"%{m: {:memory, :w, :u8, 16, at: 2}}", ~r/a multiple of 4/},
          {"%{m: {:memory, :w, :u8, 16, size: 2}}", ~r/unknown option/},
          {"%{m: {:memory, :w, :u8, 16, at: 0}, n: {:memory, :r, :u8, 16, at: 8}}", ~r/overlaps the memory m/}
        ] do
      package(dir, endpoints: endpoints, circuits: "")
      compile!(dir, ["pkg.ex"])
      error = assert_raise CompileError, fn -> compile!(dir, ["circuits.ex"]) end
      assert Exception.message(error) =~ message
    end
  end

  test "the step reads a :w memory only, writes an :r one only, at its type, from zeros", %{dir: dir} do
    cases = [
      {"put_elem(tx, i, 1)", "rx", ~r/tx is the memory tx the CPU writes: the step only reads it/},
      {"tx", "put_elem(rx, i, elem(rx, i))", ~r/rx is the memory rx the CPU reads: the step only writes it/}
    ]

    for {tx2, rx2, message} <- cases do
      step = """
      defhls step(go :: u1, {i, done, tx, rx} :: {u4, u1, tuple(u8, 16), tuple(u16, 16)}) ::
               {u1, {u4, u1, tuple(u8, 16), tuple(u16, 16)}} do
        w = elem(tx, i)
        {done, {i + go, w &&& 1, #{tx2}, #{rx2}}}
      end
      """

      package(dir, circuits: step <> @instance)
      compile!(dir, ["pkg.ex"])
      error = assert_raise CompileError, fn -> compile!(dir, ["circuits.ex"]) end
      assert Exception.message(error) =~ message
    end

    for {instance, message} <- [
          {String.replace(@instance, "rx: :rx]", "rx: :tx]"),
           ~r/rx is tuple\(u16, 16\), the memory tx is 16 of u8/},
          {String.replace(@instance, "Tuple.duplicate(0, 16)}", "Tuple.duplicate(1, 16)}"), ~r/rx is the memory rx, zeros at power-on/},
          {String.replace(@instance, "rx: :rx]", "rx: :nothing]"), ~r/no memory :nothing among the packages' endpoints/},
          {String.replace(@instance, "rx: :rx]", "rx: :go]"), ~r/the endpoint :go is no memory/},
          {String.replace(@instance, "|> output(:done)", "|> output(:rx)"), ~r/:rx is a memory of its package/}
        ] do
      package(dir, circuits: @step <> instance)
      compile!(dir, ["pkg.ex"])
      error = assert_raise CompileError, fn -> compile!(dir, ["circuits.ex"]) end
      assert Exception.message(error) =~ message
    end
  end

  test "endpoints/1 only with circuits/0; a memory a part of its own package's circuits only", %{dir: dir} do
    n = System.unique_integer([:positive])

    write!(dir, "plain.ex", """
    defmodule Plain#{n} do
      @behaviour EHLS.Blocks
      def soc, do: :litex
      def gateware, do: "plain#{n}"
      def blocks, do: %{}
      def peripherals, do: []
      def endpoints(_options), do: %{m: {:memory, :w, :u8, 16}}
    end

    defmodule Plain#{n}.App do
      use EHLS, blocks: [Plain#{n}]
    end
    """)

    error = assert_raise CompileError, fn -> compile!(dir, ["plain.ex"]) end
    assert Exception.message(error) =~ "endpoints/1 are the ends of the package's own circuits"

    {pkg, _} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])

    write!(dir, "app.ex", """
    defmodule #{pkg}.App do
      use EHLS, blocks: [#{pkg}, {EHLS.GPIO, in: [clk: "j5:0", rst: "j5:1"]}]
      #{@step}
      #{String.replace(@instance, "output(:done)", "output(:none)")}
    end
    """)

    error = assert_raise CompileError, fn -> compile!(dir, ["app.ex"]) end
    assert Exception.message(error) =~ "a part of a step of its own circuits"
  end

  test "each memory is a part of exactly one step", %{dir: dir, out: out} do
    twice = @step <> @instance <> (String.replace(@instance, "definstance copy", "definstance copy2") |> String.replace("output(:done)", "output(:done2)"))
    package(dir, circuits: twice, endpoints: String.replace(@endpoints, "done: {:register, :r, 1}}", "done: {:register, :r, 1}, done2: {:register, :r, 1}}"))
    compile!(dir, ["pkg.ex", "circuits.ex"])
    assert {log, status} = manifest(out)
    assert status != 0 and log =~ "is a part of two steps", log

    File.rm_rf!(out)
    File.mkdir_p!(out)

    endpoints = String.replace(@endpoints, "done: {:register, :r, 1}}", "done: {:register, :r, 1}, spare: {:memory, :r, :u8, 4}}")
    package(dir, endpoints: endpoints)
    compile!(dir, ["pkg.ex", "circuits.ex"])
    assert {log, status} = manifest(out)
    assert status != 0 and log =~ "the memory spare of", log
  end

  test "on the CPU the step is the function: what the CPU wrote is in the tuple it is given", %{dir: dir} do
    {pkg, _} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])
    circuits = Module.concat([pkg, Circuits])
    tx = List.to_tuple(Enum.to_list(10..25))

    # (done after the 16th)
    {_, {0, 1, ^tx, rx}} =
      Enum.reduce(1..16, {0, {0, 0, tx, Tuple.duplicate(0, 16)}}, fn _, {_, state} -> circuits.step(1, state) end)

    assert Tuple.to_list(rx) == Enum.to_list(11..26)
    assert {1, {0, 1, ^tx, ^rx}} = circuits.step(1, {0, 1, tx, rx})
  end

  # (Migen, LiteX, CIRCT and Icarus)
  @tag :circt
  test "the CPU writes tx and reads rx over Wishbone, the step on another clock", %{dir: dir, out: out} do
    {_pkg, gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])
    assert {_, 0} = manifest(out)
    priv = to_string(:code.priv_dir(:elixir_hls))
    [wiring] = Path.wildcard(Path.join(out, "*.wiring"))
    node = Enum.find(read_json!(wiring)["nodes"], &(&1["op"] == "clocked_transform"))
    mlir = Path.join(out, node["module"] <> ".comb.mlir")
    assert {_, 0} = System.cmd("bash", [Path.join(priv, "compile_comb.sh"), mlir, String.replace_suffix(mlir, ".mlir", ".sv")],
                               stderr_to_stdout: true)

    script = Path.expand("sim_shared_memory.py", __DIR__)
    {log, status} = System.cmd("python3", [script, out, gw], stderr_to_stdout: true)
    assert status == 0, log
    assert log =~ "sim_shared_memory: passed"
  end

  # the CPU fills tx while the step's clock is stopped, the step's go (a pin of its domain) 1 at its first edge: the
  # step waits for the read port's first edge, not taking zeros
  @tag :circt
  test "a step starting after the CPU wrote its memory", %{dir: dir, out: out} do
    instance = String.replace(@instance, "input(:go) |> cdc(:aux, mode: :bit)", "input(:gopin, clock: :aux) |> to_clocked(:aux)")
    {_pkg, gw} = package(dir, circuits: @step <> instance)
    compile!(dir, ["pkg.ex", "circuits.ex"])
    assert {_, 0} = manifest(out)
    priv = to_string(:code.priv_dir(:elixir_hls))
    [wiring] = Path.wildcard(Path.join(out, "*.wiring"))
    node = Enum.find(read_json!(wiring)["nodes"], &(&1["op"] == "clocked_transform"))
    mlir = Path.join(out, node["module"] <> ".comb.mlir")
    assert {_, 0} = System.cmd("bash", [Path.join(priv, "compile_comb.sh"), mlir, String.replace_suffix(mlir, ".mlir", ".sv")],
                               stderr_to_stdout: true)

    script = Path.expand("sim_shared_memory.py", __DIR__)
    {log, status} = System.cmd("python3", [script, out, gw, "cold_start"], stderr_to_stdout: true)
    assert status == 0, log
    assert log =~ "sim_shared_memory: passed"
  end

  # memories of one word (every bit of the index a lane): built, and the step's copy seen by the CPU
  @tag :circt
  test "memories of one word", %{dir: dir, out: out} do
    endpoints = """
    %{tx: {:memory, :w, :u8, 4}, rx: {:memory, :r, :u16, 2, at: 0x40}, go: {:register, :w, 1}, done: {:register, :r, 1}}
    """

    step = """
    defhls step(go :: u1, {i, done, tx, rx} :: {u2, u1, tuple(u8, 4), tuple(u16, 2)}) ::
             {u1, {u2, u1, tuple(u8, 4), tuple(u16, 2)}} do
      if go == 1 and done == 0 do
        w = elem(tx, i)
        {0, {i + 1, if(i == 1, do: 1, else: 0), tx, put_elem(rx, i &&& 1, w + 1)}}
      else
        {done, {if(go == 1, do: i, else: 0), go &&& done, tx, rx}}
      end
    end
    """

    instance = String.replace(@instance, "Tuple.duplicate(0, 16), Tuple.duplicate(0, 16)", "Tuple.duplicate(0, 4), Tuple.duplicate(0, 2)")
    {_pkg, gw} = package(dir, endpoints: endpoints, circuits: step <> instance)
    compile!(dir, ["pkg.ex", "circuits.ex"])
    assert {_, 0} = manifest(out)
    priv = to_string(:code.priv_dir(:elixir_hls))
    [wiring] = Path.wildcard(Path.join(out, "*.wiring"))
    node = Enum.find(read_json!(wiring)["nodes"], &(&1["op"] == "clocked_transform"))
    mlir = Path.join(out, node["module"] <> ".comb.mlir")
    assert {_, 0} = System.cmd("bash", [Path.join(priv, "compile_comb.sh"), mlir, String.replace_suffix(mlir, ".mlir", ".sv")],
                               stderr_to_stdout: true)

    script = Path.expand("sim_shared_memory.py", __DIR__)
    {log, status} = System.cmd("python3", [script, out, gw, "one_word"], stderr_to_stdout: true)
    assert status == 0, log
    assert log =~ "sim_shared_memory: passed"
  end
end
