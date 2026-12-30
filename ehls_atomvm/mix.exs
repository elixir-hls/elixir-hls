defmodule EHLSAtomVM.MixProject do
  use Mix.Project

  # Elixir HLS's runtime for AtomVM: a package of its own in elixir-hls' repository, as a change of what the compiler
  # writes and of the C it is built with is one change.
  def project do
    [
      app: :ehls_atomvm,
      version: "0.4.0",
      elixir: "~> 1.18",
      deps: deps(),
      # test/*.ex are programs for AtomVM on the host (test/host_atomvm.sh)
      test_ignore_filters: [~r/\.ex$/],
      description:
        "Elixir HLS's runtime for AtomVM: circuits in the FPGA from Elixir on a soft CPU, and Elixir as C",
      package: [
        licenses: ["Apache-2.0"],
        links: %{"GitHub" => "https://github.com/elixir-hls/elixir-hls"},
        files: ~w(lib priv mix.exs README.md LICENSE),
        exclude_patterns: [~r/__pycache__/, ~r/\.pyc$/]
      ]
    ]
  end

  def application, do: []

  # ELIXIR_HLS: a working copy (a board's build runs mix here with the application's); in elixir-hls' repository the one
  # beside; else, and for EHLS_RELEASE=1 mix hex.publish, the released one
  defp deps do
    beside = Path.expand("..", __DIR__)
    path = System.get_env("ELIXIR_HLS")
    # Mix takes a relative path from each package's own directory
    if path && Path.type(path) != :absolute,
      do: Mix.raise("ELIXIR_HLS=#{path}: give an absolute path")

    cond do
      path ->
        [{:elixir_hls, path: path}]

      System.get_env("EHLS_RELEASE") != "1" and File.exists?(Path.join(beside, "lib/ehls.ex")) ->
        [{:elixir_hls, path: beside}]

      true ->
        [{:elixir_hls, "~> 0.4.0"}]
    end
  end
end
