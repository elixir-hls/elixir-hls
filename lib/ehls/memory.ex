defmodule EHLS.Memory do
  @moduledoc """
  A memory of a block package seen from the CPU (an endpoint `{:memory, mode, type, depth}`,
  `c:EHLS.Blocks.endpoints/1`), as the tuple a `defmem` function takes.

  `of/2` gives a handle to it: nothing is read then. A `defmem` function reads an element with
  `elem/2` and writes one with `put_elem/3`, on the handle as on a tuple (`EHLS.defmem/2`): with a
  tuple, the function is the plain Elixir one (for tests); with a handle, each `elem` reads the element
  from the memory and each `put_elem` writes it (the 32-bit word holding it). The handle stands for the
  memory as the CPU holds it: the package's registers hand the words over between the CPU and the
  circuit, and while a function runs on them the CPU has them, so the handle behaves as the tuple.
  """
  @compile {:no_warn_undefined, :hw_kernels}
  import Bitwise

  defstruct [:package, :name, :index, :width, :signed, :depth, :writable, :version, :owner]

  @type t :: %__MODULE__{}

  @doc "A handle to the memory `name` of `package` (a module of `EHLS.Blocks`); reads nothing."
  def of(package, name) when is_atom(package) and is_atom(name) do
    {index, width, signed, depth, writable} = :hw_kernels.memory(String.to_atom(package.gateware()), name)
    m = %__MODULE__{package: package, name: name, index: index, width: width, signed: signed, depth: depth, writable: writable}
    newest(m)
  end

  # The handle is a version of the memory, as a tuple is: put_elem gives a new one, and the process remembers the
  # newest of each memory. A handle older than it (one put_elem was given, one of an earlier of/2) is refused, as
  # the versions' rule refuses it in the code: the memory no longer holds what that version held. A handle is the
  # process's that made it: a tuple is a value of one process, the memory one place.
  defp newest(m) do
    version = make_ref()
    Process.put({__MODULE__, m.index}, version)
    %{m | version: version, owner: self()}
  end

  defp current!(m) do
    unless m.owner == self(),
      do: raise(ArgumentError, "the handle of the memory #{m.name} of #{inspect(m.package)} is another process's: " <>
                               "EHLS.Memory.of in the process that uses it")

    unless Process.get({__MODULE__, m.index}) == m.version,
      do: raise(ArgumentError, "an older version of the memory #{m.name} of #{inspect(m.package)}: a newer one was " <>
                               "made from it (put_elem, or EHLS.Memory.of again); use the newer one")
  end

  @doc false
  # at the start of a defmem function: each handle the newest version of its memory, no memory given twice
  def enter!(memories) do
    handles = for %__MODULE__{index: i} = m <- memories, do: (current!(m); i)

    if length(handles) != length(Enum.uniq(handles)),
      do: raise(ArgumentError, "a defmem function takes one memory as two of its arguments: give each memory once")

    :ok
  end

  @doc false
  # the enumerable of Enum.reduce in a defmem function: data (a list, a range, a map, a MapSet); an Enumerable of
  # code (a function, another struct) would be given the accumulator, a memory
  def data!(enum) when is_list(enum) or is_struct(enum, Range) or is_struct(enum, MapSet), do: enum
  def data!(enum) when is_map(enum) and not is_struct(enum), do: enum

  def data!(enum),
    do: raise(ArgumentError, "Enum.reduce in a defmem goes over a list, a range, a map or a MapSet, got #{inspect(enum)}")

  @doc false
  # elem/2 in a defmem function
  def elem(tuple, i) when is_tuple(tuple), do: Kernel.elem(tuple, i)

  def elem(%__MODULE__{} = m, i) do
    current!(m)
    index!(m, i)
    {word, shift} = place(m, i)
    lane(read_word(m, word) >>> shift, m)
  end

  @doc false
  # put_elem/3 in a defmem function: the handle back, the memory written
  def put_elem(tuple, i, v) when is_tuple(tuple), do: Kernel.put_elem(tuple, i, v)

  def put_elem(%__MODULE__{} = m, i, v) do
    current!(m)
    index!(m, i)

    unless m.writable,
      do: raise(ArgumentError, "the memory #{m.name} of #{inspect(m.package)} is one the CPU reads (:r): put_elem cannot write it")

    {lo, hi} = if m.signed, do: {-(1 <<< (m.width - 1)), (1 <<< (m.width - 1)) - 1}, else: {0, (1 <<< m.width) - 1}

    unless is_integer(v) and v >= lo and v <= hi,
      do: raise(ArgumentError, "the memory #{m.name} holds #{if m.signed, do: "s", else: "u"}#{m.width}: cannot put #{inspect(v)}")

    {word, shift} = place(m, i)
    mask = ((1 <<< m.width) - 1) <<< shift
    bits = (v &&& ((1 <<< m.width) - 1)) <<< shift
    old = if m.width == 32, do: 0, else: read_word(m, word)
    new = Bitwise.bor(Bitwise.band(old, Bitwise.bnot(mask)), bits) &&& 0xFFFFFFFF
    runtime().memory_write(m.index, word * 4, <<new::little-32>>)
    newest(m)
  end

  defp index!(m, i) do
    unless is_integer(i) and i >= 0 and i < m.depth,
      do: raise(ArgumentError, "the memory #{m.name} of #{inspect(m.package)} has #{m.depth} elements: no element #{inspect(i)}")
  end

  # the word holding element i and the element's bits in it (little-endian)
  defp place(m, i) do
    per = div(32, m.width)
    {div(i, per), rem(i, per) * m.width}
  end

  defp read_word(m, word) do
    <<w::little-32>> = runtime().memory_read(m.index, word * 4, 4)
    w
  end

  defp lane(bits, m) do
    v = bits &&& ((1 <<< m.width) - 1)
    if m.signed and v >= 1 <<< (m.width - 1), do: v - (1 <<< m.width), else: v
  end

  defp runtime, do: :hw_kernels.runtime()
end
