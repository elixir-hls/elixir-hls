defmodule Mix.Tasks.Ehls.Clean do
  @shortdoc "Removes what mix ehls.build made (build/), so the next build makes all of it"
  @moduledoc """
  Removes the application's build directory, `build/`: every step's outputs and what `EHLS.Build` recorded of
  them, so the next `mix ehls.build` runs every step (on the Tang Primer 25K a few minutes for the SoC):

      mix ehls.clean

  What the board's flash holds is recorded in the user's cache (`EHLS.Flash`), not in `build/`, and stays.
  `mix ehls.build --force` builds every step again without removing anything first.
  """
  use Mix.Task

  @impl true
  def run(_argv), do: clean(EHLS.Project.load!())

  @doc false
  def clean(project) do
    if File.exists?(project.build) do
      File.rm_rf!(project.build)
      Mix.shell().info("removed #{Path.relative_to_cwd(project.build)}")
    else
      Mix.shell().info("nothing to remove (no #{Path.relative_to_cwd(project.build)})")
    end
  end
end
