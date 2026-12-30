defmodule ElixirHLS.MixProject do
  use Mix.Project

  @version "0.4.0"
  @source_url "https://github.com/elixir-hls/elixir-hls"

  def project do
    [
      app: :elixir_hls,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: false,
      deps: deps(),
      name: "Elixir HLS",
      source_url: @source_url,
      homepage_url: @source_url,
      docs: docs(),
      package: package(),
      description: "Systems with an FPGA written in Elixir, from circuits at the pins to the application: Elixir functions become circuits, called from Elixir on the CPU",
      test_paths: ["test"],
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"])
    ]
  end

  def application, do: [extra_applications: []]

  defp deps do
    # nx: for EHLS.Nx alone, where an application has it
    [{:ex_doc, "~> 0.38", only: :dev, runtime: false}, {:nx, "~> 0.12 or ~> 1.0", optional: true}]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib priv docs mix.exs README.md README.ja.md CHANGELOG.md LICENSE),
      exclude_patterns: [~r/__pycache__/, ~r/\.pyc$/]
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      assets: %{"docs/images" => "images"},
      extras: [
        "README.md": [title: "Overview"],
        "docs/elixir_to_hardware.md": [title: "Elixir code and hardware"],
        "docs/getting_started.md": [title: "Getting started"],
        "docs/syntax_and_rules.md": [title: "Syntax and rules"],
        "docs/running_on_the_cpu.md": [title: "Running on the CPU and as NIFs"],
        "docs/describing_hardware.md": [title: "Elixir that describes hardware"],
        "docs/circuit_examples.md": [title: "Often found in circuits"],
        "docs/block_packages.md": [title: "Making block packages"],
        "docs/glossary.md": [title: "Glossary / 用語集"],
        "docs/vision.md": [title: "Vision"],
        "docs/design.md": [title: "Design"],
        "README.ja.md": [title: "概要", filename: "readme-ja"],
        "docs/elixir_to_hardware.ja.md": [title: "Elixir の記述とハードウェア", filename: "elixir_to_hardware-ja"],
        "docs/getting_started.ja.md": [title: "はじめに", filename: "getting_started-ja"],
        "docs/syntax_and_rules.ja.md": [title: "書き方と決まり", filename: "syntax_and_rules-ja"],
        "docs/running_on_the_cpu.ja.md": [title: "CPU と NIF で動かす", filename: "running_on_the_cpu-ja"],
        "docs/describing_hardware.ja.md": [title: "ハードウェアを記述する Elixir", filename: "describing_hardware-ja"],
        "docs/circuit_examples.ja.md": [title: "回路でよく出てくるもの", filename: "circuit_examples-ja"],
        "docs/block_packages.ja.md": [title: "ブロックパッケージの作り方", filename: "block_packages-ja"],
        "docs/vision.ja.md": [title: "構想", filename: "vision-ja"],
        "docs/design.ja.md": [title: "設計", filename: "design-ja"],
        "CHANGELOG.md": [title: "Changelog"],
        "LICENSE": [title: "License"]
      ],
      groups_for_extras: [
        Guides: ~r{^(README|docs/(getting_started|elixir_to_hardware|syntax_and_rules|running_on_the_cpu|describing_hardware|circuit_examples|block_packages|glossary|vision|design))\.md$},
        "ガイド（日本語）": ~r{\.ja\.md$}
      ],
      groups_for_modules: [
        "Writing circuits": [EHLS, EHLS.Pipeline, EHLS.Stream, EHLS.Memory, EHLS.Agent, EHLS.PubSub, EHLS.GPIO, EHLS.Wiring, EHLS.Server, EHLS.Data, EHLS.Nx, EHLS.NxBoard, EHLS.NxMixed],
        "On the CPU": [EHLS.NIF.Module, EHLS.TypeCheck],
        Blocks: [EHLS.Blocks, EHLS.Blocks.Own, EHLS.SoC.LiteX.Blocks],
        "Building for a board": [EHLS.Target, EHLS.Project, EHLS.Machine, EHLS.Build, EHLS.Flash],
        Backends: [
          EHLS.Backend,
          EHLS.Device,
          EHLS.Device.Generic,
          EHLS.Device.GowinGW5A,
          EHLS.SoC,
          EHLS.SoC.LiteX,
          EHLS.Runtime
        ],
        Internals: [EHLS.MLIR, EHLS.NIF],
        "Mix tasks": [~r/^Mix\.Tasks\./]
      ]
    ]
  end
end
