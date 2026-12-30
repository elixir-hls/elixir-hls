defmodule EHLS.TestRuntime do
  # a runtime backend for the tests: elixir-hls has none of its own. Its module is never loaded but where a test defines it
  @behaviour EHLS.Runtime
  def name, do: :test
  def module, do: :hwstream
  def socs, do: [:litex]
  def generate(out), do: EHLS.Runtime.write_indices(out, module())
end
