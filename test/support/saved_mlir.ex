defmodule EHLS.SavedMLIR do
  @moduledoc false
  # What EXLA, iree-opt and mlir-opt make of the `defn`s in the tests (EHLS.NxMLIR), saved in test/mlir, one file for each: so the tests of what
  # is read there run where none of the three is. With EHLS_TEST_MLIR=1 the test "what is saved is what the tools make" compares the two,
  # EHLS_TEST_MLIR=write writes the files. Both take IREE_OPT, CIRCT_BIN and EXLA, compiled by an application that has it: EXLA_LIBS=<it>/_build/dev/lib.

  @dir Path.expand("../mlir", __DIR__)

  def use! do
    if libs = System.get_env("EXLA_LIBS"), do: for(app <- ~w(exla xla telemetry nimble_pool fine elixir_make), do: Code.append_path(Path.join([libs, app, "ebin"])))
    Application.put_env(:elixir_hls, :nx_mlir, &saved/2)
  end

  # the files taken so far, and how each is made
  def taken, do: :persistent_term.get(__MODULE__, %{})

  defp saved({name, templates, block}, make) do
    file = Path.join(@dir, "#{name}_#{templates |> sizes() |> Enum.join("_")}#{if block, do: "_by_#{block |> Tuple.to_list() |> Enum.join("_")}"}.mlir")
    :persistent_term.put(__MODULE__, Map.put(taken(), file, make))

    cond do
      System.get_env("EHLS_TEST_MLIR") == "write" ->
        File.mkdir_p!(@dir)
        File.write!(file, text(make))
        given!(File.read!(file))

      File.exists?(file) -> given!(File.read!(file))
      true -> raise ArgumentError, "defn #{name}: no #{Path.relative_to_cwd(file)}: EHLS_TEST_MLIR=write mix test test/nx_mlir_test.exs writes it (test/support/saved_mlir.ex)"
    end
  end

  # what is made, or the error where the tools say no
  def text(make) do
    make.()
  rescue
    e in ArgumentError -> "error: " <> e.message
  end

  defp given!("error: " <> why), do: raise(ArgumentError, why)
  defp given!(text), do: text

  # (the types too: two of one name and size are two files)
  defp sizes(%Nx.Tensor{shape: shape, type: {s, w}}), do: [Enum.join(["#{s}#{w}" | Tuple.to_list(shape)], "x")]
  defp sizes(t) when is_tuple(t), do: t |> Tuple.to_list() |> sizes()
  defp sizes(l) when is_list(l), do: Enum.flat_map(l, &sizes/1)
end
