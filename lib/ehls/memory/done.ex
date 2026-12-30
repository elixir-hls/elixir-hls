defmodule EHLS.Memory.Done do
  @moduledoc false
  # (a long name: the function goes into the module of the instance)
  # an instance that writes several lists: what comes out once both are there (EHLS.MemoryArgs)
  use EHLS

  # Mix asks this before it compiles the packages that depend on this one, the board's runtime among them, so EHLS's own answer (what it is
  # compiled for) cannot be given; and nothing here depends on it
  def __mix_recompile__?, do: false

  @spec memory_written_both(u32, u32) :: u32
  def memory_written_both(a, _b), do: a
end
