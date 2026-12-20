# Changelog

## 0.3.0 (2026-12-21)

### Removed (breaking)

- Loop instances: `poll(...)`, `merge()`, `output(:r)` and `now_ms()` in a `definstance`, `EHLS.CpuLoop`, and their C
  (`hwnif:loop/5`, `hw_nif:loop/1`). A polling loop is a plain function; in a module placed `use EHLS, on: :nif` (or
  reached from one) it is C (#241).
- The build-wide slice: `mix ehls.compile --nif-slice-ms`, `config :elixir_hls, nif_slice_ms:`. A module placed as C
  declares its own (`use EHLS, on: :nif, slice_ms: n`); else 2 ms (#241).
- The runtime's `ehls_loop_io` / `ehls_loop_platform_io()` become `ehls_platform_clock` / `ehls_platform_clock()`, the
  cycle counter only (the slices' clock) (#241).

### Added

- Related clocks: a package's module clocks from one source, edges coinciding, an integer ratio of periods, declared
  `{:clock, :module, period, related: other}`, and between their domains `cdc(..., mode: :related)`, one register in
  the receiving domain, no synchronizer, as hand-written RTL crosses between clocks of one PLL (#237).
- `x <<< k` with `k` an unsigned value, not only a constant: bits appended at a counted position, a mask of `n` bits.
  Exact, as Elixir's: the result has `x`'s bits plus the largest amount `k`'s type allows, and over 64 bits the
  compile stops and says how far to narrow `k` (#257).
- `mix ehls.verilog --instance` writes an instance connected by its package's wires: the wires it reads or drives,
  and the module clocks of its `clock_domain`s, are its ports; a shared memory is a port only when the instance uses
  it (#258).

### Changed

- `mix ehls.new` (ehls_new 0.3.0) makes projects on atomvm_tang25k_hls `~> 0.3`.
- `mix ehls.compile --target cpu` writes every `defhls` (helpers too) as a callable in `cpu/calls/`: its MLIR with
  every argument a parameter and a description, or the reason it cannot be typed C (a list, a `u64`, a table that
  stays a table); `EHLS.NIF.call_source/3` makes its step function and `EHLS.NIF.check_calls/3` checks it against
  the Elixir function. For modules placed as C to call (#247).
- A `defhls` a module placed as C reaches runs as its typed C: the arguments' leaves out of the terms, the step
  function, the result built back; its Core is not lowered (about a twentieth of the code). The build checks each
  one used against its Elixir function, and the report counts them (`N functions as C (k typed)`) and says why a
  `defhls` stays term-level (#247).
- In a module placed as C, `:hw_kernels.reg(gateware, name)` is the register's number of the build: a constant for
  literal names (a name the build does not have stops the build at its line), a lookup in a table of the C for names
  in terms (`{no_register, Package, Name}` for one that is not). No call of `hw_kernels` and no cache in the
  application. The numbers come from the build's `hw/packages.json` (nothing changes without it); the C and
  `ehls_regs.h` carry the map's identifier, and the firmware build stops when they differ. The report counts them
  (`registers: n by number, m looked up in the C`) (#250).

## 0.2.1 (2026-12-19)

- `cdc(..., mode: :snapshot)` is a req/ack handshake on a held word instead of a 4-deep asynchronous FIFO:
  about a third of the registers, no read multiplexers; one word per round trip (#243).

## 0.2.0 (2026-12-13)

### Changed behaviour

- `>>>` by the value's width or more gives 0 (unsigned) or the sign (signed), as Elixir's, in the circuit and in the
  C (#70).
- A value wider than 64 bits stops the compile at its line, whatever makes it (#71).
- `mix ehls.run` without `--seconds` shows the console until Ctrl+C, not for 10 s (#84).

### FPGA wiring and clocks

- Circuits wired directly on the FPGA, without streams: typed levels in a `definstance` (#123), clocked value
  transforms on the system clock (#127), `to_value` (#129), level changes as FPGA events and events to values (#131),
  events buffered into streams with an explicit overflow (#132), clocked cycles selected into streams (#135), accepted
  stream elements as values, clocked pairs and events (#136, #137), tuples of values, `transform(..., output: :comb)`,
  registers with `reset: false` (#138, #149, #159). Concepts, section 3.
- Clock domains: `clock_domain(name, clock: c)` with or without a reset (#171), a domain's reset from a level of
  `:sys` (#179), `reset(:dev)` as a level (#184); `cdc` between domains, checked across clock ratios (#138, #173), its
  queues reset on both sides when either side resets (#180).
- An integer constant as a level, `7500 :: u16`, in every domain (#186).
- Tables in wiring circuits, and in block RAM with `rom:` (#151); `EHLS.Data.read!/2` reads a table from a file.
- A clocked step's state tuple in block RAM with `memory:` (#162).
- An FPGA-only SPI transmitter as an example (`examples/clocked_spi.ex`, #130).

### Block packages written in elixir-hls

- `circuits/0` and `endpoints/1`: a package's own circuits (#157), stream sinks and ports to the application's circuits
  (#168), a source that waits (#174), wires between its circuits (#175), its pins: buses with an enable, clock pins, I/O
  timing (#176), its SoC backend's blocks without `EHLS_SOC` (#190).
- Memories shared with the CPU (#163); `defmem` functions on the CPU take them as tuples (`EHLS.Memory`, #166); a
  CPU-written memory builds on Gowin GW5A (#195).
- Block options from the config: `config :elixir_hls, block_options: [...]` over `use EHLS` (#115).
- A package's Verilog modules beside its circuits (`verilog/1`), for what only a device's primitives do: their ports
  on the package's wires, on pads handed to them as they are (`{:pads, pins, opts}`: differential pairs, `drive:`,
  `vccio:`, `diff_termination: :off`), on a clock they drive (`{:clock, :module, period_ns}`) and on the board's
  clock; their SDC lines; `hls_litex.add_hls(..., device=)` for the device's pad constraints (#233, #234, #235).

### Kernels

- Fixed-latency kernels for functions of one block, fixed-schedule kernels with loops, branches and memories, pipelined
  loops (a new iteration every II clocks), the state once for them (#87, #89, #91, #93).
- Fewer link registers (#97), peek without a copy of the state (#95), multiplies by small constants as shifts and adds
  (#99), no LUT per state bit in `hls_state_adapter` (#134), flip-flops shared between bits that always hold the same
  value (#146), clocked transform state narrowed by value range and observed bits (#148), portable combinational RTL
  (#143).
- Output lists of any bounded length, `list(t, n)` (#101); `latest(n)`: whole frames between two rates (#108); levels
  into a function with a memory (#107); memory elements up to 64 bits (#117); integer module attributes in patterns
  (#120); tuple patterns of the input with a `tuple(t, n)` state (#172).
- `defhls` functions of another module: `&Mod.f/2` in a `definstance`, `Mod.f(...)` in a `defhls`, a named chain of
  another module as a stage (#118, #182).
- Tuples of three or more at an instance's CPU ends, a named state holding a fixed-schedule kernel's memory (#112).
- Gowin: 32/36-bit SDP block RAMs kept whole (`GW_SDP36`, #128).

### On the CPU

- Loop instances: an instance with `poll(...)` runs in its caller, reading and writing the packages' registers
  (`EHLS.CpuLoop`, #206), as C with `on: :nif`, one NIF call per slice of rounds (#207).
- A module of ordinary Elixir as C: `use EHLS, on: :nif` on a `GenServer` and what it calls (`EHLS.NIF.Module`, #209),
  what it reaches C by default (#216), on the board (#218); `direct: true`: a placed server called from placed callers'
  C without a message (#222).
- The slice: `mix ehls.compile --nif-slice-ms N` for the build (#224), `use EHLS, on: :nif, slice_ms: n` for a module
  (#226).

### Mix tasks

- `mix ehls.verilog --instance NAME`: one placed instance as a self-contained Verilog module (#229);
  `mix ehls.verilog --soc`: the whole design as the board's SoC without its CPU, for a testbench (#230).
- `mix ehls.clean` (#83); `--start` for `mix ehls.build` / `run` / `flash` (#81).

## 0.1.0 (2026-11-20)

The first release.
