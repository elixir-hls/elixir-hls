# ehls_atomvm

[Elixir HLS](https://github.com/elixir-hls/elixir-hls)'s runtime for [AtomVM](https://github.com/atomvm/AtomVM): the
circuits written in Elixir, used from Elixir on a soft CPU beside them in the FPGA. A board's package depends on it and builds it
in; an application depends on the board's.

| | |
|---|---|
| `EHLS.Runtime.AtomVM` | the runtime backend: what the generated functions call, and what the build writes for it |
| `priv/src/hwstream_nif.c`, `hwstream_pack.c` | the `:hwstream` NIFs on the LiteX SoC's registers, DMA and interrupt; packed elements |
| `priv/src/ehls_nif.c`, `ehls_nif.h`, `ehls_nif_module.h` | Elixir as C: functions and modules with `use EHLS, on: :nif` |
| `priv/lib` | modules for the application's pack: the NIFs' stubs, `EHLS.Check`, `EHLS.NIFRun`, the CPU stages' driver |
| `priv/gen_csr_header.py` | the C headers of the SoC's registers, from its csr.json |

It is in elixir-hls' repository, as the compiler and the C its output is built with change together, and is released with it.

## Tests

`mix test`, and on an AtomVM built for the host (cmake, ninja, gperf, rebar3 and gcc):

```sh
test/host_atomvm.sh <AtomVM's sources> <work directory>
test/host_placement.sh ...      # its head says how
```

## License

Apache-2.0
