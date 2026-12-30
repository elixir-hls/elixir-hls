defmodule EHLS.TableTest do
  use ExUnit.Case

  # Tables (Enum.at(@t, i)) in the value circuits of the wiring: in logic, or in block RAM: @ehls block_ram: :t, or a large one

  @gpio """
  use EHLS, blocks: [{EHLS.GPIO,
    in: [a: "j5:0"],
    out: [p0: "j6:0", p1: "j6:1", p2: "j6:2", p3: "j6:3", p4: "j6:4", p5: "j6:5", p6: "j6:6", p7: "j6:7"],
    groups: [pins: [:p0, :p1, :p2, :p3, :p4, :p5, :p6, :p7]]}]
  """

  # a position that steps by 1 or 3, reading an 11-entry table (some negative, five indices past its end) and a
  # 2-entry one at the input
  @step """
  @t [5, -1, 7, 100, -128, 3, 9, 27, 81, -40, 2]
  @u [0, 16]

  @spec step(u1, {u4, u8}) :: {[u8], {u4, u8}}
  def step(b, {pos, count}) do
    word = Enum.at(@t, pos) + Enum.at(@u, b)
    {[word + count &&& 0xFF], {if(b == 1, do: pos + 3, else: pos + 1) &&& 15, count + 1 &&& 0xFF}}
  end
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_table_#{System.unique_integer([:positive])}")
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
    name = "TableFixture#{System.unique_integer([:positive])}"
    [{module, _}] = Code.compile_string("defmodule #{name} do\n#{@gpio}\n#{body}\nend")
    module
  end

  defp in_ram(body), do: fixture("@ehls block_ram: :t\n" <> body)

  defp wiring(dir, instance) do
    [path] = Path.wildcard(Path.join(dir, "*_#{instance}.wiring"))
    {path, JSON.decode!(File.read!(path))}
  end

  defp transform_node(dir, instance) do
    {_, wiring} = wiring(dir, instance)
    Enum.find(wiring["nodes"], &(&1["op"] == "clocked_transform"))
  end

  test "a table in a clocked step reads as on the CPU, in logic", %{dir: dir} do
    module = fixture(@step <> """
    definstance logic, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, 0}, &step/2) |> output(:pins)
    end
    """)

    node = transform_node(dir, "logic")
    refute Map.has_key?(node, "roms")
    mlir = File.read!(Path.join(dir, node["module"] <> ".comb.mlir"))
    assert mlir =~ "arith.select"
    refute mlir =~ "memref"

    # the CPU function
    assert module.step(1, {4, 2}) == {[Bitwise.band(-128 + 16 + 2, 255)], {7, 3}}
  end

  test "a table read at a constant index is a constant: a shift by it", %{dir: dir} do
    fixture("""
    @shifts [3, 1, 2]
    @spec scale(u1) :: u8
    def scale(b) do
      (b <<< Enum.at(@shifts, 0)) + (b <<< Enum.at(@shifts, 2)) + (b <<< Enum.at(@shifts, 5))
    end

    definstance logic, on: :fpga do
      input(:a) |> sync(:sys) |> scale() |> output(:pins)
    end
    """)

    {_, wiring} = wiring(dir, "logic")
    assert [comb] = for(n <- wiring["nodes"], n["op"] == "comb", do: n)
    refute File.read!(Path.join(dir, comb["module"] <> ".comb.mlir")) =~ "arith.select"
  end

  test "a table read in a combinational function", %{dir: dir} do
    fixture("""
    @squares [0, 1, 4, 9, 16, 25, 36, 49, 64, 81]
    @spec square(u1) :: u8
    def square(b), do: Enum.at(@squares, b + 8)

    definstance logic, on: :fpga do
      input(:a) |> sync(:sys) |> square() |> output(:pins)
    end
    """)

    {_, wiring} = wiring(dir, "logic")
    assert [comb] = for(n <- wiring["nodes"], n["op"] == "comb", do: n)
    assert File.read!(Path.join(dir, comb["module"] <> ".comb.mlir")) =~ "arith.select"
  end

  test "@ehls block_ram: places a table read at a state field in block RAM", %{dir: dir} do
    in_ram(@step <> """
    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({3, 0}, &step/2) |> output(:pins)
    end
    """)

    node = transform_node(dir, "ram")
    assert [rom] = node["roms"]
    assert %{"field" => 0, "width" => 8, "depth" => 11, "address_width" => 4} = rom
    assert rom["init"] == Enum.map([5, -1, 7, 100, -128, 3, 9, 27, 81, -40, 2], &EHLS.unsigned(&1, 8))
    assert String.ends_with?(rom["name"], ".ram.t")
    # the word is an input of the step's circuit after the argument and the state; @u stays in logic
    mlir = File.read!(Path.join(dir, node["module"] <> ".comb.mlir"))
    assert mlir =~ "in %arg3: i64"
    assert mlir =~ "arith.select"
  end

  test "block RAM: finds the field through a nested state and a binding of a part of it", %{dir: dir} do
    in_ram("""
    @t [1, 2, 3, 4]

    @spec step(u1, {u8, {u1, u2}}) :: {[u8], {u8, {u1, u2}}}
    def step(b, {count, {flag, pos}}) do
      inner = {flag, pos}
      {_, at} = inner
      {[Enum.at(@t, at) + count], {count + b, {flag, pos + 1}}}
    end

    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, {0, 0}}, &step/2) |> output(:pins)
    end
    """)

    assert [%{"field" => 2}] = transform_node(dir, "ram")["roms"]
  end

  test "block RAM: takes elem of the state at a constant index as that field", %{dir: dir} do
    in_ram("""
    @t [1, 2, 3, 4]

    @spec step(u1, {u2, u2}) :: {[u8], {u2, u2}}
    def step(_b, s) do
      at = elem(s, 1)
      {[Enum.at(@t, elem(s, 1)) + Enum.at(@t, at)], {elem(s, 0) + 1, elem(s, 1) + 1}}
    end

    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, 0}, &step/2) |> output(:pins)
    end
    """)

    assert [%{"field" => 1}] = transform_node(dir, "ram")["roms"]
  end

  # [-1] is one signed bit: its word shifted to the top of a u64 needs no 65th bit, in logic as in block RAM
  test "block RAM: follows a state field through a helper of the field's type, not through another cast", %{dir: dir} do
    helpers = """
    @t [1, 2, 3, 4]
    @spec look(u2) :: u8
    def look(i), do: Enum.at(@t, i)
    @spec look3(u3) :: u8
    def look3(i), do: Enum.at(@t, i)
    """

    in_ram(helpers <> """
    @spec step(u1, {u2, u2}) :: {[u8], {u2, u2}}
    def step(_b, {pos, n}) do
      {[look(n)], {pos + 1, n}}
    end

    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, 0}, &step/2) |> output(:pins)
    end
    """)

    assert [%{"field" => 1}] = transform_node(dir, "ram")["roms"]

    # u2 -> u3 widens: still the field's value, but no longer the state's own register; refused
    assert_raise CompileError, ~r/is not\)/, fn ->
      in_ram(helpers <> """
      @spec step(u1, {u2, u2}) :: {[u8], {u2, u2}}
      def step(_b, {pos, n}) do
        {[look3(n)], {pos + 1, n}}
      end

      definstance ram3, on: :fpga do
        input(:a) |> sync(:sys) |> transform({0, 0}, &step/2) |> output(:pins)
      end
      """)
    end

    assert_raise CompileError, ~r/there is no option rom: .* @ehls block_ram: :art/, fn ->
      fixture(helpers <> """
      @spec step(u1, u2) :: {[u8], u2}
      def step(_b, n), do: {[look(n)], n + 1}

      definstance ram_opt, on: :fpga do
        input(:a) |> sync(:sys) |> transform(0, &step/2, rom: [:t]) |> output(:pins)
      end
      """)
    end
  end

  # placement only (no circuit is written: a loop is no combinational circuit)
  test "block RAM: in a reduce's body, a read before a rebinding is the field, one after it is not" do
    System.delete_env("EHLS_OUT_DIR")

    body = fn read ->
      """
      @t [1, 2, 3, 4]

      @spec step(u1, {u2, u2}) :: {[u8], {u2, u2}}
      def step(_b, {pos, n}) do
        total =
          for _k <- 0..1, reduce: 0 do
            acc ->
              #{read}
              acc + w
          end

        {[total], {pos + 1, n}}
      end
      """
    end

    in_ram(body.("w = Enum.at(@t, pos)\n pos = pos + 1\n _ = pos") <> """
    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, 0}, &step/2) |> output(:pins)
    end
    """)

    assert_raise CompileError, ~r/\(pos is not\)/, fn ->
      in_ram(body.("pos = pos + 1\n w = Enum.at(@t, pos)") <> """
      definstance late, on: :fpga do
        input(:a) |> sync(:sys) |> transform({0, 0}, &step/2) |> output(:pins)
      end
      """)
    end
  end

  test "a table's word has the same type in logic and in block RAM", %{dir: dir} do
    for {name, mark} <- [{"logic", ""}, {"ram", "@ehls block_ram: :t"}] do
      fixture("""
      #{mark}
      @t [-1]

      @spec step(u1, u1) :: {[u64], u1}
      def step(_b, pos) do
        {[Enum.at(@t, pos) <<< 63], pos + 1}
      end

      @spec top_bits(u64) :: u8
      def top_bits(w), do: w >>> 56

      definstance #{name}, on: :fpga do
        input(:a) |> sync(:sys) |> transform(0, &step/2) |> top_bits() |> output(:pins)
      end
      """)

      assert File.exists?(Path.join(dir, transform_node(dir, name)["module"] <> ".comb.mlir"))
    end
  end

  test "block RAM: follows a part of the state bound inside a branch, in that branch only", %{dir: dir} do
    in_ram("""
    @t [1, 2, 3, 4]

    @spec step(u1, {u2, u2}) :: {[u8], {u2, u2}}
    def step(b, {pos, n}) do
      word =
        if b == 1 do
          at = pos
          Enum.at(@t, at)
        else
          Enum.at(@t, pos) + 1
        end

      {[word], {pos + 1, n}}
    end

    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, 0}, &step/2) |> output(:pins)
    end
    """)

    assert [%{"field" => 0}] = transform_node(dir, "ram")["roms"]

    # a rebinding inside a branch stays there: after the if, at is n again
    in_ram("""
    @t [1, 2, 3, 4]

    @spec step(u1, {u2, u2}) :: {[u8], {u2, u2}}
    def step(b, {pos, n}) do
      at = n

      word =
        if b == 1 do
          at = pos
          at + 1
        else
          0
        end

      {[word + Enum.at(@t, at)], {pos + 1, n}}
    end

    definstance shadowed, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, 0}, &step/2) |> output(:pins)
    end
    """)

    assert [%{"field" => 1}] = transform_node(dir, "shadowed")["roms"]

    # a rebinding in the condition holds in the branches
    assert_raise CompileError, ~r/\(at is not\)/, fn ->
      in_ram("""
      @t [1, 2, 3, 4]

      @spec step(u1, {u2, u2}) :: {[u8], {u2, u2}}
      def step(_b, {pos, n}) do
        word =
          if (pos = pos + 1) == 1 do
            at = pos
            Enum.at(@t, at)
          else
            0
          end

        {[word], {pos, n}}
      end

      definstance rebound, on: :fpga do
        input(:a) |> sync(:sys) |> transform({0, 0}, &step/2) |> output(:pins)
      end
      """)
    end
  end

  test "block RAM: rejects a read that is not at a field of the state" do
    for {body, message} <- [
          {"{[Enum.at(@t, pos + 1)], {pos + 1, n}}", ~r/definstance ram: transform\(&step\/2\): @t in block RAM is read at a field of the state/},
          {"{[Enum.at(@t, b)], {pos + 1, n}}", ~r/\(b is not\)/},
          {"{[Enum.at(@t, pos) + Enum.at(@t, n)], {pos + 1, n}}", ~r/@t in block RAM has one read port/},
          {"pos = pos + 1\n {[Enum.at(@t, pos)], {pos, n}}", ~r/\(pos is not\)/},
          {"_x = (pos = pos + 1) + 0\n {[Enum.at(@t, pos)], {pos, n}}", ~r/\(pos is not\)/},
          {"(pos = pos + 1) + 0\n {[Enum.at(@t, pos)], {pos, n}}", ~r/\(pos is not\)/},
          {"{at, _} = {pos, (pos = n)}\n {[Enum.at(@t, at) + Enum.at(@t, pos)], {pos, n}}", ~r/@t in block RAM has one read port/},
          {"{[Enum.sum(for pos <- 0..1, do: Enum.at(@t, pos))], {pos + 1, n}}", ~r/\(pos is not\)/},
          {"word = Enum.at(@t, (m = pos))\n {[word], {m, n}}", ~r/takes an index that binds nothing/},
          {"at = b\n _ = (b == 1) and ((at = pos) == 0)\n {[Enum.at(@t, at)], {pos, n}}", ~r/\(at is not\)/},
          {"{[0], {pos + 1, n}}", ~r/@ehls block_ram: :t: no clocked step of the FPGA wiring reads @t/}
        ] do
      assert_raise CompileError, message, fn ->
        in_ram("""
        @t [1, 2, 3, 4]

        @spec step(u1, {u2, u2}) :: {[u8], {u2, u2}}
        def step(b, {pos, n}) do
          #{body}
        end

        definstance ram, on: :fpga do
          input(:a) |> sync(:sys) |> transform({0, 0}, &step/2) |> output(:pins)
        end
        """)
      end
    end

    for {mark, message} <- [
          {"block_ram: :nope", ~r/@ehls block_ram: :nope: the name of a table of the module/},
          {"registers: :t", ~r/the one option is block_ram: :art/}
        ] do
      assert_raise CompileError, message, fn ->
        fixture("""
        @t [1, 2]
        @ehls #{mark}
        @spec step(u1, u1) :: {[u8], u1}
        def step(b, n), do: {[Enum.at(@t, n)], n + b}

        definstance ram, on: :fpga do
          input(:a) |> sync(:sys) |> transform(0, &step/2) |> output(:pins)
        end
        """)
      end
    end

    # a function without a state has no register for the memory's address
    assert_raise CompileError, ~r/is read here by a function without a state/, fn ->
      in_ram("""
      @t [1, 2]
      @spec look(u1) :: u8
      def look(b), do: Enum.at(@t, b)

      definstance comb, on: :fpga do
        input(:a) |> sync(:sys) |> look() |> output(:pins)
      end
      """)
    end

    assert_raise CompileError, ~r/@t must be a list of integers/, fn ->
      fixture("""
      @t [1, :two]
      @spec step(u1, u1) :: {[u8], u1}
      def step(b, n), do: {[Enum.at(@t, n)], b}

      definstance ram, on: :fpga do
        input(:a) |> sync(:sys) |> transform(0, &step/2) |> output(:pins)
      end
      """)
    end
  end

  test "EHLS.Data.read! reads hex words and rejects files that do not fit", %{dir: dir} do
    File.mkdir_p!(dir)
    path = Path.join(dir, "art.mem")
    File.write!(path, "dead_beef // a comment\n\n 0 7fffffff\n")
    assert EHLS.Data.read!(path, width: 32, depth: 3) == [0xDEADBEEF, 0, 0x7FFFFFFF]

    for {text, options, message} <- [
          {"1 2", [width: 8, depth: 3], ~r/holds 2 words, depth: is 3/},
          {"1\n2 0x3", [width: 8], ~r/art.mem:2: "0x3" is not a hex word/},
          {"1 _2", [width: 8], ~r/"_2" is not a hex word/},
          {"1\n100", [width: 8], ~r/art.mem:2: 100 does not fit in 8 bits/},
          {"// nothing", [width: 8], ~r/holds no words/},
          {"1", [depth: 1], ~r/width: must be a positive integer/}
        ] do
      File.write!(path, text)
      assert_raise ArgumentError, message, fn -> EHLS.Data.read!(path, options) end
    end

    assert_raise ArgumentError, ~r/cannot read .*none.mem/, fn ->
      EHLS.Data.read!(Path.join(dir, "none.mem"), width: 8)
    end
  end

  test "a module of steps marks its table for the module that places them", %{dir: dir} do
    steps = "TableSteps#{System.unique_integer([:positive])}"

    Code.compile_string("""
    defmodule #{steps} do
      use EHLS
      @small [3, 1, 2, 5]
      @ehls block_ram: :small
      @spec step(u1, u2) :: {[u8], u2}
      def step(b, pos), do: {[Enum.at(@small, pos)], pos + b &&& 3}
    end
    """)

    fixture("""
    definstance placed, on: :fpga do
      input(:a) |> sync(:sys) |> transform(0, &#{steps}.step/2) |> output(:pins)
    end
    """)

    assert [%{"init" => [3, 1, 2, 5]}] = transform_node(dir, "placed")["roms"]

    assert_raise CompileError, ~r/@ehls block_ram: :small: no clocked step/, fn ->
      Code.compile_string("defmodule #{steps}None do\nuse EHLS\n@small [3, 1]\n@ehls block_ram: :small\n@spec f(u1) :: u1\ndef f(x), do: x\nend")
    end
  end

  test "a table from a file, in a module attribute", %{dir: dir} do
    File.mkdir_p!(dir)
    path = Path.join(dir, "art.mem")
    File.write!(path, "11 22 33")

    module = fixture("""
    @ehls block_ram: :art
    @external_resource #{inspect(path)}
    @art EHLS.Data.read!(#{inspect(path)}, width: 8, depth: 3)

    @spec step(u1, u2) :: {[u8], u2}
    def step(_b, pos), do: {[Enum.at(@art, pos)], pos + 1}

    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform(0, &step/2) |> output(:pins)
    end
    """)

    assert Enum.map(0..2, &elem(module.step(0, &1), 0)) == [[0x11], [0x22], [0x33]]
    assert [%{"init" => [0x11, 0x22, 0x33], "field" => 0}] = transform_node(dir, "ram")["roms"]
  end

  # The same step with its table in logic and in block RAM, built by LevelWiring (the RAM a LiteX Memory) and
  # compared on every clock in Icarus
  # a signed index, negative from its reset on, sign-extended to the address of a 16-entry table (-1 the last)
  @signed_step """
  @t Enum.map(0..15, &(&1 * 13 + 1))

  @spec step(u1, {s3, u8}) :: {[u8], {s3, u8}}
  def step(b, {pos, count}) do
    {[Enum.at(@t, pos) + count], {if(b == 1, do: pos - 3, else: pos + 1), count + 1}}
  end
  """

  # one entry: index 1 reads 0
  @one_step """
  @t [77]

  @spec step(u1, {u1, u8}) :: {[u8], {u1, u8}}
  def step(b, {pos, count}) do
    {[Enum.at(@t, pos) + count], {b, count + 3}}
  end
  """

  @tag :circt
  test "a table in block RAM gives the outputs of the table in logic, cycle by cycle", %{dir: dir} do
    priv = to_string(:code.priv_dir(:elixir_hls))
    script = Path.expand("sim_table_rom.py", __DIR__)

    for {step, init} <- [{@step, "{3, 0}"}, {@signed_step, "{-1, 0}"}, {@one_step, "{0, 0}"}] do
      dir = Path.join(dir, "case#{System.unique_integer([:positive])}")
      System.put_env("EHLS_OUT_DIR", dir)

      fixture(step <> """
      definstance logic, on: :fpga do
        input(:a) |> sync(:sys) |> transform(#{init}, &step/2) |> output(:pins)
      end
      """)

      in_ram(step <> """
      definstance ram, on: :fpga do
        input(:a) |> sync(:sys) |> transform(#{init}, &step/2) |> output(:pins)
      end
      """)

      for instance <- ["logic", "ram"] do
        mlir = Path.join(dir, transform_node(dir, instance)["module"] <> ".comb.mlir")
        sv = String.replace_suffix(mlir, ".mlir", ".sv")
        assert {_, 0} = System.cmd("bash", [Path.join(priv, "compile_comb.sh"), mlir, sv], stderr_to_stdout: true)
      end

      {logic, _} = wiring(dir, "logic")
      {ram, _} = wiring(dir, "ram")
      {out, status} = System.cmd("python3", [script, dir, logic, ram, "6000"], stderr_to_stdout: true)
      assert status == 0, out
      assert out =~ "sim_table_rom: 6000 cycles equal"
    end
  end

  test "a large table read at a field of the state is in block RAM by itself; a small one, or one read elsewhere, in logic", %{dir: dir} do
    body = fn n, read ->
      """
      @t Enum.map(0..#{n - 1}, &rem(&1 * 7, 256))

      @spec step(u1, u8) :: {[u8], u8}
      def step(b, pos), do: {[Enum.at(@t, #{read})], pos + b}

      definstance placed, on: :fpga do
        input(:a) |> sync(:sys) |> transform(0, &step/2) |> output(:pins)
      end
      """
    end

    for {n, read, roms} <- [{256, "pos", 1}, {128, "pos", 1}, {127, "pos", 0}, {256, "pos + b", 0}] do
      File.rm_rf!(dir)
      said = ExUnit.CaptureIO.capture_io(fn -> fixture(body.(n, read)) end)
      assert length(Map.get(transform_node(dir, "placed"), "roms", [])) == roms
      assert said =~ "not in block RAM" == (read != "pos")
    end
  end

  test "a table's entries are as wide as their two's complement needs" do
    assert EHLS.Table.type([0]) == {1, false}
    assert EHLS.Table.type([255, 3]) == {8, false}
    assert EHLS.Table.type([-1]) == {1, true}
    assert EHLS.Table.type([-128, -1]) == {8, true}
    assert EHLS.Table.type([-1, 127]) == {8, true}
    assert EHLS.Table.type([-9_223_372_036_854_775_808]) == {64, true}
  end

  test "a signed index field kept whole is sign-extended to the address; a narrowed one is not", %{dir: dir} do
    in_ram(@signed_step <> """
    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({-1, 0}, &step/2) |> output(:pins)
    end
    """)

    assert [%{"sign_extend" => true, "address_width" => 4, "field" => 0}] = transform_node(dir, "ram")["roms"]
  end

  test "the word of a placed table cannot meet a variable of the step", %{dir: dir} do
    in_ram("""
    @t [1, 2, 3, 4]

    @spec step(u1, u2) :: {[u8], u2}
    def step(hw__rom_t, pos) do
      {[Enum.at(@t, pos) + hw__rom_t], pos + 1}
    end

    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform(0, &step/2) |> output(:pins)
    end
    """)

    node = transform_node(dir, "ram")
    mlir = File.read!(Path.join(dir, node["module"] <> ".comb.mlir"))
    # the argument, the state and the word: three inputs, the argument read (an add of it), not replaced
    assert mlir =~ "in %arg2: i64"
    assert mlir =~ "%arg0"
    assert length(Regex.scan(~r/arith.addi/, mlir)) >= 2
  end
end
