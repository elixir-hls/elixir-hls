defmodule EHLS.TaggedTest do
  # values of several shapes, {:add, x, y} | {:keep, x} | :none
  use ExUnit.Case

  @tmp Path.join(System.tmp_dir!(), "ehls_tagged")

  defp with_env(env, fun) do
    old = Map.new(env, fn {k, _} -> {k, System.get_env(k)} end)
    System.put_env(env)

    try do
      fun.()
    after
      for {k, v} <- old, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end
  end

  defp source(n, on) do
    """
    defmodule TaggedOther#{n} do
      use EHLS
      @type op :: {:add, s16, s16} | {:neg, s16}
      @spec run_op(op) :: s17
      def run_op({:add, a, b}), do: a + b
      def run_op({:neg, a}), do: -a
      @spec ops(stream(op)) :: stream(s17)
      definstance ops(xs), on: #{on} do
        map(xs, &run_op/1)
      end
      @spec same(s17) :: s17
      def same(x), do: x
      @spec plain(stream(s17)) :: stream(s17)
      definstance plain(xs), on: #{on} do
        map(xs, &same/1)
      end
    end

    defmodule Tagged#{n} do
      use EHLS
      alias TaggedOther#{n}, as: Other
      @type place :: u16
      @type step :: {:add, place, u8} | {:keep, s8} | :none | {:far, {u8, s16}, place}
      @type phase :: :idle | :busy | :done
      @type job :: :idle | {:busy, u8, phase}

      @spec value(step) :: s18
      def value({:add, 7, n}), do: n
      def value({:add, at, n}) when n > 100, do: at
      def value({:add, at, n}), do: at + n
      def value({:keep, x}), do: x
      def value(:none), do: 0
      def value({:far, {a, b}, at}), do: a + b + at

      # made from numbers, through a name, by if and cond
      @spec made({u2, u16, s8}) :: step
      def made({k, at, x}) do
        far = {:far, {unsigned(at, 8), x}, at}

        cond do
          k == 0 -> {:add, at, unsigned(x, 8)}
          k == 1 -> if x > 0, do: {:keep, x}, else: :none
          true -> far
        end
      end

      @spec twice(step) :: {step, u1}
      def twice(s) do
        case s do
          {:keep, x} when x < 0 -> {{:keep, -(x + 1)}, 1}
          {:far, pair, at} -> {{:far, pair, at}, 0}
          other -> {other, 0}
        end
      end

      # a state of such a type, one within it
      @spec work(step, job) :: {[{u8, phase}], job}
      def work(step, :idle) do
        case step do
          {:add, _, n} -> {[{n, :busy}], {:busy, n, :busy}}
          _ -> {[{0, :idle}], :idle}
        end
      end

      def work(_, {:busy, 0, _}), do: {[{0, :done}], :idle}
      def work(step, {:busy, n, p}) do
        p = if step == :none, do: :done, else: p
        {[{n, p}], {:busy, n - 1, p}}
      end

      # an atom where a value would do: numbers in the same tuple
      @spec phase({phase, u8}) :: phase
      def phase({p, 0}), do: p
      def phase({:idle, _}), do: :busy
      def phase({_, _}), do: :done

      @spec through({u2, u16, s8}) :: s18
      def through(t), do: t |> made() |> value()

      @spec choose(step) :: {:both, s16, s16} | {:one, s8} | :nothing
      def choose({:add, 0, _}), do: :nothing
      def choose({:add, _, b}), do: {:both, b, b}
      def choose({:keep, x}), do: {:one, x}
      def choose(:none), do: {:one, 1}
      def choose({:far, {a, b}, _}), do: {:both, a, b}

      @spec values(stream(step)) :: stream(s18)
      definstance values(xs), on: #{on} do
        map(xs, &value/1)
      end
      @spec steps(stream({u2, u16, s8})) :: stream(step)
      definstance steps(xs), on: #{on} do
        map(xs, &made/1)
      end
      @spec turned(stream(step)) :: stream({step, u1})
      definstance turned(xs), on: #{on} do
        map(xs, &twice/1)
      end
      @spec works(stream(step)) :: stream({u8, phase})
      definstance works(xs), on: #{on} do
        transform(xs, :idle, &work/2)
      end
      @spec phases(stream({phase, u8})) :: stream(phase)
      definstance phases(xs), on: #{on} do
        map(xs, &phase/1)
      end
      @spec throughs(stream({u2, u16, s8})) :: stream(s18)
      definstance throughs(xs), on: #{on} do
        map(xs, &through/1)
      end
      @spec chosen(stream(step)) :: stream(s17)
      definstance chosen(xs), on: #{on} do
        xs
        |> map(&choose/1)
        |> flat_map(fn
          {:both, a, b} -> Other.ops([{:add, a, b}])
          {:one, x} -> Other.plain([x])
          :nothing -> Other.ops([{:neg, -9}])
        end)
      end
    end
    """
  end

  defp host do
    n = System.unique_integer([:positive])
    with_env(%{"EHLS_SOC" => ""}, fn -> Code.compile_string(source(n, ":cpu")) end)
    Module.concat([:"Tagged#{n}"])
  end

  test "in Elixir: the functions as written, the instances' elements with their atoms" do
    m = host()
    steps = [{:add, 7, 3}, {:add, 9, 200}, {:add, 9, 1}, {:keep, -5}, :none, {:far, {1, -2}, 3}]
    assert m.values(steps) == [3, 9, 10, -5, 0, 2]
    assert m.steps([{0, 5, -1}, {1, 0, 4}, {1, 0, -4}, {3, 258, -7}]) == [{:add, 5, 255}, {:keep, 4}, :none, {:far, {2, -7}, 258}]
    assert m.turned(steps) == [{{:add, 7, 3}, 0}, {{:add, 9, 200}, 0}, {{:add, 9, 1}, 0}, {{:keep, 4}, 1}, {:none, 0}, {{:far, {1, -2}, 3}, 0}]
    assert m.works([:none, {:add, 0, 2}, {:keep, 1}, :none, {:keep, 1}, :none]) == [{0, :idle}, {2, :busy}, {2, :busy}, {1, :done}, {0, :done}, {0, :idle}]
    assert m.phases([{:busy, 0}, {:idle, 1}, {:done, 2}]) == [:busy, :busy, :done]
    assert m.chosen(steps ++ [{:add, 0, 0}]) == [6, 400, 2, -5, 1, -1, 9]
  end

  defp one(body) do
    n = System.unique_integer([:positive])
    source = "defmodule TaggedOne#{n} do\n  use EHLS\n  @type s :: {:a, u8} | {:b, u8, u8} | :c\n#{body}\nend"
    Code.compile_string(source)
    Module.concat(["TaggedOne#{n}"])
  end

  defp placed(takes, gives, f), do: "@spec i(stream(#{takes})) :: #{gives}\ndefinstance i(xs), on: :cpu do\n  #{f}\nend"

  # map(&f/1), with f's types
  defp mapped(f) do
    [_, takes, gives] = Regex.run(~r/@spec f\((.*)\) :: (.*)/, f)
    f <> "\n" <> placed(takes, "stream(#{gives})", "map(xs, &f/1)")
  end

  test "in functions of lists, and out of a function that may give none" do
    sum = """
    @spec f(list(s)) :: u16
    def f(l) do
      Enum.reduce(l, 0, fn
        {:a, x}, acc -> unsigned(acc + x, 16)
        {:b, x, y}, acc when x > y -> unsigned(acc + x * y, 16)
        _, acc -> acc
      end)
    end
    """

    assert one(mapped(sum)).i([[{:a, 1}, {:b, 3, 2}, {:b, 2, 3}], [:c]]) == [7, 0]

    some = """
    @spec f(s, u8) :: {[s], u8}
    def f({:a, x}, n), do: {[{:b, x, n}], n + 1 &&& 255}
    def f(_, n), do: {[], n}
    """

    assert one(some <> placed("s", "stream(s)", "transform(xs, 0, &f/2)")).i([{:a, 1}, :c, {:a, 4}]) == [{:b, 1, 0}, {:b, 4, 1}]
  end

  @state """
  @type p :: :low | :high
  @spec f(u8, s) :: {s, s}
  def f(x, {:a, n}) when n == 0, do: {{:a, x}, :c}
  def f(_, {:a, n}), do: {:c, {:a, n - 1}}
  def f(x, st), do: {{:b, x, 1}, if(st == :c, do: {:a, x}, else: st)}
  @spec g(s, p) :: {p, p}
  def g(:c, _), do: {:low, :high}
  def g(_, p), do: {p, p}
  """

  test "an agent's state and a held value are read with their atoms" do
    m = one(@state <> placed("u8", ":ok", "{:ok, st} = EHLS.Agent.start_link({:a, 1}, name: TaggedHeld.St)\n{:ok, ph} = EHLS.Agent.start_link(:low, name: TaggedHeld.Ph)\nxs |> EHLS.Agent.get_and_update(st, &f/2) |> EHLS.Agent.get_and_update(ph, &g/2) |> hold(:last)"))
    m.i([1, 2, 3])
    assert {EHLS.Agent.get(TaggedHeld.St), EHLS.Agent.get(TaggedHeld.Ph), m.i(:value, :last)} == {{:a, 3}, :high, :high}
  end

  test "an instance in the FPGA: an element given, a state and a held value read" do
    # (:hw_kernels and the runtime's module are the build's: here what they answer)
    Code.compile_string("""
    defmodule :hw_kernels do
      def pipeline(_), do: 0
      def cpu_end(_, _), do: 1
      def cpu_ends(_), do: [1]
      def state(_, :st), do: {7, [{2, false}, {8, false}, {8, false}]}
      def state(_, :ph), do: {8, [{1, false}]}
      def hold(_, :last), do: {9, [{1, false}], 0}
    end
    defmodule :hwstream do
      def pack(l, layout), do: EHLS.Packing.pack(l, layout)
      def end_cancel(_), do: true
      def pipe_enable(_, _), do: true
      def peek(7, 3), do: [1, 5, 6]
      def peek(8, 1), do: [1]
      def peek(9, 1), do: [0]
      def end_push(1, 0, words), do: (send(self(), {:pushed, words}); true)
    end
    """)

    m =
      with_env(%{"EHLS_SOC" => "litex", "EHLS_RUNTIME" => "EHLS.TestRuntime"}, fn ->
        one("""
        #{@state}
        @spec h(s) :: u8
        def h({:b, _, y}), do: y
        def h(_), do: 0
        @spec i(stream(s)) :: :ok
        definstance i(xs), on: :fpga do
          {:ok, st} = EHLS.Agent.start_link({:a, 1}, name: TaggedRead.St)
          {:ok, ph} = EHLS.Agent.start_link(:low, name: TaggedRead.Ph)
          xs |> map(&h/1) |> EHLS.Agent.get_and_update(st, &f/2) |> EHLS.Agent.get_and_update(ph, &g/2) |> hold(:last)
        end
        """)
      end)

    assert {m.i(:get, :st), m.i(:get, :ph), m.i(:value, :last)} == {{:b, 5, 6}, :high, :low}
    m.i(:send, :xs, {:b, 3, 4})
    assert_received {:pushed, [w]} when w == 0x040302 or w == 0x040301
    m.i(:send, :xs, :c)
    assert_received {:pushed, [2]}
  after
    for m <- [:hw_kernels, :hwstream], do: (:code.purge(m); :code.delete(m))
  end

  # the ways ordinary Elixir takes such values apart and hands them on
  defp forms(n, on) do
    """
    defmodule TaggedForms#{n} do
      use EHLS
      import EHLS.Stream
      @type s :: {:a, u8} | {:b, u8, u8} | :c
      @type p :: :low | :mid | :high
      @type n :: {:x, {u8, p}, s} | {:y, s}

      # as another type: its members by their names
      @spec other(:low | :high) :: u8
      def other(x), do: number(x)
      @spec number(p) :: u8
      def number(:low), do: 1
      def number(:mid), do: 2
      def number(:high), do: 3
      @spec swapped({p, u8}) :: {:high | :mid | :low, u8}
      def swapped(x), do: x

      # a helper of the same name that only Elixir calls
      @spec number(u8, :fast | :slow) :: u8
      def number(x, :fast), do: x
      def number(_, :slow), do: 0

      @spec named(n) :: {s, u8}
      def named(v) do
        case v do
          {:x, {k, _} = kp, {:a, _} = q} when k > 3 -> {q, elem(kp, 0)}
          {:x, {_, l}, q} when l == :mid -> {q, 1}
          {:x, _, q} -> {q, 2}
          {:y, {:b, _, _} = q} -> {q, 3}
          {:y, _} -> {:c, 0}
        end
      end

      @spec again(s) :: s
      def again({:a, _} = x), do: x
      def again(y = {:b, 3, _}), do: y
      def again(_), do: :c

      @spec inner({:v, tuple(u8, 2), u8} | :w) :: u10
      def inner({:v, {a, b}, c}), do: a + b + c
      def inner(:w), do: 0

      @spec hidden(s) :: u8
      def hidden(x) do
        case x do
          {:a, v} ->
            case {v + 1, v + 2} do
              {x, 5} -> if x == 4, do: 1, else: 2
              _ -> 3
            end

          _ ->
            9
        end
      end

      @spec piped(s) :: u8
      def piped(x) do
        x
        |> case do
          {:a, v} -> v
          _ -> 0
        end
      end

      @spec local(u8) :: s
      def local(x) do
        y = if(x > 3, do: :c, else: {:a, x})

        case y do
          :c -> {:a, 0}
          o -> o
        end
      end

      # of another type's members, by a function's name and in a loop
      @type r :: :c | {:b, u8, u8} | {:a, u8}
      @spec more(r, u8) :: r
      def more({:a, x}, i), do: {:a, unsigned(x + i, 8)}
      def more(y, _), do: y
      @spec first(r, r) :: r
      def first({:a, x}, _), do: {:a, x}
      def first(_, y), do: y
      @spec looped(s) :: r
      def looped(x) do
        y = for i <- 0..3, reduce: x, do: (a -> more(a, i))

        case y do
          {:a, v} -> {:a, for(y <- 0..1, reduce: v, do: (a -> unsigned(a + y, 8)))}
          _ -> y
        end
      end
      @spec agained(list(s)) :: list(r)
      def agained(xs), do: Enum.map(xs, &again/1)
      @spec firsts(list(s)) :: r
      def firsts(xs), do: Enum.reduce(xs, {:b, 1, 2}, &first/2)

      @spec level(u8) :: p
      def level(x), do: if(x > 127, do: :mid, else: :low)
      @spec pair(tuple(p, 2)) :: u8
      def pair(w), do: if(elem(w, 0) == :mid, do: number(elem(w, 1)), else: 0)

      @spec kept(s, {p, u8}) :: {[s], {p, u8}}
      def kept({:a, x}, {:low, n}), do: {[{:b, x, n}], {:mid, x}}
      def kept(x, {_, n}), do: {[x], {:low, n}}

      @spec turn(u8, p) :: {u8, p}
      def turn(x, :low), do: {x, :mid}
      def turn(_, _), do: {0, :low}

      @spec stream_fn(stream(u8)) :: stream(u8)
      def stream_fn(xs) do
        xs |> map(&local/1) |> map(&piped/1)
      end

      @spec others(stream(:low | :high)) :: stream(u8)
      definstance others(xs), on: #{on} do
        map(xs, &other/1)
      end
      @spec swappeds(stream({p, u8})) :: stream({:high | :mid | :low, u8})
      definstance swappeds(xs), on: #{on} do
        map(xs, &swapped/1)
      end
      @spec nameds(stream(n)) :: stream({s, u8})
      definstance nameds(xs), on: #{on} do
        map(xs, &named/1)
      end
      @spec agains(stream(s)) :: stream(s)
      definstance agains(xs), on: #{on} do
        map(xs, &again/1)
      end
      @spec inners(stream({:v, tuple(u8, 2), u8} | :w)) :: stream(u10)
      definstance inners(xs), on: #{on} do
        map(xs, &inner/1)
      end
      @spec hiddens(stream(s)) :: stream(u8)
      definstance hiddens(xs), on: #{on} do
        map(xs, &hidden/1)
      end
      @spec streams(stream(u8)) :: stream(u8)
      definstance streams(xs), on: #{on} do
        xs |> stream_fn()
      end
      # the same value twice, compared, given another name, lost for a while
      @spec twice({s, s, u8}) :: u8
      def twice({x, x, _}), do: 1
      def twice({{:b, n, _}, _, n}), do: 2
      def twice({x, y, n}) do
        z = w = y

        case {x, w} do
          {{:a, v}, {:a, v}} -> 3
          {q, _} when q != z and n == 0 -> 4
          _ -> if x === :c, do: 5, else: 6
        end
      end
      @spec kept_in({s, s, u8}) :: u8
      def kept_in({x, y, n}) do
        {last, count} = Enum.reduce(0..2, {x, n}, fn i, {q, c} -> {if(i == 1, do: y, else: q), if(q == y, do: unsigned(c + 1, 8), else: c)} end)

        case last do
          {:a, v} -> v
          {:b, v, _} -> unsigned(v + count, 8)
          _ -> count
        end
      end
      @spec plain({u8, u8}) :: u8
      def plain({x, x}), do: 1
      def plain({x, _}), do: x
      @spec order({u8, u8}) :: u8
      def order({x, y}) when x > y, do: 7
      def order({x, y}) when x < y, do: 8
      def order({x, x}), do: x
      @spec twices(stream({s, s, u8})) :: stream(u8)
      definstance twices(xs), on: #{on} do
        map(xs, &twice/1)
      end
      @spec lasts(stream({s, s, u8})) :: stream(u8)
      definstance lasts(xs), on: #{on} do
        map(xs, &kept_in/1)
      end
      @spec plains(stream({u8, u8})) :: stream(u8)
      definstance plains(xs), on: #{on} do
        map(xs, &plain/1)
      end
      @spec orders(stream({u8, u8})) :: stream(u8)
      definstance orders(xs), on: #{on} do
        map(xs, &order/1)
      end
      @spec loops(stream(s)) :: stream(r)
      definstance loops(xs), on: #{on} do
        map(xs, &looped/1)
      end
      @spec lists(stream(list(s))) :: stream(r)
      definstance lists(xs), on: #{on} do
        xs |> map(&agained/1) |> concat()
      end
      @spec reduced(stream(list(s))) :: stream(r)
      definstance reduced(xs), on: #{on} do
        map(xs, &firsts/1)
      end
      @spec locals(stream(u8)) :: stream(s)
      definstance locals(xs), on: #{on} do
        map(xs, &local/1)
      end
      @spec pairs(stream(u8)) :: stream(u8)
      definstance pairs(xs), on: #{on} do
        xs |> map(&level/1) |> chunk_every(2, 1, :discard) |> map(&pair/1)
      end
      @spec keeps(stream(s)) :: stream(s)
      definstance keeps(xs), on: #{on} do
        transform(xs, {:low, 0}, &kept/2)
      end
      @spec turns(stream(u8)) :: stream(u8)
      definstance turns(xs), on: #{on} do
        {:ok, a} = EHLS.Agent.start_link(:low, name: TaggedAgent#{n})
        xs |> EHLS.Agent.get_and_update(a, &turn/2)
      end
      @spec one(u8) :: s
      definstance one(x), on: #{on} do
        local(x)
      end
      @spec other_one(u8) :: s
      definstance other_one(x), on: #{on}, initial: {:b, 1, 2} do
        local(x)
      end
    end
    """
  end

  test "handed on, named, hidden, piped, in chunks and agents: as in Elixir" do
    n = System.unique_integer([:positive])
    with_env(%{"EHLS_SOC" => ""}, fn -> Code.compile_string(forms(n, ":cpu")) end)
    m = Module.concat([:"TaggedForms#{n}"])
    assert m.others([:high, :low]) == [3, 1]
    assert m.swappeds([{:high, 1}, {:low, 2}, {:mid, 3}]) == [{:high, 1}, {:low, 2}, {:mid, 3}]
    named = [{:x, {4, :mid}, {:a, 7}}, {:x, {3, :mid}, {:a, 7}}, {:x, {9, :low}, :c}, {:y, {:b, 1, 2}}, {:y, {:a, 1}}]
    assert m.nameds(named) == [{{:a, 7}, 4}, {{:a, 7}, 1}, {:c, 2}, {{:b, 1, 2}, 3}, {:c, 0}]
    s = [{:a, 3}, {:b, 3, 7}, {:b, 2, 7}, :c]
    assert m.agains(s) == [{:a, 3}, {:b, 3, 7}, :c, :c]
    assert m.inners([{:v, {1, 2}, 3}, :w]) == [6, 0]
    assert m.hiddens(s) == [1, 9, 9, 9]
    assert m.streams([1, 9]) == [1, 0]
    assert m.loops(s) == [{:a, 10}, {:b, 3, 7}, {:b, 2, 7}, :c]
    assert {m.lists([s, []]), m.reduced([s, [:c, {:b, 5, 6}], [:c]])} == {[{:a, 3}, {:b, 3, 7}, :c, :c], [{:a, 3}, {:b, 1, 2}, {:b, 1, 2}]}
    ts = for x <- s, y <- s, n <- [0, 3], do: {x, y, n}
    assert m.twices(ts) == Enum.map(ts, &m.twice/1) and m.lasts(ts) == Enum.map(ts, &m.kept_in/1)
    assert m.twices([{:c, :c, 1}, {{:b, 3, 1}, :c, 3}, {{:b, 3, 1}, :c, 0}, {:c, {:a, 1}, 2}]) == [1, 2, 4, 5]
    assert m.plains([{3, 3}, {4, 3}]) == [1, 4] and m.orders([{3, 3}, {4, 3}, {3, 4}]) == [3, 7, 8]
    assert m.locals([1, 9]) == [{:a, 1}, {:a, 0}]
    assert m.pairs([1, 200, 200, 1]) == [0, 2, 1]
    assert m.keeps(s) == [{:b, 3, 0}, {:b, 3, 7}, {:b, 2, 7}, :c]
    assert {m.turns([4, 5, 6]), EHLS.Agent.get(Module.concat([:"TaggedAgent#{n}"]))} == {[4, 0, 6], :mid}
    m.one(:start)
    assert {m.one(3), m.one(:value)} == {{:a, 3}, {:a, 3}}
    m.other_one(:start)
    assert {m.other_one(:value), m.other_one(9)} == {{:b, 1, 2}, {:a, 0}}
  end

  test "a value or a clause of another shape stops the compile" do
    for {f, msg} <- [
          {"@spec f(s) :: u8\ndef f({:a, x}), do: x\ndef f({:z, x}), do: x\ndef f(_), do: 0", ~r/\{:z, x\} is no member of \{:a, u8\} \| \{:b, u8, u8\} \| :c/},
          {"@spec f(u8) :: s\ndef f(x), do: {:b, x}", ~r/\{:b, x\} is no member of/},
          {"@spec f(s) :: u8\ndef f({:a, x}), do: x\ndef f(:c), do: 0", ~r/must match everything/},
          {"@spec f(s) :: u8\ndef f(x), do: elem(x, 1)", ~r/taken apart by a pattern/},
          {"@spec f({:a, u8} | {:a, u16}) :: u8\ndef f({:a, x}), do: x", ~r/an atom of its own/},
          {"@spec f(:x | :y | :z) :: :x | :y\ndef f(v), do: v", ~r/v is of the type :x \| :y \| :z, and what is expected there is :x \| :y/},
          {"@spec f(u8) :: u8\ndef f(x) do\n  y = if(x > 3, do: :p, else: :q)\n  case y do\n    :p -> 1\n    _ -> 0\n  end\nend\n@spec g(s) :: s\ndef g(x), do: x", ~r/which type its values are of is not known/},
          {"@type z :: {:b, u8, u8} | :c | {:a, u8}\n@spec f({s, z, u1}) :: u8\ndef f({a, b, i}) do\n  case elem({a, b}, i) do\n    {:a, v} -> v\n    _ -> 7\n  end\nend\n@spec j(stream({s, z, u1})) :: stream(u8)\ndefinstance j(xs), on: :cpu do\n  map(xs, &f/1)\nend", ~r/which type the value is of is not known here/},
          {"@type z :: {:b, u8, u8} | :c | {:a, u8}\n@spec f({{s, z}, u1, s}) :: {s, z}\ndef f({w, i, v}), do: put_elem(w, i, v)\n@spec j(stream({{s, z}, u1, s})) :: stream({s, z})\ndefinstance j(xs), on: :cpu do\n  map(xs, &f/1)\nend", ~r/the places are of different types/},
          {"@spec g(s) :: u8\ndef g(_), do: 1\n@spec f(s) :: u8\ndef f(x) do\n  n = g(y = x)\n  unsigned(g(y) + n, 8)\nend\n@spec j(stream(s)) :: stream(u8)\ndefinstance j(xs), on: :cpu do\n  map(xs, &f/1)\nend", ~r/a statement of its own/},
          {"@spec f({s, s}) :: u1\ndef f({x, y}), do: if(x < y, do: 1, else: 0)\n@spec j(stream({s, s})) :: stream(u1)\ndefinstance j(xs), on: :cpu do\n  map(xs, &f/1)\nend", ~r/which of two values with atoms is the greater/},
          {"@spec f(u8) :: s\ndef f(x), do: {:a, x}\n@spec g(:c | {:a, u8} | {:b, u8, u8}) :: u8\ndef g(_), do: 1\n@spec j(stream(u8)) :: stream(u8)\ndefinstance j(xs), on: :cpu do\n  xs |> map(&f/1) |> map(&g/1)\nend", ~r/f gives \{:a, u8\} \| .* and g takes :c \|/},
          {"@spec f(u8) :: u8\ndef f(x), do: f(x, :c)\n@spec f(u8, s) :: u8\ndef f(x, _), do: x", ~r/f\/1 and f\/2 both have/}
        ] do
      assert_raise CompileError, msg, fn -> one(mapped(f)) end
    end

    # one that no instance places is Elixir's only
    m = one("@spec f(s) :: s\ndef f(x) do\n  send(self(), x)\n  receive do\n    {:a, _} = y -> y\n  end\nend\n@spec g(u8) :: u8\ndef g(x), do: x\n" <> placed("u8", "stream(u8)", "map(xs, &g/1)"))
    assert m.f({:a, 3}) == {:a, 3}
    assert_raise CaseClauseError, fn -> one(mapped("@spec f(s) :: s\ndef f(x), do: x")).i([{:q, 1}]) end
  end

  test "from an instance of another module to the next: the same type, whatever bits its number has" do
    build = fn use ->
      n = System.unique_integer([:positive])
      hw = Path.join(@tmp, "links#{n}")
      File.rm_rf!(hw)

      code = """
      defmodule Linked#{n} do
        use EHLS
        @type p :: :low | :mid | :high
        @type q :: :high | :mid | :low
        @spec give(u8) :: p
        def give(x), do: if(x > 9, do: :low, else: :mid)
        @spec pair(u8) :: {p, u8}
        def pair(x), do: {give(x), x}
        @spec take(p) :: u8
        def take(:low), do: 1
        def take(_), do: 2
        @spec gives(stream(u8)) :: stream(p)
        definstance gives(xs), on: :fpga do
          map(xs, &give/1)
        end
        @spec pairs(stream(u8)) :: stream({p, u8})
        definstance pairs(xs), on: :fpga do
          map(xs, &pair/1)
        end
        @spec takes(stream(p)) :: stream(u8)
        definstance takes(xs), on: :fpga do
          map(xs, &take/1)
        end
      end
      defmodule Links#{n} do
        use EHLS
        @type q :: :high | :mid | :low
        @type p :: :low | :mid | :high
        @spec h(u8) :: u8
        def h(x), do: x
        # (q first: p's number has a bit more in this module)
        @spec turned(q) :: p
        def turned(x), do: x
        @spec wide({p, u16}) :: u16
        def wide({:low, n}), do: n
        def wide(_), do: 0
        @spec low(p) :: u8
        def low(:low), do: 1
        def low(_), do: 0
        @spec other(q) :: u8
        def other(:low), do: 1
        def other(_), do: 0
        @spec i(stream(u8)) :: stream(u16)
        definstance i(xs), on: :fpga do
          #{String.replace(use, "Linked", "Linked#{n}")}
        end
      end
      """

      soc = System.get_env("EHLS_SOC")
      System.put_env(%{"EHLS_SOC" => "litex", "EHLS_OUT_DIR" => hw})

      try do
        Code.compile_string(code)
      after
        System.delete_env("EHLS_OUT_DIR")
        if soc, do: System.put_env("EHLS_SOC", soc), else: System.delete_env("EHLS_SOC")
      end

      System.cmd("python3", [Path.join(to_string(:code.priv_dir(:elixir_hls)), "gen_manifest.py"), hw], stderr_to_stdout: true)
    end

    for use <- [
          "xs |> map(&h/1) |> Linked.gives() |> Linked.takes() |> map(&h/1)",
          "xs |> map(&h/1) |> Linked.gives() |> map(&low/1)",
          "xs |> map(&h/1) |> Linked.pairs() |> map(&wide/1)",
          "xs |> map(&h/1) |> flat_map(fn x -> Linked.gives([x]) end) |> map(&low/1)"
        ],
        do: assert({_, 0} = build.(use))

    assert {msg, 1} = build.("xs |> map(&h/1) |> Linked.gives() |> map(&other/1)")
    assert msg =~ ~r/gives gives :low \| :mid \| :high, taken as :high \| :mid \| :low/
    assert_raise CompileError, ~r/gives :low \| :mid \| :high and .* :high \| :mid \| :low/, fn -> build.("xs |> map(&h/1) |> flat_map(fn x -> Linked.gives([x]) end) |> map(&other/1)") end
  end

  describe "the circuits" do
    @describetag :circt
    @describetag timeout: 300_000

    test "equal the functions as written" do
      check(&source/2, ~w(value__t made__t twice__t phase__t through chosen__calls run_op__t))
    end

    test "equal them where values are handed on, named, in chunks" do
      check(&forms/2, ~w(other__t swapped__t named__t again__t inner__t hidden__t piped__t local__t looped__t twice__t kept_in__t plain order kept__t__s turn__t__s pair__t_c2_s1 one__level))
    end

    defp check(source, functions) do
      n = System.unique_integer([:positive])
      dir = Path.join(@tmp, "sim#{n}")
      File.rm_rf!(dir)
      File.mkdir_p!(dir)
      file = Path.join(dir, "tagged.ex")
      File.write!(file, source.(n, ":fpga"))
      me = self()

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          send(me, {:done, try(do: Mix.Tasks.Ehls.Sim.run(["--out", dir, "--vectors", "1000", file]), rescue: (e in Mix.Error -> {:stopped, e.message}))})
        end)

      assert_received {:done, r}
      refute match?({:stopped, _}, r), out
      refute out =~ ~r"errors=[1-9]|MISMATCH", out
      for k <- functions, do: assert(out =~ ~r/RESULT \S*#{k}: .*errors=0/, "#{k}\n" <> out)
    end
  end
end
