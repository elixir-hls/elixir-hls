defmodule EHLS.Packing do
  @moduledoc false
  # The packed format of elements (EHLS.packed_size/1), by layouts: a value's bits, negative when signed, or a tuple of those (EHLS.layout/1). The
  # compiler and the runtimes speak of types so (a runtime's pack and unpack do this in C); what a user writes is :s16 (bits!/1).
  import Bitwise
  import EHLS, only: [wrap: 3, packed_size: 1]

  @doc "a type as it is written, `:s16` or a tuple of types, as a layout"
  def bits!(type) when is_tuple(type), do: type |> :erlang.tuple_to_list() |> Enum.map(&bits!/1) |> :erlang.list_to_tuple()

  def bits!(type) when is_atom(type) do
    with [kind | digits] when kind in [?u, ?s] and digits != [] <- :erlang.atom_to_list(type),
         true <- Enum.all?(digits, &(&1 in ?0..?9)) and hd(digits) != ?0,
         n when n <= 64 <- :erlang.list_to_integer(digits) do
      if kind == ?s, do: -n, else: n
    else
      _ -> no_type!(type)
    end
  end

  def bits!(n) when is_integer(n) and n != 0 and abs(n) <= 64, do: raise(ArgumentError, "a type is written #{inspect(type(n))}, not #{n}")
  def bits!(other), do: no_type!(other)

  defp no_type!(t), do: raise(ArgumentError, "#{inspect(t)} is no type of an element: :u1 to :u64, :s1 to :s64, or a tuple of those, {:u8, :s16}")

  @doc "a layout as the type is written, for messages"
  def type(l) when is_tuple(l), do: l |> :erlang.tuple_to_list() |> Enum.map(&type/1) |> :erlang.list_to_tuple()
  def type(n) when n < 0, do: :erlang.list_to_atom([?s | :erlang.integer_to_list(-n)])
  def type(n), do: :erlang.list_to_atom([?u | :erlang.integer_to_list(n)])

  def pack(elements, layout) when is_list(elements), do: :erlang.list_to_binary(pack_list(elements, layout))

  defp pack_list([], _l), do: []
  defp pack_list([x | rest], l), do: [pack_value(x, l) | pack_list(rest, l)]
  defp pack_list(_, _l), do: :erlang.error(:badarg)

  # bytes, not binaries: AtomVM may collect garbage on every binary it builds (EHLS.Check)
  defp pack_value(x, l) when is_integer(l) and is_integer(x),
    do: le_bytes(wrap(x, abs(l), l < 0), packed_size({abs(l), l < 0}))

  defp pack_value(t, l) when is_tuple(l) and is_tuple(t) and tuple_size(t) == tuple_size(l),
    do: pack_values(:erlang.tuple_to_list(t), :erlang.tuple_to_list(l))

  defp pack_value(_, _l), do: :erlang.error(:badarg)

  defp pack_values([], []), do: []
  defp pack_values([x | xs], [l | ls]), do: [pack_value(x, l) | pack_values(xs, ls)]

  defp le_bytes(v, 1), do: [v &&& 255]
  defp le_bytes(v, 2), do: [v &&& 255, v >>> 8 &&& 255]
  defp le_bytes(v, 4), do: [v &&& 255, v >>> 8 &&& 255, v >>> 16 &&& 255, v >>> 24 &&& 255]
  defp le_bytes(v, 8), do: le_bytes(v, 4) ++ le_bytes(v >>> 32, 4)

  def unpack(bin, layout) when is_binary(bin) do
    if rem(byte_size(bin), layout_size(layout)) != 0, do: :erlang.error(:badarg)
    unpack_list(:erlang.binary_to_list(bin), layout, [])
  end

  defp unpack_list([], _l, acc), do: :lists.reverse(acc)

  defp unpack_list(bytes, l, acc) do
    {x, rest} = unpack_value(bytes, l)
    unpack_list(rest, l, [x | acc])
  end

  defp unpack_value(bytes, l) when is_integer(l) do
    {v, rest} = from_le(bytes, packed_size({abs(l), l < 0}))
    {wrap(v, abs(l), l < 0), rest}
  end

  defp unpack_value(bytes, l) when is_tuple(l) do
    {vals, rest} = unpack_values(bytes, :erlang.tuple_to_list(l), [])
    {:erlang.list_to_tuple(vals), rest}
  end

  defp unpack_values(bytes, [], acc), do: {:lists.reverse(acc), bytes}

  defp unpack_values(bytes, [l | ls], acc) do
    {v, rest} = unpack_value(bytes, l)
    unpack_values(rest, ls, [v | acc])
  end

  defp from_le([a | rest], 1), do: {a, rest}
  defp from_le([a, b | rest], 2), do: {a ||| b <<< 8, rest}
  defp from_le([a, b, c, d | rest], 4), do: {a ||| b <<< 8 ||| c <<< 16 ||| d <<< 24, rest}

  defp from_le(bytes, 8) do
    {lo, rest} = from_le(bytes, 4)
    {hi, rest} = from_le(rest, 4)
    {lo ||| hi <<< 32, rest}
  end

  defp layout_size(l) when is_integer(l), do: packed_size({abs(l), l < 0})
  defp layout_size(l) when is_tuple(l), do: :lists.foldl(&(layout_size(&1) + &2), 0, :erlang.tuple_to_list(l))
end
