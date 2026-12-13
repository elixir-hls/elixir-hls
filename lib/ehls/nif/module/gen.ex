defmodule EHLS.NIF.Module.Gen do
  @moduledoc false
  # mix ehls.compile --target cpu: the modules placed with `use EHLS, on: :nif` (their `<base>.nif_module` in the output
  # directory) as C, from their .beam's Core Erlang: `<dir>/ehls_nif_module.c` (included in gen/ehls_nif_kernels.c by
  # EHLS.NIF.registry/1) and, per module, `<Module>.callouts`: where the C leaves for the BEAM.
  #
  # What they reach is C too: a module of the build (the application's and packages', compiled into `ebin`, and
  # elixir-hls' own) is loaded when one of its functions is called, unless it is kept in the BEAM (`on: :beam`, its
  # marker too). Elixir's and OTP's modules are not: on the board they are AtomVM's own (a BIF / NIF, else a call-out).

  alias EHLS.NIF.Module.{C, Lower}

  # dir: the cpu output directory; ebin: where the modules were compiled. [{module, report lines}]
  def generate(dir, ebin, slice_us) do
    marks =
      for marker <- Path.wildcard(Path.join(dir, "*.nif_module")) |> Enum.sort() do
        m = JSON.decode!(File.read!(marker))
        {String.to_atom(m["module"]), m["on"] || "nif", Path.rootname(marker), m["direct"] == true, m["slice_ms"]}
      end

    modules = for {mod, "nif", base, _, _} <- marks, do: {mod, core!(mod, ebin), base}
    beam = for {mod, "beam", _, _, _} <- marks, into: MapSet.new(), do: mod
    # the servers declared to be called directly (use EHLS, on: :nif, direct: true)
    direct = for {mod, "nif", _, true, _} <- marks, into: MapSet.new(), do: mod
    # the modules' own slices (use EHLS, on: :nif, slice_ms: n), in microseconds: a run entered at the module takes it
    slices = for {mod, "nif", _, _, ms} <- marks, is_integer(ms), into: %{}, do: {mod, ms * 1000}

    if modules == [] do
      File.rm(Path.join(dir, "ehls_nif_module.c"))
      []
    else
      cores = for {m, core, _} <- modules, do: {m, core}

      # the callbacks each module defines: their Elixir as renamed (__ehls_beam_<name>) when the module was built with a
      # runtime, else as written; and its other functions wrapped (EHLS.NIF.Module.Wrap), each an entry of the C
      entries =
        for {m, core, _} <- modules, defs = defs(core), {f, arity} <- Enum.sort(defs),
            name = Lower.public_name(f),
            ({name, arity} in EHLS.NIF.Module.Wrap.callbacks() and
               (f != name or not MapSet.member?(defs, {Lower.beam_name(name), arity}))) or
              (f != name and MapSet.member?(MapSet.new(:cerl.module_exports(core), &:cerl.var_name/1), {name, arity})) do
          {{m, f, arity}, {name, arity}}
        end

      # also every exported function of the modules (a module without callbacks, called from another's C), but the
      # wrappers (their renamed Elixir is the function)
      exports =
        for {m, core, _} <- modules, defs = defs(core), e <- :cerl.module_exports(core), {f, a} = :cerl.var_name(e),
            f not in [:module_info, :__info__, :__ehls_local__], not MapSet.member?(defs, {Lower.beam_name(f), a}),
            do: {m, f, a}

      load = fn m -> if not MapSet.member?(beam, m), do: core(m, ebin) end
      {functions, index, loaded} = Lower.lower_modules(cores, Enum.map(entries, &elem(&1, 0)) ++ exports, load, direct)

      # the servers a placed caller calls directly: their state held by the runtime
      stores =
        for f <- functions, {:direct, _, mod, _, _, _, _, _, _} <- f.code, uniq: true do
          mod
        end
        |> Enum.sort()

      # (an entry not written as C, a NIF's stub, is left to the runtime)
      entries = Enum.filter(entries, fn {mfa, _} -> Map.has_key?(index, mfa) end)
      File.write!(Path.join(dir, "ehls_nif_module.c"), C.source(functions, index, entries, slice_us, stores, slices))

      placed = for f <- functions, f.exported, into: MapSet.new(), do: {Lower.public_name(f.name), f.arity}

      # the modules reached: their own report (only those with functions in the C)
      reached =
        for m <- loaded, Enum.any?(functions, &(&1.mod == m)) do
          {m, Path.join(dir, inspect(m)), " (reached)"}
        end

      own = fn m -> if us = slices[m], do: " (its slice #{div(us, 1000)} ms)", else: "" end

      for {m, base, tag} <- Enum.map(modules, fn {m, _, base} -> {m, base, own.(m)} end) ++ reached do
        [summary | rest] = report(m, Enum.filter(functions, &(&1.mod == m)), placed)
        lines = [String.replace(summary, ":", tag <> ":", global: false) | rest]
        File.write!(base <> ".callouts", Enum.join(lines, "\n") <> "\n")
        {m, lines}
      end
    end
  end

  defp defs(core), do: MapSet.new(:cerl.module_defs(core), fn {v, _} -> :cerl.var_name(v) end)

  # a reached module's Core: from the build's .beam, else elixir-hls' own; nil for any other (Elixir's, OTP's) or one
  # without debug_info
  defp core(mod, ebin) do
    own = Path.dirname(:code.which(EHLS))

    beam =
      Enum.find([Path.join(ebin, "#{mod}.beam"), Path.join(own, "#{mod}.beam")], &File.exists?/1)

    with path when is_binary(path) <- beam,
         {:ok, {^mod, [debug_info: {:debug_info_v1, backend, data}]}} <- :beam_lib.chunks(String.to_charlist(path), [:debug_info]),
         {:ok, core} <- backend.debug_info(:core_v1, mod, data, []) do
      core
    else
      _ -> nil
    end
  end

  defp core!(mod, ebin) do
    beam = Path.join(ebin, Atom.to_string(mod) <> ".beam")

    with {:ok, {^mod, [debug_info: {:debug_info_v1, backend, data}]}} <- :beam_lib.chunks(String.to_charlist(beam), [:debug_info]),
         {:ok, core} <- backend.debug_info(:core_v1, mod, data, []) do
      core
    else
      other -> raise ArgumentError, "#{inspect(mod)} (on: :nif): no Core Erlang from #{beam}: #{inspect(other)}"
    end
  end

  # file:line: what, per function of the module that is not all C
  defp report(mod, functions, placed) do
    file = source(mod)

    summary =
      "#{inspect(mod)}: #{Enum.count(functions, &is_nil(&1.beam))} functions as C, " <>
        "#{Enum.count(functions, & &1.beam)} in the BEAM"

    lines =
      for f <- functions, {line, kind, what} <- f.calls, text = describe(kind, what, placed), text != nil do
        "#{file}:#{line}: #{Lower.public_name(f.name)}/#{f.arity}: #{text}"
      end

    [summary | Enum.uniq(lines)]
  end

  defp describe(:beam, reason, _placed), do: "runs in the BEAM (#{reason})"
  defp describe(:beam_clause, reason, _placed), do: "this clause runs in the BEAM (#{reason})"
  defp describe(:callout, why, _placed), do: "a call-out (#{why})"
  defp describe(:direct, name, _placed), do: "GenServer.call(#{inspect(name)}, _, :infinity) as a direct call of its handle_call/3"

  defp describe(:by_message, {name, why}, _placed),
    do: "GenServer.call(#{inspect(name)}, _, :infinity) by message (#{why})"

  # a module held in a term: a placed module's C when it is one (not listed), else a BIF / NIF, else a call-out
  defp describe(:ext_var, {f, a}, placed) do
    unless MapSet.member?(placed, {f, a}),
      do: "?.#{f}/#{a} on a module in a term: in the C if the runtime has it as a BIF / NIF, else a call-out"
  end

  # the fallback of a map's field access on another term (never taken on a map)
  defp describe(:ext, {:elixir_erl_pass, _, _}, _placed), do: nil

  defp describe(:ext, {m, f, a}, _placed) do
    name = if String.starts_with?(Atom.to_string(m), "Elixir."), do: inspect(m), else: ":#{m}"

    cond do
      String.starts_with?(Atom.to_string(m), "Elixir.") -> "a call-out (#{name}.#{f}/#{a})"
      m == :erlang -> nil
      true -> "#{name}.#{f}/#{a}: in the C if the runtime has it as a BIF / NIF, else a call-out"
    end
  end

  defp source(mod) do
    case :code.which(mod) do
      path when is_list(path) ->
        case :beam_lib.chunks(path, [:compile_info]) do
          {:ok, {_, [compile_info: info]}} -> info |> Keyword.get(:source, ~c"?") |> to_string() |> Path.relative_to_cwd()
          _ -> "?"
        end

      _ ->
        "?"
    end
  end
end
