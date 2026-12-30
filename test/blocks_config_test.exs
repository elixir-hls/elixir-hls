defmodule EHLS.BlocksConfigTest do
  # config :elixir_hls, block_options: [...] over the options in use EHLS, blocks: (the board's wiring in the config)
  use ExUnit.Case, async: false

  @gpio [in: [b: "x:1", c: "x:3"], out: [l: "x:2"]]

  test "an entry is merged over the package's options, nested keyword lists key by key, in order" do
    assert [{EHLS.GPIO, o}] = EHLS.Blocks.configured([{EHLS.GPIO, @gpio}], [{EHLS.GPIO, in: [b: "y:7"]}])
    assert o == [in: [b: "y:7", c: "x:3"], out: [l: "x:2"]]
    assert [{EHLS.GPIO, o}] = EHLS.Blocks.configured([{EHLS.GPIO, @gpio}], [{EHLS.GPIO, in: [d: "x:4"], pull: :up}])
    assert o == [in: [b: "x:1", c: "x:3", d: "x:4"], out: [l: "x:2"], pull: :up]
  end

  test "a package without options in the source takes the config's" do
    assert EHLS.Blocks.configured([{EHLS.GPIO, []}], [{EHLS.GPIO, out: [l: "x:2"]}]) ==
             [{EHLS.GPIO, [out: [l: "x:2"]]}]
  end

  test "an entry's [] changes nothing" do
    assert EHLS.Blocks.configured([{EHLS.GPIO, @gpio}], [{EHLS.GPIO, []}]) == [{EHLS.GPIO, @gpio}]
  end

  test "the build checks the config too" do
    Application.put_env(:elixir_hls, :block_options, [:x])

    try do
      with_env(nil, fn -> assert_raise ArgumentError, ~r/takes \{package, options\}/, &EHLS.Blocks.options/0 end)
    after
      Application.delete_env(:elixir_hls, :block_options)
    end
  end

  test "[] empties a list; a key given twice in the config: the last one" do
    assert [{EHLS.GPIO, [in: [], out: [l: "x:2"]]}] = EHLS.Blocks.configured([{EHLS.GPIO, @gpio}], [{EHLS.GPIO, in: []}])

    assert [{EHLS.GPIO, o}] =
             EHLS.Blocks.configured([{EHLS.GPIO, @gpio}], [{EHLS.GPIO, in: [b: "y:1", b: "y:2", d: "y:3", d: "y:4"]}])

    assert o[:in] == [b: "y:2", c: "x:3", d: "y:4"]
  end

  test "a value that is no keyword list is replaced as a whole" do
    assert [{EHLS.GPIO, [board: [:led1]]}] =
             EHLS.Blocks.configured([{EHLS.GPIO, [board: [:led0, :b]]}], [{EHLS.GPIO, board: [:led1]}])
  end

  defmodule OtherPackage do
    def gateware, do: "other"
  end

  test "the config adds no packages; with none the options stay" do
    assert EHLS.Blocks.configured([{EHLS.GPIO, @gpio}], [{OtherPackage, x: 1}]) == [{EHLS.GPIO, @gpio}]
    assert EHLS.Blocks.configured([], [{EHLS.GPIO, @gpio}]) == []
    assert EHLS.Blocks.configured([{EHLS.GPIO, @gpio}], []) == [{EHLS.GPIO, @gpio}]
  end

  test "blocks: :config takes the config's packages, in order, an entry's options merged" do
    assert EHLS.Blocks.configured(:config, []) == []
    assert EHLS.Blocks.configured(:config, [{OtherPackage, []}, {EHLS.GPIO, @gpio}]) == [{OtherPackage, []}, {EHLS.GPIO, @gpio}]
    assert [{EHLS.GPIO, [in: [b: "x:1"], pull: :up]}] = EHLS.Blocks.configured(:config, [{EHLS.GPIO, in: [b: "x:1"]}, {EHLS.GPIO, pull: :up}])
    assert_raise ArgumentError, ~r/no package NoSuchPackage/, fn -> EHLS.Blocks.configured(:config, [{NoSuchPackage, []}]) end
    assert_raise ArgumentError, ~r/takes \{package, options\}/, fn -> EHLS.Blocks.configured(:config, [:x]) end
  end

  test "an entry that is no {package, options}, or no list, stops it" do
    assert_raise ArgumentError, ~r/takes \{package, options\} entries/, fn -> EHLS.Blocks.configured([], [:x]) end
    assert_raise ArgumentError, ~r/a list of \{package, options\}/, fn -> EHLS.Blocks.configured([], :x) end
  end

  test "EHLS_BLOCK_OPTIONS that EHLS.Build did not make stops it" do
    with_env("not base64", fn ->
      assert_raise ArgumentError, ~r/EHLS_BLOCK_OPTIONS/, fn -> EHLS.Blocks.configured([], __ENV__) end
    end)
  end

  # EHLS_BLOCK_OPTIONS set to v (nil: unset) while f runs
  defp with_env(v, f) do
    saved = System.get_env("EHLS_BLOCK_OPTIONS")
    if v, do: System.put_env("EHLS_BLOCK_OPTIONS", v), else: System.delete_env("EHLS_BLOCK_OPTIONS")

    try do
      f.()
    after
      if saved, do: System.put_env("EHLS_BLOCK_OPTIONS", saved), else: System.delete_env("EHLS_BLOCK_OPTIONS")
    end
  end

  test "elixirc of mix ehls.compile gets the config through EHLS_BLOCK_OPTIONS" do
    {var, val} =
      with_env(nil, fn ->
        Application.put_env(:elixir_hls, :block_options, [{EHLS.GPIO, out: [l: "x:6"]}])
        e = EHLS.Blocks.options_env()
        Application.delete_env(:elixir_hls, :block_options)
        e
      end)

    assert var == "EHLS_BLOCK_OPTIONS"
    assert with_env(nil, &EHLS.Blocks.options_env/0) == {var, ""}

    with_env(val, fn ->
      assert [{EHLS.GPIO, [in: [b: "x:1"], out: [l: "x:6"]]}] =
               EHLS.Blocks.configured([{EHLS.GPIO, [in: [b: "x:1"], out: [l: "x:2"]]}], __ENV__)

      # a child command gets it on
      assert EHLS.Blocks.options_env() == {var, val}
    end)
  end

  test "use EHLS reads the config: the package's description has the merged options" do
    dir = Path.join(System.tmp_dir!(), "ehls_blocks_config_#{System.unique_integer([:positive])}")
    saved = for v <- ["EHLS_SOC", "EHLS_OUT_DIR"], do: {v, System.get_env(v)}
    System.put_env("EHLS_SOC", "litex")
    System.put_env("EHLS_OUT_DIR", dir)
    Application.put_env(:elixir_hls, :block_options, [{EHLS.GPIO, out: [l: "x:5"]}])

    saved_bo = System.get_env("EHLS_BLOCK_OPTIONS")
    System.delete_env("EHLS_BLOCK_OPTIONS")

    try do
      Code.compile_string("""
      defmodule BlocksConfigCase do
        use EHLS, blocks: [{EHLS.GPIO, in: [b: "x:1"], out: [l: "x:2"]}]
      end
      """)

      [pkg] = Path.join(dir, "blocks_config_case.packages") |> File.read!() |> JSON.decode!()
      assert pkg["gateware"] == "ehls_gpio"
      assert JSON.encode!(pkg["options"]) =~ "x:5"
      refute JSON.encode!(pkg["options"]) =~ "x:2"

      # the packages themselves from the config
      Code.compile_string("""
      defmodule BlocksConfigAll do
        use EHLS, blocks: :config
      end
      """)

      [pkg] = Path.join(dir, "blocks_config_all.packages") |> File.read!() |> JSON.decode!()
      assert pkg["gateware"] == "ehls_gpio"
      assert JSON.encode!(pkg["options"]) =~ "x:5"
    after
      Application.delete_env(:elixir_hls, :block_options)
      for {v, was} <- [{"EHLS_BLOCK_OPTIONS", saved_bo} | saved], do: if(was, do: System.put_env(v, was), else: System.delete_env(v))
      File.rm_rf!(dir)
    end
  end
end
