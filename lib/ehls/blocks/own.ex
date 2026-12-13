defmodule EHLS.Blocks.Own do
  @moduledoc """
  The blocks of the language itself, there with or without a SoC backend (each SoC backend makes them, as it makes
  joins and forks; LiteX: `priv/backend/litex/hls_litex.py`):

    * `latest(n)`: whole frames of `n` elements between a part that cannot wait and one that takes its time. It
      keeps the frame being written, the last complete one and the one being read (block RAM, three frames of the
      element's bits): what comes in is never held back; what goes out is the newest complete frame each time
      the one before is out, and a frame complete while another waits replaces it. A frame is `n` elements from
      the instance's start. Its elements are of the type that comes in. On the CPU every element passes: which
      frames go out in the circuit depends on time, as with `overflow: :drop`.
      It needs a stage before it in its pipe (its type). Between a source that cannot wait and the CPU it does not
      keep frames whole: the CPU end takes elements, and `overflow: :drop` drops elements.
  """
  @behaviour EHLS.Blocks

  @impl true
  def soc, do: nil

  @impl true
  def blocks, do: %{latest: {:block, 1}}

  # latest: what comes in goes out
  @impl true
  def types, do: %{latest: {:any, :same}}

  @impl true
  def peripherals, do: []

  @impl true
  def gateware, do: "hw__internal"

  @impl true
  def check_stage(:latest, [n], _table) when is_integer(n) and n >= 1 and n <= 65_536, do: :ok
  def check_stage(:latest, args, _table), do: raise(ArgumentError, "definstance: latest(n), the elements of a frame, 1 to 65536, got #{inspect(args)}")
  def check_stage(_block, _args, _table), do: :ok
end
