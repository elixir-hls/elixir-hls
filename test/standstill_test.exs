defmodule EHLS.StandstillTest do
  # an instance whose circuit would wait for itself is refused, whatever is between (EHLS.Standstill, #354)
  use ExUnit.Case, async: true

  @fns """
    @spec next1(s16) :: s16
    def next1(x), do: signed(x + 1, 16)
    @spec next(list(s16)) :: list(s16)
    def next(xs), do: Enum.map(xs, &next1/1)
    @spec add(s16, s16) :: s16
    def add(x, acc), do: signed(x + acc, 16)
    @spec total(list(s16)) :: s16
    def total(xs), do: Enum.reduce(xs, 0, &add/2)
    @spec alone(list(s16)) :: list(s16)
    def alone(xs), do: [Enum.reduce(xs, 0, &add/2)]
    @spec range(s16) :: {u32, u32}
    def range(x), do: {x &&& 63, 60}
    @spec plus(list(s16), s16) :: list(s16)
    def plus(xs, v), do: Enum.map(xs, fn x -> signed(x + v, 16) end)
    @spec mac(s16, s16, s16) :: s16
    def mac(a, b, acc), do: signed(acc + a * b, 16)
    @spec kept(list(s16), list(s16, 64)) :: list(s16)
    def kept(ys, w), do: ys |> Enum.chunk_every(length(w)) |> Enum.map(fn p -> Enum.zip_reduce(p, w, 0, &mac/3) end)
    @spec pair(list(s16), list(s16)) :: list(s16)
    def pair(xs, ys), do: Enum.zip_with(xs, ys, &add/2)
  """

  defp compiled(body, on \\ ":fpga") do
    args = for {v, type} <- [{"m", "memory"}, {"a", "stream(list(s16))"}, {"b", "stream(list(s16))"}], body =~ ~r/\b#{v}\b/, do: {v, type}
    Code.compile_string("defmodule Standstill#{System.unique_integer([:positive])} do\nuse EHLS\n#{@fns}@spec i(#{Enum.map_join(args, ", ", &elem(&1, 1))}) :: stream(s16)\ndefinstance i(#{Enum.map_join(args, ", ", &elem(&1, 0))}), on: #{on} do\n#{body}\nend\nend")
    :ok
  rescue
    e in CompileError -> e.description
  end

  # what is read at a place the whole list says
  @read "y = a |> map(&next/1)\nw = m |> read(y |> map(&total/1) |> map(&range/1))\n"

  test "a list that goes on only once what is made of the whole of it is there" do
    for body <- [
          @read <> "zip_with(y, w, &kept/2) |> map(&total/1)",
          @read <> "zip_with(y, w, &pair/2) |> map(&total/1)",
          # with functions between, the other way round, and through a second list
          @read <> "zip_with(w |> map(&next/1), y |> map(&next/1), &pair/2) |> map(&total/1)",
          @read <> "z = zip_with(b |> map(&next/1), w, &kept/2)\nzip_with(y, z |> map(&total/1), &plus/2) |> map(&total/1)"
        ] do
      said = compiled(body)
      assert is_binary(said) and said =~ "the circuit would wait for itself: the list next gives goes to several functions at once", "#{body}: #{inspect(said)}"
      assert said =~ ~r/(kept|pair|plus|next) takes none of it before it has/, said
      # (the CPU can wait)
      assert compiled(body, ":cpu") == :ok
    end
  end

  test "what goes on by itself is not refused" do
    for body <- [
          # the list read goes with another one, or with one read at the same place
          @read <> "zip_with(zip_with(b, w, &kept/2) |> map(&total/1), y |> map(&total/1), &add/2)",
          "r = a |> map(&next/1) |> map(&total/1)\nx = m |> read(r |> map(&range/1))\ny = m |> read(r |> map(&range/1))\nzip_with(x, y, &kept/2) |> map(&total/1)",
          # lists of one element: the links hold them
          "y = a |> map(&alone/1)\nw = m |> read(y |> map(&total/1) |> map(&range/1))\nzip_with(y |> map(&next/1), w, &pair/2) |> map(&total/1)",
          "y = a |> map(&next/1)\nzip_with(y |> map(&next/1) |> map(&total/1), y |> map(&total/1), &add/2)",
          "y = a |> map(&next/1)\nz = y |> map(&next/1)\nzip_with(y |> map(&total/1), zip_with(z |> map(&total/1), z |> map(&next/1) |> map(&total/1), &add/2), &add/2)"
        ],
        on <- [":fpga", ":cpu"] do
      assert compiled(body, on) == :ok, "#{body} #{on}"
    end
  end
end
