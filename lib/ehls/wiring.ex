defmodule EHLS.Wiring do
  @moduledoc ~S"""
  The rules of the notation for pins, clocks and registers, in full. Begin with the guide,
  [Elixir that describes hardware](describing_hardware.md), which explains the notation, and
  [Often found in circuits](circuit_examples.md), which has small examples; this page has the rare options and the finer rules.

  ## Levels and registers

  A value, also called a level, is there at any time and has no `valid` or `ready`. In a hardware
  `definstance`, `input(:name)` and `output(:name)` connect declared endpoints.
  A pipe between levels forms a combinational path, including through a
  compatible scalar function or a pure named level instance in the same module.

  ```elixir
  use EHLS, blocks: [{EHLS.GPIO, in: [src: "j5:0"], out: [dst: "j5:1"]}]

  definstance loopback do
    input(:src) |> output(:dst)
  end
  ```

  With single-bit pins, `input([:a, :b])` returns a `u2` with `:a` at bit 0.
  `output([:x, :y])` splits the word in the same order. A list may also hold endpoints wider than a bit,
  each taking as many bits as it has. GPIO also accepts
  `groups: [bus: [:a, :b]]` so the same input can be written as `input(:bus)`.

  Use `reg(:sys, initial: 0)` for a register that updates every system clock. It returns to `initial:` while
  its domain is in reset; with `reset: false` it stays outside the reset and keeps capturing, `initial:` being
  only its value at power-on. In a domain with a reset, `reset: false` takes a value (an input, say), not a clocked
  signal, whose availability starts again after each reset; in a domain without one every register is so already. Registers at the pads are often written so: the first clock out of reset then
  already sees what the external device did in the last clock of the reset.
  A physical GPIO input can change at any time relative to the system clock.
  `input(:src) |> sync(:sys)` passes a single-bit level through two flip-flops
  in series, both clocked by `:sys`. This reduces the risk of metastability
  propagating to downstream logic. The result is a clocked `u1` in `:sys`, ready to connect to a clocked operation. To cross a multi-bit word coherently, use a protocol that transfers it as a word.

  ```elixir
  definstance button_events do
    synced = input(:src) |> sync(:sys)
    sampled = ticks(1_000) |> sample(synced)
    changes(sampled, :both) |> EHLS.PubSub.broadcast(:button)
  end
  ```

  `sample` captures the level at each tick on the system clock and holds it
  between ticks. `changes` uses the first available sample as a baseline and
  turns later transitions into stream elements. A physical input must be
  synchronized before edge detection. While the stream stalls, the offered
  word stays stable and later edges are coalesced into the latest pending
  level. The existing stream stages `sample(:src)` and
  `pin_out(:dst)` retain their behavior.

  ## Clocked circuits

  `to_clocked(:sys)` treats a value already synchronized to `:sys` as a clocked signal. The signal passes through without an added register. A clocked signal carries a value every cycle and has no valid/ready handshake.

  ```elixir
  @spec delay_bit(u1, u1) :: {[u1], u1}
  def delay_bit(bit, previous) do
    {[previous], bit}
  end

  definstance clocked_gpio, on: :fpga do
    input(:src)
    |> sync(:sys)
    |> transform(0, &delay_bit/2, initial: 1)
    |> output(:dst)
  end
  ```

  `transform(state_initial, &step/2, initial: output_initial)` computes `{[output], next_state}` in combinational logic and registers both on every clock edge. The output reset defaults to zero. In the example, the synchronized bit takes two edges to reach the output: one to enter the state and one to enter the output register. In a chain, each transform reads the previous stage's output from before the edge. `output/1` wires that result directly. Scalar and tuple inputs, state and outputs are supported.

  ### Combinational outputs (Mealy)

  With `output: :comb`, only the state is registered: the output is computed from the current input and the current state in the same cycle, as the function returns it (a Mealy machine). Use it when an output must answer an input without a clock of delay, such as releasing a bus in the cycle its other side takes it. When the input is always available (input endpoints and what is built from them, no `sync(:sys)` or `sample` waiting for startup), a field of the state returned as it is comes out of the state register itself, with no logic in between, so it can still be placed in an I/O register; an input that becomes available later puts a multiplexer for `initial:` in front of the output. In reset the state returns to its initial value and the output follows from it. Until the input is available (after `sync(:sys)`, say) the output is `initial:`.

  ```elixir
  @spec step({u1, u1}, u1) :: {[u1], u1}
  def step({dir, req}, owned) do
    drive = if owned == 1 and dir == 0, do: 1, else: 0
    {[drive], if(dir == 1, do: 0, else: req ||| owned)}
  end

  input_pair |> transform(0, &step/2, output: :comb) |> output(:drive)
  ```

  ### Resets and initial values

  After each system reset is released, downstream operations that use startup availability wait for two system clock edges before consuming the output of `sync(:sys)`. `sample` makes its output available after the first tick that captures an available input. On a clocked signal, `reg(:sys)` and `transform` hold their initial values until they can capture the input and make their outputs available on that edge. This startup condition stays satisfied until reset. A plain value register still captures on every edge, and `output/1` always drives the current value, including the initial value.

  With `reset: false` (`transform(init, &step/2, reset: false)`) the state, and the output register of a registered output, stay outside the domain's reset: `init` is only their value at power-on, and in reset the step goes on as outside it, as long as its input is available. With inputs that are always available (input endpoints and what is built from them) that is through reset too, so what a reset clears is written in the step, with the reset signal as an input: a circuit that clears some of its registers in reset and keeps the others, such as a frame counter that survives the reset of the sender, is one step function. An input that waits for startup (`sync(:sys)`, `sample`) is not available in reset and again until it settles: the state holds meanwhile, and an `output: :comb` output is `initial:`. It combines with `output: :comb`.

  ```elixir
  @spec step({u1, u1}, {u1, u16}) :: {[u16], {u1, u16}}
  def step({rst, tick}, {busy, count}) do
    # rst clears busy only; count runs on through it
    {[count], {if(rst == 1, do: 0, else: busy ||| tick), count + tick &&& 0xFFFF}}
  end

  {input(:rst, clock: :ulpi), input(:tick, clock: :ulpi)}
  |> to_clocked(:ulpi)
  |> transform({0, 0}, &step/2, output: :comb, reset: false)
  |> output(:count)
  ```

  ### Register optimization

  The state registers are not necessarily as wide as the declared types. The compiler analyses the step function: starting from the initial state, it finds the range of values each state field can take for any input, and narrows the register to the bits that range needs. A counter that loads `@reload` and counts down to zero, for example, takes the width of `@reload` even when declared `u32`. A field of which only the low bits are read, such as an address whose outputs carry only its low bits, narrows to the bits read. A field used in a comparison, or whose range cannot be established, keeps its declared width. The step's circuit, the input and output types and the behaviour seen from outside stay the same.

  A setting fixed per build, such as the system clock frequency, is a constant to this analysis when it is an integer module attribute. Built again with another setting, the widths are computed again.

  ```elixir
  @sys_clk String.to_integer(System.get_env("SYS_CLK", "50000000"))
  @poll_reload div(@sys_clk, 200) - 1
  ```

  `<circuit>.state.log` in `EHLS_OUT_DIR` gives each field's width and why (its range of values, the low bits read). To compare, build with `EHLS_NARROW_STATE=0` for the declared widths.

  The [clocked SPI example](https://github.com/elixir-hls/elixir-hls/blob/main/examples/clocked_spi.ex) uses a clocked transform to drive GPIO directly. It sends the fixed byte `0xA6` MSB first in SPI mode 0. CS idles high, SCK idles low, and each bit takes two system clocks. Hold `start` high to request one transfer and bring it low to re-arm.

  A step often returns part of its next state as its output, as `{{next_cs, next_sclk}, {next_cs, next_sclk, count}}`. Then the output register and the state register would hold the same bits. When the circuit is built, a flip-flop is shared by register bits that always hold the same value. Those bits have the same clock and the same update condition. Their initial values are equal, and their next values are the same bit. CIRCT's result tells which bits of the step's result are the same. This applies to every register of the wiring: `transform`, `reg`, events and samples. It also applies across different stages. A bit whose initial value differs keeps its own flip-flop, and `sync` and `cdc` synchronizers are never shared. Sharing is on by default. Turn it off with `config :elixir_hls, merge_registers: false` or `EHLS_MERGE_REGISTERS=0`. The circuit behaves the same either way, only the number of flip-flops differs.

  ## Signal conversion

  ### Conversion to a level

  `clocked |> to_value()` changes the connection kind from a clocked signal to a value for downstream operations. The same signal passes through with its startup availability and no added register. A subsequent `reg(:sys)` uses the ordinary value-register behavior. Use `synced |> to_value(on: ticks(1_000), initial: 0)` to capture on a tick and hold between captures. That form returns a value whether its source is a value or a clocked signal.

  On a `:sys` signal, `sync(:sys) |> to_value() |> to_clocked(:sys)` has the same signal, latency, and startup behavior as `sync(:sys)` alone.

  An FPGA stream can end in `words |> to_value(type: :u8, initial: 0)`. Declare a scalar type up to 32 bits or a tuple of such fields. The upstream element type must be known so the compiler can check that the value fits. The result drives the initial value at reset and then holds the most recently accepted element. Transfer happens on valid/ready. Pipeline reset restores the initial value.

  ### Edge detection

  Use `to_event(on: :change)` on a synchronized value or clocked signal to emit its new value when it changes. For a `u1` input, `:rising` and `:falling` select one edge. The first available input establishes the baseline. An event can occur on consecutive cycles and has no handshake. `to_value(initial: 0)` holds the latest event payload and drives the initial value before the first event.

  ```elixir
  input(:src)
  |> sync(:sys)
  |> to_event(on: :change)
  |> to_value(initial: 0)
  |> output(:dst)
  ```

  ### Event FIFO

  Use `event |> to_stream(buffer: 16, overflow: :drop)` to enqueue event payloads in a FIFO. The stream uses valid/ready and delivers queued payloads in order. When the FIFO cannot accept an incoming event, that event is dropped. The pipeline reset clears the FIFO together with the stream links. Bind the resulting stream to a variable before passing it to a stage such as `zip`. Event payloads may be scalars up to 32 bits or tuples of such fields.

  Use `clocked |> to_stream(when: &selected/1, buffer: 16, overflow: :drop)` to select cycles from a clocked signal. The module's predicate takes the payload type and returns `u1`. Once the input is available, every cycle with a result of `1` offers its payload to the same FIFO. Consecutive matching cycles can offer identical values.

  ### Detecting handshakes

  Use `words |> to_clocked(:sys, type: :u8, initial: 0)` to feed a clocked `transform` whose step accepts `{valid, payload} :: {u1, u8}`. The bridge registers both fields together. When no element is accepted, valid is zero and the payload holds its most recent value. On reset, valid is zero and the payload returns to the initial value.

  Use `words |> to_event(on: :accept, type: :u8)` for an event on every acceptance. Consecutive transfers with identical payloads each produce an event. Both conversions accept statically typed streams with scalar fields of up to 32 bits.

  The example drives a GPIO group with the low two bits of the tick count. After startup the transform runs on every clock edge. It updates its state only when `valid` is high, so the pins hold their levels between ticks.

  ```elixir
  defmodule ClockedCounter do
    use EHLS, blocks: [{EHLS.GPIO,
      out: [led0: "j5:0", led1: "j5:1"],
      groups: [leds: [:led0, :led1]]}]

    @spec low_bits(u32) :: u2
    def low_bits(word), do: word &&& 3

    @spec step({u1, u2}, u2) :: {[u2], u2}
    def step({valid, word}, held) do
      next = if valid == 1, do: word, else: held
      {[next], next}
    end

    definstance counter, on: :fpga do
      ticks(1_000)
      |> map(&low_bits/1)
      |> to_clocked(:sys, type: :u2, initial: 0)
      |> transform(0, &step/2, initial: 0)
      |> output(:leds)
    end
  end
  ```

  ## ROM and RAM

  ### Block ROM

  A clocked `transform` or a combinational function can read a table with `Enum.at(@t, i)`. Keep the index within the table: past the last entry Elixir gives `nil`, and the circuit something else. A small table becomes logic, with one select per entry. A large one, of 64 entries and 1024 bits or more, such as an image, goes into block RAM where a clocked step reads it at one field of its state:

  ```elixir
  @art_file Path.expand("../priv/panel_art.mem", __DIR__)
  @external_resource @art_file
  @art EHLS.Data.read!(@art_file, width: 32, depth: 600)

  @spec draw(u1, {u10, u9}) :: {[u32], {u10, u9}}
  def draw(_tick, {pos, x}) do
    {[Enum.at(@art, pos)], {if(pos == 599, do: 0, else: pos + 1), x}}
  end

  definstance panel, on: :fpga do
    input(:tick) |> sync(:sys) |> transform({0, 0}, &draw/2) |> output(:word)
  end
  ```

  `EHLS.Data.read!` reads a file of hex words when the module compiles. A missing file, a token that is not a hex word, a word wider than `width:` bits, and a word count that differs from `depth:` all stop the build. A relative path is resolved from the current directory, which in a build for a board need not be the project's root: write the path from the source file, `__DIR__`.

  In block RAM, the step reads the values at one field of the state: in `Enum.at(@art, pos)`, `pos` is part of the state as the step receives it. A block RAM read takes its address at a clock edge, and the address register holds what the state field holds. The step therefore sees the same words at the same clocks as with the values in logic, and no stage is added. With an index computed in the step, such as `Enum.at(@art, pos + 1)`, or reads at two fields (the block RAM has one read port here), the table stays in logic, and `mix ehls.compile` says why: keep that index in the state instead. `@ehls block_ram: :art` beside the table asks for block RAM whatever its size, and stops the compile where it cannot be. A combinational function has no clock for a memory's read, so its tables are logic. The backend emits the values as a synchronous-read memory with initial contents, the same form as LiteX's own memories, and the synthesis tool maps it to block RAM. Check the placement in the synthesis report.

  ### Memories (RAM)

  Values are written while the circuit runs and read later, as in a buffer that keeps the data that came in.

  A clocked step can keep a buffer in its state as a tuple, `tuple(u8, 64)`, read with `elem` and written with `put_elem`. On the CPU it is a plain Elixir tuple. In the circuit a small one is registers, and a large one, of 64 elements and 1024 bits or more, goes into block RAM where the step uses it as a memory can (below), the values the same either way:

  ```elixir
  @spec step({u1, u8, u8}, {u8, tuple(u8, 256)}) :: {[u8], {u8, tuple(u8, 256)}}
  def step(w, {pos, buf}) do
    {we, wa, d} = w
    word = elem(buf, pos)
    buf2 = if we == 1, do: put_elem(buf, wa, d), else: buf
    {[word], {pos + 1 &&& 255, buf2}}
  end

  definstance fifo, on: :fpga do
    # writes: a clocked {we, addr, data}
    writes |> transform({0, Tuple.duplicate(0, 256)}, &step/2, reset: false) |> output(:word)
  end
  ```

  A reset does not clear a block RAM. So a tuple goes there only where a reset leaves the state as it is, with `reset: false` or in a domain without a reset. Elsewhere it stays in registers, which a reset takes back to the initial value.

  The other conditions for block RAM:

  * The number of elements is a power of two, and they are integers of one type.
  * The step reads at a field of its state as it receives it, `elem(buf, pos)`, of an unsigned type that fits the number of elements. An index computed in the step does not do: keep it in the state.
  * Each path through the step makes at most one `put_elem`, and every read sees the tuple as it came in. Give a written version a new name (`buf2`) that nothing else in the step uses.
  * The next state is a tuple of its parts with the memory in its own place, `{word, {pos + 1, buf2}}`, in the step's last expression or in variables and branches that it gives.
  * The initial state is written as its parts, `{0, Tuple.duplicate(v, n)}`, a literal tuple or an attribute in the memory's place: its content at power-on.

  `mix ehls.compile` says which large tuple is not in block RAM, and why. To choose by hand, mark that part of the initial value: `{0, block_ram(Tuple.duplicate(0, 32))}` puts a small one there and stops the compile where that cannot be, `{0, registers(Tuple.duplicate(0, 256))}` keeps a large one in registers. On the CPU both are the value itself.

  ### Memory shared with the CPU

  A block package written in elixir-hls (`circuits/0`) can have a memory in common with the CPU, for packet buffers and the like. The package declares it in `endpoints/1`, with the side the CPU takes: `:w`, the CPU writes and the circuit reads; `:r`, the circuit writes and the CPU reads.

  ```elixir
  def endpoints(_options),
    do: %{tx_buf: {:memory, :w, :u8, 512},
          rx_buf: {:memory, :r, :u8, 512, at: 0x800},
          start: {:register, :w, 1},
          done: {:register, :r, 1}}
  ```

  The package's circuits use it by name, with clocked signals. This form is to be removed after 0.4.0, when circuits too will use a shared memory by way of an `Agent`; the new form is not decided yet. Until then nothing arbitrates between the CPU and the circuit:

  ```elixir
  word = read(:tx_buf, at)                 # the element at `at`, a clock after it
  write(:rx_buf, at, data, when: we)       # data to `at`, in the clocks `we` is 1; a line of its own
  ```

  Without `when:`, `write` writes in every clock. What goes with a word read is a clock behind its address too: `pos |> reg(:sys)` is the number of the word that `read(:tx_buf, pos)` gives.

  The circuit can be in any domain, all the signals of a `read` or a `write` in one; the memory has one port there and another in `:sys` for the CPU. Nothing is written while the domain is in reset. The content is zeros at power-on and stays through resets. The CPU sees a memory as 32-bit words, with the elements packed little-endian. The memories sit in the package's Wishbone window `<gateware>_mem`. Each is at its `at:` offset. Without one, it goes at the lowest free offset aligned to its size, in order of name. Over the bus, a CPU write to a `:w` memory writes the whole word if any byte select is set, and nothing if none is. A memory has a power-of-two number of elements, at least two and at least one 32-bit word. A word belongs to one side at a time, handed over through the package's registers. For example, the CPU writes `tx_buf` before it sets `start`, and reads `rx_buf` once `done` is set. If both sides use the same word at once, the result is undefined. Each memory is read or written at one place of the circuits.

  The CPU has it with `EHLS.Memory.of(package, name)`. It is made in an `Agent` and used with `read` and `write`, as a memory of the board is ([Memory](syntax_and_rules.md#board-memory)):

  ```elixir
  Agent.start_link(fn -> %{tx: EHLS.Memory.of(USBHost, :tx_buf), rx: EHLS.Memory.of(USBHost, :rx_buf)} end, name: Buffers)

  Agent.update(Buffers, fn m ->
    EHLS.Memory.write(m.tx, [{0, 3}], [[0x2D, 0x00, 0x10]])
    m
  end)

  Agent.get(Buffers, &EHLS.Memory.read(&1.rx, [{0, 3}]))
  ```

  `of` only says where the memory is and reads nothing. The other elements of a word that is written stay as they are. A place outside the memory, a value outside its element type and a `write` to an `:r` memory raise `ArgumentError`.

  ## Package endpoints

  ### Sinks and ports

  A block package written in elixir-hls can also take an application's stream, and share levels with the application's circuits without the CPU. Both are declared in `endpoints/1`, which may depend on the package's options.

  ```elixir
  def endpoints(_options) do
    %{leds_out: {:sink, :u64}, start: {:port, :in, 1}, lamp: {:port, :out, 1}}
  end
  ```

  The application's pipeline ends in the sink, `... |> leds_out()`. In the package's circuits `input(:leds_out)` is an event in `:sys`, one for each value that arrives, two equal ones in a row too. The circuit says what it does with them:

  ```elixir
  input(:leds_out) |> to_value(initial: 0)                    # the last value, 0 until the first after the SoC's reset
  input(:leds_out) |> to_clocked(:sys, initial: 0)            # {valid, value}, valid 1 for one cycle a value
  input(:leds_out) |> to_stream(buffer: 16, overflow: :drop)  # a stream, of up to 32 bits a field
  ```

  The type is the one in `endpoints/1`, so `type:` is not given: an integer of up to 64 bits, or a tuple of fields of up to 32 bits, whose `initial:` is a tuple too. The value `to_value` holds is kept while the pipeline is stopped. At most one pipeline ends in a sink, and nothing comes after it. The sink takes a value a cycle and does not wait for the circuit: one that is busy with the last value keeps the next, or loses it.

  A port is one level in `:sys`. Its direction is the application's. On `:in`, the package's circuits drive it with `output(:start)` and the application's circuits read it with `input(:start)`; on `:out` it is the other way round, as `input(:start) |> output(:lamp)` in the application. One side drives a port, and it is 0 if nothing does. The reading side sees the value one cycle later: the port is registered there, so two ports driven from each other across the package's edge make no combinational loop. A touch switch of a panel is an `:in` port, its LED an `:out` one.

  ### Sources with backpressure

  A package's source (`{:source, type, buffer: n}` in `endpoints/1`) gives the application's pipeline what its circuits output to it, through a FIFO `n` deep. A word that comes while the FIFO is full is dropped. With `ready:` the source makes the circuits wait instead (backpressure), as a receive path that may not lose a byte needs:

  ```elixir
  def endpoints(_), do: %{iq: {:source, :u8, buffer: 1024, ready: :iq_ready}}
  ```

  The circuits read `input(:iq_ready)`, which is 1 while the source takes a word. A word goes in only in a cycle where the circuits offer it and `iq_ready` is 1, so they hold the word until then: valid / ready, the valid as `when:`. `when:` takes a predicate of the output, or a `u1` signal of the same clock, such as a valid beside the data:

  ```elixir
  clock_domain(:ulpi, clock: :ulpi_clk)
  offer = input(:iq_ready, clock: :ulpi) |> to_clocked(:ulpi) |> transform(initial, &engine/2, output: :comb)
  offer |> data() |> output(:iq, when: offer |> valid())
  ```

  The definstance that outputs to the source reads `ready`, in the domain of the output, and offers a clocked signal with `when:` (an event is gone the next cycle, it cannot wait). The output may be in another clock domain than `:sys`; the source's FIFO then crosses to `:sys`. While the pipeline that takes the source is stopped, or when no pipeline does, the source takes every word and drops it, so the circuits never stand still for a stopped application. One pipeline takes a source that waits. A stream to the CPU from it needs no `overflow: :drop`.

  A FIFO that crosses clocks has no reset. After a stop of the pipeline it takes no words once the stop reaches the circuits' clock, and it is emptied; the stop is through (the next start waits for it) once it is empty, and the start after a reset of `:sys` begins only then too, so the stream gives only words offered after its start (a start after a stop that timed out does not empty the pipeline's links). The start reaches the circuits' clock a few of its cycles later; the words offered before that are dropped as while stopped. This needs the circuits' clock running. While the circuits' domain is in reset, `ready` is 0 and nothing goes in, so a step that keeps its state through the reset (`reset: false`) holds its word; the words already taken stay. (A source no pipeline takes keeps `ready` at 1: every word dropped, in a reset too.)

  ### Internal signals (wires)

  A package's circuits can be several definstances joined by wires, as Verilog modules are joined by nets: `{:wire, width}` in `endpoints/1`, 1 to 64 bits. One definstance drives a wire with `output(name)`, others read it with `input(name, clock: c)` (`input(name)` in `:sys`), in the same cycle: nothing is put between them. Only the package's own circuits see its wires.

  ```elixir
  def endpoints(_), do: %{k: {:wire, 8}, ack: {:wire, 1}, seen: {:wire, 8}}

  # (in the package's circuits)
  @spec ask(u1, u8) :: {[u8], u8}
  def ask(ack, k) do
    if ack == 1, do: {[k], k + 1 &&& 255}, else: {[k], k}
  end

  @spec answer(u8, u8) :: {[{u1, u8}], u8}
  def answer(k, seen) do
    if k != seen, do: {[{1, seen}], k}, else: {[{0, seen}], k}
  end

  definstance asker, on: :fpga do
    input(:ack) |> to_clocked(:sys) |> transform(0, &ask/2, output: :comb) |> output(:k)
  end

  definstance answerer, on: :fpga do
    input(:k) |> to_clocked(:sys) |> transform(255, &answer/2) |> output([:ack, :seen])
  end
  ```

  Here `k` comes from the asker's state in the same cycle, and `ack` is 1 in the cycle after the answerer sees a new `k`: `k` goes 0, 0, 1, 1, 2, ... from the reset.

  The driver gives a signal synchronous to its clock: a step's output, a synchronized pin, another wire (`to_clocked` takes the same). Its readers are on the same clock: in each definstance a domain whose `clock:` is the same pin (their resets may differ). A wire is no clock or reset of a domain. A wire read by a circuit is driven by one, and a wire nobody reads is allowed.

  A loop through wires needs a register in it, judged by the steps' logic: a field of an `output: :comb` step's output follows its input in the same cycle only if the function computes it from the input. Above, `ask/2` returns `k` from its state in both branches, so the answerer may take `output: :comb` too. With `ask_now/2`, whose output is the new count (`if ack == 1, do: {k + 1, k + 1}, else: {k, k}`), and both with `output: :comb`, the build stops: `the wires ack -> k -> ack of ... make a loop in one cycle`. A function of several wires follows those its logic computes each field from, as a step does. The check goes by wires and fields, not bits: a field computed from some bits of a wider one follows all of it, and a wire follows every wire any of its bits comes from. Where that makes a loop the bits do not, split the wire into wires of their own.

  ### Pins and I/O buffers

  A package written in elixir-hls has its own pins, for a chip on the board that its circuits talk to directly: `endpoints/1` declares them, and its circuits read and drive them. Only the package's own circuits see them.

  ```elixir
  def endpoints(_) do
    %{ulpi_clk: {:clock, "j4:7", 16.667},
      dir: {:pins, :in, "j4:5", timing: [clock: :ulpi_clk, min: 1.5, max: 5.5]},
      stp: {:pins, :out, "j4:0", timing: [clock: :ulpi_clk, setup: 5.5, hold: 0.5]},
      data: {:bus, ["j5:0", "j5:1", "j5:2", "j5:3", "j5:4", "j5:5", "j5:6", "j5:7"], enable: :data_oe,
             timing: [clock: :ulpi_clk, min: 1.5, max: 5.5, setup: 5.5, hold: 0.5]}}
  end
  ```

  * `{:pins, :in | :out, pins, opts}`: one pin or a list (a level of their bits, the first the lowest). The circuits read an input with `input(name, clock: c)` and drive an output with `output(name)`; an output no circuit drives is 0. Options: `io_standard:` (`"LVCMOS33"` by default), an input's `pull:` (`:up`, `:down`, `:none`) and `timing:`.
  * `{:bus, pins, enable: e}` (and the options): pins both ways. `input(name, clock: c)` reads the pins; `output(name)` gives the data, and `output(e)`, an endpoint of one bit the bus declares, its enable: the pins are driven with the data while it is 1 and let go while it is 0 (it is an input while no circuit drives it). The two are ends of their own, so a step can let go of the bus in the cycle the other side asks for it (as a ULPI link does on `dir`).
  * `{:clock, pin, period_ns}`: a clock from the pin, for `clock_domain(:ulpi, clock: :ulpi_clk)`. The SoC backend constrains its period and makes it asynchronous to the other clocks: the circuits cross from its domain with `cdc`. A clock pin is no level, and other pins are no clock.

  `timing:` says when the chip's pins change, against a clock pin of the package, in ns: for an input the window after the clock's edge in which it arrives (`min:` / `max:`, the chip's clock-to-output and the board's skew), for an output the setup and hold time the chip needs (`setup:` / `hold:`). The SoC backend turns them into the I/O constraints of the build and puts those paths in the timing report (with elixir-hls' Gowin device backend, which writes them into the build's SDC and there checks that no other port takes a pad's ball and no clock the toolchain knows has a clock pin's name; SDC lines a board writes itself it does not read), so the report shows whether the pads meet the chip. A pin with `timing:` is read and driven in the domain of that clock, in the same cycle when the protocol needs it (a pin to a register or to another pin, the paths the timing report checks against the chip's). Taken straight into `cdc`, it is synchronized as an asynchronous input, and its `timing:` constrains nothing.

  ## Verilog modules

  Some parts of a chip only its primitives can do: a PLL, a serializer at 1 Gbps, a differential input buffer. A package
  writes those in Verilog and places them beside its circuits with `verilog/1`, as a Verilog designer instantiates a
  vendor primitive in a top module. The module's ports go to the package's endpoints: wires to and from its circuits,
  pads it alone uses, a clock it drives, and the board's clock.

  ```elixir
  def endpoints(_) do
    %{bclk: {:clock, :module, 16.667},
      dx: {:pads, [p: "j4:0", n: "j4:4"], io_standard: "LVCMOS33D", drive: 8, diff_termination: :off},
      rx: {:wire, 8},
      tx: {:wire, 8}}
  end

  def verilog(_) do
    %{phy: %{module: "my_phy", sources: [Path.expand("../gateware/my_phy.v", __DIR__)],
             ports: %{clk_ref: {:in, {:clock, :board, 50_000_000}}, clk_out: {:out, :bclk},
                      rx_data: {:out, :rx, clock: :bclk}, tx_data: {:in, :tx},
                      dx_p: {:inout, {:pads, :dx, :p}}, dx_n: {:inout, {:pads, :dx, :n}}},
             sdc: ["create_clock -name phy_clk -period 16.667 [get_pins {{instance}/u_div/CLKOUT}]"]}}
  end
  ```

  * `{:pads, pins, opts}`: pins handed to a module port as they are; the module has their I/O buffers. A keyword list
    of pins is one resource's subsignals, a differential pair. Besides `io_standard:` and `pull:`, `drive:` (mA),
    `vccio:` and `diff_termination: :off`, which the device backend turns into its own constraints (Gowin's
    `DIFF_RESISTOR=OFF` only on balls of banks that have the termination). The circuits do not read or drive them.
  * `{:clock, :module, period_ns}`: a clock a module port drives (`{:out, :bclk}`), for `clock_domain(:b, clock:
    :bclk)`, asynchronous to the other clocks. Its constraint is the module's: its `sdc:` lines, `{instance}` standing
    for the module's instance in the Verilog (`<gateware>_<name>`).
  * A wire the module drives names the clock it changes on (`{:out, :rx, clock: :bclk}`): the circuits read it in that
    domain, as a wire a circuit drives. A wire it reads is driven by a circuit. Its outputs are taken as registered.
  * `{:in, {:clock, :board, hz}}` is the board's clock (the platform's default clock), checked to be `hz`; `mix
    ehls.verilog --soc` makes it a top port `board_clk`, with the modules' sources in `sources.txt`.

  ## Clock domain crossing (CDC)

  ### Tuples and clock domains

  A clocked `transform` and a combinational function can carry nonempty tuples, including nested tuples. Initial state and output literals follow the declared shape. An explicit zero also clears every field. Grouped GPIO outputs pack the first field into the least-significant bits, then pack each remaining field in order. For stream conversions, each scalar field is at most 32 bits. Declare a tuple stream type with, for example, `type: {:u8, :s16}`.

  Writing `{a, b}` (or `{a, b, c, ...}`, nested as needed) in a hardware `definstance` puts values of one clock domain side by side in a tuple, the first field in the least-significant bits. The tuple is clocked when every field is clocked in the same domain, and available when every field is. An integer that never changes is a level written with its type, as an argument of an instance: `7500 :: u16`, `{0, 0} :: {u1, u7}`, `@cycle :: u16`. A constant (such an integer, a function of constants, a tuple of them) is in every domain: a field of a tuple of any domain's signals, changing neither the tuple's clock nor its availability; `to_clocked(:dev)` or `reg(:dev)` of one is in `:dev`; it drives a pin or a wire read on any clock, and serves as `when:`. It crosses nothing: `cdc` of a constant is an error. A value that does not fit its type is an error. Bound to a name, `cycle = 7500 :: u16` (Elixir reads it as `(cycle = 7500) :: u16`, the wiring as the constant bound); before a pipe, in parentheses: `(7500 :: u16) |> widen()`. A step of several inputs takes them this way, matched by a tuple pattern:

  ```elixir
  {{input(:dir, clock: :ulpi), input(:nxt, clock: :ulpi), input(:data, clock: :ulpi)},
   {input(:tx_valid, clock: :ulpi), input(:tx_data, clock: :ulpi)}}
  |> to_clocked(:ulpi)
  |> transform(initial, &link/2, output: :comb)
  |> output([:data_o, :data_oe, :tx_ack])
  ```

  A tuple given to a list with endpoints wider than a bit is checked field by field: each top-level field (or each scalar) must be as wide as its endpoint. Over single-bit pins a tuple spreads by its packed bits, as over a group. No endpoint may be driven twice, also through a group in the list. Fields from different domains stop the compile; cross them with `cdc` first.

  An event in the same domain can become a clocked pair with `event |> to_clocked(:sys, initial: 0)`. Its payload type comes from the event.

  ### External clocks and timing constraints

  ```elixir
  defmodule ExternalCapture do
    use EHLS, blocks: [{EHLS.GPIO,
      in: [aux_clk: "j5:0", aux_reset: "j5:1", d0: "j5:2", d1: "j5:3"],
      out: [q0: "j5:4", q1: "j5:5"],
      groups: [aux_data: [:d0, :d1], captured: [:q0, :q1]]}]

    definstance capture, on: :fpga do
      clock_domain(:aux, clock: :aux_clk, reset: :aux_reset)

      input(:aux_data, clock: :aux)
      |> to_clocked(:aux)
      |> cdc(:sys, mode: :snapshot)
      |> output(:captured)
    end
  end
  ```

  `clock_domain` declares a clock within the enclosing `definstance`: `clock:` is a single-bit input endpoint, and so is `reset:`, which is optional. The reset is active high. An input is taken as it comes and must be synchronous to its domain. A level of `:sys` (a register the CPU writes, a package's port; not a `written:` event, a pulse) is synchronized for it, together with the SoC's reset, by the platform's reset synchronizer (LiteX's `AsyncResetSynchronizer`): released on the domain's own clock a few edges later (two on Gowin). Where the platform's lowering asserts it at once (Gowin's), the domain is in reset from the first edge of its clock even when that clock was stopped meanwhile (a device that stops its clock while the CPU holds it in reset); a platform without that lowering cannot build such a domain. A domain without a reset (`clock_domain(:aux, clock: :aux_clk)`) suits one that only has, say, a memory port or pad registers: its registers and the state of its `transform`s only have their power-on values, as with `reset: false` (and `reset: true` there is an error). `reset(:aux)` reads a domain's reset as a level of one bit in that domain, 1 while the domain is in reset, as the domain has it (synchronized with the SoC's reset, for a level of `:sys`): a step with `reset: false` that keeps some of its state through a reset can clear the rest itself, `{input(:tick, clock: :aux), reset(:aux)} |> to_clocked(:aux) |> transform(0, &step/2, reset: false)`. The state takes the level at its clock's edges, as any input, when the step's inputs are available in reset (an input waiting for its startup, a `cdc`'s for one, holds the step, its `output: :comb` output at its `initial:` value; otherwise that output follows the level at once): a reset that comes and goes while the clock is stopped clears nothing (a domain reset by a level of `:sys` is held in reset until its clock is back). A reset from a level of `:sys` is asserted at once, at any time against the domain's clock, and released on it: at the edge it arrives near, a step with `reset: false` may take its next state from either side of it, field by field, as the hand-written partial resets on such a synchronizer do. From the second edge in reset on, every field is cleared together. `reset(:sys)` is the SoC's reset; a domain without a reset has none to read. A snapshot or an event FIFO (`cdc` with `mode: :snapshot` or `:fifo`) needs both its domains with a reset or both without, as its two sides are reset together (below); `mode: :bit` crosses between any two. Using `input(..., clock: :aux)` declares that the input meets that domain's timing. For `:sys`, the port provider must already declare the input synchronous, or the wiring must use `sync(:sys)`. Set clock and I/O timing constraints for the wiring in the board project (a package's own pins carry them: see Pins and I/O buffers).

  The pin assignments are examples. Check the board schematic and place `aux_clk` on a suitable clock input. This SDC illustrates a 50 MHz clock and an input arrival window of 1–4 ns at the FPGA. Use the generated top-level port names and derive the delay bounds from the external device and board delays. In the post-route report, verify clock recognition and setup and hold timing at the external inputs. Apply the board toolchain's CDC constraints, including the requirements for Gray-coded FIFO signals.

  ```tcl
  create_clock -name aux_external -period 20.000 [get_ports {ehls_gpio_aux_clk}]
  set aux_inputs [get_ports {ehls_gpio_d0 ehls_gpio_d1 ehls_gpio_aux_reset}]
  set_input_delay -clock aux_external -min 1.000 $aux_inputs
  set_input_delay -clock aux_external -max 4.000 $aux_inputs
  ```

  | What to cross | Operation | Transfer behavior |
  |---|---|---|
  | A stable bit | `cdc(:sys, mode: :bit)` | Two flip-flops (a synchronizer) synchronize the level. Short pulses can be missed. |
  | A multi-bit snapshot | `cdc(:sys, mode: :snapshot)` | The bits stay together. One word per handshake round trip (about three clocks of each side), source cycles in between are skipped. |
  | Ordered events | `cdc(:sys, mode: :fifo, buffer: 4, overflow: :drop)` | Queued events retain their order. A new event is dropped when the queue is full. |
  | A value between related clocks | `cdc(:h, mode: :related)` | One register in the receiving domain, no synchronizer: the receiver holds, at each of its edges, what the source register held just before it. Only between domains of related clocks (below). |

  Related clocks come from one source with their edges coinciding and an integer ratio of periods: a PLL's outputs, a
  divider's. A package declares them where it declares its module's clocks, `fclk: {:clock, :module, 8.333}, hclk:
  {:clock, :module, 16.667, related: :fclk}` (one names the other, which names none itself; several may name the same
  one, and are then related to each other too), and
  its module's `sdc:` times the two together (one group, with what only the module knows, such as the skew between its
  dividers). Between their domains a register crosses as one register, as hand-written RTL does with clocks of one
  PLL. The path into that register is timed as any path between the two clocks (through logic before it as within one
  domain); keeping it within the faster clock's period (a value the slower side reads updated only in the faster cycle
  before the slower edge, say) is the design's, as in RTL, and static timing checks it.

  The event FIFO (an asynchronous FIFO) capacity must be a power of two and at least two entries. A snapshot takes no queue: the sending side holds a word until the receiver has taken it, a toggle synchronized each way (registers about twice the word's width, the only memory). With `:snapshot` or `:fifo` between two domains with a reset, the crossing is emptied whenever either domain is reset: each of its sides is reset at once (the platform's reset synchronizer, as for a domain reset by a level of `:sys`) and let go on its own clock a few edges after both domains are out of reset, once the other side has been reset on its clock too: while one clock is stopped, the other side waits in reset until it is back. So the two domains may reset apart. What was on its way is lost (a word the receiver took before the reset is still delivered, unless the receiver's domain is reset too; one offered while the crossing's write side is still in reset is dropped), the receiver takes only words written after the reset, and a receiver not reset itself keeps its last value (between two domains without a reset, the crossing is never reset). FPGA stream pipelines run on `:sys`. Cross events from other domains to `:sys` before using `to_stream`.

  A command from the CPU to a circuit on another clock is one event: the register's value together with its
  `written:` pulse (EHLS.Blocks `endpoints/1`) changes at each write (to `{1, cmd}`, then back to `{0, cmd}`), and
  the event carries both, so the circuit takes the command whole. Its answer comes back the same way: the circuit
  holds its last answer and puts a count in it, so that two equal answers are still two changes. The FIFOs drop
  when full, so the CPU sends one command at a time and waits for its answer (the count moved on) before the next:
  then neither FIFO holds more than two entries.

  ```elixir
  {input(:xfer_go), input(:xfer_cmd)}           # written: pulse and the register, in :sys
  |> to_clocked(:sys)
  |> to_event(on: :change)                      # each write: {1, cmd}, then {0, cmd}
  |> cdc(:ulpi, mode: :fifo, buffer: 4, overflow: :drop)
  |> to_clocked(:ulpi, initial: 0)              # {occurs, {go, cmd}}: a command where occurs and go are 1
  |> transform({0, 0}, &engine/2)            # {count, last answer}
  |> to_event(on: :change)
  |> cdc(:sys, mode: :fifo, buffer: 4, overflow: :drop)
  |> to_value(initial: 0)
  |> output(:xfer_stat)                         # a register the CPU reads
  ```

  A word the circuit keeps (a counter, a status) crosses as a snapshot, a single status bit with `mode: :bit`.
  """

  @event_value_error "an event must be converted with to_value(initial: ...) before use as a value"

  @doc false
  def wiring?(body) do
    {_, found?} =
      Macro.prewalk(body, false, fn
        {:|>, _, [_, {:output, _, [_]}]} = node, _ -> {node, true}
        {:output, _, [_, _]} = node, _ -> {node, true}
        {:output, _, [_, _, [{:when, _}]]} = node, _ -> {node, true}
        {:clock_domain, _, [_, _]} = node, _ -> {node, true}
        # (a memory of the package by its name; the board's memory is an argument, a variable)
        {:write, _, [name, _, _ | _]} = node, _ when is_atom(name) -> {node, true}
        node, found? -> {node, found? or accept_conversion?(unpipe_call(node))}
      end)

    found?
  end

  defp unpipe_call({:|>, _, [_, {name, _, args}]} = node)
       when name in [:to_value, :to_event, :to_clocked] and is_list(args),
       do: unpipe(node)

  defp unpipe_call(node), do: node

  defp accept_conversion?({:to_value, _, [_, options]}) when is_list(options),
    do: Keyword.keyword?(options) and Keyword.has_key?(options, :type)

  defp accept_conversion?({:to_clocked, _, [_, _ | _]}), do: true

  defp accept_conversion?({:to_event, _, [_, options]}) when is_list(options),
    do: Keyword.keyword?(options) and Keyword.get(options, :on) == :accept

  defp accept_conversion?(_), do: false

  defp contains_accept_conversion?(expression) do
    {_, found?} =
      Macro.prewalk(expression, false, fn node, found? ->
        {node, found? or accept_conversion?(unpipe_call(node))}
      end)

    found?
  end

  @doc false
  def stream_bridges?(body, builtin_to_stream?) do
    {_, found?} =
      Macro.prewalk(body, false, fn
        {:to_stream, _, [_, _]} = node, _ when builtin_to_stream? -> {node, true}
        {:|>, _, [_, {:to_stream, _, [_]}]} = node, _ when builtin_to_stream? -> {node, true}
        {:changes, _, [source, _]} = node, _ when not is_atom(source) -> {node, true}
        {:|>, _, [source, {:changes, _, [_]}]} = node, _ when not is_atom(source) -> {node, true}
        node, found? -> {node, found?}
      end)

    found?
  end

  @doc false
  def compile!(name, body, caller, functions, instances, describe, emit, builtin_to_stream?) do
    ctx = Map.put(context(name, caller, functions, instances, describe, emit), :builtin_to_stream?, builtin_to_stream?)

    statements =
      case body do
        {:__block__, _, expressions} -> expressions
        expression -> [expression]
      end

    {stream, ctx} =
      Enum.flat_map_reduce(statements, ctx, fn ast, ctx ->
        {remaining, ctx} = statement(ast, ctx)
        {ctx.pending ++ List.wrap(remaining), %{ctx | pending: []}}
      end)

    has_hold? = Enum.any?(ctx.nodes, &(&1.op == :stream_hold))

    if ctx.taps == [] and ctx.outputs == [] and not Enum.any?(ctx.nodes, &(&1.op == :memory_write)) do
      if has_hold?, do: error(ctx, "stream conversion result must feed a value output or another stream conversion")
      {body, MapSet.new()}
    else
      stream = Enum.reject(stream, &is_nil/1)

      if ctx.taps == [] and not has_hold? and stream != [],
        do: error(ctx, "expected an output connection, a named level, or a stream converted from a level or event")

      check_ready_reads(ctx)
      write(ctx)
      remaining = if stream == [], do: nil, else: {:__block__, [], stream}
      {remaining, ctx.used}
    end
  end

  # (`::` binds looser than `=`: `c = 7500 :: u16` is `(c = 7500) :: u16`, a constant bound to a name)
  defp statement({:"::", tm, [{:=, meta, [{var, _, scope} = target, literal]}, type]}, ctx)
       when is_atom(var) and is_atom(scope),
       do: statement({:=, meta, [target, {:"::", tm, [literal, type]}]}, ctx)

  defp statement({:=, meta, [{var, _, scope} = target, expression]}, ctx)
       when is_atom(var) and is_atom(scope) do
    hold? = contains_accept_conversion?(expression)
    {converted, ctx} = if hold?, do: {expression, ctx}, else: stream_bridges(expression, ctx)

    if hold? or (converted == expression and level_expression?(expression, ctx)) do
      {ref, type, ctx} = value(expression, ctx)
      {nil, put_in(ctx.vars[var], {ref, type})}
    else
      {{:=, meta, [target, converted]}, %{ctx | vars: Map.delete(ctx.vars, var)}}
    end
  end

  defp statement(expression, ctx) do
    case unpipe(expression) do
      {:clock_domain, meta, [name, options]} ->
        {nil, EHLS.Error.at(meta[:line], fn -> declare_domain(name, options, ctx) end)}

      {:output, _, [source, target]} -> {nil, connect(source, target, [], ctx)}
      {:output, meta, [source, target, options]} -> {nil, EHLS.Error.at(meta[:line], fn -> connect(source, target, options, ctx) end)}
      {:write, meta, [name, at, data | options]} when is_atom(name) ->
        {nil, EHLS.Error.at(meta[:line], fn -> memory_write(name, at, data, options, ctx) end)}

      _ -> stream_bridges(expression, ctx)
    end
  end

  # read(:tx_buf, at): the word at `at` of a memory the package shares with the CPU (EHLS.Blocks endpoints/1), one clock
  # after `at`, in its domain: the memory's port has the register
  defp memory_read(name, at, ctx) do
    memory = memory!(name, :w, "read(#{inspect(name)}, at)", ctx)
    {ref, type, ctx} = level(at, ctx)
    memory_address!(name, memory, type, ctx)
    clock = memory_clock!(name, ref, ctx)
    node = %{op: :memory_read, source: ref, clock: clock, memory: Map.take(memory, [:provider, :name]), synchronous: true}
    add(ctx, node, {memory.width, memory.signed})
  end

  # write(:rx_buf, at, data, when: we): data is at `at` of the memory from the next clock on, in the clocks we is 1
  defp memory_write(name, at, data, options, ctx) do
    memory = memory!(name, :r, "write(#{inspect(name)}, at, data)", ctx)

    enable =
      case options do
        [] -> {:"::", [], [1, {:u1, [], nil}]}
        [[when: enable]] -> enable
        _ -> error(ctx, "write(#{inspect(name)}, at, data) takes one option, when: a u1, the clocks it writes in")
      end

    {ref, {:tuple, [enable, at, data]}, ctx} = tuple_value([enable, at, data], ctx)
    if enable != {1, false}, do: error(ctx, "write(#{inspect(name)}, ..., when: ...) takes a u1, got #{show(enable)}")
    memory_address!(name, memory, at, ctx)

    if data != {memory.width, memory.signed},
      do: error(ctx, "the memory #{inspect(name)} holds #{show({memory.width, memory.signed})}, and is given #{show(data)}")

    memory_clock!(name, ref, ctx)
    node = %{op: :memory_write, source: ref, memory: Map.take(memory, [:provider, :name]), fields: Enum.map([enable, at, data], &elem(&1, 0))}
    {_, _, ctx} = add(ctx, node, {1, false})
    ctx
  end

  defp memory!(name, mode, call, ctx) do
    case ctx.ports[name] do
      %{memory: memory, ports: [%{provider: provider}]} ->
        unless own?(provider, ctx),
          do: error(ctx, "#{call}: #{inspect(name)} is a memory of the package #{provider}, for its own circuits (circuits/0)")

        unless memory.mode == mode do
          if mode == :w,
            do: error(ctx, "#{call}: #{inspect(name)} is a memory the CPU reads (:r): the circuit only writes it, write(#{inspect(name)}, at, data)"),
            else: error(ctx, "#{call}: #{inspect(name)} is a memory the CPU writes (:w): the circuit only reads it, read(#{inspect(name)}, at)")
        end

        Map.merge(memory, %{provider: provider, name: name})

      nil ->
        error(ctx, "#{call}: no memory #{inspect(name)} among the packages' endpoints")

      _ ->
        error(ctx, "#{call}: the endpoint #{inspect(name)} is no memory ({:memory, mode, type, depth} in endpoints/1)")
    end
  end

  # (an address wider than the memory would name words it has not)
  defp memory_address!(name, memory, type, ctx) do
    width = EHLS.Table.address_width(memory.depth)

    unless match?({w, false} when is_integer(w) and w <= width, type),
      do: error(ctx, "the memory #{inspect(name)} of #{memory.depth} elements takes an address of at most u#{width}, got #{show(type)}")
  end

  defp memory_clock!(name, ref, ctx) do
    if constant?(ref, ctx) or not Enum.at(ctx.nodes, ref).synchronous,
      do: error(ctx, "the memory #{inspect(name)} takes signals of one clock domain; synchronize them with sync or cdc")

    domain(ref, ctx)
  end

  defp stream_bridges(body, ctx) do
    {body, ctx} = if ctx.builtin_to_stream?, do: event_stream_source(body, ctx), else: {body, ctx}

    body =
      Macro.prewalk(body, fn
        {:|>, _, [_, {:changes, _, [_]}]} = node ->
          unpipe(node)
        node -> node
      end)

    Macro.prewalk(body, ctx, fn
      {:to_stream, m, [_, _]}, %{builtin_to_stream?: true} = ctx ->
        nested_event_stream(m, ctx)

      {:|>, _, [_, {:to_stream, m, [_]}]}, %{builtin_to_stream?: true} = ctx ->
        nested_event_stream(m, ctx)

      {:changes, m, [source, edge]} = node, ctx ->
        if level_expression?(source, ctx) do
          unless edge in [:rising, :falling, :both],
            do: error(ctx, "unknown edge #{inspect(edge)}")

          {ref, type, ctx} = level(source, ctx)
          if type != {1, false}, do: error(ctx, "changes currently takes a u1 level")
          if not in_domain?(ref, :sys, ctx), do: error(ctx, "changes requires a :sys input; use cdc")

          unless Enum.at(ctx.nodes, ref).synchronous,
            do:
              error(
                ctx,
                "changes requires a synchronized level; use sync(:sys) on asynchronous inputs"
              )

          tap = tap_name(ctx)

          {{:level_changes, m, [tap, edge]},
           %{ctx | taps: ctx.taps ++ [%{name: tap, source: ref}]}}
        else
          {node, ctx}
        end

      node, ctx ->
        {node, ctx}
    end)
  end

  defp event_stream_source({:|>, _, [_, {:to_stream, _, [_]}]} = ast, ctx),
    do: event_stream_source(unpipe(ast), ctx)

  defp event_stream_source({:|>, meta, [source, stage]}, ctx) do
    {source, ctx} = event_stream_source(source, ctx)
    {{:|>, meta, [source, stage]}, ctx}
  end

  defp event_stream_source({:to_stream, m, [source, options]}, ctx) do
    EHLS.Error.at(m[:line], fn ->
      {depth, predicate} =
        with true <- is_list(options) and Keyword.keyword?(options),
             {:ok, opts} <- Keyword.validate(options, [:buffer, :overflow, :when]),
             :drop <- opts[:overflow],
             depth when is_integer(depth) and depth > 0 <- constant(opts[:buffer], ctx) do
          {depth, Keyword.fetch(opts, :when)}
        else
          _ -> error(ctx, "to_stream requires a positive buffer: depth and overflow: :drop")
        end

      unless level_expression?(source, ctx),
        do: error(ctx, "to_stream requires an FPGA event source or a clocked signal")

      {ref, type, ctx} = value(source, ctx)
      {tap, payload, ctx} = stream_tap(ref, type, predicate, ctx)
      signed = match?({_, true}, payload)
      name = tap_name(ctx)
      stage = {:hw__event_stream, Keyword.put(m, :event_type, payload), [name, depth, signed]}
      {stage, %{ctx | taps: ctx.taps ++ [Map.merge(tap, %{name: name, source: ref})]}}
    end)
  end

  defp event_stream_source(ast, ctx), do: {ast, ctx}

  # sys_only: to_stream's (a package's source takes a tap in any domain: the tap's domain:, if not :sys)
  defp stream_tap(ref, given, predicate, ctx, sys_only \\ true)

  defp stream_tap(ref, {:event, type}, :error, ctx, sys_only) do
    check_stream_fields(type, ctx)
    domain = domain(ref, ctx)
    if sys_only and domain != :sys, do: error(ctx, "cross the event to :sys with cdc before to_stream")
    {tap_domain(%{}, domain), type, ctx}
  end

  defp stream_tap(_ref, {:event, _}, {:ok, _}, ctx, _),
    do: error(ctx, "to_stream when: selects cycles on a clocked signal; omit when: for an event")

  defp stream_tap(ref, type, {:ok, predicate}, ctx, sys_only) do
    check_stream_fields(type, ctx)
    clock = Enum.at(ctx.nodes, ref)[:clock]

    unless clock == :sys or (clock != nil and not sys_only),
      do: error(ctx, "to_stream when: requires a clocked signal; use to_clocked(:sys)")

    {condition, ctx} =
      case predicate do
        {:&, _, _} ->
          function = stream_predicate(predicate, type, ctx)
          module = circuit_name(ctx)
          ctx.emit.(module, function, ctx.functions, [])
          node = %{op: :comb, module: module, source: ref, input_fields: field_widths(type, ctx)}
          {condition, _, ctx} = add(ctx, node, {1, false})
          {condition, ctx}

        # a u1 signal of the same clock: the cycles it is 1 in (e.g. a valid beside the data)
        signal ->
          {condition, given, ctx} = value(signal, ctx)

          unless given == {1, false} and (Enum.at(ctx.nodes, condition)[:clock] == clock or constant?(condition, ctx)),
            do: error(ctx, "when: a &predicate/1 or a u1 clocked signal of #{inspect(clock)}, got #{show(given)}")

          {condition, ctx}
      end

    {tap_domain(%{condition: condition}, clock), type, ctx}
  end

  defp stream_tap(ref, type, :error, ctx, _) do
    check_stream_fields(type, ctx)
    if Enum.at(ctx.nodes, ref)[:clock] == :sys,
      do: error(ctx, "to_stream from a clocked signal requires when: &predicate/1")

    error(ctx, "to_stream requires an FPGA event source or a clocked signal")
  end

  defp tap_domain(tap, :sys), do: tap
  defp tap_domain(tap, domain), do: Map.put(tap, :domain, domain)

  # the ready: levels read (input(name[, clock: domain])), each where its source is output
  # (ref: the input node about to be added)
  defp ready_reads(names, domain, ctx) do
    reads = for name <- List.flatten([names]), match?(%{ready: _}, ctx.ports[name]), do: {name, domain, length(ctx.nodes)}
    %{ctx | ready_reads: ctx.ready_reads ++ reads}
  end

  defp sink_type([width, signed]) when is_integer(width), do: {width, signed}
  defp sink_type(fields), do: {:tuple, Enum.map(fields, &sink_type/1)}

  # the nodes a node's value comes from, itself included
  defp ancestors(ref, ctx, seen \\ MapSet.new())
  defp ancestors(nil, _ctx, seen), do: seen

  defp ancestors(ref, ctx, seen) do
    if MapSet.member?(seen, ref) do
      seen
    else
      node = Enum.at(ctx.nodes, ref)
      Enum.reduce([node[:source] | List.wrap(node[:sources])], MapSet.put(seen, ref), &ancestors(&1, ctx, &2))
    end
  end

  defp check_ready_reads(ctx) do
    # a source that waits: the circuits that output to it hold the word until it is taken, so they read its ready, and
    # what they offer (the word or its when:) comes from it
    for {name, %{source: %{ready: ready}, ports: [port]}} <- ctx.ports, ready != nil,
        tap = Enum.find(ctx.taps, &(&1.name == source_tap(port))) do
      reaches = ancestors(tap.source, ctx, ancestors(tap[:condition], ctx))

      unless Enum.any?(ctx.ready_reads, fn {n, _, ref} -> n == ready and MapSet.member?(reaches, ref) end),
        do: error(ctx, "the source #{inspect(name)} waits (ready: #{inspect(ready)}): read input(#{inspect(ready)}) where it is output, " <>
                       "and hold the word until it is 1 (the word or its when: from it)")
    end

    for {name, domain, _} <- ctx.ready_reads do
      source = ctx.ports[name].ready
      tap = Enum.find(ctx.taps, &(&1.name == source_tap(hd(ctx.ports[source].ports))))

      cond do
        tap == nil ->
          error(ctx, "input(#{inspect(name)}), the ready: of the source #{inspect(source)}: read it in the definstance that outputs to #{inspect(source)}")

        Map.get(tap, :domain, :sys) != domain ->
          error(ctx, "input(#{inspect(name)}) is read in #{inspect(domain)}, the source #{inspect(source)} is output in " <>
                       "#{inspect(Map.get(tap, :domain, :sys))}: read it there (clock: #{inspect(Map.get(tap, :domain, :sys))})")

        true ->
          :ok
      end
    end
  end

  defp check_stream_fields(type, ctx) do
    if Enum.any?(field_widths(type, ctx), &(&1 > 32)),
      do: error(ctx, "to_stream supports scalar payloads up to 32 bits and tuples of those fields")
  end

  defp stream_predicate({:&, _, [{:/, _, [{name, _, scope}, 1]}]}, type, ctx)
       when is_atom(name) and is_atom(scope) do
    case ctx.functions[name] do
      %{params: [{_, ^type}], ret: {1, false}} = function -> function
      _ -> error(ctx, "to_stream predicate must accept #{show(type)} and return u1")
    end
  end

  defp stream_predicate(_predicate, _type, ctx),
    do: error(ctx, "to_stream when: expects a local &predicate/1")

  defp nested_event_stream(meta, ctx) do
    EHLS.Error.at(meta[:line], fn ->
      error(ctx, "bind the result of to_stream to a stream variable before using it as an argument")
    end)
  end

  defp tap_name(ctx), do: :"#{inspect(ctx.caller.module)}.#{ctx.name}.#{length(ctx.taps)}"

  defp level_expression?(expression, ctx) do
    {_, found?} =
      Macro.prewalk(expression, false, fn
        {:input, _, args} = node, _ when length(args) in [1, 2] ->
          {node, true}

        {:reset, _, [clock]} = node, _ when is_atom(clock) ->
          {node, true}

        {:read, _, [name, _]} = node, _ when is_atom(name) ->
          {node, true}

        {:"::", _, [_, _]} = node, _ ->
          {node, true}

        {var, _, scope} = node, found? when is_atom(var) and is_atom(scope) ->
          {node, found? or Map.has_key?(ctx.vars, var)}

        node, found? ->
          {node, found? or accept_conversion?(unpipe_call(node))}
      end)

    found?
  end

  defp context(name, caller, functions, instances, describe, emit) do
    %{
      caller: caller,
      functions: functions,
      instances: instances,
      describe: describe,
      emit: emit,
      ports: Module.get_attribute(caller.module, :hw_endpoint_ports) || %{},
      nodes: [],
      outputs: [],
      input_names: %{},
      taps: [],
      # the ready: levels of sources the circuits read: [{name, domain}] (checked against the sources' outputs)
      ready_reads: [],
      pending: [],
      domains: %{},
      # a declared domain's clock endpoint (for cdc mode: :related: the package's related clocks)
      domain_clocks: %{},
      vars: %{},
      used: MapSet.new(),
      name: name
    }
  end

  defp write(ctx) do
    if dir = EHLS.out_dir(ctx.caller.module) do
      module = inspect(ctx.caller.module)
      key = EHLS.kernel_name(module, ctx.name)
      File.mkdir_p!(dir)

      File.write!(
        Path.join(dir, key <> ".wiring"),
        JSON.encode!(%{
          name: "#{module}.#{ctx.name}",
          merge_registers: EHLS.merge_registers?(),
          domains: ctx.domains,
          nodes: ctx.nodes,
          outputs: ctx.outputs,
          taps: ctx.taps
        })
      )
    end
  end

  defp unpipe({:|>, _, [left, right]}), do: Macro.pipe(left, right, 0)
  defp unpipe(other), do: other

  defp connect(source, target, options, ctx) do
    case is_atom(target) && ctx.ports[target] do
      %{source: spec, ports: [port]} ->
        source_connect(source, target, port, spec, options, ctx)

      _ ->
        if options != [], do: error(ctx, "output #{inspect(target)} takes no options (when: is for a package's source)")
        level_connect(source, target, ctx)
    end
  end

  # a package's source block (EHLS.Blocks endpoints/1): the events go into its FIFO, the pipeline that names the
  # block takes them (the SoC backend finds the tap by the package's name and the block's)
  defp source_connect(source, target, port, %{fields: fields} = spec, options, ctx) do
    ready = spec[:ready]

    predicate =
      case Keyword.keyword?(options) && Keyword.validate(options, [:when]) do
        {:ok, opts} -> Keyword.fetch(opts, :when)
        _ -> error(ctx, "output #{inspect(target)}: the only option is when: &predicate/1")
      end

    type = case Enum.map(fields, &List.to_tuple/1) do
      [one] -> one
      many -> {:tuple, many}
    end

    if Enum.any?(ctx.taps, &(&1.name == source_tap(port))),
      do: error(ctx, "the source #{inspect(target)} is already driven")

    {ref, given, ctx} = value(source, ctx)

    case {given, predicate} do
      # (an event cannot wait: it is gone the next cycle)
      {{:event, _}, _} when ready != nil ->
        error(ctx, "output #{inspect(target)}, a source that waits (ready: #{inspect(ready)}), takes a clocked signal with when:, held until it is taken, not an event")

      {{:event, _}, _} -> :ok
      {_, {:ok, _}} -> :ok
      _ -> error(ctx, "output #{inspect(target)}, a source block, takes an event (to_event), or a clocked signal with when: &predicate/1, got #{show(given)}")
    end

    # (in another domain than :sys: the source's FIFO crosses it)
    {tap, payload, ctx} = stream_tap(ref, given, predicate, ctx, false)

    unless flat_fields(payload) == flat_fields(type),
      do: error(ctx, "output #{inspect(target)} takes events of #{show(type)}, got #{show(payload)}")

    %{ctx | taps: ctx.taps ++ [Map.merge(tap, %{name: source_tap(port), source: ref})]}
  end

  defp flat_fields({:tuple, fields}), do: Enum.flat_map(fields, &flat_fields/1)
  defp flat_fields(scalar), do: [scalar]

  defp source_tap(%{provider: provider, name: name}), do: :"#{provider}.#{name}"

  defp level_connect(source, target, ctx) do
    {ref, type, ctx} = level(source, ctx)
    {ports, width, _} = ports(target, :out, ctx)

    # an output read in :sys (a package's register the CPU reads) takes a value of :sys, synchronized
    for name <- List.flatten([target]), ctx.ports[name][:clock] == :sys do
      cond do
        not in_domain?(ref, :sys, ctx) -> error(ctx, "output #{inspect(name)} is read in :sys; cross the value with cdc(:sys, ...)")
        not Enum.at(ctx.nodes, ref).synchronous -> error(ctx, "output #{inspect(name)} is read in :sys; synchronize the value with sync(:sys)")
        true -> :ok
      end
    end

    unless type == {width, false} or (match?({:tuple, _}, type) and packed_width(type, ctx) == width),
      do: error(ctx, "output #{inspect(target)} expects u#{width}, got #{show(type)}")

    # a tuple spread over a list with endpoints wider than a bit: its fields (or all its scalars) one endpoint
    # each, in order (single-bit pins take the packed bits, as a group does)
    with {:tuple, fields} <- type,
         [_ | _] <- target,
         widths = Enum.map(target, fn name -> elem(ports(name, :out, ctx), 1) end),
         true <- Enum.any?(widths, &(&1 > 1)) do
      unless Enum.map(fields, &packed_width(&1, ctx)) == widths or field_widths(type, ctx) == widths,
        do: error(ctx, "output #{inspect(target)} takes #{Enum.map_join(widths, ", ", &"u#{&1}")} in order, got #{show(type)}")
    end

    for name <- List.flatten([target]), is_atom(name), ctx.ports[name][:pad] != nil, not constant?(ref, ctx),
        do: pad_domain!(name, domain(ref, ctx), ctx)
    output = %{ports: ports, source: ref}

    # a wire (EHLS.Blocks endpoints/1) is read on its driver's clock, in the same cycle: what drives it is clocked
    # there; the wires it is from, in the same cycle, for gen_manifest's check of loops
    output =
      if Enum.any?(List.flatten([target]), &match?(%{inner: true}, ctx.ports[&1])) do
        node = Enum.at(ctx.nodes, ref)

        unless node.synchronous,
          do: error(ctx, "output #{inspect(target)} drives a wire: give it a clocked signal (to_clocked, a step's output)")

        # (each endpoint its bits of the value, in order: the wires each is from)
        {through, _} =
          Enum.map_reduce(ports, 0, fn %{name: name}, at ->
            {_, width, _} = ports(name, :out, ctx)
            {wires, _} = wires_through(ref, {at, at + width}, ctx, MapSet.new())
            {Enum.uniq(wires), at + width}
          end)

        # (a constant: read on any clock)
        if constant?(ref, ctx),
          do: Map.merge(output, %{constant: true, through: through}),
          else: Map.merge(output, %{domain: domain(ref, ctx), through: through})
      else
        output
      end

    %{ctx | outputs: ctx.outputs ++ [output]}
  end

  # the wires bits lo..hi-1 of a node's value come from in the same cycle: back through what has no register, by the bits
  # of tuples and the fields of a step with output: :comb its logic gives from its input
  defp wires_through(ref, {lo, hi} = bits, ctx, seen) do
    if MapSet.member?(seen, {ref, bits}) do
      {[], seen}
    else
      seen = MapSet.put(seen, {ref, bits})
      node = Enum.at(ctx.nodes, ref)
      whole = fn source -> {0, Enum.at(ctx.nodes, source).width} end

      op = if node.op == :clocked_transform and node[:output] == :comb, do: :comb_step, else: node.op

      case op do
        :input ->
          {wires, _} =
            # (by the endpoints the input names, each its width: a wire or a pad is one port of its own name)
            Enum.flat_map_reduce(ctx.input_names[ref], 0, fn name, at ->
              %{width: width} = endpoint = ctx.ports[name]
              {if(match?(%{inner: true}, endpoint) and at < hi and lo < at + width, do: [hd(endpoint.ports)], else: []), at + width}
            end)

          {wires, seen}

        :tuple ->
          {parts, _} =
            Enum.zip(node.sources, node.fields)
            |> Enum.map_reduce(0, fn {source, width}, at ->
              part = if at < hi and lo < at + width, do: [{source, {max(lo, at) - at, min(hi, at + width) - at}}], else: []
              {part, at + width}
            end)

          through(List.flatten(parts), ctx, seen)

        op when op in [:to_clocked, :to_value] ->
          through([{node.source, bits}], ctx, seen)

        :comb when is_map_key(node, :from_input) ->
          from_fields(node, bits, ctx, seen)

        op when op in [:to_event, :comb] ->
          through([{node.source, whole.(node.source)}], ctx, seen)

        :comb_step ->
          from_fields(node, bits, ctx, seen)

        _ ->
          {[], seen}
      end
    end
  end

  # (a function or step: the bits of its input the overlapped fields of its output come from)
  defp from_fields(node, {lo, hi}, ctx, seen) do
    starts = Enum.scan([0 | node.input_fields], &+/2)

    {fields, _} =
      Enum.zip(node.output_fields, node.from_input)
      |> Enum.flat_map_reduce(0, fn {width, from}, at -> {if(at < hi and lo < at + width, do: from, else: []), at + width} end)

    parts = for k <- Enum.uniq(fields), do: {node.source, {Enum.at(starts, k), Enum.at(starts, k) + Enum.at(node.input_fields, k)}}
    through(parts, ctx, seen)
  end

  # the input fields (by index) each output field of an emitted module comes from (EHLS.MLIR.lane_inputs, its arguments
  # the input's fields first): all of them if not known
  defp input_lanes(module, outputs, inputs) do
    case Process.delete({EHLS.MLIR, :lane_inputs, module}) do
      lanes when is_list(lanes) and length(lanes) >= outputs ->
        for lane <- Enum.take(lanes, outputs), do: lane |> Enum.filter(&(&1 < inputs)) |> Enum.sort()

      _ ->
        List.duplicate(Enum.to_list(0..(inputs - 1)//1), outputs)
    end
  end

  defp through(parts, ctx, seen) do
    Enum.reduce(parts, {[], seen}, fn {source, bits}, {acc, seen} ->
      {more, seen} = wires_through(source, bits, ctx, seen)
      {acc ++ more, seen}
    end)
  end

  defp value({:|>, _, _} = ast, ctx), do: value(unpipe(ast), ctx)

  # a sink of the package itself: an event, each value it takes (its type endpoints/1's)
  defp value({:input, meta, [name | options]}, %{ports: ports} = ctx) when is_map_key(ports, name) and is_map_key(:erlang.map_get(name, ports), :sink) do
    EHLS.Error.at(meta[:line], fn ->
      %{sink: type, ports: [%{provider: provider}] = ports} = ctx.ports[name]

      unless own?(provider, ctx),
        do: error(ctx, "#{inspect(name)} is a sink of its package: a pipeline ends in it (|> #{name}()); its own circuits take its values with input(#{inspect(name)})")

      case options do
        [] -> :ok
        [[clock: :sys]] -> :ok
        [[clock: clock]] -> error(ctx, "input #{inspect(name)} is an event in :sys; cross it to #{inspect(clock)} with cdc(#{inspect(clock)}, mode: :fifo, ...)")
        _ -> error(ctx, "input(#{inspect(name)}) takes only clock:")
      end

      type = sink_type(type)
      {ref, _, ctx} = add(ctx, %{op: :input, ports: ports, event: true, synchronous: true}, type)
      {ref, {:event, type}, put_in(ctx.input_names[ref], [name])}
    end)
  end

  defp value({:input, _, [names]}, ctx) do
    pad_read!(names, :sys, ctx)
    {ports, width, synchronous} = ports(names, :in, ctx)
    {ref, type, ctx} = add(ready_reads(names, :sys, ctx), %{op: :input, ports: ports, synchronous: synchronous}, {width, false})
    {ref, type, put_in(ctx.input_names[ref], List.flatten([names]))}
  end

  defp value({:input, meta, [names, [clock: clock]]}, ctx) do
    EHLS.Error.at(meta[:line], fn ->
      require_domain(clock, ctx)
      pad_read!(names, clock, ctx)
      {ports, width, synchronous} = ports(names, :in, ctx)

      # a port in :sys (e.g. a package's register) is not another domain's: cross it with cdc
      for name <- List.flatten([names]), clock != :sys, ctx.ports[name][:clock] == :sys,
          do: error(ctx, "input #{inspect(name)} is in :sys; cross it to #{inspect(clock)} with cdc")

      if clock == :sys and not synchronous,
        do: error(ctx, "input clock: :sys requires a port already synchronized to :sys; use sync(:sys)")
      {ref, type, ctx} =
        add(ready_reads(names, clock, ctx), %{op: :input, ports: ports, domain: clock, synchronous: true}, {width, false})

      {ref, type, put_in(ctx.input_names[ref], List.flatten([names]))}
    end)
  end

  defp value({:read, meta, [name, at]}, ctx) when is_atom(name),
    do: EHLS.Error.at(meta[:line], fn -> memory_read(name, at, ctx) end)

  defp value({:write, _, [name, _, _ | _]}, ctx) when is_atom(name),
    do: error(ctx, "write(#{inspect(name)}, ...) gives no value: a line of its own")

  defp value({:{}, meta, [_, _ | _] = members}, ctx),
    do: EHLS.Error.at(meta[:line], fn -> tuple_value(members, ctx) end)

  defp value({first, second}, ctx), do: tuple_value([first, second], ctx)

  defp value({:cdc, meta, [source, clock, options]}, ctx) do
    EHLS.Error.at(meta[:line], fn -> crossing(source, clock, options, ctx) end)
  end

  defp value({:transform, _, [source, reset, {:&, _, [{:/, _, [{name, _, scope}, 2]}]} | options]}, ctx)
       when is_atom(name) and is_atom(scope) do
    {ref, input, ctx} = value(source, ctx)
    input_fields = transform_input_fields(input, ctx)

    clock = Enum.at(ctx.nodes, ref)[:clock]
    unless clock, do: error(ctx, "clocked transform requires a clocked signal; use to_clocked for a synchronized value")

    EHLS.Placement.gone!(List.first(options), "transform(&#{name}/2)")
    no_reset_to_follow!(options, clock, "transform", ctx)
    {kept?, options} = transform_reset(options, ctx)
    # large tuples of the state in block RAM (EHLS.ClockedMemory): the step as the circuit sees it
    {reset, marks} = EHLS.Placement.marks(reset)
    {function, reset, memories} = clocked_memories(ctx.functions[name], marks, reset, kept? or not resets?(clock, ctx), name, ctx)

    case function do
      %{params: [{_, ^input}, {_, state}],
        ret: {:tuple, [output, state]}} = function ->
        module = circuit_name(ctx)
        state_reset = reset_value(reset, state, "initial state", ctx)
        {comb?, options} = transform_output(options, ctx)
        output_reset = initial(options, output, ctx)
        roms = tables_of(memories, name, ctx)
        {body, placed} = ctx.emit.(module, function, ctx.functions, roms)
        # a memory's write {we, addr, data} drives its write port (never a register): read whole, at its declared widths
        writes = memory_writes(memories, state)
        {stored, stored_reset} = state_registers(module, body, function, state, state_reset, ctx, Map.keys(writes.leaves))

        # (output: :comb: the input fields each output field comes from in the same cycle, by the step's logic)
        from_input = input_lanes(module, length(field_widths(output, ctx)), length(input_fields))

        node = %{
          op: :clocked_transform,
          source: ref,
          clock: clock,
          module: module,
          from_input: from_input,
          initial: output_reset,
          state_width: Enum.sum(stored),
          state_fields: stored,
          output_fields: field_widths(output, ctx),
          input_fields: input_fields,
          state_initial: stored_reset
        }

        leaves = EHLS.Range.leaves(state)

        node =
          if placed == [],
            do: node,
            else: Map.put(node, :roms, Enum.map(placed, &rom_node(&1, leaves, stored, writes, memories, ctx)))

        node = if comb?, do: Map.put(node, :output, :comb), else: node
        add(ctx, if(kept?, do: Map.put(node, :reset, false), else: node), output)

      _ ->
        if (Module.get_attribute(ctx.caller.module, :hw_outputs) || %{})[name] == :list do
          error(ctx, "clocked transform(init, &#{name}/2): #{name} gives an output each clock, so every end of it is {[y], next}, a list of one, and its @spec " <>
                       "#{name}(...) :: {[t], state}; not {[], next}: whether there is a value is a part of it, {[{valid, y}], next}")
        else
          error(ctx, "clocked transform expects a typed #{name}/2 step returning {[output], next_state}")
        end
    end
  end

  defp value({:transform, _, [_, _, _ | _]}, ctx),
    do: error(ctx, "clocked transform expects an initial state, a local &step/2, and optional initial: output")

  defp value({:to_value, _, [source]}, %{functions: functions, instances: instances} = ctx)
       when not is_map_key(functions, :to_value) and not is_map_key(instances, :to_value) do
    {ref, type, ctx} = level(source, ctx)

    unless Enum.at(ctx.nodes, ref)[:clock],
      do: error(ctx, "to_value() requires a clocked signal")

    add(ctx, %{op: :to_value, source: ref}, type)
  end

  defp value({:to_clocked, meta, [source, clock | args]}, ctx) do
    EHLS.Error.at(meta[:line], fn ->
      require_domain(clock, ctx)

      case args do
        [options] when is_list(options) ->
          if Keyword.keyword?(options) and Keyword.has_key?(options, :type) do
            if clock != :sys, do: error(ctx, "stream to_clocked uses :sys; cross with cdc")
            stream_hold(source, options, meta, :clocked, ctx)
          else
            clock_value_or_event(source, clock, args, ctx)
          end

        [] ->
          clock_value_or_event(source, clock, args, ctx)

        _ ->
          error(ctx, "to_clocked expects a domain and an options keyword list")
      end
    end)
  end

  defp value({:to_event, meta, [source, options]}, ctx) do
    EHLS.Error.at(meta[:line], fn ->
      if is_list(options) and Keyword.keyword?(options) and options[:on] == :accept do
        stream_hold(source, Keyword.delete(options, :on), meta, :event, ctx)
      else
        change_event(source, options, ctx)
      end
    end)
  end

  defp value({:to_value, meta, [source, options]}, ctx) when is_list(options) do
    if Keyword.keyword?(options) and Keyword.has_key?(options, :type) do
      EHLS.Error.at(meta[:line], fn -> stream_hold(source, options, meta, :value, ctx) end)
    else
      sampled_or_event_value(source, options, meta, ctx)
    end
  end

  defp value({:to_value, meta, [source, options]}, ctx),
    do: sampled_or_event_value(source, options, meta, ctx)

  defp value({:sync, _, [source, :sys]}, ctx) do
    {ref, type, ctx} = level(source, ctx)
    if type != {1, false}, do: error(ctx, "sync(:sys) requires a single-bit level")
    if not in_domain?(ref, :sys, ctx), do: error(ctx, "use cdc(:sys, mode: :bit) to cross a named domain")
    add(ctx, %{op: :sync, source: ref, clock: :sys, synchronous: true}, type)
  end

  defp value({:reg, meta, [source, clock | options]}, ctx) do
    EHLS.Error.at(meta[:line], fn ->
      require_domain(clock, ctx)
      {ref, type, ctx} = level(source, ctx)
      if not in_domain?(ref, clock, ctx), do: error(ctx, "reg cannot cross clock domains; use cdc")
      no_reset_to_follow!(options, clock, "reg", ctx)
      {reset?, options} = reg_reset(options, ctx)

      # (in a domain without a reset there is no reset to wait for: reset: false is what every register there is)
      if not reset? and resets?(clock, ctx) and Enum.at(ctx.nodes, ref)[:clock],
        do: error(ctx, "reg reset: false takes a value; a clocked signal is available again only after reset")
      node = %{op: :reg, source: ref, initial: initial(options, type, ctx)}
      # (a constant's register is in the domain named)
      node = if constant?(ref, ctx) and clock != :sys, do: Map.put(node, :domain, clock), else: node
      add(ctx, if(reset?, do: node, else: Map.put(node, :reset, false)), type)
    end)
  end

  # an integer constant as a level, with its type: 7500 :: u16, {0, 0} :: {u1, u7} (a module attribute too). A
  # constant (this, a function of constants, a tuple of them) is in every domain: in_domain?/3
  defp value({:"::", meta, [literal, type_ast]}, ctx) do
    EHLS.Error.at(meta[:line], fn ->
      type =
        constant_type(type_ast) ||
          error(ctx, "#{Macro.to_string(type_ast)}: a constant's type is u1..u64 or s1..s64, or a tuple of them")

      bits = reset_value(literal, type, "the constant #{Macro.to_string(literal)}", ctx)
      add(ctx, %{op: :const, value: bits, synchronous: true, constant: true}, type)
    end)
  end

  # a domain's reset as a level of that domain (1 while it is in reset), for a step that keeps part of its state
  # through the reset (reset: false) and clears the rest itself
  defp value({:reset, meta, [clock]}, ctx) when is_atom(clock) do
    EHLS.Error.at(meta[:line], fn ->
      require_domain(clock, ctx)
      unless resets?(clock, ctx), do: error(ctx, "reset(#{inspect(clock)}): the domain has no reset")
      node = if clock == :sys, do: %{op: :reset}, else: %{op: :reset, domain: clock}
      add(ctx, Map.put(node, :synchronous, true), {1, false})
    end)
  end

  defp value({:sample, _, [{:ticks, _, [rate]}, source | options]}, ctx),
    do: sampled_value(level(source, ctx), rate, options)

  defp value({name, _, [source]}, ctx) when is_atom(name) do
    {ref, type, ctx} = level(source, ctx)

    {f, ctx} =
      case ctx.instances do
        %{^name => {args, [], body}} ->
          if MapSet.member?(ctx.used, name),
            do: error(ctx, "named level instance #{name} is already connected")

          lvl = ctx.describe.(name, args, body)

          case lvl do
            %{args: [{arg, arg_type, _, _}], ret: ret} ->
              {EHLS.Inline.describe([{arg, arg_type}], ret, lvl.body),
               %{ctx | used: MapSet.put(ctx.used, name)}}

            _ ->
              error(ctx, "#{name}/1 must take one scalar level")
          end

        _ ->
          {ctx.functions[name] ||
             error(ctx, "#{name}/1 is not a combinational function or a pure level instance"),
           ctx}
      end

    case f do
      %{params: [{_, ^type}], ret: ret} ->
        module = circuit_name(ctx)
        ctx.emit.(module, f, ctx.functions, [])
        inputs = field_widths(type, ctx)
        outputs = field_widths(ret, ctx)

        node = %{op: :comb, module: module, source: ref, input_fields: inputs, output_fields: outputs,
                 from_input: input_lanes(module, length(outputs), length(inputs))}
        add(ctx, node, ret)

      %{params: [{_, expected}]} ->
        error(
          ctx,
          "#{name}/1 expects #{show(expected)}, got #{show(type)}"
        )

      _ ->
        error(ctx, "#{name}/1 must take and return one value")
    end
  end

  defp value({name, _, scope}, ctx) when is_atom(name) and is_atom(scope) do
    {ref, type} = ctx.vars[name] || error(ctx, "unknown level #{name}")
    {ref, type, ctx}
  end

  defp value(ast, ctx), do: error(ctx, "cannot use #{Macro.to_string(ast)} as a level")

  # a table in block RAM, for the backend: the state's field its address, its words (two's complement), and the
  # width of its address (the field's low bits, as the table's index wraps). The step reads the field's register
  # zero-extended to its declared type: a signed field kept whole is then sign-extended to the address, as on the CPU
  # (-1 reads the last entry of a power of two); one narrowed (EHLS.Range) holds no sign to extend.
  defp rom_node(%{table: t, type: {width, _}, field: field, values: values}, declared, stored, writes, memories, ctx) do
    {w, signed} = Enum.at(declared, field)
    memory = Enum.find(memories, &(&1.attr == t))
    label = if memory, do: memory.name, else: t

    # a memory's read index never past its tuple (in registers such a read is no word of it; on the CPU it raises)
    if memory && (signed or w > memory.address_width),
      do: error(ctx, "#{label} in block RAM is read at a field of type #{if signed, do: "s", else: "u"}#{w}: " <>
                     "an index of a memory is unsigned, at most #{memory.address_width} bits for its #{memory.depth} words")

    node =
      %{name: "#{inspect(ctx.caller.module)}.#{ctx.name}.#{label}", field: field, width: width,
        depth: length(values), address_width: EHLS.Table.address_width(length(values)),
        sign_extend: signed and Enum.at(stored, field) == w,
        init: Enum.map(values, &EHLS.unsigned(&1, width))}

    # a memory: written from the step's next state, at its leaves {we, addr, data}
    if memory, do: Map.put(node, :write, writes.at[memory.name]), else: node
  end

  defp clocked_memories(nil, _marks, reset, _kept?, _name, _ctx), do: {nil, reset, []}

  defp clocked_memories(function, marks, reset, kept?, name, ctx) do
    # (as the circuit is made: is each read at a field of the state?)
    check = fn function, memories -> ctx.emit.(nil, function, ctx.functions, Map.put(tables_of(memories, name, ctx), :check, true)) end

    with %{params: [_, _]} <- function do
      EHLS.ClockedMemory.place(function, reset, marks, %{kept: kept?, module: ctx.caller.module, who: "transform(&#{name}/2)", check: check})
    else
      _ -> {function, reset, []}
    end
  rescue
    e in ArgumentError -> error(ctx, Exception.message(e))
  end

  # what a clocked step reads from block RAM: its memories, and the tables it is found to read so (auto; EHLS.Compiler)
  defp tables_of(memories, name, ctx) do
    %{tables: Enum.map(memories, & &1.attr), who: "definstance #{ctx.name}: transform(&#{name}/2)",
      known: Map.new(memories, &{&1.attr, %{values: &1.init, type: &1.type, name: &1.name}})}
  end

  # each memory's write {we, addr, data}: the leaf of its we among the state's scalars; leaves: those three
  defp memory_writes(memories, {:tuple, parts}) do
    at =
      Map.new(memories, fn %{name: m, part: k} ->
        before = parts |> Enum.take(k) |> Enum.map(&length(EHLS.Range.leaves(&1))) |> Enum.sum()
        {m, %{field: before}}
      end)

    leaves = for {_, %{field: f}} <- at, k <- f..(f + 2), into: %{}, do: {k, true}
    %{at: at, leaves: leaves}
  end

  defp memory_writes([], _state), do: %{at: %{}, leaves: %{}}

  defp clock_value_or_event(source, clock, options, ctx) do
    case value(source, ctx) do
      {ref, {:event, type}, ctx} ->
        if not in_domain?(ref, clock, ctx), do: error(ctx, "to_clocked cannot cross clock domains; use cdc")
        result = {:tuple, [{1, false}, type]}
        node = %{op: :clock_event, source: ref, clock: clock, initial: initial(options, type, ctx)}
        add(ctx, node, result)

      {ref, type, ctx} when options in [[], [[]]] ->
        node = Enum.at(ctx.nodes, ref)

        unless node.synchronous and in_domain?(ref, clock, ctx),
          do: error(ctx, "to_clocked requires a synchronized value in that domain; use sync or cdc")

        cond do
          node[:clock] == clock -> {ref, type, ctx}
          # (a constant, clocked in the domain named)
          constant?(ref, ctx) and clock != :sys -> add(ctx, %{op: :to_clocked, source: ref, clock: clock, domain: clock}, type)
          true -> add(ctx, %{op: :to_clocked, source: ref, clock: clock}, type)
        end

      _ ->
        error(ctx, "to_clocked takes no options for synchronized values; a stream requires type:")
    end
  end

  # {a, b, ...}: values of one domain side by side, the first field in the least-significant bits; clocked
  # when every field is clocked, available when every field is
  defp tuple_value(members, ctx) do
    {fields, ctx} =
      Enum.map_reduce(members, ctx, fn member, ctx ->
        {ref, type, ctx} = level(member, ctx)
        {{ref, type}, ctx}
      end)

    nodes = Enum.map(fields, fn {ref, _} -> Enum.at(ctx.nodes, ref) end)
    # (a constant is in every domain, and no clocked signal: the other fields decide both; a tuple of constants is one)
    signals = for {{ref, _}, node} <- Enum.zip(fields, nodes), node[:constant] != true, do: {ref, node}

    domain =
      case Enum.uniq(Enum.map(signals, fn {ref, _} -> domain(ref, ctx) end)) do
        [] -> :sys
        [domain] -> domain
        _ -> error(ctx, "the fields of a tuple must be in one clock domain; cross with cdc")
      end

    node = %{op: :tuple, sources: Enum.map(fields, &elem(&1, 0)),
             fields: Enum.map(fields, fn {_, type} -> packed_width(type, ctx) end),
             synchronous: Enum.all?(nodes, & &1.synchronous)}
    node = if domain == :sys, do: node, else: Map.put(node, :domain, domain)
    node = if signals == [], do: Map.put(node, :constant, true), else: node

    node =
      case Enum.uniq(Enum.map(signals, fn {_, n} -> n[:clock] end)) do
        [clock] when clock != nil -> Map.put(node, :clock, clock)
        _ -> node
      end

    add(ctx, node, {:tuple, Enum.map(fields, &elem(&1, 1))})
  end

  defp change_event(source, options, ctx) do
    edge =
      case options do
        [on: edge] when edge in [:change, :rising, :falling] -> edge
        _ -> error(ctx, "to_event expects on: :change, :rising, or :falling")
      end

    {ref, type, ctx} = level(source, ctx)

    unless Enum.at(ctx.nodes, ref).synchronous,
      do: error(ctx, "to_event requires a synchronized value")

    if edge != :change and type != {1, false},
      do: error(ctx, "rising and falling events require a u1 value")

    {event, _, ctx} = add(ctx, %{op: :to_event, source: ref, edge: edge}, type)
    {event, {:event, type}, ctx}
  end

  # reset: false, a register outside its domain's reset: it keeps capturing through reset, initial: only its value
  # at power-on (pad registers)
  defp reg_reset([opts], ctx) when is_list(opts) do
    unless Keyword.keyword?(opts), do: error(ctx, "reg options must be a keyword list")

    case Keyword.pop(opts, :reset, true) do
      {reset, rest} when is_boolean(reset) -> {reset, [rest]}
      {other, _} -> error(ctx, "reg reset: is true or false, got #{inspect(other)}")
    end
  end

  defp reg_reset(options, _ctx), do: {true, options}

  # output: :comb (the output from the current input and state, only the state registered) or :reg (the default)
  defp transform_output([opts], ctx) when is_list(opts) do
    unless Keyword.keyword?(opts), do: error(ctx, "transform options must be a keyword list")

    case Keyword.pop(opts, :output, :reg) do
      {:reg, rest} -> {false, [rest]}
      {:comb, rest} -> {true, [rest]}
      {other, _} -> error(ctx, "transform output: is :reg or :comb, got #{inspect(other)}")
    end
  end

  defp transform_output(options, _ctx), do: {false, options}

  # reset: false, the state outside the domain's reset (its initial value at power-on only)
  defp transform_reset([opts], ctx) when is_list(opts) do
    case Keyword.pop(opts, :reset, true) do
      {true, rest} -> {false, [rest]}
      {false, rest} -> {true, [rest]}
      {other, _} -> error(ctx, "transform reset: is true or false, got #{inspect(other)}")
    end
  end

  defp transform_reset(options, _ctx), do: {false, options}

  defp transform_input_fields({:event, _}, ctx), do: error(ctx, @event_value_error)
  defp transform_input_fields(type, ctx), do: field_widths(type, ctx)

  defp field_widths({width, signed}, _ctx) when width in 1..64 and is_boolean(signed), do: [width]

  defp field_widths({:tuple, [_ | _] = fields}, ctx),
    do: Enum.flat_map(fields, &field_widths(&1, ctx))

  defp field_widths(type, ctx),
    do: error(ctx, "expected a scalar or nonempty tuple of scalar fields, got #{inspect(type)}")

  defp packed_width(type, ctx), do: Enum.sum(field_widths(type, ctx))

  defp stream_hold(source, options, meta, mode, ctx) do
    keys = if mode == :event, do: [:type], else: [:type, :initial]

    with true <- is_list(options) and Keyword.keyword?(options),
         {:ok, opts} <- Keyword.validate(options, keys),
         {:ok, type} <- stream_type(opts[:type]) do
      {stream, ctx} = stream_bridges(source, ctx)

      if stream == source and level_expression?(source, ctx),
        do: error(ctx, "this conversion requires a stream source")

      name = :"#{inspect(ctx.caller.module)}.#{ctx.name}.hold.#{length(ctx.nodes)}"
      reset = initial([Keyword.delete(opts, :type)], type, ctx)
      metadata = Keyword.put(meta, :ehls_in, type)
      sink = {:|>, meta, [stream, {:hw__stream_hold, metadata, [name]}]}
      ctx = %{ctx | pending: ctx.pending ++ [sink]}
      node = %{op: :stream_hold, name: name, initial: reset, synchronous: true}
      node = if match?({:tuple, _}, type), do: Map.put(node, :fields, field_widths(type, ctx)), else: node
      node = if mode == :value, do: node, else: Map.put(node, :mode, mode)

      {ref, _, ctx} =
        add(ctx, if(mode == :clocked, do: Map.put(node, :clock, :sys), else: node), type)

      result =
        case mode do
          :value -> type
          :event -> {:event, type}
          :clocked -> {:tuple, [{1, false}, type]}
        end

      {ref, result, ctx}
    else
      {:error, _} when mode == :event ->
        error(ctx, "to_event(on: :accept) accepts only the type: option")

      _ ->
        error(ctx, "stream conversion requires type: for a scalar of up to 32 bits or a tuple of those fields")
    end
  end

  defp constant_type({name, _, scope}) when is_atom(name) and is_atom(scope) do
    with [_, sign, digits] <- Regex.run(~r/^([us])([1-9][0-9]?)$/, Atom.to_string(name)),
         width when width in 1..64 <- String.to_integer(digits) do
      {width, sign == "s"}
    else
      _ -> nil
    end
  end

  defp constant_type({:{}, _, [_ | _] = types}), do: constant_tuple_type(types)
  defp constant_type({a, b}), do: constant_tuple_type([a, b])
  defp constant_type(_), do: nil

  defp constant_tuple_type(types) do
    fields = Enum.map(types, &constant_type/1)
    if Enum.all?(fields), do: {:tuple, fields}
  end

  defp stream_type(type) when is_atom(type) do
    with [_, sign, digits] <- Regex.run(~r/^([us])([1-9][0-9]?)$/, Atom.to_string(type)),
         width when width in 1..32 <- String.to_integer(digits) do
      {:ok, {width, sign == "s"}}
    else
      _ -> :error
    end
  end

  defp stream_type({:{}, _, types}), do: stream_tuple_type(types)
  defp stream_type({a, b}), do: stream_tuple_type([a, b])
  defp stream_type(_), do: :error

  defp stream_tuple_type([_ | _] = types) do
    fields = Enum.map(types, &stream_type/1)

    if Enum.all?(fields, &match?({:ok, _}, &1)),
      do: {:ok, {:tuple, Enum.map(fields, &elem(&1, 1))}},
      else: :error
  end

  defp stream_tuple_type([]), do: :error

  defp sampled_or_event_value(source, options, meta, ctx) do
    EHLS.Error.at(meta[:line], fn ->
      with true <- Keyword.keyword?(options),
           {:ok, options} <- Keyword.validate(options, [:on, :initial]) do
        case Keyword.fetch(options, :on) do
          {:ok, {:ticks, _, [rate]}} ->
            reset = Keyword.delete(options, :on)
            input =
              level(source, ctx, "to_value with on: ticks(rate) requires a value; hold the event with to_value(initial: ...) first")

            {ref, type, ctx} = sampled_value(input, rate, [reset])
            add(ctx, %{op: :to_value, source: ref}, type)

          :error ->
            # Resolve the source type first so invalid upstream wiring keeps its diagnostic.
            case value(source, ctx) do
              {ref, {:event, type}, ctx} ->
                add(ctx, %{op: :event_hold, source: ref, initial: initial([options], type, ctx)}, type)

              _ when options != [] ->
                error(ctx, "initial: requires on: ticks(rate) or an event; use to_value() for a direct read")

              _ ->
                error(ctx, "use to_value() for a direct read or pass on: ticks(rate)")
            end

          _ ->
            error(ctx, "to_value expects on: ticks(rate)")
        end
      else
        _ -> error(ctx, "to_value accepts only on: and initial:")
      end
    end)
  end

  defp level(source, ctx) do
    level(source, ctx, @event_value_error)
  end

  defp level(source, ctx, event_error) do
    case value(source, ctx) do
      {ref, {:event, _}, after_source} ->
        case Enum.at(after_source.nodes, ref) do
          %{op: :input} ->
            name = hd(after_source.input_names[ref])
            error(ctx, "#{inspect(name)} is a sink, an event each time a value arrives: input(#{inspect(name)}) |> to_value(initial: ...) holds the last " <>
                         "as a value, to_clocked(:sys, initial: ...) gives {valid, value}")

          _ ->
            error(ctx, event_error)
        end

      result ->
        result
    end
  end

  defp sampled_value({ref, type, ctx}, rate, options) do
    rate = constant(rate, ctx)

    unless is_integer(rate) and rate > 0,
      do: error(ctx, "ticks expects a positive integer rate")

    if not in_domain?(ref, :sys, ctx), do: error(ctx, "system ticks require a :sys input; use cdc")

    add(ctx, %{op: :sample, source: ref, rate: rate, initial: initial(options, type, ctx)}, type)
  end

  defp circuit_name(ctx),
    do: EHLS.kernel_name(inspect(ctx.caller.module), :"#{ctx.name}__wire_#{length(ctx.nodes)}")

  defp initial(options, type, ctx) do
    options =
      case options do
        [] -> []
        [opts] when is_list(opts) -> Keyword.validate!(opts, [:initial])
        _ -> error(ctx, "expected initial: integer")
      end

    case Keyword.fetch(options, :initial) do
      {:ok, value} -> reset_value(value, type, "initial", ctx)
      :error -> 0
    end
  end

  # The widths of the state's registers, field by field, and their packed reset: each field as wide as the values the
  # step can store in it, or the bits of it that are read (EHLS.Range). The step's circuit keeps the declared types;
  # it reads a field zero-extended and the register keeps the low bits of the next value. <module>.state.log says
  # why. EHLS_NARROW_STATE=0 keeps the declared widths (to compare).
  defp state_registers(module, body, function, state, packed, ctx, full) do
    declared = field_widths(state, ctx)
    leaves = EHLS.Range.leaves(state)

    {values, _} =
      Enum.map_reduce(leaves, packed, fn {w, s}, rest ->
        bits = Bitwise.band(rest, Bitwise.bsl(1, w) - 1)
        {if(s, do: EHLS.signed(bits, w), else: bits), Bitwise.bsr(rest, w)}
      end)

    report =
      cond do
        body == nil -> nil
        System.get_env("EHLS_NARROW_STATE") in ["0", "false"] -> {:kept, "EHLS_NARROW_STATE=0"}
        true ->
          %{params: [input, {state_var, _}], ret: {:tuple, [output, _]}} = function
          EHLS.Range.state(body, [input, {state_var, state}], output, values, full) |> elem(1)
      end

    widths = if is_list(report), do: Enum.map(report, & &1.width), else: declared

    if report do
      dir = EHLS.out_dir(ctx.caller.module)
      File.write!(Path.join(dir, module <> ".state.log"), state_log(report, leaves))
    end

    {reset, _} =
      Enum.zip(values, widths)
      |> Enum.reduce({0, 0}, fn {v, w}, {acc, at} -> {acc + Bitwise.bsl(EHLS.unsigned(v, w), at), at + w} end)

    {widths, reset}
  end

  defp state_log({:kept, why}, leaves),
    do: "declared widths kept (#{why}): #{Enum.map_join(leaves, ", ", &show/1)}\n"

  defp state_log(report, _leaves) do
    report
    |> Enum.with_index()
    |> Enum.map_join(fn {r, i} ->
      range = case r.range do {lo, hi} -> "#{lo}..#{hi}"; _ -> "-" end
      "field #{i}: #{show(r.declared)} -> #{r.width} bits (values #{range}, low bits read #{r.observed})\n"
    end)
  end

  defp reset_value(value, {:tuple, fields} = type, label, ctx) do
    case constant(value, ctx) do
      0 -> 0
      {{:., _, [{:__aliases__, _, [:Tuple]}, :duplicate]}, _, [v, n]} when is_integer(n) -> pack_reset(List.duplicate(v, n), fields, type, label, ctx)
      {:{}, _, members} -> pack_reset(members, fields, type, label, ctx)
      tuple when is_tuple(tuple) -> pack_reset(Tuple.to_list(tuple), fields, type, label, ctx)
      _ -> error(ctx, "#{label} must match #{show(type)}")
    end
  end

  defp reset_value(value, {width, signed}, label, ctx) do
    n = constant(value, ctx)

    range =
      if signed,
        do: -Bitwise.bsl(1, width - 1)..(Bitwise.bsl(1, width - 1) - 1),
        else: 0..(Bitwise.bsl(1, width) - 1)

    unless is_integer(n) and n in range,
      do: error(ctx, "#{label} must fit in #{show({width, signed})}")

    EHLS.unsigned(n, width)
  end

  defp pack_reset(values, fields, type, label, ctx) do
    unless length(values) == length(fields),
      do: error(ctx, "#{label} must match #{show(type)}")

    {packed, _} =
      Enum.zip(values, fields)
      |> Enum.reduce({0, 0}, fn {member, field}, {packed, offset} ->
        bits = reset_value(member, field, label, ctx)
        {packed + Bitwise.bsl(bits, offset), offset + packed_width(field, ctx)}
      end)

    packed
  end

  defp constant({:-, _, [value]} = ast, ctx) do
    case constant(value, ctx) do
      n when is_integer(n) -> -n
      _ -> ast
    end
  end
  defp constant({:@, _, [{name, _, _}]}, ctx), do: Module.get_attribute(ctx.caller.module, name)
  defp constant(value, _ctx), do: value

  defp declare_domain(name, options, ctx) do
    if is_list(options) and Keyword.keyword?(options) do
      for {key, ports} <- options, key in [:clock, :reset], port <- List.flatten([ports]), is_atom(port),
          match?(%{ready: _}, ctx.ports[port]),
          do: error(ctx, "#{inspect(port)} is the ready: of a source, a level of its FIFO; not a #{key}")

      for {key, ports} <- options, key in [:clock, :reset], port <- List.flatten([ports]), is_atom(port),
          match?(%{sink: _}, ctx.ports[port]),
          do: error(ctx, "#{inspect(port)} is a sink, events, no level; not a #{key}" <>
                           if(key == :reset, do: " (a level of the application's is a port, {:port, :out, 1})", else: ""))

      for {key, ports} <- options, key in [:clock, :reset], port <- List.flatten([ports]), is_atom(port),
          match?(%{inner: true}, ctx.ports[port]),
          do: error(ctx, "#{inspect(port)} is a wire of its package, a level in its circuits' cycle; not a #{key}")

      for {key, ports} <- options, key in [:clock, :reset], port <- List.flatten([ports]), is_atom(port),
          pad = ctx.ports[port][:pad], pad != nil, (key == :clock) != (pad == :clock) do
        if key == :clock,
          do: error(ctx, "#{inspect(port)} is no clock pin of its package: declare it {:clock, pin, period_ns}"),
          else: error(ctx, "#{inspect(port)} is a clock pin of its package; not a reset")
      end
    end

    with true <- is_atom(name) and name not in [nil, false, true] and Regex.match?(~r/^[a-z][a-z0-9_]*$/, Atom.to_string(name)),
         false <- name == :sys or Map.has_key?(ctx.domains, name),
         true <- is_list(options) and Keyword.keyword?(options),
         {:ok, opts} <- Keyword.validate(options, [:clock, :reset]),
         {:ok, clock} <- Keyword.fetch(opts, :clock),
         {[clock_port], 1, _} <- ports(clock, :in, ctx),
         {:ok, domain} <- domain_reset(%{clock: clock_port}, Keyword.fetch(opts, :reset), ctx) do
      # (a register's written: event is one cycle after a write, no level to hold a domain in reset)
      for reset <- List.flatten([opts[:reset]]), is_atom(reset), ctx.ports[reset][:event] == true,
          do: error(ctx, "#{inspect(reset)} is a register's written: event, a pulse: reset a clock_domain with a level (the register)")

      # (a package's pin with timing as the reset: on the clock of its timing; the endpoint named, not its port's name)
      with [reset] when is_atom(reset) and reset != nil <- List.flatten([opts[:reset]]),
           %{clock: timed} <- ctx.ports[reset][:timing] || %{},
           true <- timing_clock(reset, ctx) != Map.take(clock_port, [:provider, :name]),
           do: error(ctx, "#{inspect(reset)} has timing against #{inspect(timed)}: it resets a clock_domain of #{inspect(timed)} only")

      ctx = put_in(ctx.domains[name], domain)
      # (the endpoint's name, as the ports are keyed: clock: :c or clock: [:c])
      put_in(ctx.domain_clocks[name], List.first(List.flatten([clock])))
    else
      _ -> error(ctx, "declare a unique clock_domain with a single-bit clock: input and, if it has one, a single-bit reset: input")
    end
  end

  # no reset: (a domain without one): its registers hold their power-on values only, its steps' state as reset: false
  defp domain_reset(domain, :error, _ctx), do: {:ok, domain}

  # a reset synchronous to the domain (an input it reads as it comes), or a level of :sys (a register the CPU writes,
  # the application's port): that one the backend synchronizes, with the SoC's reset, asserted at once and
  # released on the domain's clock (reset_sys), so it reaches the domain while its clock is stopped
  defp domain_reset(%{clock: clock_port} = domain, {:ok, reset}, ctx) do
    case ports(reset, :in, ctx) do
      {[^clock_port], 1, _} -> :error
      {[reset_port], 1, true} -> {:ok, Map.merge(domain, %{reset: reset_port, reset_sys: true})}
      {[reset_port], 1, false} -> {:ok, Map.put(domain, :reset, reset_port)}
      _ -> :error
    end
  end

  defp require_domain(:sys, _ctx), do: :ok

  defp require_domain(clock, ctx) do
    unless Map.has_key?(ctx.domains, clock), do: error(ctx, "unknown clock domain #{inspect(clock)}")
  end

  defp domain(ref, ctx), do: Map.get(Enum.at(ctx.nodes, ref), :domain, :sys)

  # a constant never changes: it is in every domain, and needs no crossing
  defp constant?(ref, ctx), do: Enum.at(ctx.nodes, ref)[:constant] == true
  defp in_domain?(ref, clock, ctx), do: constant?(ref, ctx) or domain(ref, ctx) == clock

  # a queue's two sides are reset together when either domain is (reset: true, the backend's synchronizers), or never:
  # a domain without a reset has no reset to give the other side, nor to take from it
  defp same_resets!(origin, target, ctx) do
    if resets?(origin, ctx) != resets?(target, ctx),
      do: error(ctx, "cdc #{inspect(origin)} -> #{inspect(target)}: a crossing (mode: :snapshot or :fifo) needs both domains with a reset or both without")
  end

  # reset: true asks for a reset the domain does not have
  defp no_reset_to_follow!([opts], clock, what, ctx) when is_list(opts) do
    if Keyword.keyword?(opts) and true in Keyword.get_values(opts, :reset) and not resets?(clock, ctx),
      do: error(ctx, "#{what} reset: true, but clock domain #{inspect(clock)} has no reset")
  end

  defp no_reset_to_follow!(_options, _clock, _what, _ctx), do: :ok

  defp resets?(:sys, _ctx), do: true
  defp resets?(name, ctx), do: Map.has_key?(ctx.domains[name], :reset)

  defp crossing(source, target, options, ctx) do
    require_domain(target, ctx)
    {ref, type, ctx} = value(source, ctx)
    origin = domain(ref, ctx)
    node = Enum.at(ctx.nodes, ref)

    if constant?(ref, ctx), do: error(ctx, "cdc of a constant: it is in every domain, use it in #{inspect(target)} as it is")
    if origin == target, do: error(ctx, "cdc requires different source and destination domains")

    case {options, type} do
      {[mode: :bit], {1, false}} ->
        add(ctx, %{op: :cdc_bit, source: ref, domain: target, clock: target, synchronous: true}, type)

      {[mode: :related], {kind, _}} when kind != :event ->
        unless related?(origin, target, ctx),
          do: error(ctx, "cdc mode: :related needs two domains of related clocks (related: in the package's endpoints, {:clock, :module, period, related: c})")
        # (one register in the receiving domain: the clocks' edges coincide, the paths between them timed, through
        # any logic before it as within one domain)
        add(ctx, %{op: :cdc_related, source: ref, domain: target, from: origin, clock: target, synchronous: true}, type)

      {[mode: :snapshot], {kind, _}} when kind != :event ->
        unless node[:clock], do: error(ctx, "cdc snapshot requires a clocked source")
        same_resets!(origin, target, ctx)
        # (a handshake, the latest whole word: no queue)
        add(ctx, %{op: :cdc_snapshot, source: ref, domain: target, from: origin,
                   reset: resets?(target, ctx), clock: target, synchronous: true}, type)

      {opts, {:event, payload}} when is_list(opts) ->
        with true <- Keyword.keyword?(opts),
             {:ok, opts} <- Keyword.validate(opts, [:mode, :buffer, :overflow]),
             :fifo <- opts[:mode],
             :drop <- opts[:overflow],
             depth when is_integer(depth) and depth >= 2 <- constant(opts[:buffer], ctx),
             0 <- Bitwise.band(depth, depth - 1) do
          same_resets!(origin, target, ctx)
          {result, _, ctx} = add(ctx, %{op: :cdc_queue, source: ref, domain: target, from: origin, depth: depth,
                                       reset: resets?(target, ctx), event: true, synchronous: true}, payload)
          {result, type, ctx}
        else
          _ -> error(ctx, "cdc event FIFO requires mode: :fifo, a power-of-two buffer: >= 2, and overflow: :drop")
        end

      _ ->
        error(ctx, "cdc expects a u1 with mode: :bit, a clocked value with mode: :snapshot, a value with mode: :related, or an event FIFO")
    end
  end

  # two domains on related clocks, as the package declares them: one names the other (related: c), or both name the
  # same one (one PLL's outputs)
  defp related?(:sys, _target, _ctx), do: false
  defp related?(_origin, :sys, _ctx), do: false

  defp related?(origin, target, ctx) do
    {a, b} = {ctx.domain_clocks[origin], ctx.domain_clocks[target]}
    root = fn c -> ctx.ports[c][:related] || c end
    a != nil and b != nil and Map.has_key?(ctx.ports, a) and Map.has_key?(ctx.ports, b) and root.(a) == root.(b)
  end

  defp add(ctx, node, type) do
    node =
      node
      |> Map.put(:width, packed_width(type, ctx))
      |> Map.put_new_lazy(:synchronous, fn -> Enum.at(ctx.nodes, node.source).synchronous end)

    node =
      if node[:source] != nil and not Map.has_key?(node, :domain) do
        Map.merge(Map.take(Enum.at(ctx.nodes, node.source), [:domain]), node)
      else
        node
      end

    node =
      if node.op in [:comb, :reg],
        do: Map.merge(Map.take(Enum.at(ctx.nodes, node.source), [:clock]), node),
        else: node

    # (a function of a constant is a constant)
    node = if node.op == :comb and constant?(node.source, ctx), do: Map.put(node, :constant, true), else: node

    {length(ctx.nodes), type, %{ctx | nodes: ctx.nodes ++ [node]}}
  end

  # a package's pins with timing: are read and driven in the domain of that clock; a clock pin is no level
  defp pad_read!(names, domain, ctx) do
    for name <- List.flatten([names]), is_atom(name), pad = ctx.ports[name][:pad], pad != nil do
      if pad == :clock, do: error(ctx, "#{inspect(name)} is a clock pin of its package: clock_domain(..., clock: #{inspect(name)})")
      pad_domain!(name, domain, ctx)
    end
  end

  # the clock pin a pad's timing is against: the provider port, its package's (the same name in another provider is
  # another clock)
  defp timing_clock(name, ctx), do: ctx.ports[ctx.ports[name].timing.clock].ports |> hd() |> Map.take([:provider, :name])

  defp pad_domain!(name, domain, ctx) do
    with %{clock: clock} <- ctx.ports[name][:timing] || %{} do
      at = if domain == :sys, do: nil, else: Map.take(ctx.domains[domain][:clock], [:provider, :name])

      unless at == timing_clock(name, ctx),
        do: error(ctx, "#{inspect(name)} has timing against #{inspect(clock)}: use it in the clock_domain of #{inspect(clock)}")
    end
  end

  defp ports(name, direction, ctx) when is_atom(name) do
    case ctx.ports[name] do
      %{source: _} ->
        error(ctx, "#{inspect(name)} is a source of its package: output(#{inspect(name)}) alone, of an event or with when:")

      %{memory: _} ->
        error(ctx, "#{inspect(name)} is a memory of its package: its circuits read it with read(#{inspect(name)}, at) (one the CPU writes) or write it with " <>
                     "write(#{inspect(name)}, at, data, when: we)")

      # (an event, not a level: alone in an input, value/2)
      %{sink: _} ->
        error(ctx, "#{inspect(name)} is a sink of its package: a pipeline ends in it (|> #{name}()); its own circuits take its values, events, with " <>
                     "input(#{inspect(name)}) alone, then to_value(initial: ...) or to_clocked(:sys, initial: ...)")

      # a source's ready: (EHLS.Blocks endpoints/1): its own circuits read it, in the domain of the source's output
      %{ready: source, ports: [%{provider: provider}] = ports} ->
        unless direction == :in and own?(provider, ctx),
          do: error(ctx, "#{inspect(name)} is the ready: of the source #{inspect(source)}: its package's own circuits read it with input(#{inspect(name)})")

        {ports, 1, true}

      # a package's pins: its own circuits read and drive them (a bus: read its pins, drive its data; its enable)
      %{pad: pad, ports: [%{provider: provider}] = ports, width: width} ->
        unless own?(provider, ctx), do: error(ctx, "#{inspect(name)} are pins of its package, for its own circuits")

        cond do
          pad == :pads -> error(ctx, "#{inspect(name)} are pads of its package's Verilog modules (verilog/1), not of its circuits")
          pad == :bus and direction == :out -> {ports, width, true}
          pad == :bus -> {ports, width, false}
          pad == :enable and direction == :out -> {ports, 1, true}
          pad in [:in, :clock] and direction == :in -> {ports, width, false}
          pad == :out and direction == :out -> {ports, width, true}
          true -> error(ctx, "#{inspect(name)} are #{pad} pins of its package")
        end

      # a wire between a package's own circuits: one drives it, others read it, on the same clock (gen_manifest)
      %{inner: true, ports: [%{provider: provider}] = ports, width: width} ->
        unless own?(provider, ctx),
          do: error(ctx, "#{inspect(name)} is a wire of its package, between its own circuits")

        {ports, width, true}

      # a level between a package's own circuits and the others: the circuits see it the other way round
      %{wire: true, direction: mode, ports: [%{provider: provider}] = ports, width: width} ->
        seen = if own?(provider, ctx), do: %{in: :out, out: :in}[mode], else: mode

        unless direction == seen,
          do: error(ctx, "endpoint #{inspect(name)} is an #{seen} here (a port #{inspect(mode)} of its package, the other way round in its own circuits)")

        {ports, width, true}

      %{direction: ^direction, ports: ports, width: width} = port ->
        {ports, width, Map.get(port, :clock) == :sys}

      nil ->
        error(ctx, "unknown endpoint #{inspect(name)}")

      _ ->
        error(ctx, "endpoint #{inspect(name)} is not an #{direction}")
    end
  end

  defp ports(names, direction, ctx) when is_list(names) and names != [] do
    if direction == :out and length(names) != length(Enum.uniq(names)),
      do: error(ctx, "an output list may only drive an endpoint once")

    members = Enum.map(names, &ports(&1, direction, ctx))
    flat = Enum.flat_map(members, &elem(&1, 0))

    if direction == :out and length(flat) != length(Enum.uniq(flat)),
      do: error(ctx, "an output list may only drive an endpoint once")

    {flat, Enum.sum(Enum.map(members, &elem(&1, 1))), Enum.all?(members, &elem(&1, 2))}
  end

  defp ports(_, _, ctx), do: error(ctx, "expected a literal endpoint name or nonempty list")

  # the module being compiled is one of the circuits (circuits/0) of the package of this gateware
  defp own?(provider, ctx) do
    blocks = Module.get_attribute(ctx.caller.module, :hw_blocks) || []
    package = Enum.find(blocks, &(function_exported?(&1, :gateware, 0) and &1.gateware() == provider))
    package != nil and function_exported?(package, :circuits, 0) and ctx.caller.module in package.circuits()
  end
  defp show({:tuple, fields}), do: "{" <> Enum.map_join(fields, ", ", &show/1) <> "}"
  defp show({width, signed}) when is_integer(width), do: "#{if signed, do: "s", else: "u"}#{width}"
  defp show(type), do: inspect(type)
  defp error(ctx, message), do: raise(ArgumentError, "definstance #{ctx.name}: #{message}")
end
