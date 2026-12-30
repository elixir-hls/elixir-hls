# defns whose instances, on data in the board's memory, are made: by an example of the arguments, and by a @spec (EHLS.NxBoard)
# (from what is saved, also where mix ehls.sim compiles this file, in a process of its own)
EHLS.SavedMLIR.use!()

# no @spec, no definstance
defmodule NxFree do
  import Nx.Defn
  defnp wide(x), do: Nx.as_type(x, :s64)

  defn scaled(weights, {scale_exp, scales}, {exp, xs}) do
    y = (Nx.dot(wide(weights), wide(xs)) * wide(scales)) >>> 8
    by = Nx.max(49 - Nx.count_leading_zeros(Nx.reduce_max(Nx.abs(y))), 0)
    {Nx.as_type(wide(exp) + wide(scale_exp) - by, :s16), Nx.as_type(y >>> by, :s16)}
  end

  defn added(x, y), do: Nx.as_type(Nx.clip(wide(x) + wide(y), -32_768, 32_767), :s16)

  # none is made
  defn halved(x), do: x / 2
end

s16 = Nx.template({}, :s16)
Nx.Defn.compile(&NxFree.scaled/3, [Nx.template({32, 16}, :s8), {s16, Nx.template({32}, :u16)}, {s16, Nx.template({16}, :s16)}], compiler: EHLS.NxBoard, tune: Path.join(__DIR__, "nx_tune.exs"))
Nx.Defn.compile(&NxFree.added/2, [Nx.template({64}, :s16), Nx.template({64}, :s16)], compiler: EHLS.NxBoard)

defmodule NxSpec do
  use EHLS.Nx, through: :mlir, circuits: true

  # one after the other: the result is the next one's vector
  @spec next(tensor(s8, {32, 32}), tensor(s16, {32})) :: tensor(s16, {32})
  defn next(w, x), do: Nx.as_type(Nx.clip(Nx.dot(Nx.as_type(w, :s64), Nx.as_type(x, :s64)) >>> 7, -32_768, 32_767), :s16)

  # values, and a type that is none of Nx's
  @spec ranged(tensor(s12, {64}), {s16, u4}) :: {s32, s16}
  defn ranged(x, {a, by}) do
    {Nx.as_type(Nx.sum(Nx.as_type(x, :s64)) >>> by, :s32), Nx.as_type(Nx.clip(Nx.as_type(Nx.reduce_max(x), :s64) + a, -32_768, 32_767), :s16)}
  end
end
