defmodule EHLS.MemoryReadTest do
  use ExUnit.Case
  doctest EHLS.Memory
  import EHLS.InAgent
  alias EHLS.Memory

  @s8x4 {:s8, :s8, :s8, :s8}

  Code.compile_string("""
  defmodule MemoryReadCases do
    use EHLS
    @spec dot(tuple(s8, 4), tuple(s16, 4), s40) :: s40
    def dot(w, x, acc), do: Enum.reduce(0..3, acc, fn i, acc -> acc + elem(w, i) * elem(x, i) end)
    @spec product(list(tuple(s16, 4), 8), list(tuple(s8, 4))) :: list(s40)
    def product(x, ws), do: ws |> Enum.chunk_every(length(x)) |> Enum.map(fn row -> Enum.zip_reduce(row, x, 0, &dot/3) end)
    @spec add(u32, u40) :: u40
    def add(x, acc), do: x + acc
    @spec sum(list(u32)) :: u40
    def sum(xs), do: Enum.reduce(xs, 0, &add/2)
    @spec range(u16) :: {u32, u32}
    def range(i), do: {i * 2, 2}

    @spec matrix(memory, stream(list(tuple(s16, 4), 8)), stream({u32, u32})) :: stream(s40)
    definstance matrix(mem, xs, ranges), on: :cpu do
      zip_with(xs, read(mem, ranges), &product/2) |> concat()
    end
    @spec sums(memory, stream({u32, u32})) :: stream(u40)
    definstance sums(mem, ranges), on: :cpu do
      mem |> read(ranges) |> map(&sum/1)
    end
    # the ranges made in the circuit
    @spec pairs(memory, stream(u16)) :: stream(u40)
    definstance pairs(mem, is), on: :cpu do
      mem |> read(is |> map(&range/1)) |> map(&sum/1)
    end
    @spec circuit(memory, stream(list(tuple(s16, 4), 8)), stream({u32, u32})) :: stream(s40)
    definstance circuit(mem, xs, ranges), on: :fpga do
      zip_with(xs, read(mem, ranges), &product/2) |> concat()
    end
    # by a name, taken by two functions
    @spec last(list(u32)) :: u32
    def last(xs), do: Enum.reduce(xs, 0, &later/2)
    @spec later(u32, u32) :: u32
    def later(x, _), do: x
    @spec both(u40, u32) :: {u40, u32}
    def both(a, b), do: {a, b}
    @spec named(memory, stream({u32, u32})) :: stream({u40, u32})
    definstance named(mem, ranges), on: :cpu do
      data = read(mem, ranges)
      zip_with(data |> map(&sum/1), data |> map(&last/1), &both/2)
    end
    @spec addb(s8, s16) :: s16
    def addb(x, acc), do: x + acc
    @spec sumb(list(s8)) :: s16
    def sumb(xs), do: Enum.reduce(xs, 0, &addb/2)
    @spec bytes(memory, stream({u32, u32})) :: stream(s16)
    definstance bytes(mem, ranges), on: :cpu do
      mem |> read(ranges) |> map(&sumb/1)
    end
  end
  """)

  test "an instance on the CPU reads the data given, a list for each range" do
    data = Memory.load(<<1, 2, 3, 4, 255, 0, 0, 1, 5, 0, 0, 0>>, @s8x4)
    x = [{1, 10, 100, 1000}]
    m = MemoryReadCases
    assert apply(m, :matrix, [data, [x], [{0, 3}]]) == [4321, 999, 5]
    assert apply(m, :matrix, [data, [x, x, x], [{2, 1}, {0, 0}, {1, 2}]]) == [5, 999, 5]
    # the same functions, without an instance
    assert Enum.zip_with([x, x], Memory.read(data, [{0, 3}, {2, 1}]), &m.product/2) == [[4321, 999, 5], [5]]
    # elements that are not whole words
    assert apply(m, :bytes, [Memory.load(<<1, 2, 253, 4, 5>>, :s8), [{0, 3}, {1, 0}, {2, 3}]]) == [0, 0, 6]

    data = Memory.load(<<7::32-little, 8::32-little, 1::32-little, 2::32-little>>, :u32)
    assert apply(m, :sums, [data, [{0, 1}, {1, 0}, {2, 2}]]) == [7, 0, 3]
    assert apply(m, :pairs, [data, [0, 1, 0]]) == [15, 3, 15]
    assert apply(m, :named, [data, [{0, 2}, {3, 1}]]) == [{15, 8}, {2, 2}]
    assert_raise ArgumentError, ~r/read\(mem, ranges\): \{3, 2\} is beyond its 4 elements/, fn -> apply(m, :sums, [data, [{3, 2}]]) end
  end

  test "read, an ordinary function" do
    data = Memory.load(EHLS.pack([{1, -2}, {3, -4}, {5, -6}], {:u8, :s32}), {:u8, :s32})
    assert Memory.read(data, [{0, 2}, {2, 1}, {3, 0}]) == [[{1, -2}, {3, -4}], [{5, -6}], []]
    assert_raise ArgumentError, ~r/\{2, 2\} is beyond its 3 elements/, fn -> Memory.read(data, [{2, 2}]) end
    assert_raise ArgumentError, ~r/no whole number of elements of 5/, fn -> Memory.load(<<1, 2, 3, 4>>, {:u8, :s32}) end
  end

  @tag :circt
  @tag :tmp_dir
  @tag timeout: 120_000
  test "the circuit's parts, and the numbers the runtime writes the data's place to", %{tmp_dir: dir} do
    file = Path.join(dir, "read.ex")

    File.write!(file, """
    defmodule MemoryReadCircuit do
      use EHLS
      @spec add(u32, u40) :: u40
      def add(x, acc), do: x + acc
      @spec sum(list(u32)) :: u40
      def sum(xs), do: Enum.reduce(xs, 0, &add/2)
      @spec dot(u32, {s16, s16}, s56) :: s56
      def dot(a, {x, y}, acc), do: acc + a * x + y
      @spec inner(list(u32), list({s16, s16}, 8)) :: s56
      def inner(ws, xs), do: Enum.zip_reduce(ws, xs, 0, &dot/3)
      @spec addb(s8, s16) :: s16
      def addb(x, acc), do: x + acc
      @spec sumb(list(s8)) :: s16
      def sumb(xs), do: Enum.reduce(xs, 0, &addb/2)
      @spec both(u40, u40) :: u40
      def both(a, b), do: Bitwise.bxor(a, b)
      @spec wide({s40, u8, u8, u16}, u16) :: u16
      def wide({_, _, _, x}, acc), do: Bitwise.bxor(x, acc)
      @spec last(list({s40, u8, u8, u16})) :: u16
      def last(xs), do: Enum.reduce(xs, 0, &wide/2)
      @spec sums(memory, stream({u32, u32})) :: stream(u40)
      definstance sums(mem, r), do: mem |> read(r) |> map(&sum/1)
      @spec bytes(memory, stream({u32, u32})) :: stream(s16)
      definstance bytes(mem, r), do: mem |> read(r) |> map(&sumb/1)
      @spec inners(memory, stream(list({s16, s16}, 8)), stream({u32, u32})) :: stream(s56)
      definstance inners(mem, xs, r), do: zip_with(read(mem, r), xs, &inner/2)
      @spec lasts(memory, stream({u32, u32})) :: stream(u16)
      definstance lasts(mem, r), do: mem |> read(r) |> map(&last/1)
      @spec scale(u40) :: u48
      def scale(x), do: x * 3
      # with the module, and an ordinary function after it
      @spec scaled(memory, stream({u32, u32})) :: stream(u48)
      definstance scaled(mem, r), do: mem |> EHLS.Memory.read(r) |> EHLS.Stream.map(&sum/1) |> EHLS.Stream.map(&scale/1)
    end
    """)

    out = ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Sim.run(["--out", dir, "--vectors", "200", file]) end)
    refute out =~ ~r/MISMATCH|TIMEOUT|errors=[1-9]/, out
    erl = Path.join(dir, "hw_kernels.erl")
    script = Path.join(:code.priv_dir(:elixir_hls), "gen_hw_kernels.py")
    assert {_, 0} = System.cmd("python3", ["-B", script, Path.join(dir, "hw"), erl, "rt"], stderr_to_stdout: true)
    {:ok, :hw_kernels, beam} = :compile.file(String.to_charlist(erl), [:binary])
    {:module, m} = :code.load_binary(:hw_kernels, ~c"hw_kernels", beam)

    try do
      there = for i <- ~w(sums inners scaled lasts bytes), do: apply(m, :storage, [:"MemoryReadCircuit.#{i}.mem"])
      assert [[{a, [32]}], [{b, [32]}], [{c, [32]}], [{d, [-40, 8, 8, 16]}], [{e, [-8]}]] = there
      assert Enum.sort([a, b, c, d, e]) == [0, 1, 2, 3, 4]
      assert apply(m, :storage, [:"MemoryReadCircuit.sums"]) == []
    after
      :code.purge(m)
      :code.delete(m)
    end
  end

  defmodule Board do
    # the memories: the test process's
    def storage_make(6), do: {:error, :too_large}
    def storage_make(n), do: with(ref = make_ref(), nil <- Process.put(ref, :binary.copy(<<0>>, n)), do: {:ok, ref})
    def storage_get(ref, at, n), do: binary_part(Process.get(ref), at, n)

    def storage_set(ref, at, bin) do
      b = Process.get(ref)
      Process.put(ref, binary_part(b, 0, at) <> bin <> binary_part(b, at + byte_size(bin), byte_size(b) - at - byte_size(bin)))
      :ok
    end

    def storage_give(numbers, ref), do: if(Process.get(:busy), do: {:error, :busy}, else: (send(self(), {:give, numbers, ref}); :ok))

    def storage_load(numbers, "") do
      send(self(), {:none, numbers})
      {:ok, ""}
    end
  end

  test "on a board: in the runtime's memory, for the circuits that have it, their type checked", do: in_agent(&on_a_board/0)

  defp on_a_board do
    Module.create(:hw_kernels, quote do
      def runtime, do: EHLS.MemoryReadTest.Board
      def storage(:"Two.i.mem"), do: [{0, [-8, 8]}, {0, [-8, 8]}]
      def storage(:"Two.j.mem"), do: [{1, [16]}]
      def storage(:"EHLS.Nx.tensors"), do: [{2, [8]}]
      def storage(_), do: []
    end, Macro.Env.location(__ENV__))

    try do
      for data <- [Memory.load(<<1, 2, 255, 4>>, {:s8, :u8}), Memory.load([<<1, 2, 255>>, <<4>>], {:s8, :u8}, bytes: 4)] do
        assert Memory.read(data, [{1, 1}]) == [[{-1, 4}]]
        there = data.place |> elem(1)
        assert Memory.__attach__(data, [:"Two.i.mem"]) == :ok
        assert_received {:give, [0], ^there}
        assert_raise ArgumentError, ~r/a circuit reads elements of :u16, and those of the memory given are \{:s8, :u8\}/, fn -> Memory.__attach__(data, [:"Two.j.mem"]) end
      end

      assert_raise ArgumentError, ~r/the pieces have 3 bytes, not the 4/, fn -> Memory.load(["abc"], :s8, bytes: 4) end
      assert_raise RuntimeError, "gone", fn -> ["ab", "cd"] |> Stream.map(&if(&1 == "cd", do: raise("gone"), else: &1)) |> Memory.load(:s8, bytes: 4) end
      assert_raise ArgumentError, ~r/no memory of 6 bytes: :too_large/, fn -> Memory.load("abcdef", :s8) end

      # one to write is of any type
      mem = Memory.new(:s16, 10)
      Memory.write(mem, [{2, 2}], [[-3, 4]])
      assert Memory.read(mem, [{1, 4}]) == [[0, -3, 4, 0]]
      assert Memory.__attach__(mem, [:"Two.i.mem", :"Two.j.mem"]) == :ok
      assert_received {:give, [0, 1], _}

      # a circuit that did not end in time may still write
      late = Memory.new(:s16, 10)
      info = %{slots: [{:m, :"Two.j.mem", []}], gives: :ok, writes: [:m]}
      assert_raise RuntimeError, "late", fn -> EHLS.MemoryArgs.__call__([m: late], info, fn -> raise "late" end, fn -> nil end) end
      assert_raise ArgumentError, ~r/its circuit may still be writing/, fn -> Memory.read(late, [{0, 1}]) end
      assert Memory.read(mem, [{2, 1}]) == [[-3]]

      Process.put(:busy, true)
      assert_raise ArgumentError, ~r/a memory for a circuit: :busy, it is still at work on the one before/, fn -> Memory.__attach__(mem, [:"Two.j.mem"]) end
      Memory.__let_go__([:"Two.i.mem"])
      assert_received {:none, [0]}

      # the tensors' (EHLS.NxBoard): one for all circuits, and the CPU's
      Process.delete(:busy)
      Application.put_env(:elixir_hls, :tensors, 128)
      Process.put(:tensors, :persistent_term.get({EHLS.MemoryPlace, EHLS.NxCircuits.memory()}, nil))
      assert {:ok, %{size: 128}} = EHLS.NxBoard.Memory.init(nil)
      assert_received {:give, [2], _}
      EHLS.MemoryPlace.bytes_to(EHLS.NxCircuits.memory(), 64, "abc")
      assert EHLS.MemoryPlace.bytes_at(EHLS.NxCircuits.memory(), 65, 3) == "bc\0"
    after
      Application.delete_env(:elixir_hls, :tensors)
      # (the memory of the tests before, whose process goes on)
      if there = Process.get(:tensors), do: :persistent_term.put({EHLS.MemoryPlace, EHLS.NxCircuits.memory()}, there)
      :code.purge(:hw_kernels)
      :code.delete(:hw_kernels)
      :code.purge(:hw_kernels)
    end
  end

  test "a runtime that has no place for the data stops the compile" do
    before = Map.new(["EHLS_SOC", "EHLS_RUNTIME"], &{&1, System.get_env(&1)})
    System.put_env(%{"EHLS_SOC" => "litex", "EHLS_RUNTIME" => "EHLS.TestRuntime"})

    try do
      e = assert_raise CompileError, fn ->
        Code.compile_string("defmodule MemoryNoRuntime do\nuse EHLS\n@spec add(u32, u40) :: u40\ndef add(x, acc), do: x + acc\n@spec sum(list(u32)) :: u40\ndef sum(xs), do: Enum.reduce(xs, 0, &add/2)\n@spec i(memory, stream({u32, u32})) :: stream(u40)\ndefinstance i(mem, r), do: mem |> read(r) |> map(&sum/1)\nend")
      end

      assert e.description =~ "puts no data into the board's memory"
    after
      System.put_env(before)
    end
  end

  test "a function of the module's own named read is that function" do
    [{m, _}] = Code.compile_string("defmodule MemoryOwnRead do\nuse EHLS\n@spec read(u8) :: u8\ndef read(a), do: a + 1\n@spec i(stream(u8)) :: stream(u8)\ndefinstance i(xs), on: :cpu do\nxs |> map(&read/1) |> map(&read/1)\nend\nend")
    assert apply(m, :i, [[1, 5]]) == [3, 7]
  end

  test "as many ranges as lists, given as a list or packed" do
    assert EHLS.__as_many__([1, 2], 4, [{0, 1}, {1, 1}], 8) == :ok
    assert EHLS.__as_many__([1, 2], 4, <<0::128>>, 8) == :ok
    for ranges <- [[{0, 1}], <<0::64>>, <<0::100>>, <<0::120>>], do: assert_raise(ArgumentError, fn -> EHLS.__as_many__([1, 2], 4, ranges, 8) end)
  end

  test "a value for each range: as many come out, unless the caller says it" do
    assert EHLS.__out_each__([], [{0, 1}, {1, 1}], 8) == [out: 2]
    assert EHLS.__out_each__([timeout: 5], <<0::128>>, 8) == [out: 2, timeout: 5]
    assert EHLS.__out_each__([out: 7], [{0, 1}], 8) == [out: 7]
  end

  defmodule Each do
    defmacro __before_compile__(env) do
      send(Module.get_attribute(env.module, :each_to), {:each, EHLS.FiniteList.each(env.module, :i)})
      nil
    end
  end

  test "how many come out is known through what gives a value for each" do
    defs = "use EHLS\n@spec add(u8, u16) :: u16\ndef add(x, acc), do: x + acc\n@spec sum(list(u8)) :: u16\ndef sum(xs), do: Enum.reduce(xs, 0, &add/2)\n@spec scale(u16) :: u24\ndef scale(x), do: x * 3\n@spec both(u16, u16) :: u17\ndef both(a, b), do: a + b\n@spec at(u8) :: {u8, u8}\ndef at(i), do: {i, 2}\n@spec big(u16) :: u1\ndef big(x), do: if(x > 3, do: 1, else: 0)\n"

    for {body, each} <- [
          {"m |> read(r) |> map(&sum/1)", :r},
          {"m |> EHLS.Memory.read(r) |> map(&sum/1) |> map(&scale/1)", :r},
          {"m |> read(r) |> map(&sum/1) |> map(&scale(&1))", :r},
          {"y = read(m, r)\nzip_with(map(y, &sum/1), map(y, &sum/1), &both/2)", :r},
          {"m |> read(r |> map(&at/1)) |> map(&sum/1)", :r},
          {"m |> read(r) |> map(&sum/1) |> filter(&big/1)", nil}
        ] do
      # (known once the instances are placed, at the end of the module)
      code = "defmodule MemoryReadEach#{System.unique_integer([:positive])} do\n@each_to self()\n#{defs}@before_compile EHLS.MemoryReadTest.Each\n@spec i(memory, stream(#{if body =~ "at/1", do: "u8", else: "{u32, u32}"})) :: stream(#{if body =~ "scale", do: "u24", else: if(body =~ "both", do: "u17", else: "u16")})\ndefinstance i(m, r), on: :cpu do\n#{body}\nend\nend"
      Code.compile_string(code)
      assert_received {:each, ^each}, body
    end
  end

  test "what read cannot do says why" do
    sum = "use EHLS\n@spec add(u8, u16) :: u16\ndef add(x, acc), do: x + acc\n@spec sum(list(u8)) :: u16\ndef sum(xs), do: Enum.reduce(xs, 0, &add/2)\n@spec add16(u16, u16) :: u16\ndef add16(x, acc), do: x + acc\n@spec sum16(list(u16)) :: u16\ndef sum16(xs), do: Enum.reduce(xs, 0, &add16/2)\n"

    for {body, text} <- [
          {"read(r, \"m\") |> map(&sum/1)", "a memory has no name: it is an argument of the instance"},
          {"r |> read(:m) |> map(&sum/1)", "and this is read(mem, ranges)"},
          {"r |> read(:m, 8) |> map(&sum/1)", "a memory has no name"},
          {"read(m, r)", "no function takes"},
          {"y = read(m, r)\nm |> read(r) |> map(&sum/1)", "no function takes"},
          {"y = read(m, r)\nzip_with(map(y, &sum/1), map(y, &sum16/1), &add/2)", "read it for each"},
          {"read(m, r)\nm |> read(r) |> map(&sum/1)", "no function takes"},
          {"read(m, r) |> map(&add/1)", "gives lists: concat()"},
          {"read(m, r) |> concat()", "a function that gives a list"}
        ], place <- [:cpu, :fpga] do
      e = assert_raise CompileError, fn -> Code.compile_string("defmodule MemoryReadError#{System.unique_integer([:positive])} do\n#{sum}@spec i(memory, stream({u32, u32})) :: stream(u16)\ndefinstance i(m, r), on: #{inspect(place)} do\n#{body}\nend\nend") end
      assert e.description =~ text
    end
  end
end
