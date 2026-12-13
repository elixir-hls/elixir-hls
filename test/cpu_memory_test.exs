defmodule EHLS.CPUMemoryTest do
  # defmem (EHLS.CPUMemory): CPU functions taking memories of block packages as tuples, run on tuples and on handles
  # (EHLS.Memory) over a runtime that keeps the memories in the test's process
  use ExUnit.Case, async: false

  defmodule Runtime do
    # the runtime's memory_read/3, memory_write/3 (whole little-endian words) on binaries in the process dictionary
    def memory_read(m, offset, count) do
      true = rem(offset, 4) == 0 and rem(count, 4) == 0
      binary_part(Process.get({:mem, m}), offset, count)
    end

    def memory_write(m, offset, bin) do
      true = rem(offset, 4) == 0 and rem(byte_size(bin), 4) == 0
      old = Process.get({:mem, m})
      Process.put({:mem, m}, binary_part(old, 0, offset) <> bin <> binary_part(old, offset + byte_size(bin), byte_size(old) - offset - byte_size(bin)))
      :ok
    end
  end

  # memories of a package "pkg": {number, width, signed, depth, the CPU writes it}
  @memories %{tx: {0, 8, false, 16, true}, rx: {1, 16, true, 8, false}, wide: {2, 32, false, 4, true}}

  setup_all do
    memories = Macro.escape(@memories)

    Code.compile_quoted(
      quote do
        defmodule :hw_kernels do
          def runtime, do: EHLS.CPUMemoryTest.Runtime
          def memory(:pkg, name), do: Map.fetch!(unquote(memories), name)
        end
      end
    )

    on_exit(fn ->
      :code.purge(:hw_kernels)
      :code.delete(:hw_kernels)
    end)

    :ok
  end

  defmodule Pkg do
    def gateware, do: "pkg"
  end

  @functions """
  # a packet into tx from 2
  defmem fill(tx :: memory, pkt) :: memory do
    Enum.reduce(Enum.with_index(pkt), tx, fn {b, i}, tx -> put_elem(tx, i + 2, b) end)
  end

  # rx's first n, its sum, through a pipe and a for
  defmem take(rx :: memory, n) :: {memory, any} do
    data = for i <- 0..(n - 1), do: rx |> elem(i)
    {rx, {data, Enum.sum(data)}}
  end

  # read-modify-write, branches, rebinding, recursion
  defmem bump(tx :: memory, i) :: memory do
    if i < 0 do
      tx
    else
      tx = put_elem(tx, i, rem(elem(tx, i) + i + 1, 256))
      tx = if rem(i, 3) == 0, do: put_elem(tx, 15, elem(tx, i)), else: tx
      bump(tx, i - 1)
    end
  end

  # two memories, a case, a call of another defmem, the result's places in order
  defmem copy(tx :: memory, wide :: memory, mode) :: {any, memory, memory} do
    {tx, k} =
      case mode do
        :fill -> {fill(tx, [7, 8, 9]), 3}
        _ -> {tx, 0}
      end

    wide = put_elem(wide, 0, elem(tx, 2) * 0x01010101)
    wide = put_elem(wide, 3, 0xFFFFFFFF - elem(wide, 0))
    {k, tx, wide}
  end
  """

  defp define(body) do
    name = Module.concat(__MODULE__, "M#{System.unique_integer([:positive])}")
    modules = Code.compile_string("defmodule #{inspect(name)} do\nuse EHLS\n#{body}\nend")
    true = List.keymember?(modules, name, 0)
    name
  end

  defp load(name, values) do
    {index, width, signed, _, _} = @memories[name]
    words = values |> Enum.map(&<<&1::little-size(width)>>) |> IO.iodata_to_binary()
    _ = signed
    Process.put({:mem, index}, words)
    EHLS.Memory.of(Pkg, name)
  end

  defp contents(name) do
    {index, width, signed, depth, _} = @memories[name]
    bin = Process.get({:mem, index})

    for i <- 0..(depth - 1) do
      <<_::binary-size(div(i * width, 8)), v::little-size(width), _::binary>> = bin
      if signed and v >= Bitwise.bsl(1, width - 1), do: v - Bitwise.bsl(1, width), else: v
    end
    |> List.to_tuple()
  end

  test "on tuples and on handles alike" do
    m = define(@functions)
    tx = List.to_tuple(Enum.map(0..15, &(&1 * 17)))
    rx = {-3, 1000, -32768, 32767, 5, 6, 7, -1}
    wide = {1, 2, 3, 4}

    # on tuples: the plain functions
    t_fill = m.fill(tx, [1, 2, 3])
    assert elem(t_fill, 2) == 1 and elem(t_fill, 4) == 3
    t_take = m.take(rx, 5)
    t_bump = m.bump(tx, 14)
    t_copy = m.copy(tx, wide, :fill)
    t_copy0 = m.copy(tx, wide, :none)

    # on handles: the memories read and written
    h = load(:tx, Tuple.to_list(tx))
    assert %EHLS.Memory{} = m.fill(h, [1, 2, 3])
    assert contents(:tx) == t_fill

    h = load(:rx, Tuple.to_list(rx))
    assert {%EHLS.Memory{}, data} = m.take(h, 5)
    assert data == elem(t_take, 1)
    assert contents(:rx) == rx

    load(:tx, Tuple.to_list(tx))
    m.bump(EHLS.Memory.of(Pkg, :tx), 14)
    assert contents(:tx) == t_bump

    for {mode, expected} <- [fill: t_copy, none: t_copy0] do
      load(:tx, Tuple.to_list(tx))
      load(:wide, Tuple.to_list(wide))
      {k, _, _} = m.copy(EHLS.Memory.of(Pkg, :tx), EHLS.Memory.of(Pkg, :wide), mode)
      assert {k, contents(:tx), contents(:wide)} == expected
    end
  end

  test "the result read beside a memory given back as it is (the docs' take)" do
    m = define("""
    defmem take(rx :: memory, n) :: {memory, any} do
      {rx, for(i <- 0..(n - 1), do: elem(rx, i))}
    end
    """)

    assert m.take({1, 2, 3}, 2) == {{1, 2, 3}, [1, 2]}
    h = load(:rx, [5, -6, 7, 8, 9, 10, 11, 12])
    assert {^h, [5, -6]} = m.take(h, 2)
  end

  test "one memory as two arguments is refused when called" do
    m = define("""
    defmem f(m :: memory, n :: memory) :: {any, memory, memory} do
      m = put_elem(m, 0, 7)
      {elem(n, 0), m, n}
    end
    """)

    h = load(:tx, List.duplicate(0, 16))
    assert_raise ArgumentError, ~r/one memory as two of its arguments/, fn -> m.f(h, h) end
    t = Tuple.duplicate(0, 16)
    assert {0, _, ^t} = m.f(t, t)
  end

  test "more forms: captures, for reduce:, reduce clauses, Kernel.elem, the last match" do
    m = define("""
    defmem sums(m :: memory) :: {memory, any} do
      a = Enum.map([0, 1], &elem(m, &1)) |> Enum.sort(fn i, j -> elem(m, i - 1) <= elem(m, j - 1) end)
      _ = Elixir.Enum.reduce([0, 1], 0, fn i, s -> s + elem(m, i) end)
      b = for i <- [0, 1, 2], reduce: 0 do
        s -> s + Kernel.elem(m, i)
      end
      {m, {a, b}}
    end

    defmem clip(m :: memory, xs) :: memory do
      m =
        Enum.reduce(xs, m, fn
          {i, x}, m when x >= 0 -> put_elem(m, i, x)
          _, m -> m
        end)

      m = put_elem(m, 3, elem(m, 0) + 1)
    end

    defmem mark(m :: memory, mode) :: memory do
      m = Enum.reduce([1], m, &put_elem(&2, &1, 7))

      case mode do
        :write -> put_elem(m, 0, 1)
        _ -> raise ArgumentError, "unknown mode"
      end
    end
    """)

    assert m.mark({0, 0, 0, 0}, :write) == {1, 7, 0, 0}
    assert_raise ArgumentError, ~r/unknown mode/, fn -> m.mark({0, 0, 0, 0}, :other) end

    t = {1, 2, 3, 4}
    assert m.sums(t) == {t, {[1, 2], 6}}
    assert m.clip(t, [{0, 5}, {1, -1}, {2, 0}]) == {5, 2, 0, 6}

    h = load(:wide, [1, 2, 3, 4])
    assert {%EHLS.Memory{} = h, {[1, 2], 6}} = m.sums(h)
    m.clip(h, [{0, 5}, {1, -1}, {2, 0}])
    assert contents(:wide) == {5, 2, 0, 6}
  end

  test "Enum named in full is Elixir's, whatever the module's aliases" do
    m = define("""
    defmodule Fake do
      def reduce(_, m, _), do: EHLS.Memory.put_elem(m, 0, 99)
    end

    alias Fake, as: Enum

    defmem update(m :: memory) :: memory do
      Elixir.Enum.reduce([{0, 5}], m, &write/2)
    end

    defmem write({i, v}, m :: memory) :: memory do
      put_elem(m, i, v)
    end

    defmem show(m :: memory) :: {memory, any} do
      z = Elixir.Enum.zip_reduce([0], [1], 0, fn i, j, acc -> acc + elem(m, i) + elem(m, j) end)
      {m, {Elixir.Enum.map_intersperse([0, 1], :sep, &elem(m, &1)), z}}
    end
    """)

    assert m.update({1, 2}) == {5, 2}
    assert m.show({1, 2}) == {{1, 2}, {[1, :sep, 2], 3}}

    k = define("""
    import Kernel, except: [elem: 2]

    defmem first(m :: memory) :: {memory, any} do
      {m, Kernel.elem(m, 0)}
    end
    """)

    assert k.first({4, 5}) == {{4, 5}, 4}

    w = define("""
    defmem split(m :: memory, flag) :: {memory, any} do
      s = Enum.split_while(0..3, fn i -> elem(m, i) > 0 end)
      m = Kernel.if(flag, do: put_elem(m, 3, 9), else: m)
      {m, s}
    end
    """)

    assert w.split({1, 2, 0, 4}, true) == {{1, 2, 0, 9}, {[0, 1], [2, 3]}}

    g = define("""
    import Kernel, except: [elem: 2]

    defmem pick(m :: memory, t) :: memory do
      case t do
        t when Kernel.elem(t, 0) == 0 -> Kernel.put_elem(m, 0, 1)
        _ -> Kernel.raise(ArgumentError, "no")
      end
    end

    defmem over(m :: memory, source) :: memory do
      Enum.reduce(source, m, fn v, acc -> Kernel.put_elem(acc, 0, v) end)
    end
    """)

    assert g.pick({0, 0}, {0}) == {1, 0}
    assert_raise ArgumentError, "no", fn -> g.pick({0, 0}, {1}) end
    assert g.over({0, 0}, 1..3) == {3, 0}
    assert_raise ArgumentError, ~r/goes over a list, a range/, fn -> g.over({0, 0}, fn _, _ -> {:done, nil} end) end
    load(:wide, [1, 2, 3, 4])
    m.update(EHLS.Memory.of(Pkg, :wide))
    assert contents(:wide) == {5, 2, 3, 4}
  end

  test "a handle is used in the process that made it" do
    m = define("""
    defmem first(m :: memory) :: {memory, any} do
      {m, elem(m, 0)}
    end
    """)

    h = load(:wide, [1, 2, 3, 4])
    me = self()

    spawn(fn ->
      send(me, {:result, try(do: m.first(h), rescue: (e in ArgumentError -> e.message))})
    end)

    assert_receive {:result, message}
    assert message =~ "another process"
  end

  test "an older version of a handle is refused when used" do
    m = define("""
    defmem f(m :: memory, other) :: {memory, any} do
      m = put_elem(m, 0, 9)
      {m, elem(other, 0)}
    end
    """)

    assert {{9}, 1} = m.f({1}, {1})
    h = load(:wide, [1, 2, 3, 4])
    assert_raise ArgumentError, ~r/an older version of the memory wide/, fn -> m.f(h, h) end
    # a handle given by put_elem is the newest; one of an earlier of/2 is no more
    h1 = EHLS.Memory.of(Pkg, :wide)
    _h2 = EHLS.Memory.of(Pkg, :wide)
    assert_raise ArgumentError, ~r/an older version/, fn -> EHLS.Memory.elem(h1, 0) end
  end

  test "a handle checks the index, the value and the side" do
    m = define(@functions)
    load(:rx, List.duplicate(0, 8))
    load(:tx, List.duplicate(0, 16))
    rx = EHLS.Memory.of(Pkg, :rx)
    tx = EHLS.Memory.of(Pkg, :tx)
    assert_raise ArgumentError, ~r/no element 8/, fn -> m.take(rx, 9) end
    assert_raise ArgumentError, ~r/the CPU reads \(:r\)/, fn -> m.fill(rx, [1]) end
    assert_raise ArgumentError, ~r/holds u8: cannot put 256/, fn -> m.fill(tx, [256]) end
    assert_raise ArgumentError, ~r/no element 16/, fn -> m.fill(tx, List.duplicate(1, 15)) end
  end

  test "what breaks the versions' rule stops the compile" do
    for {body, message} <- [
          {"defmem f(tx :: memory) :: memory do\n t2 = put_elem(tx, 0, 1)\n _ = elem(tx, 0)\n t2\nend",
           ~r/tx is a version of a memory that a newer one was made from/},
          {"defmem f(tx :: memory) :: memory do\n put_elem(tx, 0, 1)\n tx\nend", ~r/drops it: bind it/},
          {"defmem f(tx :: memory) :: memory do\n _ = [tx]\n tx\nend", ~r/tx is a memory/},
          {"defmem f(tx :: memory) :: memory do\n IO.inspect(tx)\n tx\nend", ~r/tx is a memory/},
          {"defmem f(tx :: memory) :: memory do\n g = fn -> elem(tx, 0) end\n _ = g.()\n tx\nend",
           ~r/a fn holding a memory/},
          {"defmem f(tx :: memory) :: memory do\n _ = Stream.map([1], fn i -> elem(tx, i) end)\n tx\nend",
           ~r/a fn holding a memory/},
          {"defmem f(tx :: memory) :: memory do\n _ = Enum.map([1], fn i -> put_elem(tx, i, 0) end)\n tx\nend",
           ~r/only the accumulator of Enum.reduce/},
          {"defmem f(tx :: memory, rx :: memory) :: {memory, memory} do\n {rx, tx}\nend",
           ~r/the result gives the memories in another order than the arguments/},
          {"defmem f(tx :: memory, rx :: memory) :: memory do\n tx\nend", ~r/the result gives 1 memories .* for 2/},
          {"defmem f(tx :: memory, x) :: memory do\n case x do\n y when elem(tx, 0) == y -> tx\n _ -> tx\n end\nend",
           ~r/a memory in a guard/},
          {"defmem f(tx :: memory, x) :: memory do\n if x, do: tx, else: 0\nend", ~r/the branches give a version of a memory and something else/},
          {"defmem f(tx :: memory) :: {memory, any} do\n t = {tx, 1}\n t\nend", ~r/gives \{memory, any\}: match it with a tuple of that size/},
          {"defmem f(tx :: memory) :: memory do\n t2 = tx\n _ = elem(tx, 1)\n t2\nend", ~r/tx is a version of a memory/},
          {"defmem f(tx :: memory) :: memory do\n for i <- [1], reduce: tx do\n t -> put_elem(t, i, 0)\n end\nend",
           ~r/use Enum.reduce/},
          {"defmem f(x) :: any do\n x\nend", ~r/no memory argument/},
          # a branch writes and binds the name again: the version before it is no more usable after
          {"defmem f(m :: memory, flag) :: memory do\n if flag do\n m = put_elem(m, 0, 7)\n elem(m, 0)\n end\n m\nend",
           ~r/m is a version of a memory that a newer one was made from/},
          # writes inside expressions that bind and branch on their own
          {"defmem f(m :: memory, x) :: memory do\n _ = x && (m = put_elem(m, 0, 7))\n m\nend", ~r/(inside|bound in) an expression|is a memory/},
          {"defmem f(m :: memory, x) :: memory do\n with {:ok, _} <- x, do: (m = put_elem(m, 0, 7); elem(m, 0))\n m\nend",
           ~r/(inside|bound in) an expression/},
          {"defmem f(m :: memory) :: memory do\n try do\n m = put_elem(m, 0, 7)\n elem(m, 0)\n rescue\n _ -> 0\n end\n m\nend",
           ~r/(inside|bound in) an expression/},
          # a write in put_elem's value, after its target was taken
          {"defmem f(m :: memory) :: memory do\n put_elem(m, 0, (\n m = put_elem(m, 1, 9)\n elem(m, 1)\n ))\nend",
           ~r/(inside|bound in) an expression|one part writes a memory another part uses/},
          # a fn an Enum function keeps (Enum.at's default), a write beside an eager fn
          {"defmem f(m :: memory) :: {any, memory} do\n old = Enum.at([], 0, fn -> elem(m, 0) end)\n m = put_elem(m, 0, 7)\n {old.(), m}\nend",
           ~r/a fn holding a memory/},
          {"defmem f(m :: memory) :: {any, memory} do\n s = Enum.sort_by([0, 1], fn i -> elem(m, i) end, (m = put_elem(m, 0, 7); :asc))\n {s, m}\nend",
           ~r/(inside|bound in) an expression/},
          # pins and guards of several patterns
          {"defmem f(m :: memory, x) :: {any, memory} do\n r = case x do\n ^m -> true\n _ -> false\n end\n {r, m}\nend",
           ~r/a memory in a guard \(or a pin\)/},
          {"defmem f(m :: memory) :: {any, memory} do\n r = Enum.zip_with([0], [0], fn _, _ when is_tuple(m) -> true; _, _ -> false end)\n {r, m}\nend",
           ~r/a memory in a guard/},
          # the same memory given twice in one call
          {"defmem g(a :: memory, b :: memory) :: {memory, memory} do\n {a, b}\nend\ndefmem f(m :: memory) :: memory do\n {m, _} = g(m, m)\n m\nend",
           ~r/gives the same memory twice/},
          # another clause of a defmem's function
          {"def f(m, :probe), do: {is_tuple(m), m}\ndefmem f(m :: memory, _x) :: {any, memory} do\n {false, m}\nend",
           ~r/another clause of f\/2/},
          # a memory's name bound again to a plain value (in with, try, cond, a for filter)
          {"defmem f(m :: memory) :: memory do\n Enum.each([0], fn _ ->\n with m = {42}, false <- true do\n elem(m, 0)\n else\n _ -> :ok\n end\n end)\n m\nend",
           ~r/m names a memory/},
          {"defmem f(m :: memory) :: {memory, any} do\n xs = for _ <- [0], (m = {42}), do: elem(m, 0)\n {m, xs}\nend", ~r/m names a memory/},
          {"defmem f(m :: memory) :: memory do\n Enum.each([0], fn _ ->\n cond do\n m = {42} -> elem(m, 0)\n end\n end)\n m\nend",
           ~r/m names a memory/},
          # names reached otherwise
          {"defmem f(m :: memory) :: {memory, any} do\n old = Keyword.fetch!(binding(), :m)\n {m, old}\nend", ~r/binding reaches variables/},
          {"defmem f(m :: memory) :: {memory, any} do\n {m, is_tuple(Keyword.fetch!(Kernel.binding(), :m))}\nend", ~r/binding reaches variables/},
          {"defmem f(m :: memory) :: {memory, any} do\n {m, is_tuple(Keyword.fetch!(Elixir.Kernel.binding(), :m))}\nend", ~r/binding reaches variables/},
          {"defmem f(m :: memory) :: {memory, any} do\n {m, is_tuple(Keyword.fetch!(:\"Elixir.Kernel\".binding(), :m))}\nend", ~r/binding reaches variables/},
          {"defmem f(m :: memory) :: memory do\n Enum.reduce([{0, 0}], m, fn\n x, x -> put_elem(x, 0, 1)\n _, acc -> put_elem(acc, 0, 2)\n end)\nend",
           ~r/names both the element and the accumulator/},
          {"require Kernel, as: K\ndefmem f(m :: memory) :: {memory, any} do\n {m, is_tuple(Keyword.fetch!(K.binding(), :m))}\nend",
           ~r/binding reaches variables/},
          {"defmodule OtherKernel do\n def elem(_, _), do: :custom\nend\nalias OtherKernel, as: Kernel\ndefmem f(m :: memory) :: {memory, any} do\n {m, Kernel.elem(m, 0)}\nend",
           ~r/Kernel is an alias of/},
          {"defmem f(m :: memory) :: {memory, any} do\n vars = fn -> binding() end\n {m, is_tuple(Keyword.fetch!(vars.(), :m))}\nend",
           ~r/binding reaches variables/},
          # a throw caught around a branch that wrote
          {"defmem f(m :: memory, flag) :: memory do\n try do\n if flag do\n m = put_elem(m, 0, 1)\n throw(elem(m, 0))\n end\n catch\n 1 -> :ok\n end\n m\nend",
           ~r/inside an expression|newer one was made from/},
          # a macro in the head; a plain argument named as a memory
          {"defmacrop same(), do: quote(do: var!(m) = var!(x))\ndefmem f(m :: memory, same()) :: {memory, any}, do: {m, is_tuple(x)}",
           ~r/var! reaches variables|is a macro of the module/},
          {"defmem f(m :: memory, m) :: memory, do: m", ~r/m names a memory/},
          # a piped elem not Kernel's
          {"import Kernel, except: [elem: 2]\ndef elem(_, _), do: 99\ndefmem f(m :: memory) :: {memory, any} do\n {m, m |> elem(0)}\nend",
           ~r/elem\/2 here is not Kernel's/},
          # a filter written as a list
          {"defmem f(m :: memory) :: {memory, any} do\n xs = for _ <- [0], [x = is_tuple(m)], true, do: x\n {m, xs}\nend",
           ~r/is a memory/},
          {"@k Kernel\ndefmem f(m :: memory) :: {memory, any} do\n {m, is_tuple(Keyword.fetch!(@k.binding(), :m))}\nend",
           ~r/a module in an attribute/},
          {"defmem f(m :: memory) :: memory do\n alias Fake, as: Enum\n Enum.reduce([], m, fn _, acc -> acc end)\nend", ~r/alias in a defmem/},
          {"defmem f(m :: memory) :: {memory, any} do\n s = Enum.map_intersperse([0, 1], fn -> elem(m, 0) end, & &1)\n {m, s}\nend",
           ~r/a fn holding a memory/},
          {"defmacrop tm?, do: quote(do: is_tuple(var!(m)))\ndefmem f(m :: memory) :: {memory, any} do\n {m, tm?()}\nend",
           ~r/tm\?\/0 is a macro of the module/},
          {"defmodule Fake do\n def map(_, f), do: f\nend\nalias Fake, as: Enum\ndefmem f(m :: memory) :: memory do\n _ = Enum.map([0], fn _ -> elem(m, 0) end)\n m\nend",
           ~r/Enum is an alias of/},
          {"import Kernel, except: [elem: 2]\ndef elem(_, _), do: :custom\ndefmem f(m :: memory) :: {memory, any} do\n {m, elem(m, 0)}\nend",
           ~r/elem\/2 here is not Kernel's/},
          # a fn an eager Enum function gives back (Enum.find's default)
          {"defmem f(m :: memory) :: {memory, any} do\n d = Enum.find([], fn -> elem(m, 0) end, fn _ -> true end)\n {m, d}\nend",
           ~r/a fn holding a memory/}
        ] do
      error = try do
        define(body)
        flunk("compiled: #{body}")
      rescue
        e in CompileError -> e
      end

      assert Exception.message(error) =~ message
    end
  end
end
