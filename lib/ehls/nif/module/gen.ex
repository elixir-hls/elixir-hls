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
  def generate(dir, ebin) do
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
            f not in [:module_info, :__info__, :__ehls_local__, :__mix_recompile__?], not MapSet.member?(defs, {Lower.beam_name(f), a}),
            do: {m, f, a}

      load = fn m -> if not MapSet.member?(beam, m), do: core(m, ebin) end
      # the functions of EHLS's types as typed C (cpu/calls/, elixir-hls-dev#247): those that can be, and the reasons of the others
      {typed, untyped} = calls(dir)
      # the build's register numbers, when its hardware pass wrote them (elixir-hls-dev#250)
      regs = regs(dir)
      {functions, index, loaded} =
        Lower.lower_modules(cores, Enum.map(entries, &elem(&1, 0)) ++ exports, load, direct, typed, regs && regs.map)

      # the step functions of the callables reached, written from their MLIR
      typed_c =
        for f <- functions, k = f[:typed], uniq: true do
          desc = Enum.find_value(typed, fn {_, d} -> if d["kernel"] == k, do: d end)
          EHLS.NIF.call_source(File.read!(Path.join([dir, "calls", k <> ".mlir"])), desc)
        end

      # which ones, for mix ehls.compile's check against their Elixir functions
      used = for f <- functions, k = f[:typed], uniq: true, do: k
      if File.dir?(Path.join(dir, "calls")), do: File.write!(Path.join([dir, "calls", "used.txt"]), Enum.map_join(used, &(&1 <> "\n")))

      # the servers a placed caller calls directly: their state held by the runtime
      stores =
        for f <- functions, {:direct, _, mod, _, _, _, _, _, _} <- f.code, uniq: true do
          mod
        end
        |> Enum.sort()

      # (an entry not written as C, a NIF's stub, is left to the runtime)
      entries = Enum.filter(entries, fn {mfa, _} -> Map.has_key?(index, mfa) end)
      File.write!(Path.join(dir, "ehls_nif_module.c"), C.source(functions, index, entries, stores, slices, typed_c, regs))

      placed = for f <- functions, f.exported, into: MapSet.new(), do: {Lower.public_name(f.name), f.arity}

      # the modules reached: their own report (only those with functions in the C)
      reached =
        for m <- loaded, Enum.any?(functions, &(&1.mod == m)) do
          {m, Path.join(dir, inspect(m)), " (reached)"}
        end

      own = fn m -> if us = slices[m], do: " (its slice #{div(us, 1000)} ms)", else: "" end

      for {m, base, tag} <- Enum.map(modules, fn {m, _, base} -> {m, base, own.(m)} end) ++ reached do
        [summary | rest] = report(m, Enum.filter(functions, &(&1.mod == m)), placed, untyped)
        lines = [String.replace(summary, ":", tag <> ":", global: false) | rest]
        File.write!(base <> ".callouts", Enum.join(lines, "\n") <> "\n")
        {m, lines}
      end
    end
  end

  defp defs(core), do: MapSet.new(:cerl.module_defs(core), fn {v, _} -> :cerl.var_name(v) end)

  @doc false
  # the register numbers of the build whose hardware pass wrote <dir>/../hw/packages.json: %{map: %{gateware => %{name
  # => number}}, id: the map's identifier}, nil without the file (a CPU-only compile: nothing resolved). The identifier
  # is the one gen_csr_header.py writes into ehls_regs.h (EHLS_REGS_MAP): the first 8 hex digits of the SHA-256 of
  # "<gateware>.<name>=<number>\n" per register, in the order of their numbers
  def regs(dir) do
    pj = Path.join([dir, "..", "hw", "packages.json"])

    if File.exists?(pj) do
      rows =
        for p <- JSON.decode!(File.read!(pj)), r <- p["registers"] || [] do
          {r["index"], p["gateware"], r["name"]}
        end
        |> Enum.sort()

      map =
        Enum.reduce(rows, %{}, fn {n, gw, name}, acc ->
          Map.update(acc, String.to_atom(gw), %{String.to_atom(name) => n}, &Map.put(&1, String.to_atom(name), n))
        end)

      text = Enum.map_join(rows, fn {n, gw, name} -> "#{gw}.#{name}=#{n}\n" end)
      %{map: map, id: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower) |> binary_part(0, 8)}
    end
  end

  # the callables of <dir>/calls/: {%{{mod, name, arity} => description} of those that are typed C, the same of the
  # reasons of the others}
  defp calls(dir) do
    descs =
      for f <- Path.wildcard(Path.join([dir, "calls", "*.json"])) |> Enum.sort(), d = JSON.decode!(File.read!(f)) do
        {{Module.concat([d["module"]]), String.to_atom(d["function"]), d["arity"]}, d}
      end

    {typed, untyped} = Enum.split_with(descs, fn {_, d} -> d["skip"] == nil end)
    {Map.new(typed), Map.new(untyped, fn {k, d} -> {k, d["skip"]} end)}
  end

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
  defp report(mod, functions, placed, untyped) do
    file = source(mod)
    typed = Enum.count(functions, & &1[:typed])

    # register numbers (elixir-hls-dev#250): by the build, and looked up in the C by a name in a term
    by_number = for f <- functions, {_, :reg_const, _} <- f.calls, do: 1
    looked_up = for f <- functions, {_, :reg_lookup, _} <- f.calls, do: 1

    regs =
      if by_number != [] or looked_up != [],
        do: "; registers: #{length(by_number)} by number, #{length(looked_up)} looked up in the C",
        else: ""

    summary =
      "#{inspect(mod)}: #{Enum.count(functions, &is_nil(&1.beam))} functions as C" <>
        if(typed > 0, do: " (#{typed} typed)", else: "") <> ", #{Enum.count(functions, & &1.beam)} in the BEAM" <> regs

    # one of EHLS's types that stays term-level C: why it is not typed
    plain =
      for f <- functions, f.beam == nil, why = untyped[{f.mod, Lower.public_name(f.name), f.arity}] do
        "#{file}:#{f.line}: #{Lower.public_name(f.name)}/#{f.arity}: term-level C, not typed (#{why})"
      end

    lines =
      plain ++
        for f <- functions, {line, kind, what} <- f.calls, text = describe(kind, what, placed), text != nil do
          "#{file}:#{line}: #{Lower.public_name(f.name)}/#{f.arity}: #{text}"
        end

    [summary | Enum.uniq(lines)]
  end

  defp describe(:reg_const, _, _placed), do: nil
  defp describe(:reg_lookup, _, _placed), do: ":hw_kernels.reg/2 on names in terms: looked up in the C (the build's registers)"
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

  defp source(mod), do: Lower.source(mod)
end
