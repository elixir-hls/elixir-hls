# The instances in these tests are circuits unless a test says otherwise (EHLS.placement/0 is :cpu with no backend)
if System.get_env("EHLS_PLACEMENT") in [nil, ""], do: System.put_env("EHLS_PLACEMENT", "fpga")
# The tests that run mix (mix ehls.compile, mix ehls.sim) run it in this environment too: in :dev it stops where ex_doc
# has not been fetched, as in a new clone or a new worktree
System.put_env("MIX_ENV", "test")
# The :circt tests run CIRCT and iverilog on every case (minutes): EHLS_TEST_CIRCT=1 mix test
exclude = if System.get_env("EHLS_TEST_CIRCT") in ["1", "true"], do: [], else: [:circt]
# The :mlir tests call EXLA, iree-opt and mlir-opt on what test/mlir has saved (support/saved_mlir.ex)
ExUnit.start(exclude: if(System.get_env("EHLS_TEST_MLIR") == "1", do: exclude, else: [:mlir | exclude]))
