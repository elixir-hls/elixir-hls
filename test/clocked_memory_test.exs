defmodule EHLS.ClockedMemoryTest do
  use ExUnit.Case

  # A tuple(t, n) of a clocked step's state in block RAM: transform({0, block_ram(tuple)}, &step/2, reset: false), or a large one (EHLS.ClockedMemory, EHLS.Placement)

  @gpio """
  use EHLS, blocks: [{EHLS.GPIO,
    in: [a: "j5:0"],
    out: [p0: "j6:0", p1: "j6:1", p2: "j6:2", p3: "j6:3", p4: "j6:4", p5: "j6:5", p6: "j6:6", p7: "j6:7"],
    groups: [pins: [:p0, :p1, :p2, :p3, :p4, :p5, :p6, :p7]]}]
  """

  # writes the count where wpos is when the input is 1, and then reads there (the word written at the last edge)
  @step """
  @spec step(u1, {u3, u3, u8, tuple(u8, 8)}) :: {[u8], {u3, u3, u8, tuple(u8, 8)}}
  def step(b, {pos, wpos, count, mem}) do
    word = elem(mem, pos)
    mem2 = if b == 1, do: put_elem(mem, wpos, count), else: mem
    pos2 = if b == 1, do: wpos, else: pos + 1
    {[word + count], {pos2, wpos + 3, count + 1, mem2}}
  end
  """

  # signed words, a cond choosing the write, the memory last of the state
  @cond_step """
  @spec step(u1, {u2, u8, tuple(s8, 4)}) :: {[u8], {u2, u8, tuple(s8, 4)}}
  def step(b, {pos, count, mem}) do
    w = elem(mem, pos)

    mem2 =
      cond do
        b == 1 and count > 100 -> put_elem(mem, count &&& 3, 0 - (count &&& 0x7F))
        b == 1 -> put_elem(mem, (pos + 1) &&& 3, w - 1)
        true -> mem
      end

    {[w + count], {pos + b, count + 1, mem2}}
  end
  """

  # a write index that passes the tuple's end now and then: nothing written, as in registers
  @wide_write_step """
  @spec step(u1, {u2, u3, u8, tuple(u8, 4)}) :: {[u8], {u2, u3, u8, tuple(u8, 4)}}
  def step(b, {pos, wpos, count, mem}) do
    word = elem(mem, pos)
    # the index binds a variable: evaluated once (again, it would see the variable it bound)
    mem2 = if b == 1, do: put_elem(mem, (wpos = wpos + 1; wpos), count), else: mem
    {[word + count], {pos + 1, wpos + b, count + 1, mem2}}
  end
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "ehls_memory_#{System.unique_integer([:positive])}")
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
    name = "MemoryFixture#{System.unique_integer([:positive])}"
    [{module, _}] = Code.compile_string("defmodule #{name} do\n#{@gpio}\n#{body}\nend")
    module
  end

  defp wiring(dir, instance) do
    [path] = Path.wildcard(Path.join(dir, "*_#{instance}.wiring"))
    {path, JSON.decode!(File.read!(path))}
  end

  defp transform_node(dir, instance) do
    {_, wiring} = wiring(dir, instance)
    Enum.find(wiring["nodes"], &(&1["op"] == "clocked_transform"))
  end

  defp compile_error(body) do
    error = assert_raise CompileError, fn -> fixture(body) end
    Exception.message(error)
  end

  test "places the tuple in block RAM: a read at a field of the state, a write from the next state", %{dir: dir} do
    module = fixture(@step <> """
    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, 0, 0, block_ram(Tuple.duplicate(7, 8))}, &step/2, reset: false) |> output(:pins)
    end
    """)

    # on the CPU the step is the Elixir function as written
    assert {[7], {1, 3, 1, _}} = module.step(0, {0, 0, 0, Tuple.duplicate(7, 8)})
    assert {_, {2, 5, 6, mem}} = module.step(1, {0, 2, 5, Tuple.duplicate(7, 8)})
    assert elem(mem, 2) == 5

    node = transform_node(dir, "ram")
    # pos, wpos, count, then the write {we, addr, data} at its declared widths
    assert %{"state_fields" => [_, _, _, 1, 3, 8]} = node

    assert [%{"name" => name, "field" => 0, "width" => 8, "depth" => 8, "address_width" => 3,
              "init" => [7, 7, 7, 7, 7, 7, 7, 7], "write" => %{"field" => 3}}] = node["roms"]

    assert name =~ ~r/\.ram\.mem$/
  end

  test "takes the memory's content at power-on from a tuple or an attribute", %{dir: dir} do
    fixture(@cond_step <> """
    @init {-1, 5, -128, 127}

    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, 0, block_ram(@init)}, &step/2, reset: false) |> output(:pins)
    end
    """)

    node = transform_node(dir, "ram")
    assert [%{"init" => [255, 5, 128, 127], "width" => 8, "write" => %{"field" => 2}}] = node["roms"]
    assert node["reset"] == false

    fixture(@cond_step <> """
    definstance dup, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, 0, block_ram(Tuple.duplicate(-1, 4))}, &step/2, reset: false) |> output(:pins)
    end
    """)

    assert [%{"init" => [255, 255, 255, 255]}] = transform_node(dir, "dup")["roms"]
  end

  test "rejects what a block RAM cannot be" do
    with_step = fn step, transform ->
      compile_error(step <> """
      definstance ram, on: :fpga do
        input(:a) |> sync(:sys) |> #{transform} |> output(:pins)
      end
      """)
    end

    assert with_step.(@step, "transform({0, 0, block_ram(0), Tuple.duplicate(0, 8)}, &step/2, reset: false)") =~
             "block_ram(...) marks a tuple(t, n) among the parts of the state"

    # a reset clears registers, not block RAM: the difference is asked for in so many words
    assert with_step.(@step, "transform({0, 0, 0, block_ram(Tuple.duplicate(0, 8))}, &step/2)") =~
             "block_ram(...) goes with reset: false"

    assert with_step.(@step, "transform({0, 0, 0, Tuple.duplicate(0, 8)}, &step/2, memory: [:mem])") =~
             "there is no option memory: the compiler places the state's tuples itself"

    assert with_step.(@step, "transform({0, 0, 0, block_ram(Tuple.duplicate(256, 8))}, &step/2, reset: false)") =~
             "the initial mem is 8 integers of its type"

    assert with_step.(@step, "transform({0, 0, 0, block_ram(0)}, &step/2, reset: false)") =~
             "the initial mem is 8 integers of its type"

    six = """
    @spec step(u1, {u3, tuple(u8, 6)}) :: {[u8], {u3, tuple(u8, 6)}}
    def step(b, {pos, mem}) do
      {[elem(mem, pos)], {pos + b, mem}}
    end
    """

    assert with_step.(six, "transform({0, block_ram(Tuple.duplicate(0, 6))}, &step/2, reset: false)") =~
             "n a power of two"

    twice = """
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      m1 = put_elem(mem, 0, b)
      {[elem(mem, pos)], {pos + 1, put_elem(m1, 1, b)}}
    end
    """

    assert with_step.(twice, "transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false)") =~
             "m1 holds a version of a memory"

    given = """
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      {[elem(mem, pos) + tuple_size(mem)], {pos + b, mem}}
    end
    """

    assert with_step.(given, "transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false)") =~
             "mem is a memory (or a version of one): it is read with elem, written with put_elem"

    unread = """
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      {[pos], {pos + b, put_elem(mem, pos, b)}}
    end
    """

    assert with_step.(unread, "transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false)") =~
             "the step never reads it"

    # the read port is addressed by a field of the state, as a table in block RAM is
    computed = """
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      {[elem(mem, pos + b)], {pos + 1, mem}}
    end
    """

    assert with_step.(computed, "transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false)") =~
             "is read at a field of the state"

    # a read after the write would see the word written on the CPU, the old one in block RAM
    rebound = """
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      mem = put_elem(mem, pos, b)
      {[elem(mem, pos)], {pos + 1, mem}}
    end
    """

    assert with_step.(rebound, "transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false)") =~
             "mem is a memory: it is not bound again"

    # two writes in one step: block RAM writes one word per clock
    nested = """
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      {[elem(mem, pos)], {pos + 1, put_elem(put_elem(mem, 0, b), 1, b)}}
    end
    """

    assert with_step.(nested, "transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false)") =~
             "put_elem of put_elem(mem, 0, b)"

    # each memory keeps its own contents: one cannot be passed on as the other
    swapped = """
    @spec step(u1, {u2, tuple(u8, 4), tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4), tuple(u8, 4)}}
    def step(b, {pos, m1, m2}) do
      {[elem(m1, pos) + elem(m2, pos)], {pos + b, m2, m1}}
    end
    """

    assert with_step.(swapped, "transform({0, block_ram(Tuple.duplicate(0, 4)), block_ram(Tuple.duplicate(1, 4))}, &step/2, reset: false)") =~
             "the next state's m1 is m1 as the step receives it or put_elem(m1, i, v) (got m2)"

    mixed = """
    @spec step(u1, {u2, tuple(u8, 4), tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4), tuple(u8, 4)}}
    def step(b, {pos, m1, m2}) do
      m3 = if b == 1, do: m1, else: m2
      {[elem(m1, pos) + elem(m2, pos)], {pos + b, m3, m2}}
    end
    """

    assert with_step.(mixed, "transform({0, block_ram(Tuple.duplicate(0, 4)), block_ram(Tuple.duplicate(1, 4))}, &step/2, reset: false)") =~
             "m3 may hold m1 or m2"

    # a variable holding the next state is the result and nothing else
    misused = """
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      next = {pos + b, mem}
      {[elem(mem, pos) + elem(elem(next, 1), 0)], next}
    end
    """

    assert with_step.(misused, "transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false)") =~
             "next holds the next state, a memory in it"

    # the next state's memory part from something else than the memory
    other = """
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      next = if b == 1, do: {pos, mem}, else: {pos + 1, {1, 2, 3, 4}}
      {[elem(mem, pos)], next}
    end
    """

    assert with_step.(other, "transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false)") =~
             "the next state's mem is mem as the step receives it or put_elem(mem, i, v) (got {1, 2, 3, 4})"

    # a memory through a match's value is a version of it too
    inline = """
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      {[elem(mem, pos) + elem(tmp = mem, 0)], {pos + b, mem}}
    end
    """

    assert with_step.(inline, "transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false)") =~
             "elem of tmp = mem: a memory is read with elem"

    subject = """
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      w = case (tmp = mem) do
        other -> elem(other, 0)
      end

      {[elem(mem, pos) + w], {pos + b, mem}}
    end
    """

    assert with_step.(subject, "transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false)") =~
             "holds a version of a memory"

    constant = """
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      {[elem(mem, pos)], {pos + 1, put_elem(mem, 4, b)}}
    end
    """

    assert with_step.(constant, "transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false)") =~
             "put_elem(t, 4, v) of a tuple of 4"

    for {index, k} <- [{"-1", -1}, {"2 + 2", 4}, {"@last + 1", 4}, {"(addr = 4; addr)", 4}] do
      folded = """
      @last 3

      @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
      def step(b, {pos, mem}) do
        {[elem(mem, pos)], {pos + 1, put_elem(mem, #{index}, b)}}
      end
      """

      assert with_step.(folded, "transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false)") =~
               "put_elem(t, #{k}, v) of a tuple of 4"
    end

    # a read index that could pass the tuple's end: no word of it in registers, raises on the CPU
    wide = """
    @spec step(u1, {u3, tuple(u8, 4)}) :: {[u8], {u3, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      {[elem(mem, pos)], {pos + b, mem}}
    end
    """

    assert with_step.(wide, "transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false)") =~
             "mem in block RAM is read at a field of type u3: an index of a memory is unsigned, at most 2 bits for its 4 words"
  end

  test "a large tuple read at a field of another type stays in registers; a state that is one tuple may be marked registers(...)", %{dir: dir} do
    fixture("""
    @spec step(u1, {u8, tuple(u8, 128)}) :: {[u8], {u8, tuple(u8, 128)}}
    def step(b, {pos, mem}) do
      {[elem(mem, pos)], {pos + 1 &&& 127, put_elem(mem, pos &&& 127, b)}}
    end

    @spec whole(u1, tuple(u8, 4)) :: {[u8], tuple(u8, 4)}
    def whole(b, mem), do: {[elem(mem, 0)], put_elem(mem, 1, b)}

    definstance wide_index, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, Tuple.duplicate(0, 128)}, &step/2, reset: false) |> output(:pins)
    end

    definstance one_tuple, on: :fpga do
      input(:a) |> sync(:sys) |> transform(EHLS.Stream.registers(Tuple.duplicate(0, 4)), &whole/2, reset: false) |> output(:pins)
    end
    """)

    for i <- ["wide_index", "one_tuple"], do: refute(Map.has_key?(transform_node(dir, i), "roms"))
  end

  test "a large tuple outside the reset is in block RAM by itself; not under a reset, a small one, or marked registers(...)", %{dir: dir} do
    body = fn n, bits, init, options ->
      """
      @spec step(u1, {u#{bits}, tuple(u8, #{n})}) :: {[u8], {u#{bits}, tuple(u8, #{n})}}
      def step(b, {pos, mem}) do
        {[elem(mem, pos)], {pos + 1, put_elem(mem, pos, b)}}
      end

      definstance ram, on: :fpga do
        input(:a) |> sync(:sys) |> transform({0, #{init}}, &step/2#{options}) |> output(:pins)
      end
      """
    end

    for {n, bits, init, options, roms, note} <- [
          {128, 7, "Tuple.duplicate(0, 128)", ", reset: false", 1, false},
          {64, 6, "Tuple.duplicate(0, 64)", ", reset: false", 0, false},
          {128, 7, "registers(Tuple.duplicate(0, 128))", ", reset: false", 0, false},
          {128, 7, "Tuple.duplicate(0, 128)", "", 0, true}
        ] do
      File.rm_rf!(dir)
      said = ExUnit.CaptureIO.capture_io(fn -> fixture(body.(n, bits, init, options)) end)
      assert length(Map.get(transform_node(dir, "ram"), "roms", [])) == roms
      assert said =~ "a reset does not clear block RAM" == note
    end
  end

  test "takes the state as one argument, its parts matched in the body", %{dir: dir} do
    fixture("""
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, state) do
      {pos, mem} = state
      mem2 = if b == 1, do: put_elem(mem, pos, b), else: mem
      {[elem(mem, pos)], {pos + 1, mem2}}
    end

    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false) |> output(:pins)
    end
    """)

    assert [%{"write" => %{"field" => 1}}] = transform_node(dir, "ram")["roms"]

    # the state matched again would take the memory past the checks
    error = compile_error("""
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, state) do
      {pos, mem} = state
      {_, other} = state
      {[elem(mem, pos) + elem(other, 0)], {pos + b, mem}}
    end

    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false) |> output(:pins)
    end
    """)

    assert error =~ "with a tuple in block RAM, state is used only through its parts, matched once"
  end

  # elixir-hls-dev#170: the input's tuple matched in the head, nested too, as in the body
  test "takes a tuple of variables in the input's head with a tuple in the state", %{dir: dir} do
    step = fn head, match ->
      """
      @spec step({u1, {u1, u1}}, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
      def step(#{head}, {pos, mem}) do
        #{match}
        mem2 = if b == 1, do: put_elem(mem, pos, c + d), else: mem
        {[elem(mem, pos)], {pos + d, mem2}}
      end

      definstance ram, on: :fpga do
        {input(:a) |> sync(:sys), {input(:a) |> sync(:sys), input(:a) |> sync(:sys) |> reg(:sys)}}
        |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false) |> output(:pins)
      end
      """
    end

    head = fixture(step.("{b, {c, d}}", ""))
    in_head = transform_node(dir, "ram")
    File.rm_rf!(dir)
    body = fixture(step.("i", "{b, {c, d}} = i"))
    in_body = transform_node(dir, "ram")
    # (the same but for the module's name)
    unnamed = fn node, m -> node |> Map.drop(["module"]) |> JSON.encode!() |> String.replace(inspect(m), "M") end
    assert unnamed.(in_head, head) == unnamed.(in_body, body)

    for b <- 0..1, c <- 0..1, d <- 0..1, pos <- 0..3 do
      s = {pos, {1, 2, 3, 4}}
      assert head.step({b, {c, d}}, s) == body.step({b, {c, d}}, s)
    end

    # with an argument after the state: the state, the second parameter, stays as it is written (EHLS.TupleState
    # reads its parts), only the input's pattern goes into the body
    clause =
      quote do
        step({b, c} :: {u1, u1}, {pos, mem} :: {u2, tuple(u8, 4)}, k :: u8) :: {u8, {u2, tuple(u8, 4)}}
      end

    {{:"::", _, [{:step, _, [input, state, level]}, _]}, lifted} = EHLS.Syntax.merge([{clause, quote(do: k), 1}])
    assert {:"::", _, [{_, _, nil}, _]} = input
    assert {:"::", _, [pattern, _]} = state
    assert Macro.to_string(pattern) == "{pos, mem}"
    assert {:"::", _, [{:k, _, _}, _]} = level
    assert {:__block__, _, [{:=, _, [matched, _]}, {:k, _, _}]} = lifted
    assert Macro.to_string(matched) == "{b, c}"

    # a literal in the head is still a pattern of its own: one clause, no guard, with a tuple in the state; so is a
    # name given twice (equal values asked for), in the input or with the state
    for {pattern, match} <- [{"{1, {c, d}}", "b = 1"}, {"{b, {c, c}}", "d = c"}, {"{b, {c, pos}}", "d = pos"},
                             {"{b, {_c, _c}}", "{c, d} = {0, 0}"}, {"{b, {c, __MODULE__}}", "d = 0"}] do
      assert compile_error(step.(pattern, match)) =~ "has one clause and no guard"
    end
  end

  test "a memory and a table in block RAM of any names are two tables", %{dir: dir} do
    fixture("""
    @hw__mem_mem [10, 20, 30, 40]
    @ehls block_ram: :hw__mem_mem

    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      {[elem(mem, pos) + Enum.at(@hw__mem_mem, pos)], {pos + b, mem}}
    end

    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, block_ram({1, 2, 3, 4})}, &step/2, reset: false) |> output(:pins)
    end
    """)

    roms = transform_node(dir, "ram")["roms"] |> Enum.sort_by(& &1["name"])
    assert [%{"init" => [10, 20, 30, 40]}, %{"init" => [1, 2, 3, 4], "write" => _}] = roms
  end

  test "takes the next state from variables and branches that the result gives", %{dir: dir} do
    fixture("""
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      word = elem(mem, pos)

      next =
        if b == 1 do
          {0, mem}
        else
          mem2 = put_elem(mem, pos, word + 1)
          {pos + 1, mem2}
        end

      {[word], next}
    end

    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false) |> output(:pins)
    end
    """)

    assert [%{"write" => %{"field" => 1}}] = transform_node(dir, "ram")["roms"]

    # the result in a match at the end
    fixture("""
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      word = elem(mem, pos)
      _result = {[word], {pos + b, put_elem(mem, pos, word + 1)}}
    end

    definstance tail, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false) |> output(:pins)
    end
    """)

    assert [%{"write" => %{"field" => 1}}] = transform_node(dir, "tail")["roms"]

    # one variable for two parts of the result
    error = compile_error("""
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      word = elem(mem, pos)
      c = {[word], {pos, mem}}
      bb = c
      a = bb
      c = a

      if b == 1, do: a, else: {[word], bb}
    end

    definstance loop, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false) |> output(:pins)
    end
    """)

    assert error =~ "is given as two different parts of the step's result"
    # a match of it inline, its value read
    error = compile_error("""
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, {pos, mem}) do
      leaked = elem(elem((next = {pos + b, mem}), 1), 0)
      {[elem(mem, pos) + leaked], next}
    end

    definstance inline, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false) |> output(:pins)
    end
    """)

    assert error =~ "next holds the next state, a memory in it"
  end

  test "a memory's name is the memory from the state's match on", %{dir: dir} do
    fixture("""
    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(buf, state) do
      data = buf
      {pos, buf} = state
      buf2 = put_elem(buf, pos, data)
      {[elem(buf, pos)], {pos + 1, buf2}}
    end

    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false) |> output(:pins)
    end
    """)

    assert [%{"write" => _}] = transform_node(dir, "ram")["roms"]
  end

  test "an attribute of a memory's or the state's name is no use of them", %{dir: dir} do
    fixture("""
    @mem 5
    @state 1

    @spec step(u1, {u2, tuple(u8, 4)}) :: {[u8], {u2, tuple(u8, 4)}}
    def step(b, state) do
      {pos, mem} = state
      {[elem(mem, pos) + @mem + @state], {pos + b, mem}}
    end

    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({0, block_ram(Tuple.duplicate(0, 4))}, &step/2, reset: false) |> output(:pins)
    end
    """)

    assert [%{"write" => _}] = transform_node(dir, "ram")["roms"]
  end

  test "keeps the write's address and data whole, and the initial state at its place", %{dir: dir} do
    # wpos is read only as the write's address, count only as its data; pos comes after the memory, from 3
    fixture("""
    @spec step(u1, {tuple(u8, 8), u3, u3, u8}) :: {[u8], {tuple(u8, 8), u3, u3, u8}}
    def step(b, {mem, pos, wpos, count}) do
      {[elem(mem, pos)], {put_elem(mem, wpos, count), pos + b, wpos + 1, count + 1}}
    end

    definstance ram, on: :fpga do
      input(:a) |> sync(:sys) |> transform({block_ram(Tuple.duplicate(0, 8)), 3, 0, 0}, &step/2, reset: false) |> output(:pins)
    end
    """)

    node = transform_node(dir, "ram")
    assert node["state_fields"] == [1, 3, 8, 3, 3, 8]
    # pos's 3 after the write's 12 bits
    assert node["state_initial"] == Bitwise.bsl(3, 12)
  end

  # The same step with its tuple in registers and in block RAM, built by LevelWiring (the RAM a LiteX Memory with a
  # write port) and compared on every clock in Icarus (test/sim_table_rom.py). Both outside the domain's reset, as a
  # memory is: registers in reset would go back to init, the memory keeps its content.
  @tag :circt
  test "a tuple in block RAM gives the outputs of the tuple in registers, cycle by cycle", %{dir: dir} do
    priv = to_string(:code.priv_dir(:elixir_hls))
    script = Path.expand("sim_table_rom.py", __DIR__)

    for {step, init, marked} <- [{@step, "{0, 0, 0, {9, 8, 7, 6, 5, 4, 3, 2}}", "{0, 0, 0, block_ram({9, 8, 7, 6, 5, 4, 3, 2})}"}, {@cond_step, "{0, 0, {-1, 5, -128, 127}}", "{0, 0, block_ram({-1, 5, -128, 127})}"},
                          {@wide_write_step, "{0, 0, 0, {1, 2, 3, 4}}", "{0, 0, 0, block_ram({1, 2, 3, 4})}"}] do
      dir = Path.join(dir, "case#{System.unique_integer([:positive])}")
      System.put_env("EHLS_OUT_DIR", dir)

      fixture(step <> """
      definstance logic, on: :fpga do
        input(:a) |> sync(:sys) |> transform(#{init}, &step/2, reset: false) |> output(:pins)
      end

      definstance ram, on: :fpga do
        input(:a) |> sync(:sys) |> transform(#{marked}, &step/2, reset: false) |> output(:pins)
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
end
