defmodule EHLS.NIF.Module.Wrap do
  @moduledoc false
  # `use EHLS, on: ...` on a module (EHLS.NIF.Module): at compile time only; the board runs EHLS.NIF.Module.run/3.

  @callbacks [init: 1, handle_call: 3, handle_cast: 2, handle_info: 2, handle_continue: 2, terminate: 2]

  # GenServer's other callbacks and what `use GenServer` defines: left as written (run by gen_server, or rarely)
  @kept [child_spec: 1, code_change: 3, format_status: 1, format_status: 2]

  def callbacks, do: @callbacks

  # use EHLS, on: ... (EHLS.Compiler.using/2)
  def using(on, direct, slice_ms, caller) do
    unless on in [:nif, :beam, :cpu],
      do: raise(ArgumentError, "use EHLS, on: is :nif, :beam or :cpu for a module (its functions on the CPU), not #{inspect(on)}")

    unless is_boolean(direct),
      do: raise(ArgumentError, "use EHLS, direct: is true or false (a placed GenServer called directly), not #{inspect(direct)}")

    unless slice_ms == nil or (is_integer(slice_ms) and slice_ms in 1..1000),
      do: raise(ArgumentError, "use EHLS, slice_ms: is 1 to 1000 (milliseconds, the module's C's slice), not #{inspect(slice_ms)}")

    Module.put_attribute(caller.module, :ehls_nif_module_on, on)
    Module.put_attribute(caller.module, :ehls_nif_module_direct, direct)
    Module.put_attribute(caller.module, :ehls_nif_module_slice_ms, slice_ms)
    quote do: @before_compile EHLS.NIF.Module.Wrap
  end

  defmacro __before_compile__(env) do
    on = Module.get_attribute(env.module, :ehls_nif_module_on)
    code = if on == :cpu, do: EHLS.cpu_code(), else: on

    # mix ehls.compile --target cpu: the module's C is written from its .beam (EHLS.NIF.Module.Gen); a module kept in the
    # BEAM is marked too, so that a placed module's C does not take it in
    if System.get_env("EHLS_TARGET") == "cpu" do
      if dir = EHLS.out_dir(env.module) do
        File.mkdir_p!(dir)
        # named as the module is (Foo.Bar and FooBar apart)
        base = inspect(env.module)
        direct = Module.get_attribute(env.module, :ehls_nif_module_direct) == true
        File.write!(Path.join(dir, base <> ".nif_module"),
                    JSON.encode!(%{module: Atom.to_string(env.module), on: Atom.to_string(code), direct: direct,
                                   slice_ms: Module.get_attribute(env.module, :ehls_nif_module_slice_ms)}))
      end
    end

    # on the host, as written: marked in the .beam, for the tests that watch what it calls (EHLS.TypeCheck)
    if EHLS.Compiler.on_host?() do
      Module.register_attribute(env.module, :ehls_on, persist: true)
      Module.put_attribute(env.module, :ehls_on, code)
    end

    # wrapped for a runtime, and always in the --target cpu build: the .beam the C is written from is the board's
    if code == :nif and (EHLS.runtime() != nil or System.get_env("EHLS_TARGET") == "cpu"), do: wrap(env), else: nil
  end

  # the callbacks and the other public functions renamed __ehls_beam_<name> (their Elixir, as written), each a wrapper
  # running the C (a call from the BEAM enters the C there); and __ehls_local__/2, by which a call-out reaches any
  # function of the module (private ones too)
  defp wrap(env) do
    mod = env.module

    public =
      for {name, arity} <- Enum.sort(Module.definitions_in(mod, :def)),
          {name, arity} not in @callbacks and {name, arity} not in @kept,
          not String.starts_with?(Atom.to_string(name), "__"),
          # a default argument's clause (it calls the whole function, wrapped) stays
          not defaults_stub?(mod, {name, arity}),
          # a NIF's stub (:erlang.nif_error): the runtime's NIF, not C
          not nif_stub?(mod, {name, arity}),
          do: {name, arity}

    wrapped = Enum.filter(@callbacks, &Module.defines?(mod, &1)) ++ public
    ws = MapSet.new(wrapped)

    # the module's other functions that call a wrapped one: rewritten to call its Elixir (renamed), as the renamed do,
    # so that the Elixir stays Elixir (the BEAM's own run, the oracle of the C)
    others =
      for {name, arity} <- Enum.sort(Module.definitions_in(mod)), {name, arity} not in ws,
          # a default argument's clause (super) stays as it is: it calls the wrapper
          not defaults_stub?(mod, {name, arity}),
          {:v1, kind, _, clauses} = Module.get_definition(mod, {name, arity}),
          kind in [:def, :defp], Enum.any?(clauses, fn {_, _, _, body} -> rewrite(body, ws) != body end) do
        Module.delete_definition(mod, {name, arity})
        for c <- clauses, do: clause(kind, name, c, ws)
      end

    renamed =
      for {name, arity} <- wrapped do
        {:v1, kind, _meta, clauses} = Module.get_definition(mod, {name, arity})
        Module.delete_definition(mod, {name, arity})
        beam = :"__ehls_beam_#{name}"

        defs =
          for {cmeta, cargs, guards, body} <- clauses do
            body = rewrite(body, ws)
            # `when a when b`: the guards nested to the right, as the parser gives them
            head =
              case Enum.reverse(guards) do
                [] -> {beam, cmeta, cargs}
                [last | rest] -> {:when, cmeta, [{beam, cmeta, cargs}, Enum.reduce(rest, last, &{:when, cmeta, [&1, &2]})]}
              end
            quote do: unquote(kind)(unquote(head), do: unquote(body))
          end

        args = Macro.generate_arguments(arity, __MODULE__)

        wrapper =
          quote do
            def unquote(name)(unquote_splicing(args)), do: EHLS.NIF.Module.run(__MODULE__, unquote(name), [unquote_splicing(args)])
          end

        {name, arity, beam, defs ++ [wrapper]}
      end

    locals =
      for {name, arity} <- Module.definitions_in(mod),
          {:v1, kind, _, _} = Module.get_definition(mod, {name, arity}),
          kind in [:def, :defp] do
        {name, arity}
      end

    # the rewritten ones, defined again below
    locals = locals ++ for(defs <- others, [{_, _, name, arity} | _] = [hd(defs)], do: {name, arity})

    # the renamed callbacks by their new names (the C's functions are the .beam's)
    locals = locals ++ for({_, arity, beam, _} <- renamed, do: {beam, arity})

    dispatch =
      for {name, arity} <- Enum.uniq(locals) do
        args = Macro.generate_arguments(arity, __MODULE__)
        quote do
          def __ehls_local__(unquote(name), [unquote_splicing(args)]), do: unquote(name)(unquote_splicing(args))
        end
      end

    emit(renamed, Enum.map(others, fn defs -> Enum.map(defs, &elem(&1, 0)) end), dispatch)
  end

  # a clause again, its body rewritten: {code, kind, name, arity}
  defp clause(kind, name, {cmeta, cargs, guards, body}, ws) do
    head =
      case Enum.reverse(guards) do
        [] -> {name, cmeta, cargs}
        [last | rest] -> {:when, cmeta, [{name, cmeta, cargs}, Enum.reduce(rest, last, &{:when, cmeta, [&1, &2]})]}
      end

    {quote(do: unquote(kind)(unquote(head), do: unquote(rewrite(body, ws)))), kind, name, length(cargs)}
  end

  # local calls of a wrapped function: of its renamed Elixir (a bitstring's specifiers, size(n) and the like, are not
  # calls: only their expressions)
  defp rewrite({:"::", m, [value, spec]}, ws), do: {:"::", m, [rewrite(value, ws), rewrite_spec(spec, ws)]}

  # a local capture, &foo/1
  defp rewrite({:&, m, [{:/, m2, [{n, m3, ctx}, a]}]} = t, ws) when is_atom(n) and is_atom(ctx) and is_integer(a) do
    if MapSet.member?(ws, {n, a}), do: {:&, m, [{:/, m2, [{:"__ehls_beam_#{n}", m3, ctx}, a]}]}, else: t
  end

  defp rewrite({n, m, args}, ws) when is_atom(n) and is_list(m) and is_list(args) do
    n = if MapSet.member?(ws, {n, length(args)}), do: :"__ehls_beam_#{n}", else: n
    {n, m, rewrite(args, ws)}
  end

  defp rewrite({f, m, args}, ws) when is_list(args), do: {rewrite(f, ws), m, rewrite(args, ws)}
  defp rewrite({a, b}, ws), do: {rewrite(a, ws), rewrite(b, ws)}
  defp rewrite(l, ws) when is_list(l), do: Enum.map(l, &rewrite(&1, ws))
  defp rewrite(t, _ws), do: t

  defp rewrite_spec({:-, m, [a, b]}, ws), do: {:-, m, [rewrite_spec(a, ws), rewrite_spec(b, ws)]}
  defp rewrite_spec({n, m, args}, ws) when is_atom(n) and is_list(args), do: {n, m, rewrite(args, ws)}
  defp rewrite_spec(t, _ws), do: t

  # a NIF's stub: every way through every clause ends in :erlang.nif_error (Lower's rule on the Core: a block's last
  # expression, every clause of a case)
  defp nif_stub?(mod, fa) do
    {:v1, _, _, clauses} = Module.get_definition(mod, fa)
    Enum.all?(clauses, fn {_, _, _, body} -> stub_body?(body) end)
  end

  defp stub_body?({{:., _, [:erlang, :nif_error]}, _, _}), do: true
  defp stub_body?({:__block__, _, [_ | _] = exprs}), do: stub_body?(List.last(exprs))
  defp stub_body?({:case, _, [_, [do: clauses]]}), do: Enum.all?(clauses, fn {:->, _, [_, b]} -> stub_body?(b) end)
  defp stub_body?(_), do: false

  defp defaults_stub?(mod, fa) do
    {:v1, _, _, clauses} = Module.get_definition(mod, fa)

    Enum.any?(clauses, fn {_, _, _, body} ->
      {_, found} = Macro.prewalk(body, false, fn
        {:super, _, _} = t, _ -> {t, true}
        t, acc -> {t, acc}
      end)

      found
    end)
  end

  defp emit(renamed, others, dispatch) do
    quote do
      unquote_splicing(Enum.flat_map(renamed, fn {_, _, _, code} -> code end))
      unquote_splicing(List.flatten(others))
      @doc false
      unquote_splicing(dispatch)
    end
  end
end
