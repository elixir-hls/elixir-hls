defmodule CpuLoopTest.Pkg do
  # a package seen from the CPU: registers only
  @behaviour EHLS.Blocks
  def soc, do: :litex
  def gateware, do: "lpkg"
  def blocks, do: %{}
  def peripherals, do: []
  def registers, do: %{stat: :r, arg: :w, cmd: :w}
end

defmodule CpuLoopTest.Other do
  @behaviour EHLS.Blocks
  def soc, do: :litex
  def gateware, do: "opkg"
  def blocks, do: %{}
  def peripherals, do: []
  def registers, do: %{stat: :r}
end

defmodule CpuLoopTest.Transfer do
  # a command and its answer: the request's x written as {arg, cmd} at the first sample, then the samples until stat's
  # done bit (8): its low byte the answer; 0xFFFF when not done 3 ms after the command
  use EHLS, blocks: [CpuLoopTest.Pkg]

  defhls req_event(x :: u8) :: {u2, u32, u32}, do: {0, x, 0}
  defhls sample_event({now, stat} :: {u32, u32}) :: {u2, u32, u32}, do: {1, now, stat}

  # state {phase, deadline, x}: 0 idle, 1 asked (the first sample writes the command), 2 the command out, 3 answered
  defhls step({kind, a, b} :: {u2, u32, u32}, {phase, deadline, x} :: {u2, u32, u8}) ::
           {{u2, u32, u32}, {u2, u32, u8}} do
    late = if a != deadline and ((a - deadline) &&& 0xFFFFFFFF) < 0x80000000, do: 1, else: 0

    if kind == 0 do
      {{0, 0, 0}, {1, 0, a}}
    else
      if phase == 1 do
        {{1, x, x + 1}, {2, (a + 3) &&& 0xFFFFFFFF, x}}
      else
        if phase == 2 and (b >>> 8 &&& 1) == 1 do
          {{2, b &&& 0xFF, 0}, {3, deadline, x}}
        else
          if phase == 2 and late == 1, do: {{2, 0xFFFF, 0}, {3, deadline, x}}, else: {{0, 0, 0}, {phase, deadline, x}}
        end
      end
    end
  end

  defhls command?({k, _a, _b} :: {u2, u32, u32}) :: u1, do: if(k == 1, do: 1, else: 0)
  defhls command({_k, a, b} :: {u2, u32, u32}) :: {u8, u16}, do: {a, b}
  defhls answer?({k, _a, _b} :: {u2, u32, u32}) :: u1, do: if(k == 2, do: 1, else: 0)
  defhls answer({_k, a, _b} :: {u2, u32, u32}) :: u32, do: a

  definstance transfer(req), on: :nif do
    actions =
      [req |> map(&req_event/1), poll({now_ms(), input(:stat)}) |> map(&sample_event/1)]
      |> merge()
      |> transform({0, 0, 0}, &step/2)

    actions |> filter(&command?/1) |> map(&command/1) |> output([:arg, :cmd])
    actions |> filter(&answer?/1) |> map(&answer/1)
  end
end

defmodule CpuLoopTest.Model do
  # the registers as a test sees them: each read of the time 1 ms on; a write of cmd answers (done, its low byte)
  # unless silent
  import Bitwise

  def start(silent) do
    {:ok, pid} = Agent.start_link(fn -> %{now: 0xFFFFFFFE, stat: 0, log: [], silent: silent} end)
    :persistent_term.put(__MODULE__, pid)
    pid
  end

  def log, do: Agent.get(pid(), &Enum.reverse(&1.log))

  def read(:stat), do: Agent.get(pid(), & &1.stat)
  def now_ms, do: Agent.get_and_update(pid(), fn s -> {s.now, %{s | now: s.now + 1}} end)

  def write(r, v) do
    Agent.update(pid(), fn s ->
      s = %{s | log: [{r, v} | s.log]}
      if r == :cmd and not s.silent, do: %{s | stat: 0x100 ||| (v &&& 0xFF)}, else: s
    end)
  end

  defp pid, do: :persistent_term.get(__MODULE__)
end

defmodule EHLS.CpuLoopTest do
  use ExUnit.Case, async: false
  alias CpuLoopTest.{Model, Transfer}

  test "a call: the command written once, the fields in the list's order, then the answer" do
    Model.start(false)
    assert Transfer.transfer(41, hw: Model) == 42
    assert Model.log() == [arg: 41, cmd: 42]
  end

  test "the step's own deadline on the polled time, across the time's wrap" do
    Model.start(true)
    assert Transfer.transfer(7, hw: Model) == 0xFFFF
    assert Model.log() == [arg: 7, cmd: 8]
  end

  test "each call from the initial states" do
    Model.start(false)
    assert Transfer.transfer(1, hw: Model) == 2
    assert Transfer.transfer(200, hw: Model) == 201
    assert Model.log() == [arg: 1, cmd: 2, arg: 200, cmd: 201]
  end

  @fns """
    defhls ev(x :: u8) :: u8, do: x
    defhls sev(s :: u32) :: u8, do: s &&& 0xFF
    defhls wide(s :: u32) :: u16, do: s &&& 0xFF
    defhls pair(x :: u8) :: {u8, u8}, do: {x, x}
    defhls big(x :: u8) :: u40, do: x
    defhls add(a :: u8, b :: u8) :: u8, do: a + b
    defhls w16(x :: u16) :: u16, do: x + 1
    defhls tsev({_t, s} :: {u32, u32}) :: u8, do: s &&& 0xFF
  """

  defp compile(body, blocks \\ "CpuLoopTest.Pkg", on \\ ":nif") do
    Code.compile_string("""
    defmodule CpuLoopX#{System.unique_integer([:positive])} do
      use EHLS, blocks: [#{blocks}]
    #{@fns}
      definstance f(req), on: #{on} do
    #{body}
      end
    end
    """)
  end

  test "on: :beam and on: :nif place an instance of a process on the CPU (:nif as Elixir without a runtime)" do
    for on <- [":beam", ":nif"] do
      [{m, _}] =
        Code.compile_string("""
        defmodule CpuLoopPlace#{System.unique_integer([:positive])} do
          use EHLS
          defhls inc(x :: u8) :: u8, do: x + 1
          definstance g(xs), on: #{on} do
            xs |> map(&inc/1)
          end
        end
        """)

      assert m.g([1, 2, 255]) == [2, 3, 0]
    end
  end

  test "on: is :fpga, :cpu, :beam or :nif" do
    assert_raise CompileError, ~r/on: is :fpga, :cpu, :beam or :nif/, fn ->
      compile("[req |> map(&ev/1), poll(input(:stat)) |> map(&sev/1)] |> merge()", "CpuLoopTest.Pkg", ":gpu")
    end
  end

  test "the registers: known, of the right kind, of one package" do
    assert_raise CompileError, ~r/no package of the module has a register :nope/, fn ->
      compile("[req |> map(&ev/1), poll(input(:nope)) |> map(&sev/1)] |> merge()")
    end

    assert_raise CompileError, ~r/:cmd is a register the CPU writes/, fn ->
      compile("[req |> map(&ev/1), poll(input(:cmd)) |> map(&sev/1)] |> merge()")
    end

    assert_raise CompileError, ~r/:stat is a register the CPU reads/, fn ->
      compile("""
      x = [req |> map(&ev/1), poll(input(:stat)) |> map(&sev/1)] |> merge()
      x |> output(:stat)
      x
      """)
    end

    assert_raise CompileError, ~r/two packages have a register :stat/, fn ->
      compile("[req |> map(&ev/1), poll(input(:stat)) |> map(&sev/1)] |> merge()", "CpuLoopTest.Pkg, CpuLoopTest.Other")
    end
  end

  test "merge takes streams of one type" do
    assert_raise CompileError, ~r/merge takes streams of one type/, fn ->
      compile("[req |> map(&ev/1), poll(input(:stat)) |> map(&wide/1)] |> merge()")
    end

    assert_raise CompileError, ~r/req goes into merge as it is/, fn ->
      compile("[req, poll(input(:stat)) |> map(&sev/1)] |> merge()")
    end
  end

  test "output: one register for each field, each wide enough" do
    assert_raise CompileError, ~r/into 1 register\(s\): one for each field/, fn ->
      compile("""
      x = [req |> map(&ev/1), poll(input(:stat)) |> map(&sev/1)] |> merge()
      x |> map(&pair/1) |> output(:cmd)
      x
      """)
    end

    assert_raise CompileError, ~r/a field of 40 bits into cmd, a register of 32/, fn ->
      compile("""
      x = [req |> map(&ev/1), poll(input(:stat)) |> map(&sev/1)] |> merge()
      x |> map(&big/1) |> output(:cmd)
      x
      """)
    end
  end

  test "a poll of one read is its value; a tuple of one is refused" do
    assert_raise CompileError, ~r/poll of one register or time without a tuple/, fn ->
      compile("[req |> map(&ev/1), poll({input(:stat)}) |> map(&sev/1)] |> merge()")
    end

    [{m, _}] = compile("[req |> map(&ev/1), poll(input(:stat)) |> map(&sev/1)] |> merge()")
    Model.start(false)
    Model.write(:cmd, 0x33)
    assert m.f(9, hw: Model) == 9
  end

  test "a stream into merge written as a call, f(req)" do
    [{m, _}] = compile("[ev(req), poll(input(:stat)) |> map(&sev/1)] |> merge()")
    Model.start(false)
    assert m.f(5, hw: Model) == 5
  end

  test "output(x, :r), the call form" do
    [{m, _}] =
      compile("""
      x = [req |> map(&ev/1), poll(input(:stat)) |> map(&sev/1)] |> merge()
      output(x, :cmd)
      x
      """)

    Model.start(true)
    assert m.f(4, hw: Model) == 4
    # the first round: the argument's element, then the first sample's (stat 0)
    assert Model.log() == [cmd: 4, cmd: 0]
  end

  test "two streams into one function: merge instead; code: is no option" do
    assert_raise CompileError, ~r/two streams into one function in an instance with poll/, fn ->
      compile("zip_with(req |> map(&ev/1), poll(input(:stat)) |> map(&sev/1), &add/2)")
    end

    assert_raise CompileError, ~r/unknown option code/, fn ->
      Code.compile_string("""
      defmodule CpuLoopOpt#{System.unique_integer([:positive])} do
        use EHLS
        defhls inc(x :: u8) :: u8, do: x + 1
        definstance g(xs), on: :cpu, code: :beam do
          xs |> map(&inc/1)
        end
      end
      """)
    end
  end

  test "--target cpu writes the loop's description for its C" do
    dir = Path.join(System.tmp_dir!(), "ehls_loop_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    System.put_env(%{"EHLS_OUT_DIR" => dir, "EHLS_TARGET" => "cpu"})

    try do
      compile("""
      x = [req |> map(&ev/1), poll({now_ms(), input(:stat)}) |> map(&tsev/1)] |> merge()
      x |> map(&pair/1) |> output([:arg, :cmd])
      x
      """)
    after
      System.delete_env("EHLS_OUT_DIR")
      System.delete_env("EHLS_TARGET")
    end

    [file] = Path.wildcard(Path.join(dir, "*_f.loop"))
    l = file |> File.read!() |> JSON.decode!()
    File.rm_rf!(dir)

    assert l["name"] =~ ~r/^CpuLoopX\d+\.f$/
    # the registers by name: the poll's, then the sinks'
    assert l["regs"] == [["lpkg", "stat"], ["lpkg", "arg"], ["lpkg", "cmd"]]
    # the poll {now_ms, stat}: 4 + 4 bytes, the time with no register
    assert l["poll_fields"] == [%{"off" => 0, "bytes" => 4, "reg" => -1, "width" => 32}, %{"off" => 4, "bytes" => 4, "reg" => 0, "width" => 32}]
    assert [%{"op" => "stages"}, %{"op" => "stages"}, %{"op" => "merge"}, %{"op" => "stages", "kernels" => [%{"kernel" => k}]}, %{"op" => "sink", "fields" => fs}] = l["ops"]
    assert k =~ ~r/\.pair$/
    # {u8, u8} into arg and cmd: a byte each
    assert fs == [%{"off" => 0, "bytes" => 1, "reg" => 1, "width" => 32, "sbits" => 0}, %{"off" => 1, "bytes" => 1, "reg" => 2, "width" => 32, "sbits" => 0}]
    assert l["arg"] == 0 and l["poll"] == 1
  end

  test "a loop as Elixir (on: :beam) widens between stages, as any instance on the CPU" do
    [{m, _}] =
      compile("""
      [req |> map(&ev/1), poll(input(:stat)) |> map(&sev/1)] |> merge() |> map(&w16/1)
      """, "CpuLoopTest.Pkg", ":beam")

    Model.start(true)
    assert m.f(7, hw: Model) == 8
  end

  test "merge() of no stream" do
    assert_raise CompileError, ~r/merge\(\) of no stream/, fn -> compile("[] |> merge()") end
  end

  test "a defhls called poll is a function, not a loop" do
    [{m, _}] =
      Code.compile_string("""
      defmodule CpuLoopPollFn#{System.unique_integer([:positive])} do
        use EHLS
        defhls poll(x :: u8, k :: u8) :: {u8, u8}, do: {x + k, k + 1}
        definstance g(xs), on: :beam do
          xs |> transform(0, &poll/2)
        end
      end
      """)

    assert m.g([10, 10, 10]) == [10, 11, 12]
  end

  test "an instance of levels as C is not there yet" do
    assert_raise CompileError, ~r/an instance of levels as C \(on: :nif\) is not there yet/, fn ->
      Code.compile_string("""
      defmodule CpuLoopLevel#{System.unique_integer([:positive])} do
        use EHLS
        definstance gain(k :: u8), on: :nif do
          k
        end
      end
      """)
    end
  end

  test "one argument, an answer" do
    assert_raise CompileError, ~r/answers with its value/, fn ->
      compile("[req |> map(&ev/1), poll(input(:stat)) |> map(&sev/1)] |> merge() |> output(:cmd)")
    end
  end
end
