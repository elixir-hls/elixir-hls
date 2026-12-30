defmodule EHLS.Data do
  @moduledoc """
  Data for tables, read from files when the module compiles.

  A table is a list of integers in a module attribute, read with `Enum.at(@t, i)`, on the CPU as in the circuit. A
  large one (an image, a waveform) can come from a file:

      @art_file Path.expand("../priv/panel_art.mem", __DIR__)
      @external_resource @art_file
      @art EHLS.Data.read!(@art_file, width: 32, depth: 600)

  `@external_resource` makes the module compile again when the file changes. A relative path is taken from the
  current directory, which in a build for a board need not be the project's root, so write the path from the source file, `__DIR__`.
  """

  @doc """
  The words of a file of hex words, in order, as unsigned integers.

  The words are separated by whitespace; `_` may separate the digits of a word (`dead_beef`), and `//` begins a comment
  that runs to the end of the line. Options: `width:` (required) the bits of a word, `depth:` the number of words the
  file must hold. A file that cannot be read, a token that is not a hex word, a word wider than `width` bits and a
  file of another depth raise an `ArgumentError` naming the file and line.

      iex> path = Path.join(System.tmp_dir!(), "ehls_data_doctest.mem")
      iex> File.write!(path, "01 ff // two words\\n1_0\\n")
      iex> EHLS.Data.read!(path, width: 8)
      [1, 255, 16]
  """
  def read!(path, options) do
    options = Keyword.validate!(options, [:width, :depth])
    width = options[:width]
    depth = options[:depth]

    unless is_integer(width) and width > 0,
      do: raise(ArgumentError, "EHLS.Data.read!: width: must be a positive integer")

    unless depth == nil or (is_integer(depth) and depth > 0),
      do: raise(ArgumentError, "EHLS.Data.read!: depth: must be a positive integer")

    text =
      case File.read(path) do
        {:ok, text} -> text
        {:error, reason} -> raise ArgumentError, "EHLS.Data.read!: cannot read #{path}: #{:file.format_error(reason)}"
      end

    words =
      for {line, n} <- Enum.with_index(String.split(text, "\n"), 1),
          token <- line |> String.split("//", parts: 2) |> hd() |> String.split() do
        unless Regex.match?(~r/^[0-9a-fA-F]+(_[0-9a-fA-F]+)*$/, token),
          do: raise(ArgumentError, "EHLS.Data.read!: #{path}:#{n}: #{inspect(token)} is not a hex word")

        word = token |> String.replace("_", "") |> String.to_integer(16)

        if word >= Bitwise.bsl(1, width),
          do: raise(ArgumentError, "EHLS.Data.read!: #{path}:#{n}: #{token} does not fit in #{width} bits")

        word
      end

    if words == [], do: raise(ArgumentError, "EHLS.Data.read!: #{path} holds no words")

    if depth && length(words) != depth,
      do: raise(ArgumentError, "EHLS.Data.read!: #{path} holds #{length(words)} words, depth: is #{depth}")

    words
  end
end
