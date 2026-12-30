defmodule EHLS do
  @moduledoc ~S"""
  Systems with an FPGA written in Elixir, from the circuits at the pins to the application. This module is about the functions that become
  circuits; what joins circuits, the CPU and pins is in `EHLS.Pipeline` and `EHLS.Wiring`. A `def` with a `@spec` of EHLS's types is an Elixir function that can be synthesized, and `definstance`
  (`EHLS.Pipeline`) places it in the FPGA.

      defmodule Demo do
        use EHLS

        @spec stream_kernel(u32) :: s18
        def stream_kernel(x) do
          a = signed(x &&& 0xFFFF, 16)
          b = signed(x >>> 16, 16)
          if a > b, do: a * 3 + b, else: a + b * 2
        end

        @spec kernel_hw(u32) :: s18
        definstance kernel_hw(x), do: stream_kernel(x)
      end

  `Demo.stream_kernel/1` runs on the CPU, as any function. When `EHLS_OUT_DIR` is set at compile time, `<kernel>.mlir` is written there
  (func + arith, see `EHLS.MLIR`) and `<kernel>.sig`, which `mix ehls.compile` turns into SystemVerilog with CIRCT and into the SoC's
  kernel list. The kernel is named `<module>_<function>` (`demo_stream_kernel`).

  ## Functions

  A `def` with a `@spec` written in EHLS's types only becomes a circuit where `definstance` places it in the FPGA; that circuit is a kernel.
  It takes one element of a stream (a value up to 64 bits, or a tuple of them) and gives one result. The CPU reaches it
  by calling the instance it is placed in, whose own `@spec` says what it takes and gives (`EHLS.Pipeline`, "The types of an instance").

  ```elixir
  @spec count(u8, u16) :: {[u8], u16}
  def count(x, n), do: {[x], n + 1}
  ```

  - **The function is Elixir's own,** called as any other: it computes with plain integers and cuts nothing to the types.
    The circuit is as wide as the types say. So a value that leaves its type and changes a result
    shows in the simulation, which compares the two and stops, `65536 is outside u16`: the type is made wider, or the
    wrap is written, `(n + 1) &&& 0xFFFF` or `signed(x, 16)`. A counter that goes round, with only its low bits used,
    needs neither. The simulation gives the function values of its types.
  - **The `@spec`:** one holds for all the clauses. `use EHLS` defines the types the module uses and does not define itself. A long type
    gets a name, as in any module: `@type taps :: tuple(s16, 8)`, `@type state :: {u8, taps}`, then `@spec fir(s16, state) :: {[s32], state}`.
  - **Where a circuit cannot be made** of such a function, that is an error only if an instance
    places it or a function that is placed calls it; else it stays the Elixir function it is, and `mix ehls.compile` prints the reason.
  - **Types:** `u1`..`u64` (unsigned), `s1`..`s64` (signed) and tuples of them. A kernel's input and output are up to 64 bits:
    its ports are 32 bits, or 64 when a value of its input, output or state is wider. A state's values and a memory's
    elements are up to 64 bits, up to 32 in an `EHLS.Agent` the CPU reads by its name, in 32-bit words, as is a
    level. Tuples hold
    state and values born together; on a stream they are one element, moving in one clock.
  - **Expressions:** `+ - *`, `&&& ||| ^^^`, the corresponding named `Bitwise` functions and `Bitwise.bnot/1`, shifts (`>>>` also by an unsigned value),
    comparisons, `and or not`, `abs/1`, `max/2`, `min/2`, `if/else`, `case`, `cond`, tuples, a pipe (`x |> max(-128) |> min(127)`), `signed(x, n)` / `unsigned(x, n)` (the low n
    bits of a value as a signed / unsigned number), `Enum.at(@t, i)` (a list of integers in a
    module attribute, looked up as a table).
  - **State:** a function of the element and a state, `count(u8, u16) :: {[u8], u16}`, returns
    `{outputs, next_state}`, the outputs a list: the shape of the function `Stream.transform/3` takes. The function itself holds nothing: on
    the CPU it is a plain function, called with a state. Placed with `transform(init, &f/2)`, its second argument is the
    state: it sits in the circuit's registers, starts from `init` and changes with every item.
  - **The output is a list,** as in `Stream.transform/3`, whose elements go on in the stream: `{[y], s}`, or `{[], s}` for none (one output for every
    four inputs, a rate change), both written `{[u8], u16}`. A function whose every end is `{[y], s}` gives one for each element, and the compiler
    sees that; where the state belongs to an agent the function gives the value itself, `{y, s}` (`EHLS.Agent`). A list of up to n elements is written `{list(u8, n), u16}`: `{[a, b], s}`, `{[h | t], s}`, `a ++ b`, the
    branches of an `if` giving lists of different lengths. Its length must stay within n: the compile says so when it
    may not, and on the CPU a longer list is an error. The circuit gives the elements one after the other, at best one a clock.
  - **Tuples in the state:** a state may hold tuples, `{pos, hist} :: {u8, tuple(s16, 8)}` (`tuple(s16, 8)`: 8
    integers of type `s16`, the same as `{s16, s16, ...}`), read with `elem(hist, i)`; the next state holds the tuple
    rewritten with `put_elem`, as Elixir would. Where it is kept is the compiler's: a large one (64 elements and 1024 bits
    or more) that starts from zeros and is read at up to two places of the step and written at one goes to the FPGA's
    memory (block RAM), smaller, at most an element read or written per clock; any other is registers. The values are the same.

    ```elixir
    @spec fir(s16, {u8, tuple(s16, 8)}) :: {[s32], {u8, tuple(s16, 8)}}
    def fir(x, {pos, hist}) do
      acc = for k <- 1..3, reduce: x do
        acc -> acc + elem(hist, (pos - k) &&& 7)
      end
      {[acc], {pos + 1, put_elem(hist, pos &&& 7, x)}}
    end

    x |> transform({0, Tuple.duplicate(0, 8)}, &fir/2)
    ```

    `block_ram(...)` around the initial value places a tuple there all the same, `{0, block_ram(Tuple.duplicate(0, 8))}`,
    and `registers(...)` keeps it out (`EHLS.Stream.block_ram/1`): only for a next state made from it with `put_elem`, from
    zeros. `mix ehls.compile` says which large tuples stay in registers, and why. In a memory, what `put_elem` writes goes in at the end of the step, as a register takes its next value: every `elem`
    of the step reads the tuple as it came in, and one of a tuple rewritten in the step reads the value written there.
    On the CPU it is Elixir's tuple; an index out of range is an error, so a ring buffer writes its wrap,
    `(pos - k) &&& 7`, which costs no circuit. The circuit does not check the index: out of range it reads or writes
    something else (a memory is rounded up to a power of two), so keep the index in range, as on the CPU.
  - **Tables:** `Enum.at(@t, i)` reads a list of integers in a module attribute. The index is
    kept within the table, `i &&& 7` for 8 entries: past the last one Elixir gives `nil` and the circuit something else. Large
    data can come from a file of hex words, read when the module compiles: `@art EHLS.Data.read!(Path.expand("../priv/art.mem", __DIR__),
    width: 32)`. In a wiring's clocked `transform` a large table is in block RAM where the step reads it at one field of the
    state, `Enum.at(@art, pos)` with `pos` a part of the state as the step receives it: the memory's address register holds what that field holds, so the step reads the same values
    as with the table in logic, a select per entry, at the same clocks. `@ehls block_ram: :art` beside the table asks for it: the
    compile stops where it cannot be.
  - **Levels:** after the element (and the state, for `transform`), plain arguments are levels: inputs read at each item,
    given where the function is placed, `map(&scale(&1, gain_hw(:value)))`,
    `transform(0, &volume(&1, &2, gain_hw(:value)))` (`EHLS.Pipeline`, "Instances of levels"), or integers. On the CPU
    they are plain arguments.
  - **`case` and `cond`:** a circuit gives a value for every input, so the last clause must match everything: `_ ->` or a variable, `true ->` in a
    `cond`. Patterns are integers, variables, `_`, `^variable` and tuples of them, with guards (`when`); a name twice, `{x, x}`, matches two equal values. In the circuit every clause is
    computed and one selected.
  - **Values of several shapes:** in the `@spec` of a `def`, `{:add, u16, u16} | {:keep, u16} | :none`: an atom of its own first in
    each, or alone. Clauses, `case` and a `fn`'s clauses take them apart, and a function may give one, or have one in its state. In
    the circuit the atom is a small number, and the shapes share the wires of their values: of those of one sign and size the first
    of each shape is on the first wire, and so on, so a link is as wide as that needs. An atom is nothing else in a circuit.
    - Such a type may stand wherever a type does: an argument, a result, a state (`:idle | {:busy, u8}`), within a tuple, the elements of
      a list. Within a shape stand integers, tuples of them and types of several shapes.
    - Patterns take a value apart, not `elem/2`; one that is none of the shapes stops the compile. `==` compares two values, `<` and `>` do not.
    - A function may pass a value on as another type that has the same shapes, in any order and with others beside them: each goes by its
      atom. A type that lacks one is refused; take the value apart first. From one stage of an instance to the next the type is the
      same; a function between them, `def as_step(x), do: x`, gives it the other.
    - An instance takes and gives the tuples with their atoms, as do `hold(h)` and an `EHLS.Agent` with a name. An event
      (`EHLS.PubSub.broadcast`) is an integer: a function before it makes one of the value.

    ```elixir
    @type step :: {:add, u16, u16} | {:keep, u16} | :none

    @spec value(step) :: u17
    def value({:add, x, y}), do: x + y
    def value({:keep, x}), do: x
    def value(:none), do: 0
    ```

  - **Functions of lists:** a `def` with `list(t)`, or `list(t, n)` of up to n elements, in its `@spec` takes a whole list as one
    element of the stream. Its body is made of `Enum.map`, `Enum.zip_with`, `Enum.reduce`, `Enum.zip_reduce` and `Enum.chunk_every`
    (`(n)`, or `(n, n, :discard)`, which leaves out a last part shorter than n):

    ```elixir
    @spec add(s16, s40) :: s40
    def add(x, sum), do: sum + x

    @spec total(list(s16)) :: s40
    def total(xs), do: Enum.reduce(xs, 0, &add/2)

    @spec louder(list(s16), u4) :: list(s20)
    def louder(xs, by), do: Enum.map(xs, &(&1 * by))
    ```

    It has one clause, without a guard, and takes one list or two; an argument that is no list is a value for the whole list. A
    list gone through once flows, at best an element a clock, and may be of any length. One the function needs again is kept in the
    FPGA's memory, so its longest length must be there, `list(t, n)`. All that can be written, with a matrix product and a weighted
    average: `docs/syntax_and_rules.md`, "Lists".
  - **Several clauses:** a function can have clauses with patterns and guards, and the last
    must match everything, as in `case`. A function with a memory has one clause.

    ```elixir
    @spec classify(u8) :: u8
    def classify(0) do
      200
    end

    def classify(x) when x < 16 do
      x * 2
    end

    def classify(x) do
      x >>> 1
    end
    ```

  - **Calls:** a function can call others of the same module, in any order. This adds no circuit of its own: the
    body is expanded at each call, so two calls cost two copies. In the circuit the arguments and the result are as wide as the callee's types. A function with several arguments is placed with the stream as one of them and levels or integers as
    the others (`map(&scale(&1, 3))`, `EHLS.Pipeline`). Functions with a memory or a list as the output cannot be called, and neither can a function call itself.

    ```elixir
    @spec sat16(s32) :: s16
    def sat16(v) do
      if v > 32767, do: 32767, else: if(v < -32768, do: -32768, else: v)
    end

    @spec mix(s16, s16, u4) :: s16
    def mix(a, b, k) do
      sat16(a * k + b)
    end
    ```

    A function of another module of `use EHLS` is used as one of this module: called in a function (`Other.f(x)`), placed in a
    `definstance` (`transform(0, &Other.step/2)`, `map(&Other.f/1)`), or, a stream function, piped into (`x |> Other.chain(k)`). All of
    that module's functions with such a `@spec` are brought in as written, with the values of the module attributes they read. A
    name defined in both modules (with such a `@spec` here or without), a name two such modules define differently, or an attribute of
    another value here, is a compile error. A name with `__` is kept for the circuits EHLS makes of a function. The other module is
    found when this one is compiled (Elixir's compiler compiles it first; a module defined inside this one may be too), by the name it
    has where the call is written.

  - **Table values:** functions and `definstance` are processed together at the end of the module, so `Enum.at(@t, i)` has the value last set in `@t`.
  - **Loops:** `for k <- a..b, reduce:` is a loop in the circuit: one copy of the body, used
    again and again. `Enum.reduce(a..b, ...)` is unrolled: n copies of the body side by side,
    `k` a constant. Unroll for speed, loop for size; both nest. A step that is a sum, `fn k, sum -> sum + e end` with no
    `sum` in `e`, is added as a balanced tree: 64 terms go through 6 adders, not 64. The bounds are constants, module
    attributes too: `0..(@lanes - 1)`.

  What cannot become a circuit stops the compile, with a `CompileError` giving the file and the line of the expression, or
  of the call in a `definstance`. Whether an expression can become a circuit shows when `mix ehls.compile` builds it.

  ## Stream functions

  A function can take a stream as well as a single value. This gives a name to functions joined with the pipe, for using them several times.
  It calls real functions, so its module has `import EHLS.Stream` (or the calls are written `EHLS.Stream.map(...)`).

  ```elixir
  import EHLS.Stream

  @spec fir(tuple(s16, 32)) :: s18
  def fir(w) do
    ...
  end

  @spec lowpass(stream(s16)) :: stream(s18)
  def lowpass(x) do
    x |> chunk_every(32, 4, :discard) |> map(&fir/1)
  end

  [100, -200, 300, 400] |> lowpass() |> Enum.to_list()    # on the CPU: a list in, an Elixir stream out

  @spec filtered(stream(s16)) :: stream(s18)
  definstance filtered(samples) do
    samples |> lowpass()            # placed as a circuit
  end
  ```

  - **What it holds:** the functions of `EHLS.Stream` (`map`, `transform`, `chunk_every`, ...) and other stream functions. The body starts with its argument and ends in a stream. Devices and built-in
    blocks cannot run on the CPU, so they cannot be here.
  - **Lists and several streams:** `chunk_every(n)`, `zip_with(xs, ys, &f/2)`, functions of lists and names (`tops = ys |> ...`) too, with streams of lists
    and more than one stream in the `@spec`. An instance that calls such a function has its stages in the call's place, and the compile looks at them there:

    ```elixir
    @spec under(stream(s16), stream(s16)) :: stream(s17)
    def under(xs, ys) do
      tops = ys |> chunk_every(4) |> map(&largest/1)
      xs |> chunk_every(4) |> zip_with(tops, &less/2) |> concat()
    end
    ```

  - **On the CPU:** a list goes through element by element. Elements stay as they are, tuples and signs included. A function whose output is a list (`{[y], s}` / `{[], s}`, `list(t, n)`) makes the list shorter or longer, `chunk_every` shorter. So a whole chain can be tested with `mix test`, without a board; to compare it with the circuit, run an instance using it through `mix ehls.sim`.
  - **State:** on the CPU each call starts from the `transform`'s initial state. A circuit's state goes on, so results agree from the initial state. To go on computing on the CPU, call
    the function with state directly, giving it the state.
  - **Levels:** after the stream, arguments with a type (up to 32 bits) are levels the functions in its pipe
    take, and the `definstance` placing it says where each comes from (`EHLS.Pipeline`, "Instances of levels"):

    ```elixir
    @spec louder(stream(s16), u9) :: stream(s16)
    def louder(x, k) do
      x |> map(&smooth/1) |> map(&scale(&1, k))
    end

    Enum.to_list(louder([100, 200, 300], 5))       # on the CPU: k is 5 for the whole list

    @spec player(stream(s16)) :: stream(s16)
    definstance player(samples) do
      louder(samples, k_hw(:value))  # in the circuit: scale reads k_hw's result at each value
    end
    ```

    So the CPU and the circuit agree while the level does not change. A level can be given on to another stream
    function, `x |> louder(k)`, or be an integer where it is placed, `louder(samples, 3)`.
  - **Circuit:** a stream function is a definition too and makes no circuit. Used in an instance, it is expanded in place. Used twice, there are two circuits, with
    two states.
  - **Types:** the argument's type must widen to the input of the first function in the pipe, and the end of the pipe to the result's type. The rule is that of the links.
  - **Names:** what is named inside is named as if placed in the instance directly: `f(:value, :total)` (`transform(0, &sum/2) |> hold(:total)`). A function used twice repeats the names.
  """
  import Bitwise

  # generated for the application (the runtime backend): EHLS.PubSub.subscribe/1 uses it on the board
  @compile {:no_warn_undefined, :hw_kernels}

  @doc false
  # where a module writes its circuits: EHLS_OUT_DIR, unless EHLS_OUT_MODULES (comma-separated) names other
  # modules only (priv/hls_compile.sh: a package's circuits)
  def out_dir(module) do
    dir = if Process.get(:ehls_without_circuits), do: nil, else: System.get_env("EHLS_OUT_DIR")

    case System.get_env("EHLS_OUT_MODULES") do
      only when is_binary(only) and only != "" -> if inspect(module) in String.split(only, ","), do: dir
      _ -> dir
    end
  end

  @doc false
  # `fun` compiles modules whose circuits are made in others
  def without_circuits(fun) do
    before = Process.put(:ehls_without_circuits, true)

    try do
      fun.()
    after
      if before, do: Process.put(:ehls_without_circuits, before), else: Process.delete(:ehls_without_circuits)
    end
  end

  @doc """
  `use EHLS` makes circuits of the module's functions with a `@spec` of its types (`EHLS`), and imports `definstance`. Options:

    * `blocks: [module | {module, options}]`: packages of blocks and peripherals
      (`EHLS.Blocks`) for the SoC backend in use, besides its built-in ones
      (`EHLS.Blocks.defaults/0`); options go to the package's gateware (e.g.
      `pins: [dout: "j5:7"]` over its default pins); `blocks: :config`: those of
      `config :elixir_hls, block_options:`, for a module that several boards build (`EHLS.Blocks`);
    * `peripherals: [atom]`: SoC peripherals of those packages the application uses (e.g. a
      LCD).
    * `on: :nif | :beam | :cpu`: the module's own functions on the CPU as the generated C, as Elixir, or as
      `config :elixir_hls, cpu:` says (`EHLS.NIF.Module`): for a `GenServer` and the functions it calls. A function with a `@spec`
      of EHLS's types is computed there as on the FPGA, in the types' widths.
    * `direct: true`: a `GenServer` placed so is called directly from placed callers' C, its `handle_call/3` run in
      the caller's process (`EHLS.NIF.Module`, "A server called directly").
    * `slice_ms: n` (1 to 1000): how long a run of the module's C goes before it gives its place back, for the runs
      entered at the module: from the BEAM, or by message (`EHLS.NIF.Module`, "Slices"); else 2 ms. A placed
      caller's direct call of the module runs under the caller's slice: a caller whose runs are long declares its own.

  With `EHLS_OUT_DIR` set at compile time, `<module>.packages` (the packages and their options)
  and `<module>.peripherals` go there for the SoC (priv/gen_manifest.py).
  """
  defmacro __using__(opts) do
    EHLS.Error.compile(__CALLER__.file, __CALLER__.line, fn -> EHLS.Compiler.using(opts, __CALLER__) end)
  end

  @doc """
  `definstance`: see `EHLS.Pipeline`.
  """
  # (on one line the options come with the do: definstance f(xs), on: :fpga, do: ...)
  defmacro definstance(head, opts) do
    {chain, opts} = Keyword.pop!(opts, :do)
    EHLS.Compiler.remember(__CALLER__, :hw_instance_defs, {head, opts, chain})
  end

  defmacro definstance(head, opts, do: chain), do: EHLS.Compiler.remember(__CALLER__, :hw_instance_defs, {head, opts, chain})

  @doc false
  defmacro __before_compile__(env), do: EHLS.Compiler.before_compile(env)

  @doc false
  # a stage's state words, taken at one clock in the hardware, as a value of their types (one
  # word: the integer, several: a tuple)
  def __state__(rt, stage, types) do
    vals = __state_words__(rt.peek(stage, length(types)), types)
    if length(vals) == 1, do: hd(vals), else: List.to_tuple(vals)
  end

  @doc false
  # an agent's state in the shape it is written in (`zeros`: tuples in tuples)
  def __state__(rt, stage, types, zeros) do
    {value, []} = __fill__(zeros, __state_words__(rt.peek(stage, length(types)), types))
    value
  end

  defp __fill__(z, vs) when is_tuple(z) do
    {items, rest} = :lists.mapfoldl(&__fill__/2, vs, :erlang.tuple_to_list(z))
    {:erlang.list_to_tuple(items), rest}
  end

  defp __fill__(_z, [v | rest]), do: {v, rest}

  defp __state_words__([], []), do: []
  defp __state_words__([v | vs], [{w, s} | ts]), do: [wrap(v, w, s) | __state_words__(vs, ts)]

  # The CPU ends of an instance (see EHLS.Pipeline). All of this runs on the board: nothing here that
  # AtomVM's library lacks (Keyword), and a caller waits in a receive, so other processes keep running.

  @default_timeout 5000

  defp opt(opts, key, default) do
    case :lists.keyfind(key, 1, opts) do
      {^key, v} -> v
      false -> default
    end
  end

  # how many elements a binary holds: a whole number, or it raises
  defp elements!(bytes, size) when rem(bytes, size) == 0, do: div(bytes, size)
  defp elements!(_, _), do: :erlang.error(:badarg)

  defp check!(:ok), do: :ok
  defp check!(reason), do: :erlang.error(reason)

  defp answer(:ok), do: :ok
  defp answer(reason), do: {:error, reason}

  @doc false
  # how many elements come out for `data`: what `out:` says, else `num` for each of its elements (or lists), nil: not known
  def __out_size__(opts, data, bytes, num) do
    case opt(opts, :out, nil) do
      nil when num == nil -> :erlang.error(:out_size_needed)
      nil -> count(data, bytes) * num
      n -> n
    end
  end

  @doc false
  # the same of an output of lists whose lengths depend on the values: {:lists, k}, asked for in parts (more/9)
  def __out_lists__(opts, data, bytes, num) do
    case opt(opts, :out, nil) do
      nil -> {:lists, count(data, bytes) * num}
      n -> n
    end
  end

  @doc false
  # a list of elements to the packed binary the CPU end takes, by the runtime's NIF
  def __packed__(_rt, bin, _layout) when is_binary(bin), do: bin
  def __packed__(rt, list, layout), do: rt.pack(list, layout)

  @doc false
  # an input of lists, each a list or its elements packed in a binary, as an instance on the CPU goes through them:
  # {x, some, last}, an empty list one without an element (EHLS.FiniteList)
  def __lists__([list | rest], zero, layout, pack) do
    list = if is_binary(list), do: pack.unpack(list, layout), else: list
    if not is_list(list), do: :erlang.error(:badarg)
    list_elements(list, zero, __lists__(rest, zero, layout, pack))
  end

  def __lists__([], _zero, _layout, _pack), do: []
  def __lists__(_, _zero, _layout, _pack), do: :erlang.error(:badarg)

  @doc false
  # the same for a CPU end of the circuit (hls_litex.py ListsIn): each list its length, a u32 in as many whole elements as it takes, and its
  # elements, `size` bytes each; the circuit makes some and last
  def __packed_lists__(rt, lists, layout, size) when is_list(lists), do: :erlang.iolist_to_binary(packed_lists(rt, lists, layout, size))
  def __packed_lists__(_rt, _, _layout, _size), do: :erlang.error(:badarg)

  defp packed_lists(_rt, [], _layout, _size), do: []

  defp packed_lists(rt, [list | rest], layout, size) do
    bin =
      cond do
        is_binary(list) -> list
        list == [] -> <<>>
        is_list(list) -> rt.pack(list, layout)
        true -> :erlang.error(:badarg)
      end

    n = elements!(byte_size(bin), size)
    [<<n::little-32>>, :lists.duplicate(div(size + 3, size) * size - 4, 0) | [bin | packed_lists(rt, rest, layout, size)]]
  end

  @doc false
  # two inputs of lists a function takes together: as many of each, else the lists of the next call would meet the wrong ones
  # (the ranges of a `read` may be a binary, packed: elements of so many bytes)
  def __as_many__(a, a_bytes, b, b_bytes) do
    if count(a, a_bytes) == count(b, b_bytes), do: :ok, else: :erlang.error(:badarg)
  end

  @doc false
  # `out:` of an output of one value for each element of `data`, where the caller does not say it
  def __out_each__(opts, data, bytes), do: if(opt(opts, :out, nil), do: opts, else: [{:out, count(data, bytes)} | opts])

  @doc false
  # .. and of an output of lists as long as those of the inputs, [{lists, an element's bytes}] (as the shortest of several); an empty one goes
  # as one element
  def __out_as_long__(opts, datas), do: if(opt(opts, :out, nil), do: opts, else: [{:out, as_long(datas, 0)} | opts])

  defp as_long([{[], _} | _], n), do: n
  defp as_long(datas, n), do: as_long(for({[_ | rest], bytes} <- datas, do: {rest, bytes}), n + max(shortest(datas), 1))

  defp shortest([{[list | _], bytes}]), do: count(list, bytes)
  defp shortest([{[list | _], bytes} | rest]), do: min(count(list, bytes), shortest(rest))
  defp shortest(_), do: :erlang.error(:badarg)

  defp count(xs, _) when is_list(xs), do: length(xs)
  defp count(bin, bytes) when rem(byte_size(bin), bytes) == 0, do: div(byte_size(bin), bytes)
  defp count(_, _), do: :erlang.error(:badarg)

  defp list_elements([], zero, rest), do: [{zero, 0, 1} | rest]
  defp list_elements([x], _zero, rest), do: [{x, 1, 1} | rest]
  defp list_elements([x | xs], zero, rest), do: [{x, 1, 0} | list_elements(xs, zero, rest)]

  @doc false
  # the output as `as:` says (:list or :binary), else in the form of the input
  def __as__(rt, bin, opts, list?, layout) do
    case opt(opts, :as, if(list?, do: :list, else: :binary)) do
      :binary -> bin
      :list -> rt.unpack(bin, layout)
      _ -> :erlang.error(:badarg)
    end
  end

  @doc false
  # an output of lists as it comes from the circuit, {x, some, last} packed (size: the bytes of x): the lists, or with :binary each one's
  # elements packed. (Not Enum: this runs on AtomVM)
  def __lists_out__(rt, bin, opts, list?, layout, size) do
    case opt(opts, :as, if(list?, do: :list, else: :binary)) do
      :binary -> parts_out(bin, size, [], [])
      :list -> lists_out(rt.unpack(bin, layout), [], [])
      _ -> :erlang.error(:badarg)
    end
  end

  @doc false
  # the same of an instance on the CPU, whose elements are {x, some, last} already; layout: of x
  def __cpu_lists_out__(pack, out, opts, list?, layout) do
    lists = lists_out(out, [], [])

    case opt(opts, :as, if(list?, do: :list, else: :binary)) do
      :binary -> for(list <- lists, do: pack.pack(list, layout))
      :list -> lists
      _ -> :erlang.error(:badarg)
    end
  end

  defp lists_out([{x, some, last} | rest], list, lists) do
    list = if some == 1, do: [x | list], else: list
    if last == 1, do: lists_out(rest, [], [:lists.reverse(list) | lists]), else: lists_out(rest, list, lists)
  end

  defp lists_out([], [], lists), do: :lists.reverse(lists)
  defp lists_out([], _, _), do: :erlang.error(:list_not_ended)

  defp parts_out(<<>>, _size, [], lists), do: :lists.reverse(lists)
  defp parts_out(<<>>, _size, _, _), do: :erlang.error(:list_not_ended)

  defp parts_out(bin, size, list, lists) do
    <<x::binary-size(size), some, last, rest::binary>> = bin
    # (one bit each: the circuit may leave the others as it likes)
    list = if band(some, 1) == 1, do: [x | list], else: list
    if band(last, 1) == 1, do: parts_out(rest, size, [], [:erlang.iolist_to_binary(:lists.reverse(list)) | lists]), else: parts_out(rest, size, list, lists)
  end

  @doc false
  def __send__(_rt, _pipe, _e, name, tag, <<>>, _size) do
    send(self(), {name, tag, :sent})
    :ok
  end

  def __send__(rt, pipe, e, name, tag, bin, size) do
    elements!(byte_size(bin), size)
    answer(rt.end_send(e, pipe, name, tag, bin))
  end

  @doc false
  def __request__(_rt, _pipe, _e, name, 0, _size) do
    send(self(), {name, :out, <<>>})
    :ok
  end

  def __request__(rt, pipe, e, name, n, size) when n > 0, do: answer(rt.end_request(e, pipe, name, :out, n * size))
  def __request__(_rt, _pipe, _e, _name, _n, _size), do: :erlang.error(:badarg)

  # a timeout cancels; a message on its way before that must not reach the next call
  defp wait(name, tag, ends, rt, opts) do
    t = opt(opts, :timeout, @default_timeout)

    receive do
      {^name, ^tag, v} -> v
    after
      t ->
        for e <- ends, do: rt.end_cancel(e)
        flush(name, tag)
        :erlang.error(:timeout)
    end
  end

  # the output of a call whose inputs `ins`, [{end, tag, ..}], have been sent: these go with it
  defp wait_out(name, ins, eout, rt, opts) do
    t = opt(opts, :timeout, @default_timeout)

    receive do
      {^name, :out, v} -> v
    after
      t ->
        rt.end_cancel(eout)
        flush(name, :out)
        cancel(name, ins, rt)
        :erlang.error(:timeout)
    end
  end

  # (an input may have been read already, its message waiting)
  defp cancel(name, ins, rt) do
    for i <- ins do
      rt.end_cancel(:erlang.element(1, i))
      flush(name, :erlang.element(2, i))
    end
  end

  defp flush(name, tag) do
    receive do
      {^name, ^tag, _} -> flush(name, tag)
    after
      0 -> :ok
    end
  end

  @doc false
  def __in__(rt, pipe, e, name, tag, bin, size, opts) do
    check!(__send_raw__(rt, pipe, e, name, tag, bin, size))
    :sent = wait(name, tag, [e], rt, opts)
    :ok
  end

  @doc false
  def __out__(rt, pipe, e, name, n, size, opts) do
    check!(__request_raw__(rt, pipe, e, name, n, size))
    wait(name, :out, [e], rt, opts)
  end

  # An output of k lists of lengths nobody knows: the CPU end's DMA ends after as many elements as it was asked for, so never more than are sure
  # to come. Of each list that has not ended one element at least is still to come (an empty one is one element): as many are asked for, their
  # ends counted, and again until all have ended. `bin` is what the first request gave.
  defp more(_rt, _pipe, _ins, _eout, _name, n, _size, bin, _opts) when is_integer(n), do: bin
  defp more(rt, pipe, ins, eout, name, {:lists, k}, size, bin, opts), do: more(rt, pipe, ins, eout, name, k, size, bin, opts, [])

  defp more(rt, pipe, ins, eout, name, open, size, bin, opts, got) do
    case open - ended(bin, size - 1, 0) do
      0 ->
        :erlang.iolist_to_binary(:lists.reverse([bin | got]))

      open ->
        case __request_raw__(rt, pipe, eout, name, open, size) do
          :ok ->
            # (`timeout:` is for each request: many of them take their time, and elements keep coming)
            more(rt, pipe, ins, eout, name, open, size, wait_out(name, ins, eout, rt, opts), opts, [bin | got])

          reason ->
            cancel(name, ins, rt)
            :erlang.error(reason)
        end
    end
  end

  # the elements {x, some, last} that are the last of their list: `last` is the last byte of each
  defp ended(<<>>, _before, n), do: n

  defp ended(bin, before, n) do
    <<_::binary-size(before), last, rest::binary>> = bin
    ended(rest, before, n + band(last, 1))
  end

  # the elements of the first request
  defp first({:lists, k}), do: k
  defp first(n), do: n

  # The callers of an instance in the FPGA, one after the other: f(data) asks for the output and sends the input, and two processes at once would
  # get each other's. A table has who is in a call of an instance, {key, pid}, and who is next, {{key, :next}, pid}; the others wait for that place,
  # so a process that calls again and again does not keep it. A turn nobody else wants costs a few lookups, no process. (Here and not in a
  # module of its own: the runtimes' packs take this one.)

  @turns :ehls_turns

  @doc false
  # f.() when it is this process's turn, `:timeout` raised if that does not come in `timeout` ms
  def __in_turn__(key, timeout, f) do
    take_turn(key, timeout)
    do_turn(key, f)
  end

  defp do_turn(key, f) do
    f.()
  after
    leave_turn(key)
  end

  defp take_turn(key, timeout) do
    if :ets.member(@turns, {key, :next}) or not :ets.insert_new(@turns, {key, self()}), do: wait_turn(key, timeout)
  catch
    # no table yet
    :error, :badarg ->
      turns_table()
      take_turn(key, timeout)
  end

  defp wait_turn(key, timeout) do
    until = if timeout == :infinity, do: timeout, else: :erlang.monotonic_time(:millisecond) + timeout
    turn_at({key, :next}, until)

    try do
      turn_at(key, until)
    after
      leave_turn({key, :next})
    end
  end

  defp turn_at(at, until) do
    cond do
      :ets.insert_new(@turns, {at, self()}) ->
        :ok

      gone?(at) ->
        turn_at(at, until)

      # (an integer is less than an atom)
      :erlang.monotonic_time(:millisecond) >= until ->
        :erlang.error(:timeout)

      true ->
        receive do
        after
          1 -> turn_at(at, until)
        end
    end
  end

  # a process that ended within its call leaves its place: taken away, unless another has it by now
  defp gone?(at) do
    case :ets.lookup(@turns, at) do
      [{_, pid} = entry] ->
        if :erlang.is_process_alive(pid) do
          false
        else
          :ets.delete_object(@turns, entry)
          true
        end

      [] ->
        true
    end
  end

  defp leave_turn(at) do
    :ets.delete_object(@turns, {at, self()})
  catch
    :error, :badarg -> :ok
  end

  @doc false
  # f(:stop): whoever is in a call of the instance waits for what does not come any more, and is not waited for
  def __turn_over__(key) do
    :ets.delete(@turns, key)
    :ok
  catch
    :error, :badarg -> :ok
  end

  defp turns_table do
    ref = make_ref()
    :erlang.spawn(__MODULE__, :__keep_turns__, [self(), ref])

    receive do
      {^ref, :there} -> :ok
      {^ref, reason} -> :erlang.error(reason)
    end
  end

  @doc false
  # a process that only has the table: a table goes with the one that made it. (It ends up in `timer`: new versions of this module leave it alone)
  def __keep_turns__(caller, ref) do
    made =
      try do
        :ets.new(@turns, [:named_table, :public])
        :there
      catch
        # another caller was first
        :error, :badarg -> :another
        _, reason -> reason
      end

    send(caller, {ref, if(made == :another, do: :there, else: made)})
    if made == :there, do: :timer.sleep(:infinity)
  end

  # A stream has no borders where its calls have them: of an instance that makes one out of several (chunk_every), what is over at the end of a
  # call goes on with the next one. So how many come out of a call depends on the calls before, and the table of the turns has, {pipe, :over},
  # for each input how many have gone in and what has not. `plan`: {steps, each, waits?}. steps, [{a, b, c}]: of n come (n * a + c) / b, one
  # after the other; each: the elements of one that comes out, or :lists where only the values say it; waits?: an output of lists could stand
  # still within one, with the input behind it, so what is over waits here, and goes in once its list can be whole.

  @doc false
  # the call f(data): fun.(what goes in of each input, how many come out). data: of each input a packed binary or a list of lists, and the bytes
  # of an element
  def __goes_on__(pipe, opts, {steps, each, waits?} = plan, data, fun) do
    __in_turn__({pipe, :goes_on}, opt(opts, :timeout, @default_timeout), fn ->
      was = over(pipe)
      ins = ins(was, data)
      counts = for {d, bytes} <- data, do: count(d, bytes)
      if length(:lists.usort(counts)) > 1, do: :erlang.error(:badarg)

      all = for {{n, over}, {d, bytes}} <- :lists.zip(ins, data), do: {n, joined(over, d), bytes}
      before = come(steps, least(for({{n, over}, {_, bytes}} <- :lists.zip(ins, data), do: n + over(over, bytes))))
      come = come(steps, least(for({n, d, bytes} <- all, do: n + count(d, bytes))))
      said = opt(opts, :out, nil)
      upto = if waits? and said == nil, do: if(come > before, do: needed(steps, come), else: 0)
      parts = for {n, d, bytes} <- all, do: split(d, bytes, if(upto, do: max(upto - n, 0), else: count(d, bytes)))
      go = for {go, _} <- parts, do: go
      # (nothing would ask the circuit)
      if was == :stopped and hd(counts) > 0 and hd(go) in [<<>>, []], do: :erlang.error(:stopped)

      out =
        cond do
          said != nil -> said
          each == :lists -> {:lists, come - before}
          true -> (come - before) * each
        end

      now = for {{n, _, bytes}, {go, over}} <- :lists.zip(all, parts), do: {n + count(go, bytes), over}
      with_over(pipe, plan, was, now, fn -> fun.(go, out) end)
    end)
  end

  @doc false
  # f(:in, data) and f(:send, ..) of the `at`-th of `inputs` inputs: fun.(what goes in), with what waited here before it
  # timeout: nil: not while a call is on its way
  def __goes_in__(pipe, plan, at, inputs, data, bytes, timeout, fun) do
    between_calls(pipe, timeout, fn ->
      was = over(pipe)
      ins = ins(was, :lists.seq(1, inputs))
      {n, over} = :lists.nth(at, ins)
      data = joined(over, data)
      with_over(pipe, plan, was, put_nth(ins, at, {n + count(data, bytes), nil}), fn -> fun.(data) end)
    end)
  end

  @doc false
  # one element without DMA, those that waited here before it
  def __goes_in_one__(rt, pipe, plan, at, inputs, e, value, layout, bytes) do
    between_calls(pipe, nil, fn -> push_on(rt, pipe, plan, at, inputs, e, value, layout, bytes) end)
  end

  defp between_calls(pipe, nil, fun) do
    key = {pipe, :goes_on}
    if turn_now?(key), do: do_turn(key, fun), else: {:error, :busy}
  end

  defp between_calls(pipe, timeout, fun), do: __in_turn__({pipe, :goes_on}, timeout, fun)

  defp turn_now?(key) do
    take_turn(key, 0)
    true
  catch
    :error, :timeout -> false
  end

  defp push_on(rt, pipe, plan, at, inputs, e, value, layout, bytes) do
    was = over(pipe)
    ins = ins(was, :lists.seq(1, inputs))

    case :lists.nth(at, ins) do
      {n, over} when over in [nil, <<>>] ->
        with_over(pipe, plan, was, put_nth(ins, at, {n + 1, nil}), fn -> __push__(rt, pipe, e, value, layout) end)

      {n, over} ->
        {one, rest} = split(over, bytes, 1)

        case with_over(pipe, plan, was, put_nth(ins, at, {n + 1, rest}), fn -> answer(rt.end_push(e, pipe, push_words(one, []))) end) do
          :ok -> push_on(rt, pipe, plan, at, inputs, e, value, layout, bytes)
          error -> error
        end
    end
  end

  @doc false
  # f(:stop) and f(:start): the stream ends, and begins anew
  def __goes_anew__(pipe, :stop) do
    __turn_over__({pipe, :goes_on})
    put_over(pipe, :stopped)
  end

  # (one that is running goes on)
  def __goes_anew__(pipe, :start), do: if(over(pipe) == :stopped, do: put_over(pipe, nil), else: :ok)

  @doc false
  # new circuits in the FPGA: nothing has gone into them
  def __all_anew__ do
    :ets.match_delete(@turns, {{:_, :over}, :_})
    :ok
  catch
    :error, :badarg -> :ok
  end

  # written before fun, which may be the last this process does; taken back where nothing went in
  defp with_over(pipe, {steps, _, _}, was, now, fun) do
    now = fewer(now, steps)
    put_over(pipe, now)

    try do
      fun.()
    catch
      kind, reason ->
        if reason != :timeout, do: back_over(pipe, now, was)
        :erlang.raise(kind, reason, [])
    else
      {:error, _} = error ->
        back_over(pipe, now, was)
        error

      done ->
        done
    end
  end

  # (unless the stream ended meanwhile)
  defp back_over(pipe, now, was), do: if(over(pipe) == now, do: put_over(pipe, was))

  defp over(pipe) do
    case :ets.lookup(@turns, {pipe, :over}) do
      [{_, over}] -> over
      [] -> nil
    end
  catch
    # no table yet
    :error, :badarg -> nil
  end

  defp put_over(pipe, nil) do
    :ets.delete(@turns, {pipe, :over})
    :ok
  catch
    :error, :badarg -> :ok
  end

  defp put_over(pipe, over) do
    :ets.insert(@turns, {{pipe, :over}, over})
    :ok
  catch
    :error, :badarg ->
      turns_table()
      put_over(pipe, over)
  end

  defp ins(was, inputs) when was in [nil, :stopped], do: for(_ <- inputs, do: {0, nil})
  defp ins(ins, _), do: ins

  defp over(nil, _bytes), do: 0
  defp over(over, bytes), do: count(over, bytes)

  defp joined(nil, data), do: data
  defp joined(over, data) when is_binary(over), do: over <> data
  defp joined(over, data), do: over ++ data

  defp split(data, bytes, n) when is_binary(data) do
    size = n * bytes
    <<go::binary-size(size), over::binary>> = data
    {go, over}
  end

  defp split(data, _bytes, n), do: :lists.split(n, data)

  defp put_nth([_ | xs], 1, x), do: [x | xs]
  defp put_nth([y | xs], n, x), do: [y | put_nth(xs, n - 1, x)]

  defp least([n]), do: n
  defp least([n | ns]), do: min(n, least(ns))

  @doc false
  # how many have come of n
  def come([], n), do: n
  def come([{a, b, c} | steps], n), do: come(steps, max(div(n * a + c, b), 0))

  @doc false
  # .. and the fewest of which m come
  def needed(_, 0), do: 0
  def needed([], m), do: m
  def needed([{a, b, c} | steps], m), do: div(needed(steps, m) * b - c + a - 1, a)

  # Counts that would grow for ever, less what makes no difference: past the first that comes, as many as all steps take together
  defp fewer(ins, steps) do
    past = least(for({n, _} <- ins, do: n)) - needed(steps, 1)
    round = :lists.foldl(fn {_, b, _}, r -> r * b end, 1, steps)
    if past < round, do: ins, else: for({n, over} <- ins, do: {n - div(past, round) * round, over})
  end

  # a call of an instance that gives back what is its own: one process at a time
  defp in_turn(pipe, opts, f), do: __in_turn__(pipe, opt(opts, :timeout, @default_timeout), f)

  @doc false
  def __both__(rt, pipe, ein, eout, name, tag, bin, in_size, n, out_size, opts),
    do: in_turn(pipe, opts, fn -> both(rt, pipe, ein, eout, name, tag, bin, in_size, n, out_size, opts) end)

  defp both(rt, pipe, ein, eout, name, tag, bin, in_size, n, out_size, opts) do
    check!(__request_raw__(rt, pipe, eout, name, first(n), out_size))

    case __send_raw__(rt, pipe, ein, name, tag, bin, in_size) do
      :ok ->
        :ok

      reason ->
        rt.end_cancel(eout)
        flush(name, :out)
        :erlang.error(reason)
    end

    # the output first: the input's message may come after it, and is then waiting already
    out = more(rt, pipe, [{ein, tag}], eout, name, n, out_size, wait_out(name, [{ein, tag}], eout, rt, opts), opts)
    :sent = wait(name, tag, [ein], rt, opts)
    out
  end

  @doc false
  # one element given to an input without DMA: packed as the DMA reads it, as 32-bit words
  def __push__(rt, pipe, e, value, layout) do
    answer(rt.end_push(e, pipe, push_words(rt.pack([value], layout), [])))
  end

  defp push_words(<<w::little-32, rest::binary>>, acc), do: push_words(rest, [w | acc])
  defp push_words(<<>>, acc), do: :lists.reverse(acc)
  defp push_words(tail, acc), do: push_words(tail <> <<0::size(32 - bit_size(tail))>>, acc)

  @doc false
  # an instance's inputs together, [{end, tag, binary, element size}], as many elements each, and its
  # output (eout nil: none): what f(a, b) gives
  def __all__(rt, pipe, ins, eout, name, n, out_size, opts, together?) do
    counts = for {_, _, bin, size} <- ins, do: elements!(byte_size(bin), size)
    # (inputs of lists: each list as long as it is)
    if together? and length(:lists.usort(counts)) > 1, do: :erlang.error(:badarg)
    in_turn(pipe, opts, fn -> all(rt, pipe, ins, eout, name, n, out_size, opts) end)
  end

  defp all(rt, pipe, ins, eout, name, n, out_size, opts) do
    if eout, do: check!(__request_raw__(rt, pipe, eout, name, first(n), out_size))
    send_all(rt, pipe, ins, eout, name, [])
    out = if eout, do: more(rt, pipe, ins, eout, name, n, out_size, wait_out(name, ins, eout, rt, opts), opts), else: :ok
    for {e, tag, _, _} <- ins, do: :sent = wait(name, tag, [e], rt, opts)
    out
  end

  defp send_all(_rt, _pipe, [], _eout, _name, _done), do: :ok

  defp send_all(rt, pipe, [{e, tag, bin, size} | rest], eout, name, done) do
    case __send_raw__(rt, pipe, e, name, tag, bin, size) do
      :ok ->
        send_all(rt, pipe, rest, eout, name, [{e, tag} | done])

      reason ->
        for {d, t} <- done do
          rt.end_cancel(d)
          flush(name, t)
        end

        if eout do
          rt.end_cancel(eout)
          flush(name, :out)
        end

        :erlang.error(reason)
    end
  end

  defp __send_raw__(rt, pipe, e, name, tag, bin, size) do
    case __send__(rt, pipe, e, name, tag, bin, size) do
      :ok -> :ok
      {:error, reason} -> reason
    end
  end

  defp __request_raw__(rt, pipe, e, name, n, size) do
    case __request__(rt, pipe, e, name, n, size) do
      :ok -> :ok
      {:error, reason} -> reason
    end
  end

  # An instance of levels (EHLS.Level) called from the CPU: runs on the board too.

  @doc false
  # {{level, peek}, lane, in_specs, out_specs, shape}: writes the arguments' words, then the start
  # write; waits, unless wait: false, until the result of that write is held and gives it back
  def __level_call__(rt, pipe, {{level, peek}, lane, in_specs, out_specs, shape}, values, opts) do
    words = level_in_words(level_flatten(values, []), in_specs, lane, [])
    call = fn -> level_call(rt, pipe, level, peek, words, lane, out_specs, shape, opts) end
    # (the circuit holds the last result only: one that waits for its own; one that only writes does so at once)
    if opt(opts, :wait, true) == false, do: call.(), else: in_turn(pipe, opts, call)
  end

  defp level_call(rt, pipe, level, peek, words, lane, out_specs, shape, opts) do
    case rt.level_start(level, pipe, words) do
      :stopped ->
        :erlang.error(:stopped)

      issued ->
        if opt(opts, :wait, true) == false do
          :ok
        else
          t = opt(opts, :timeout, @default_timeout)
          deadline = if t == :infinity, do: t, else: :erlang.monotonic_time(:millisecond) + t
          level_wait(rt, peek, issued, lane, out_specs, shape, deadline)
        end
    end
  end

  @doc false
  # the result held now
  def __level_value__(rt, {{_level, peek}, lane, _in_specs, out_specs, shape}) do
    [_done | words] = rt.peek(peek, 1 + length(out_specs) * div(lane, 32))
    level_build(shape, level_decode(words, out_specs, lane, []))
  end

  # the count held with the result reached this write's (the counts go round at 32 bits)
  defp level_wait(rt, peek, issued, lane, out_specs, shape, deadline) do
    [done | words] = rt.peek(peek, 1 + length(out_specs) * div(lane, 32))

    cond do
      band(done - issued, 0xFFFFFFFF) < 0x80000000 ->
        level_build(shape, level_decode(words, out_specs, lane, []))

      :erlang.monotonic_time(:millisecond) > deadline ->
        :erlang.error(:timeout)

      true ->
        receive do
        after
          1 -> level_wait(rt, peek, issued, lane, out_specs, shape, deadline)
        end
    end
  end

    # the values of the arguments in order, tuples taken apart
  defp level_flatten([], acc), do: :lists.reverse(acc)
  defp level_flatten([v | rest], acc) when is_tuple(v), do: level_flatten(:erlang.tuple_to_list(v) ++ rest, acc)
  defp level_flatten([v | rest], acc) when is_integer(v), do: level_flatten(rest, [v | acc])
  defp level_flatten(_, _), do: :erlang.error(:badarg)

  # each value wrapped to its type, in 32-bit words, `lane` bits each
  defp level_in_words([], [], _lane, acc), do: :lists.reverse(acc)

  defp level_in_words([v | vs], [{w, s} | specs], lane, acc) do
    u = wrap(v, w, s) &&& (1 <<< lane) - 1
    acc = if lane == 64, do: [u >>> 32, u &&& 0xFFFFFFFF | acc], else: [u | acc]
    level_in_words(vs, specs, lane, acc)
  end

  defp level_in_words(_, _, _, _), do: :erlang.error(:badarg)

  defp level_decode([], [], _lane, acc), do: :lists.reverse(acc)

  defp level_decode([lo, hi | ws], [{w, s} | specs], 64, acc),
    do: level_decode(ws, specs, 64, [wrap(lo ||| hi <<< 32, w, s) | acc])

  defp level_decode([v | ws], [{w, s} | specs], 32, acc), do: level_decode(ws, specs, 32, [wrap(v, w, s) | acc])

  defp level_build(shape, values) do
    {v, []} = level_build_one(shape, values)
    v
  end

  defp level_build_one({:tuple, specs}, values) do
    {items, rest} = level_build_items(specs, values, [])
    {:erlang.list_to_tuple(items), rest}
  end

  defp level_build_one(_spec, [v | rest]), do: {v, rest}

  defp level_build_items([], values, acc), do: {:lists.reverse(acc), values}

  defp level_build_items([s | specs], values, acc) do
    {v, rest} = level_build_one(s, values)
    level_build_items(specs, rest, [v | acc])
  end


  @doc """
  The module the generated code calls to use the hardware: the runtime backend's
  (`c:EHLS.Runtime.module/0`, `EHLS.Backend`), nil without one (CPU only: no hardware clauses).
  It provides `pipe_enable(pipeline_index, on)`, `level_start(level, pipeline, words)`,
  `peek(stage, words)`, `end_send/5`, `end_request/5`, `end_cancel/1`, `end_push/3`, and `pack(list, layout)`,
  `unpack(binary, layout)` as `pack/2` and `unpack/2` do, `layout` a value's bits, negative when signed, or a tuple of those; the indices come from the
  module `:hw_kernels` the runtime backend generates.
  """
  def runtime do
    case EHLS.Backend.runtime() do
      nil -> nil
      rt -> rt.module()
    end
  end

  @doc """
  How the stages of an instance on the CPU run: `:beam` (the functions as Elixir, in the VM, anywhere) or
  `:nif` (their C, `mix ehls.compile --target cpu`, as machine code through the runtime's NIF). `EHLS_CPU`, else
  `config :elixir_hls, cpu: ...`, else `:beam`.
  """
  def cpu_code do
    case System.get_env("EHLS_CPU") do
      v when v in [nil, ""] -> Application.get_env(:elixir_hls, :cpu, :beam)
      "beam" -> :beam
      "nif" -> :nif
      v -> raise ArgumentError, "EHLS_CPU=#{v}: beam or nif"
    end
  end

  @doc """
  Where an instance's stages run unless the stage or the instance says (`on: :cpu | :fpga`): `EHLS_PLACEMENT`, else
  `config :elixir_hls, placement: ...`, else `:fpga` with a backend that makes circuits (a SoC or a device backend,
  `EHLS.Backend`), else `default`: `:cpu` (an application runs without an FPGA), `:fpga` when circuits are being made
  (`mix ehls.compile`). See `EHLS.Pipeline`, "Placement".
  """
  def placement(default \\ :cpu) do
    case System.get_env("EHLS_PLACEMENT") do
      v when v in [nil, ""] ->
        Application.get_env(:elixir_hls, :placement) ||
          if(EHLS.Backend.soc() || EHLS.Backend.get(:device), do: :fpga, else: default)

      "cpu" ->
        :cpu

      "fpga" ->
        :fpga

      v ->
        raise ArgumentError, "EHLS_PLACEMENT=#{v}: cpu or fpga"
    end
  end

  @doc """
  Whether the registers of an instance's FPGA wiring (`definstance ..., on: :fpga` with `output`: a clocked
  `transform`'s output and state, `reg`, events, samples) share a flip-flop where their bits always hold the same
  value: the same clock, update condition and initial value, and the same next value (the same bit of a
  combinational function's result, as CIRCT computes it). A `transform` whose output repeats part of its next state
  then keeps those bits once. Synchronizers (`sync`, `cdc`) and FIFOs are never shared. `EHLS_MERGE_REGISTERS`
  (`1` / `0`), else `config :elixir_hls, merge_registers: ...`, else `true`.
  """
  def merge_registers? do
    case System.get_env("EHLS_MERGE_REGISTERS") do
      v when v in [nil, ""] -> Application.get_env(:elixir_hls, :merge_registers, true)
      v when v in ["1", "true"] -> true
      v when v in ["0", "false"] -> false
      v -> raise ArgumentError, "EHLS_MERGE_REGISTERS=#{v}: 1 or 0"
    end
  end

  @doc "The low `n` bits of `x` as an unsigned integer."
  def unsigned(x, n), do: x &&& (1 <<< n) - 1

  @doc "The low `n` bits of `x` as a two's complement signed integer."
  def signed(x, n) do
    v = unsigned(x, n)
    if v >= 1 <<< (n - 1), do: v - (1 <<< n), else: v
  end

  @doc false
  def wrap(x, n, true), do: signed(x, n)
  def wrap(x, n, false), do: unsigned(x, n)

  # Code wrapping the value of `ast` to `spec`, element by element for tuples. Only immediate
  # terms in the generated code: AtomVM decodes a literal (a tuple, a big integer) from the
  # module's literal table on every use, which allocates and often collects garbage.

  @doc """
  Runs a stateful function on the CPU over a list of inputs from `state`:
  returns {outputs, final state}, like the FPGA does with a stream.
  """
  def run_cpu(fun, inputs, state), do: run_cpu(fun, inputs, state, [])

  # (AtomVM's exavmlib has no Enum.map_reduce/3); an output list gives its elements, as Stream.transform's: [] none
  defp run_cpu(_fun, [], state, acc), do: {:lists.reverse(acc), state}

  defp run_cpu(fun, [x | rest], state, acc) do
    case fun.(x, state) do
      {ys, state} when is_list(ys) -> run_cpu(fun, rest, state, push(ys, acc))
      {y, state} -> run_cpu(fun, rest, state, [y | acc])
    end
  end

  defp push([], acc), do: acc
  defp push([y | ys], acc), do: push(ys, [y | acc])

  @doc """
  The bytes of one element of a stream in a binary at the CPU: each scalar in 1, 2, 4 or 8, the
  smallest that holds it; a tuple left to right, no padding. A block that takes any type: a word.

      iex> EHLS.packed_size({12, true})
      2
      iex> EHLS.packed_size({:tuple, [{8, false}, {32, true}]})
      5
  """
  def packed_size(nil), do: 4
  def packed_size(:any), do: 4
  def packed_size({:list, _, spec}), do: packed_size(spec)
  def packed_size({:tuple, specs}), do: specs |> Enum.map(&packed_size/1) |> Enum.sum()
  def packed_size({n, _}) when n <= 8, do: 1
  def packed_size({n, _}) when n <= 16, do: 2
  def packed_size({n, _}) when n <= 32, do: 4
  def packed_size({_, _}), do: 8

  @doc false
  # a stream element's type as the runtime's pack and unpack take it (EHLS.Packing): {:tuple, [{8, false}, {16, true}]} is {8, -16}. A block that
  # takes any type: a word
  def layout(nil), do: 32
  def layout(:any), do: 32
  def layout({:list, _, spec}), do: layout(spec)
  def layout({:tuple, specs}), do: specs |> Enum.map(&layout/1) |> List.to_tuple()
  def layout({n, true}), do: -n
  def layout({n, false}), do: n

  @doc """
  Elements to a binary, one after the other: each value wrapped to its type, little-endian, in 1, 2, 4 or 8 bytes (`packed_size/1`), a tuple left to
  right without gaps. `type` is an element's, as in `endpoints/1`: `:s16`, or a tuple of types.

      iex> EHLS.pack([1, -2], :s16)
      <<1, 0, 254, 255>>
      iex> EHLS.pack([{1, -2}, {300, 70000}], {:u8, :s16})
      <<1, 254, 255, 44, 112, 17>>
  """
  def pack(elements, type) when is_list(elements), do: EHLS.Packing.pack(elements, EHLS.Packing.bits!(type))

  @doc """
  The elements of a binary that `pack/2` made, signed values negative, tuples as tuples. A binary that is not a whole number of elements raises.

      iex> EHLS.unpack(<<1, 254, 255, 44, 112, 17>>, {:u8, :s16})
      [{1, -2}, {44, 4464}]
  """
  def unpack(bin, type) when is_binary(bin), do: EHLS.Packing.unpack(bin, EHLS.Packing.bits!(type))

  # compile-time functions other modules call by these names
  @doc false
  defdelegate __write_kernel__(file, line, dir, sig, params, result, body, tables), to: EHLS.Compiler
  @doc false
  defdelegate __try_write_kernel__(file, line, dir, sig, params, result, body, tables), to: EHLS.Compiler
  @doc false
  defdelegate __write_call__(dir, desc, params, result, body, tables), to: EHLS.Compiler
  @doc false
  defdelegate kernel_name(module, name), to: EHLS.Compiler
  @doc false
  defdelegate type_name(spec), to: EHLS.Compiler
  @doc false
  defdelegate block_type(t), to: EHLS.Compiler
  @doc false
  defdelegate __init_words__(ast, spec), to: EHLS.Compiler
  @doc false
  defdelegate __init_words__(ast, spec, bits), to: EHLS.Compiler
end
