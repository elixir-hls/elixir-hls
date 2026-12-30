defmodule EHLS.SharedMemoryTest do
  # A memory a package's circuits share with the CPU: an endpoint {:memory, mode, type, depth} (EHLS.Blocks), which they
  # read, read(:tx, at), or write, write(:rx, at, data, when: we) (EHLS.Wiring)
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
  @spec count(u1, u5) :: {[{u4, u1, u1}], u5}
  def count(go, n) do
    if go == 1, do: {[{n &&& 15, n < 16, n == 16}], if(n == 16, do: n, else: n + 1)}, else: {[{0, 0, 0}], 0}
  end

  @spec at({u4, u1, u1}) :: u4
  def at({i, _, _}), do: i
  @spec run({u4, u1, u1}) :: u1
  def run({_, r, _}), do: r
  @spec done({u4, u1, u1}) :: u1
  def done({_, _, d}), do: d

  @spec next(u8) :: u16
  def next(w), do: w + 1
  """

  @instance """
  definstance copy, on: :fpga do
    clock_domain(:aux, clock: :clk, reset: :rst)
    c = input(:go) |> cdc(:aux, mode: :bit) |> transform(0, &count/2)
    # (the word a clock after its address)
    write(:rx, c |> at() |> reg(:aux), read(:tx, c |> at()) |> next(), when: c |> run() |> reg(:aux))
    c |> done() |> reg(:aux) |> cdc(:sys, mode: :bit) |> output(:done)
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

  defp verilog!(out, priv) do
    for mlir <- Path.wildcard(Path.join(out, "*.comb.mlir")) do
      assert {_, 0} = System.cmd("bash", [Path.join(priv, "compile_comb.sh"), mlir, String.replace_suffix(mlir, ".mlir", ".sv")],
                                 stderr_to_stdout: true)
    end
  end

  test "the endpoints, their offsets and the step's ports in the description", %{dir: dir, out: out} do
    {_pkg, gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])

    [entry] = for f <- Path.wildcard(Path.join(out, "*.packages")), e <- read_json!(f), e["gateware"] == gw, do: e
    assert %{"name" => "tx", "kind" => "memory", "mode" => "w", "width" => 8, "signed" => false, "depth" => 16, "offset" => 0} in entry["endpoints"]
    assert %{"name" => "rx", "kind" => "memory", "mode" => "r", "width" => 16, "depth" => 16, "offset" => 0x40} =
             Enum.find(entry["endpoints"], &(&1["name"] == "rx"))

    [wiring] = for f <- Path.wildcard(Path.join(out, "*.wiring")), do: read_json!(f)
    assert [%{"memory" => %{"provider" => ^gw, "name" => "tx"}}] = for(n <- wiring["nodes"], n["op"] == "memory_read", do: n)
    # {we, at, data}
    assert [%{"memory" => %{"provider" => ^gw, "name" => "rx"}, "fields" => [1, 4, 16]}] = for(n <- wiring["nodes"], n["op"] == "memory_write", do: n)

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

  test "a :w memory is read only, an :r one written only, at its type and within its addresses", %{dir: dir} do
    write = "write(:rx, c |> at() |> reg(:aux), read(:tx, c |> at()) |> next(), when: c |> run() |> reg(:aux))"

    for {now, message} <- [
          {"write(:tx, c |> at(), read(:tx, c |> at()))", ~r/:tx is a memory the CPU writes \(:w\): the circuit only reads it/},
          {"write(:rx, c |> at(), read(:rx, c |> at()))", ~r/:rx is a memory the CPU reads \(:r\): the circuit only writes it/},
          {"write(:rx, c |> at(), read(:tx, c |> at()))", ~r/the memory :rx holds u16, and is given u8/},
          {"write(:rx, read(:tx, c |> at()), read(:tx, c |> at()) |> next())", ~r/the memory :rx of 16 elements takes an address of at most u4, got u8/},
          {"write(:rx, c |> at(), read(:tx, c |> at()) |> next(), when: c |> at())", ~r/when: ...\) takes a u1, got u4/},
          {"write(:rx, c |> at(), read(:tx, c |> at()) |> next(), if: c |> run())", ~r/takes one option, when:/},
          {"write(:nothing, c |> at(), read(:tx, c |> at()))", ~r/no memory :nothing among the packages' endpoints/},
          {"write(:go, c |> at(), read(:tx, c |> at()))", ~r/the endpoint :go is no memory/},
          {"write(:rx, c |> at(), read(:tx, c |> at()) |> next()) |> output(:done)", ~r/gives no value: a line of its own/},
          {"read(:tx, c |> at()) |> output(:rx)", ~r/:rx is a memory of its package/}
        ] do
      package(dir, circuits: @step <> String.replace(@instance, write, now))
      compile!(dir, ["pkg.ex"])
      error = assert_raise CompileError, fn -> compile!(dir, ["circuits.ex"]) end
      assert Exception.message(error) =~ message
    end
  end

  test "endpoints/1 only with circuits/0; a memory is for its own package's circuits only", %{dir: dir} do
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
    assert Exception.message(error) =~ "for its own circuits (circuits/0)"
  end

  test "each memory is read or written at exactly one place", %{dir: dir, out: out} do
    twice = @step <> @instance <> (String.replace(@instance, "definstance copy", "definstance copy2") |> String.replace("output(:done)", "output(:done2)"))
    package(dir, circuits: twice, endpoints: String.replace(@endpoints, "done: {:register, :r, 1}}", "done: {:register, :r, 1}, done2: {:register, :r, 1}}"))
    compile!(dir, ["pkg.ex", "circuits.ex"])
    assert {log, status} = manifest(out)
    assert status != 0 and log =~ "at two places", log

    File.rm_rf!(out)
    File.mkdir_p!(out)

    endpoints = String.replace(@endpoints, "done: {:register, :r, 1}}", "done: {:register, :r, 1}, spare: {:memory, :r, :u8, 4}}")
    package(dir, endpoints: endpoints)
    compile!(dir, ["pkg.ex", "circuits.ex"])
    assert {log, status} = manifest(out)
    assert status != 0 and log =~ "the memory spare of", log
  end

  # (Migen, LiteX, CIRCT and Icarus)
  @tag :circt
  test "the CPU writes tx and reads rx over Wishbone, the step on another clock", %{dir: dir, out: out} do
    {_pkg, gw} = package(dir)
    compile!(dir, ["pkg.ex", "circuits.ex"])
    assert {_, 0} = manifest(out)
    priv = to_string(:code.priv_dir(:elixir_hls))
    verilog!(out, priv)

    script = Path.expand("sim_shared_memory.py", __DIR__)
    {log, status} = System.cmd("python3", [script, out, gw], stderr_to_stdout: true)
    assert status == 0, log
    assert log =~ "sim_shared_memory: passed"
  end

  # the CPU fills tx while the circuit's clock is stopped, its go (a pin of its domain) 1 at its first edge
  @tag :circt
  test "a step starting after the CPU wrote its memory", %{dir: dir, out: out} do
    instance = String.replace(@instance, "input(:go) |> cdc(:aux, mode: :bit)", "input(:gopin, clock: :aux) |> to_clocked(:aux)")
    {_pkg, gw} = package(dir, circuits: @step <> instance)
    compile!(dir, ["pkg.ex", "circuits.ex"])
    assert {_, 0} = manifest(out)
    priv = to_string(:code.priv_dir(:elixir_hls))
    verilog!(out, priv)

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
    @spec count(u1, u2) :: {[{u2, u1, u1}], u2}
    def count(go, n) do
      if go == 1, do: {[{n, n < 2, n == 2}], if(n == 2, do: n, else: n + 1)}, else: {[{0, 0, 0}], 0}
    end

    @spec at({u2, u1, u1}) :: u2
    def at({i, _, _}), do: i
    @spec low({u2, u1, u1}) :: u1
    def low({i, _, _}), do: i &&& 1
    @spec run({u2, u1, u1}) :: u1
    def run({_, r, _}), do: r
    @spec done({u2, u1, u1}) :: u1
    def done({_, _, d}), do: d
    @spec next(u8) :: u16
    def next(w), do: w + 1
    """

    instance = String.replace(@instance, "write(:rx, c |> at()", "write(:rx, c |> low()")
    {_pkg, gw} = package(dir, endpoints: endpoints, circuits: step <> instance)
    compile!(dir, ["pkg.ex", "circuits.ex"])
    assert {_, 0} = manifest(out)
    priv = to_string(:code.priv_dir(:elixir_hls))
    verilog!(out, priv)

    script = Path.expand("sim_shared_memory.py", __DIR__)
    {log, status} = System.cmd("python3", [script, out, gw, "one_word"], stderr_to_stdout: true)
    assert status == 0, log
    assert log =~ "sim_shared_memory: passed"
  end
end
