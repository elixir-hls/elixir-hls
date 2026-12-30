defmodule EHLS.Device.Generic do
  @moduledoc "The generic device: the default delay model and a 12 ns budget; block RAM as AMD's has it."
  @behaviour EHLS.Device

  @impl true
  def name, do: "generic"

  @impl true
  def budget, do: 12

  @impl true
  def delay_model, do: EHLS.Device.default_model()

  @impl true
  def read_while_writing?, do: true
end

defmodule EHLS.Device.UltraScale do
  @moduledoc """
  AMD UltraScale and UltraScale+ (the KR260's Zynq UltraScale+): as the generic device, and a sum of products is added up in the
  DSPs that multiply, eight in a clock.
  """
  @behaviour EHLS.Device

  @impl true
  def name, do: "ultrascale"

  @impl true
  def budget, do: 12

  # eight in a row, from their registers to the last sum: 6.7 ns routed on a -2LV, the slowest there is; in the terms of
  # this model, which is on the safe side, nearly the whole budget
  @impl true
  def delay_model, do: Map.put(EHLS.Device.default_model(), "products", [8, 1.0, 1.2])

  @impl true
  def read_while_writing?, do: true

  # (elixir-hls-dev#436: only the Gowin backend writes platform.extra_sdc into its constraints)
  @impl true
  def takes_sdc?, do: false
end

defmodule EHLS.Device.GowinGW5A do
  @moduledoc """
  Gowin GW5A (Arora V, e.g. the Tang Primer 25K's GW5A-LV25). Besides the compile settings,
  `priv/backend/gowin` has what a build with Gowin's tools uses:

    * `check_timing.py <soc dir>`: reads the timing report and refuses a design that misses
      its constraints or the Fmax margin unless the application accepted it;
    * `gowin_litex.py`: LiteX toolchain settings (`GW_PLACE` / `GW_ROUTE`, `GW_SDP36`, the report's
      worst paths, extra SDC lines from modules).
  """
  @behaviour EHLS.Device

  @impl true
  def name, do: "gowin_gw5a"

  # the budget the Tang Primer 25K SoCs (50-60 MHz) are built with: the rest of the clock
  # period is left to the routing
  @impl true
  def budget, do: 12

  @impl true
  def delay_model, do: EHLS.Device.default_model()

  # UG300, 3.2: "one port cannot perform a read operation while another port performs a write operation at the same
  # address", the same address being the same 16 bits of the array
  @impl true
  def read_while_writing?, do: false
end
