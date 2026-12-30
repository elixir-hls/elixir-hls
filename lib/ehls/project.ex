defmodule EHLS.Project do
  @moduledoc """
  The application the Mix tasks build: its name, directory, start module, settings (`config :elixir_hls`) and
  target (`EHLS.Target`).

      config :elixir_hls,
        target: :tang25k_riscv, # the board (else the only target among the dependencies)
        start: MyApp,           # the module whose start/0 runs on the board (else the app's name camelized)
        gowin: [place: 2],      # the target's own options (here Gowin's placement)
        blocks: [:ehls_blocks]   # the block packages (else every dependency that is one)

  The machine's paths (`GOWIN_HOME`, `CIRCT_BIN`, ...) are not here but in `EHLS.Machine`.
  """

  @enforce_keys [:app, :root, :build, :start, :config, :target]
  defstruct [:app, :root, :build, :start, :config, :target]

  @type t :: %__MODULE__{
          app: atom,
          root: Path.t(),
          build: Path.t(),
          start: module,
          config: keyword,
          target: module
        }

  @doc """
  The current Mix project, its dependencies and itself compiled and its config loaded. Option `start:` (a module's
  name, as given to the tasks' `--start`) runs that module instead of the configured one.
  """
  def load!(opts \\ []) do
    Mix.Task.run("compile", [])
    from_mix() |> with_start(opts[:start])
  end

  @doc false
  # the start module given by name (`--start FMDemo`), else the project's
  def with_start(project, nil), do: project

  def with_start(project, name) do
    name = String.replace_prefix(name, "Elixir.", "")

    unless name =~ ~r/^[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)*$/,
      do: Mix.raise("--start #{name}: not a module's name (like MyApp or MyApp.Demo)")

    %{project | start: Module.concat([name])}
  end

  @doc false
  # the current Mix project as it is (no compile): for the tests and the tasks after their compile
  def from_mix(target \\ nil) do
    app = Mix.Project.config()[:app] || Mix.raise("this directory is not a Mix project of an application")
    root = File.cwd!()
    config = Application.get_all_env(:elixir_hls)

    %__MODULE__{
      app: app,
      root: root,
      build: Path.join(root, "build"),
      start: config[:start] || Module.concat([Macro.camelize(Atom.to_string(app))]),
      config: config,
      target: target || EHLS.Target.find!(config[:target])
    }
  end

  @doc """
  The block packages of the application, each after those it depends on: `config :elixir_hls, blocks:`, else every
  dependency that depends on elixir-hls, itself or through another, but the boards and the runtimes.
  """
  def blocks(project), do: project.config[:blocks] || derived_blocks()

  defp derived_blocks do
    tree = Mix.Project.deps_tree()
    others = for {app, _} <- EHLS.Target.implementing([EHLS.Target, EHLS.Runtime]), do: app
    reaches? = fn reaches?, app -> Enum.any?(tree[app] || [], &(&1 == :elixir_hls or reaches?.(reaches?, &1))) end
    in_order(Enum.sort(for {app, _} <- tree, app not in others, reaches?.(reaches?, app), do: app), tree, [])
  end

  @doc false
  def in_order([], _tree, done), do: Enum.reverse(done)

  def in_order(todo, tree, done) do
    {ready, rest} = Enum.split_with(todo, fn a -> Enum.all?(tree[a] || [], &(&1 not in todo)) end)
    if ready == [], do: Enum.reverse(done) ++ todo, else: in_order(rest, tree, Enum.reverse(ready) ++ done)
  end

  @doc "The directory of a dependency, or nil."
  def dep_path(name), do: Mix.Project.deps_paths()[name]

  @doc "The directories of the dependencies, `name => directory`."
  def deps, do: Mix.Project.deps_paths()
end
