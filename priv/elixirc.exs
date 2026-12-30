# elixirc, for files which call Nx as they are compiled (Nx.Defn.compile/3 below a module with a defn): Nx reads its options in its application
Application.load(:nx)
# (and a circuit by an example is made here, though the application's own compile made it too: EHLS.NxBoard)
Application.put_env(:elixir_hls, :circuits_anew, true)
Kernel.CLI.main(Enum.map(["+elixirc" | System.argv()], &String.to_charlist/1))
