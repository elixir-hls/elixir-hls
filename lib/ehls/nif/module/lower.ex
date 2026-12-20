defmodule EHLS.NIF.Module.Lower do
  @moduledoc false
  # Core Erlang -> the IR of a module placed as C (EHLS.NIF.Module). One IR function per Core function:
  #
  #   %{id, mod, name, arity, nslots, code, beam: nil | reason, calls: [...], line}
  #
  # Slots are the frame's terms (slot 0 the frame's header, 1..arity the arguments); every value is an Erlang term.
  # Operands: {:s, slot} | {:i, imm}, imm = {:int, n} (a small integer) | {:atom, a} | :enil (the empty list).
  #
  # Instructions (C written by EHLS.NIF.Module.C):
  #   {:label, l}  {:goto, l}  {:move, d, op}  {:ret, op}  {:raise, op}   (class error)
  #   {:tuple, d, [op]}  {:cons, d, h, t}  {:int, d, n}  {:binlit, d, bytes}  {:map_new, d}
  #   {:map_put, d, map, k, v, :assoc | :exact, exc}  {:bin_build, d, [seg], exc}
  #   {:map_get_default, d, map, k, default, exc}
  #   {:call, d, fid, [op], p, exc}       a function of the C (its own, or of a module placed too)
  #   {:tail_self, [op], p}               a call of itself last: the arguments set, from the top
  #   {:ext, d, m, f, [op], p, exc}       a BIF / NIF of the runtime, else a call-out
  #   {:ext_var, d, mop, f, [op], p, exc} the same on a module held in a term (a module placed too: its C)
  #   {:callout, d, m, f, [op], p}        always a call-out
  #   {:typed, d, kernel, args, used, ret} a callable's step function (elixir-hls-dev#247), its arguments in slots 1..
  #   {:reg_index, d, [pkg, name]}        :hw_kernels.reg/2 on names in terms: the build's number (elixir-hls-dev#250)
#   {:direct, d, mod, name, fid, lreq, ls, lf, p}
#                                       GenServer.call(name, slot lreq, :infinity) on mod, a server placed too: its
#                                       handle_call/3 (fid) run here on its state held by the runtime (EHLS.NIF.Module),
#                                       ls / lf slots for the state loaded and the From
  #   tests, to l when not: {:t_eq, op, op, l} {:t_tuple, op, n, l} {:t_cons, op, l} {:t_nil, op, l} {:t_map, op, l}
  #     {:t_true, op, l}  {:get_elem, d, op, i}  {:get_hd, d, op}  {:get_tl, d, op}  {:map_find, d, map, k, l}
  #     {:bin_match, op, [seg], l}
  # exc: nil (the exception goes on) or a label (in a guard: the clause does not match). p: the call's place (its
  # number in the function), where the C stops and goes on.

  @small 0x7FFFFFF

  # ---- the modules

  # modules: [{module, core}] placed; load: module -> core | nil, the Core of a module they reach (EHLS.NIF.Module.Gen:
  # a module of the build, not kept in the BEAM). -> {[function], index %{{mod, name, arity} => id}, [module loaded]}
  # typed: the callables (a defhls as typed C, elixir-hls-dev#247), {mod, name, arity} => their description: such a
  # function reached is a call of its step function, its Core not lowered (nor walked)
  # regs: the build's register numbers (hw/packages.json, elixir-hls-dev#250), %{gateware => %{name => number}}, or nil
  # when there is none: :hw_kernels.reg/2 with a literal package and name is the number, with names in terms a lookup
  # in the C (EHLS.NIF.Module.C)
  def lower_modules(modules, entries, load \\ fn _ -> nil end, direct \\ MapSet.new(), typed \\ %{}, regs \\ nil) do
    placed = MapSet.new(modules, &elem(&1, 0))

    st0 = %{defs: %{}, exported: MapSet.new(), mods: MapSet.new(), loaded: [], load: load, var_fas: MapSet.new(),
            placed: placed, typed: typed}

    st = Enum.reduce(modules, st0, &add_module/2)

    {reach, st} = walk(Enum.filter(entries, &Map.has_key?(st.defs, &1)), MapSet.new(), [], st)
    index = reach |> Enum.with_index() |> Map.new()

    # the modules with a dispatcher of their own (__ehls_local__): the placed ones, not those reached; the servers among
    # them (a handle_call/3 of their own), which a placed caller's GenServer.call reaches directly
    {servers, by_message} = servers(st.defs, placed, direct)
    ctx = %{defs: st.defs, index: index, exported: st.exported, placed: placed, servers: servers, by_message: by_message,
            regs: regs}

    functions =
      for {{mod, name, arity} = key, id} <- Enum.with_index(reach) do
        case typed_desc(st, key) do
          nil -> lower_function(key, id, Map.fetch!(st.defs, key), ctx)
          desc -> typed_function(desc, arity, Map.fetch!(st.defs, key))
        end
        |> Map.merge(%{id: id, mod: mod, name: name, arity: arity, exported: MapSet.member?(ctx.exported, {mod, {name, arity}})})
      end

    {stranded(functions, ctx), index, Enum.reverse(st.loaded)}
  end

  # A function of a reached module that runs in the BEAM and is private has no way there (no __ehls_local__): its
  # callers run in the BEAM too, up to the exported ones (called out by name), until none is left.
  defp stranded(functions, ctx) do
    dead = for f <- functions, f.beam && beam_way(ctx, f.mod, f.name, f.arity) == nil, into: MapSet.new(), do: f.id

    stranded =
      for f <- functions, f.beam == nil, Enum.any?(f.code, &calls_dead?(&1, dead)), do: f

    case stranded do
      [] ->
        functions

      _ ->
        ids = MapSet.new(stranded, & &1.id)

        functions
        |> Enum.map(fn f ->
          if MapSet.member?(ids, f.id) do
            reason = "it calls a private function that runs in the BEAM"
            Map.merge(f, beam_stub(ctx, f.mod, f.name, f.arity, reason, f.line, f.line))
          else
            f
          end
        end)
        |> stranded(ctx)
    end
  end

  defp calls_dead?({:call, _, fid, _, _, _}, dead), do: MapSet.member?(dead, fid)
  defp calls_dead?(_, _), do: false

  # how the C calls a function in the BEAM: a placed module's __ehls_local__ (any function), else by its name when
  # exported, else none (nil)
  defp beam_way(ctx, mod, name, arity) do
    cond do
      MapSet.member?(ctx.placed, mod) -> :local
      MapSet.member?(ctx.exported, {mod, {name, arity}}) -> :apply
      true -> nil
    end
  end

  # the call-out that runs the function {mod, name} in the BEAM on the argument list in slot list, its value into d
  defp beam_callout(ctx, mod, name, arity, d, list, p) do
    case beam_way(ctx, mod, name, arity) do
      :local -> {:callout, d, mod, :__ehls_local__, [{:i, {:atom, name}}, list], p}
      :apply -> {:callout, d, :erlang, :apply, [{:i, {:atom, mod}}, {:i, {:atom, name}}, list], p}
      nil -> {:raise, {:i, {:atom, :undef}}}
    end
  end

  # a function wholly in the BEAM: its arguments as a list, the call-out
  defp beam_stub(ctx, mod, name, arity, reason, l, fline) do
    args = for i <- 1..arity//1, do: {:s, i}
    list = {:s, arity + 1}
    code = [{:label, :entry}] ++ list_code(args, arity + 1, arity + 2) ++
      [beam_callout(ctx, mod, name, arity, arity + 2, list, 1), {:ret, {:s, arity + 2}}]

    %{nslots: arity + 2, code: code, beam: reason, calls: [{l || fline || 0, :beam, reason}]}
  end

  # a NIF's stub (it calls erlang:nif_error): not written as C, so that a call of it is the runtime's NIF (:ext)
  defp add_module({mod, core}, st) do
    defs =
      for {fv, fun} <- :cerl.module_defs(core), not nif_stub?(fun), into: st.defs,
          do: {Tuple.insert_at(:cerl.var_name(fv), 0, mod), fun}
    exported = for e <- :cerl.module_exports(core), into: st.exported, do: {mod, :cerl.var_name(e)}
    %{st | defs: defs, exported: exported, mods: MapSet.put(st.mods, mod)}
  end

  # a NIF's stub: every way through it ends in erlang:nif_error (a case's other clauses only the compiler's match_fail);
  # a function with nif_error on one branch among others is an ordinary function
  defp nif_stub?(fun), do: stub_body?(:cerl.fun_body(fun))

  defp stub_body?(t) do
    case :cerl.type(t) do
      :call ->
        m = :cerl.call_module(t)
        n = :cerl.call_name(t)
        :cerl.is_c_atom(m) and :cerl.is_c_atom(n) and :cerl.atom_val(m) == :erlang and :cerl.atom_val(n) == :nif_error

      :case ->
        bodies = for c <- :cerl.case_clauses(t), do: :cerl.clause_body(c)
        stubs = Enum.filter(bodies, &stub_body?/1)
        stubs != [] and Enum.all?(bodies, &(stub_body?(&1) or match_fail?(&1)))

      :let -> stub_body?(:cerl.let_body(t))
      :seq -> stub_body?(:cerl.seq_body(t))
      _ -> false
    end
  end

  defp match_fail?(t),
    do: :cerl.type(t) == :primop and :cerl.atom_val(:cerl.primop_name(t)) == :match_fail

  # a module the functions reach, looked at once: its Core added when the loader has it
  defp reach_module(mod, st) do
    cond do
      MapSet.member?(st.mods, mod) -> st
      core = st.load.(mod) -> add_module({mod, core}, %{st | loaded: [mod | st.loaded]})
      true -> %{st | mods: MapSet.put(st.mods, mod)}
    end
  end

  # the functions the entries reach: local applies, remote calls (a module of the build loaded on the way), and on a
  # module held in a term every loaded module's exported function of that name and arity
  defp walk([], _seen, acc, st), do: {Enum.reverse(acc), st}

  defp walk([key | rest], seen, acc, st) do
    cond do
      MapSet.member?(seen, key) or not Map.has_key?(st.defs, key) ->
        walk(rest, seen, acc, st)

      typed_desc(st, key) ->
        # typed C: what its Core calls is not reached through it
        walk(rest, MapSet.put(seen, key), [key | acc], st)

      true ->
        walk_function(key, rest, seen, acc, st)
    end
  end

  defp walk_function(key, rest, seen, acc, st) do
    {mod, _, _} = key
    fun = Map.fetch!(st.defs, key)
    loaded_before = st.loaded

    {callees, st} =
      :cerl_trees.fold(
        fn t, {cs, st} ->
          case :cerl.type(t) do
            :apply ->
              op = :cerl.apply_op(t)

              if :cerl.is_c_var(op) and is_tuple(:cerl.var_name(op)) do
                {f, a} = :cerl.var_name(op)
                {[canon(st, {mod, f, a}) | cs], st}
              else
                {cs, st}
              end

            :call ->
              m = :cerl.call_module(t)
              f = :cerl.call_name(t)
              a = :cerl.call_arity(t)

              cond do
                not :cerl.is_c_atom(f) ->
                  {cs, st}

                :cerl.is_c_atom(m) ->
                  m = :cerl.atom_val(m)
                  st = reach_module(m, st)
                  {[canon(st, {m, :cerl.atom_val(f), a}) | cs], st}

                true ->
                  fa = {:cerl.atom_val(f), a}
                  {var_keys(st, fa) ++ cs, %{st | var_fas: MapSet.put(st.var_fas, fa)}}
              end

            :literal ->
              # a module of the build named by an atom: a call on a module held in a term may be one of its
              {cs, Enum.reduce(literal_atoms(:cerl.concrete(t)), st, &reach_module/2)}

            _ ->
              {cs, st}
          end
        end,
        {[], st},
        fun
      )

    # a module loaded just now: its functions a call on a module held in a term (seen so far) may reach
    new = st.loaded -- loaded_before
    late = for m <- new, {f, a} <- st.var_fas, k <- var_keys(st, {f, a}), elem(k, 0) == m, do: k

    walk(rest ++ callees ++ late, MapSet.put(seen, key), [key | acc], st)
  end

  # the callable of a function (a placed module's renamed one by its public name), nil when it has none
  defp typed_desc(st, {m, f, a}) do
    name = if MapSet.member?(st.placed, m), do: public_name(f), else: f
    Map.get(st.typed, {m, name, a})
  end

  # a function that is a call of its typed C: the arguments in slots 1..arity, the result in the next. A value its
  # types do not describe (a tuple of another size, a leaf not an integer of at most 64 bits) raises function_clause
  # (EHLS.NIF.Module.C), where the Elixir function may raise function_clause, badmatch or badarith, or cut a bigint:
  # such a value is a design bug (dev-notes decisions.md, numbers), not compared
  defp typed_function(desc, arity, fun) do
    d = arity + 1

    %{nslots: d, beam: nil, calls: [], line: line(fun) || 0, typed: desc["kernel"],
      code: [{:label, :entry}, {:typed, d, desc["kernel"], desc["args"], desc["used"] || Enum.map(desc["args"], fn _ -> true end), desc["ret"]}, {:ret, {:s, d}}]}
  end

  # A function of a placed module is its C entry too (EHLS.NIF.Module.Wrap): its Elixir renamed __ehls_beam_<name>, the
  # name a wrapper that runs the C. Every call of it in the C is a call of the renamed one.
  defp canon(st, {m, f, a} = key) do
    renamed = {m, beam_name(f), a}
    if MapSet.member?(st.placed, m) and Map.has_key?(st.defs, renamed), do: renamed, else: key
  end

  @doc false
  def beam_name(f), do: :"__ehls_beam_#{f}"

  # the name a function is called by: __ehls_beam_<name> is <name>
  @doc false
  def public_name(f) do
    case Atom.to_string(f) do
      "__ehls_beam_" <> n -> String.to_atom(n)
      _ -> f
    end
  end

  # what f/a on a module held in a term may be: every exported function of that name of the modules loaded
  defp var_keys(st, {f, a}) do
    for {m2, f2, a2} = k <- Map.keys(st.defs), a2 == a, public_name(f2) == f, MapSet.member?(st.exported, {m2, {f2, a2}}),
        canon(st, {m2, f, a}) == k, do: k
  end

  defp literal_atoms(a) when is_atom(a) and a not in [nil, true, false], do: [a]
  defp literal_atoms(t) when is_tuple(t), do: t |> Tuple.to_list() |> Enum.flat_map(&literal_atoms/1)
  defp literal_atoms([h | t]), do: literal_atoms(h) ++ literal_atoms(t)
  defp literal_atoms(_), do: []

  # the placed modules with a handle_call/3: module => its key (renamed or not)
  # the placed servers a direct call reaches (name => their handle_call/3): those declared so (use EHLS, on: :nif,
  # direct: true); the others' calls stay messages (name => why, for the report). A declared server whose handle_call/3
  # (or a function of its module it calls) needs its own process (a later reply, a continue, self(), a monitor, a
  # link, a timer, a receive) stops the build: a direct call runs it in the caller's process. (A check of what the
  # module shows, not a proof: the declaration is the author's.)
  defp servers(defs, placed, direct) do
    all = for m <- placed, key = Enum.find([{m, beam_name(:handle_call), 3}, {m, :handle_call, 3}], &Map.has_key?(defs, &1)), do: {m, key}

    for {m, key} <- all, MapSet.member?(direct, m), (why = needs_process(defs, key)) != [] do
      raise ArgumentError,
            "#{inspect(m)} (use EHLS, on: :nif, direct: true): its handle_call/3 uses #{Enum.join(why, ", ")}, which " <>
              "needs its own process; a direct call runs it in the caller's. Leave out direct: true (called by message)"
    end

    {for({m, key} <- all, MapSet.member?(direct, m), into: %{}, do: {m, key}),
     for({m, _} <- all, not MapSet.member?(direct, m), into: %{}, do: {m, "not use EHLS, on: :nif, direct: true"})}
  end

  defp needs_process(defs, {m, _, _} = key) do
    {_, found} = needs_process(defs, m, [key], MapSet.new(), MapSet.new())
    Enum.sort(found)
  end

  defp needs_process(_defs, _m, [], seen, found), do: {seen, found}

  defp needs_process(defs, m, [key | rest], seen, found) do
    if MapSet.member?(seen, key) or not Map.has_key?(defs, key) do
      needs_process(defs, m, rest, seen, found)
    else
      {locals, found} =
        :cerl_trees.fold(
          fn t, {locals, found} ->
            case :cerl.type(t) do
              :literal -> {locals, Enum.into(process_atoms(:cerl.concrete(t)), found)}
              :call -> {locals, Enum.into(process_call(t), found)}
              :receive -> {locals, MapSet.put(found, "receive")}
              :apply ->
                op = :cerl.apply_op(t)
                if :cerl.type(op) == :var and match?({_, _}, :cerl.var_name(op)) do
                  {f, a} = :cerl.var_name(op)
                  {[{m, f, a} | locals], found}
                else
                  {locals, found}
                end
              _ -> {locals, found}
            end
          end,
          {[], found},
          Map.fetch!(defs, key)
        )

      needs_process(defs, m, locals ++ rest, MapSet.put(seen, key), found)
    end
  end

  # BIFs whose effect belongs to the process that runs them (Process.monitor/link/flag/send_after are these)
  @process_bifs [:monitor, :demonitor, :link, :unlink, :spawn_link, :spawn_monitor, :spawn_opt, :process_flag,
                 :open_port, :start_timer, :send_after, :cancel_timer, :register, :group_leader]

  defp process_atoms(:noreply), do: ["{:noreply, ...}"]
  defp process_atoms(:continue), do: ["{:continue, ...}"]
  defp process_atoms(t) when is_tuple(t), do: Enum.flat_map(Tuple.to_list(t), &process_atoms/1)
  defp process_atoms([h | t]), do: process_atoms(h) ++ process_atoms(t)
  defp process_atoms(_), do: []

  defp process_call(t) do
    m = :cerl.call_module(t)
    f = :cerl.call_name(t)

    if :cerl.is_c_atom(m) and :cerl.is_c_atom(f) do
      case {:cerl.atom_val(m), :cerl.atom_val(f), :cerl.call_arity(t)} do
        {:erlang, :self, 0} -> ["self()"]
        {GenServer, :reply, 2} -> ["GenServer.reply/2"]
        {:gen_server, :reply, 2} -> ["GenServer.reply/2"]
        {:erlang, f, a} when f in @process_bifs -> ["#{f}/#{a}"]
        _ -> []
      end
    else
      []
    end
  end

  # ---- a function

  defp lower_function({mod, name, arity}, id, fun, ctx) do
    st = %{
      mod: mod, fname: {name, arity}, id: id, ctx: ctx, n: arity, env: %{}, code: [], label: 0, point: 0,
      exc: nil, calls: [], line: line(fun) || 0, lambdas: %{}, top: false
    }

    vars = :cerl.fun_vars(fun)
    st = Enum.reduce(Enum.with_index(vars, 1), st, fn {v, i}, st -> bind(st, v, i) end)

    try do
      st = emit(st, {:label, :entry})
      body = :cerl.fun_body(fun)
      # the function's clauses (its head's patterns and guards, nothing done yet): one the C cannot be written for runs
      # the whole function in the BEAM, the others stay C
      st = if :cerl.type(body) == :case, do: lower_case(body, :ret, %{st | top: true}), else: lower(body, :ret, st)
      %{nslots: st.n, code: Enum.reverse(st.code), beam: nil, calls: Enum.reverse(st.calls), line: line(fun) || 0}
    catch
      {:beam, reason, l} ->
        # the whole function in the BEAM: the C calls it out with its arguments
        Map.put(beam_stub(ctx, mod, name, arity, reason, l, line(fun)), :line, line(fun) || 0)
    end
  end

  # the list of ops built into slot `at` (temporaries from `tmp`)
  defp list_code(ops, at, _tmp) do
    Enum.reduce(Enum.reverse(ops), [{:move, at, {:i, :enil}}], fn op, code -> code ++ [{:cons, at, op, {:s, at}}] end)
  end

  defp beam!(st, reason, node), do: throw({:beam, reason, line(node) || st.line})

  @doc false
  # a module's source file, relative to the working directory ("?" when it is not known)
  def source(mod) do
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

  # ---- expressions: k = :ret | {:dst, [slot]}

  defp lower(node, k, st) do
    st = %{st | line: line(node) || st.line}

    case :cerl.type(node) do
      t when t in [:literal, :var, :tuple, :cons, :map, :binary] -> value(node, k, st)
      :values -> values(node, k, st)
      :let -> lower_let(node, k, st)
      :seq ->
        {_, st} = op(:cerl.seq_arg(node), st)
        lower(:cerl.seq_body(node), k, st)

      :case -> lower_case(node, k, st)
      :apply -> lower_apply(node, k, st)
      :call -> lower_call(node, k, st)
      :primop -> lower_primop(node, k, st)
      :try -> if st.exc, do: lower_guard_try(node, k, st), else: beam!(st, "a try", node)
      :catch -> beam!(st, "a catch", node)
      :receive -> beam!(st, "a receive", node)
      :letrec -> beam!(st, "a local fun (letrec)", node)
      :fun -> beam!(st, "a fn", node)
      t -> beam!(st, "#{t}", node)
    end
  end

  # a single value into k
  defp value(node, k, st) do
    case k do
      :ret ->
        {o, st} = op(node, st)
        emit(st, {:ret, o})

      {:dst, [d]} ->
        build(node, d, st)

      {:dst, ds} ->
        beam!(st, "#{length(ds)} values from one", node)
    end
  end

  defp values(node, k, st) do
    es = :cerl.values_es(node)

    case k do
      {:dst, ds} when length(ds) == length(es) ->
        Enum.zip(es, ds) |> Enum.reduce(st, fn {e, d}, st -> lower(e, {:dst, [d]}, st) end)

      _ ->
        beam!(st, "values", node)
    end
  end

  # node built into slot d
  defp build(node, d, st) do
    case :cerl.type(node) do
      :literal ->
        literal(:cerl.concrete(node), d, st, node)

      :var ->
        emit(st, {:move, d, bound!(st, node)})

      :tuple ->
        {ops, st} = ops(:cerl.tuple_es(node), st)
        emit(st, {:tuple, d, ops})

      :cons ->
        {h, st} = op(:cerl.cons_hd(node), st)
        {t, st} = op(:cerl.cons_tl(node), st)
        emit(st, {:cons, d, h, t})

      :map ->
        lower_map(node, d, st)

      :binary ->
        lower_binary(node, d, st)

      _ ->
        lower(node, {:dst, [d]}, st)
    end
  end

  # an operand: an immediate, a bound variable, else the value in a new slot
  defp op(node, st) do
    case :cerl.type(node) do
      :literal ->
        case imm(:cerl.concrete(node)) do
          nil ->
            {d, st} = slot(st)
            {{:s, d}, literal(:cerl.concrete(node), d, st, node)}

          i ->
            {{:i, i}, st}
        end

      :var ->
        {bound!(st, node), st}

      _ ->
        {d, st} = slot(st)
        {{:s, d}, build(node, d, st)}
    end
  end

  defp ops(nodes, st) do
    {os, st} = Enum.reduce(nodes, {[], st}, fn n, {os, st} ->
      {o, st} = op(n, st)
      {[o | os], st}
    end)

    {Enum.reverse(os), st}
  end

  # an operand in a slot (helpers that take slots)
  defp in_slot({:s, _} = o, st), do: {o, st}

  defp in_slot(o, st) do
    {d, st} = slot(st)
    {{:s, d}, emit(st, {:move, d, o})}
  end

  defp imm(n) when is_integer(n) and n >= -@small and n <= @small, do: {:int, n}
  defp imm([]), do: :enil
  defp imm(a) when is_atom(a), do: {:atom, a}
  defp imm(_), do: nil

  defp literal(v, d, st, node) do
    cond do
      imm(v) != nil -> emit(st, {:move, d, {:i, imm(v)}})
      is_integer(v) and v >= -0x8000000000000000 and v <= 0x7FFFFFFFFFFFFFFF -> emit(st, {:int, d, v})
      is_integer(v) -> beam!(st, "an integer beyond 64 bits", node)
      is_binary(v) -> emit(st, {:binlit, d, v})
      is_bitstring(v) -> beam!(st, "a bitstring", node)
      is_tuple(v) ->
        {ops, st} = lit_ops(Tuple.to_list(v), st, node)
        emit(st, {:tuple, d, ops})

      is_list(v) ->
        [h | t] = v
        {[ho, to], st} = lit_ops([h, t], st, node)
        emit(st, {:cons, d, ho, to})

      is_map(v) ->
        st = emit(st, {:map_new, d})
        Enum.reduce(Enum.sort(Map.to_list(v)), st, fn {key, val}, st ->
          {[ko, vo], st} = lit_ops([key, val], st, node)
          emit(st, {:map_put, d, {:s, d}, ko, vo, :assoc, st.exc})
        end)

      is_float(v) -> beam!(st, "a float", node)
      true -> beam!(st, "a literal #{inspect(v)}", node)
    end
  end

  defp lit_ops(vs, st, node) do
    {os, st} = Enum.reduce(vs, {[], st}, fn v, {os, st} ->
      case imm(v) do
        nil ->
          {d, st} = slot(st)
          {[{:s, d} | os], literal(v, d, st, node)}

        i ->
          {[{:i, i} | os], st}
      end
    end)

    {Enum.reverse(os), st}
  end

  defp lower_let(node, k, st) do
    vars = :cerl.let_vars(node)
    arg = :cerl.let_arg(node)

    case vars do
      [v] ->
        if :cerl.type(arg) == :fun and only_applied?(:cerl.var_name(v), :cerl.let_body(node)) do
          # a fn only called where it is (Elixir's `with ... else`): its body at each call
          lower(:cerl.let_body(node), k, %{st | lambdas: Map.put(st.lambdas, :cerl.var_name(v), arg)})
        else
          lower_let_values(node, vars, k, st)
        end

      _ ->
        lower_let_values(node, vars, k, st)
    end
  end

  defp only_applied?(name, body) do
    {uses, applies} =
      :cerl_trees.fold(
        fn t, {u, a} ->
          case :cerl.type(t) do
            :var -> {if(:cerl.var_name(t) == name, do: u + 1, else: u), a}
            :apply ->
              op = :cerl.apply_op(t)
              {u, if(:cerl.is_c_var(op) and :cerl.var_name(op) == name, do: a + 1, else: a)}

            _ -> {u, a}
          end
        end,
        {0, 0},
        body
      )

    uses == applies
  end

  defp lower_let_values(node, vars, k, st) do
    {ds, st} = Enum.reduce(vars, {[], st}, fn _, {ds, st} ->
      {d, st} = slot(st)
      {[d | ds], st}
    end)

    ds = Enum.reverse(ds)
    st = lower(:cerl.let_arg(node), {:dst, ds}, st)
    st = Enum.zip(vars, ds) |> Enum.reduce(st, fn {v, d}, st -> bind(st, v, d) end)
    lower(:cerl.let_body(node), k, st)
  end

  # ---- case: the clauses in order, each matched, its guard, its body

  defp lower_case(node, k, st) do
    arg = :cerl.case_arg(node)

    {srcs, st} =
      if :cerl.type(arg) == :values do
        ops(:cerl.values_es(arg), st)
      else
        {o, st} = op(arg, st)
        {[o], st}
      end

    {done, st} = label(st)
    {top, st} = {st.top, %{st | top: false}}

    st =
      Enum.reduce(:cerl.case_clauses(node), st, fn clause, st ->
        {next, st} = label(st)
        st = %{st | line: line(clause) || st.line}
        st = match_all(:cerl.clause_pats(clause), srcs, next, st)
        st = guard(:cerl.clause_guard(clause), next, st)
        st = if top, do: clause_body_or_beam(clause, k, st), else: lower(:cerl.clause_body(clause), k, st)
        st = if k == :ret, do: st, else: emit(st, {:goto, done})
        emit(st, {:label, next})
      end)

    # no clause matched (Core ends with one that always does; for the rest)
    st =
      case srcs do
        [s] ->
          {d, st} = slot(st)
          st = emit(st, {:tuple, d, [{:i, {:atom, :case_clause}}, s]})
          emit(st, {:raise, {:s, d}})

        _ ->
          emit(st, {:raise, {:i, {:atom, :function_clause}}})
      end

    emit(st, {:label, done})
  end

  # a clause of the function: its body as C, or the whole function again in the BEAM (only the head was matched)
  defp clause_body_or_beam(clause, k, st) do
    lower(:cerl.clause_body(clause), k, st)
  catch
    {:beam, reason, l} ->
      {name, arity} = st.fname
      # no way to run the function in the BEAM (a private one of a reached module): all of it there, its callers too
      if beam_way(st.ctx, st.mod, name, arity) == nil, do: throw({:beam, reason, l})
      args = for i <- 1..arity//1, do: {:s, i}
      {list, st} = slot(st)
      st = Enum.reduce(list_code(args, list, nil), st, &emit(&2, &1))
      st = %{st | calls: [{l || st.line, :beam_clause, reason} | st.calls]}
      result(k, st, fn d, st ->
        {p, st} = point(st)
        emit(st, beam_callout(st.ctx, st.mod, name, arity, d, {:s, list}, p))
      end)
  end

  defp guard(g, fail, st) do
    if :cerl.is_literal(g) and :cerl.concrete(g) == true do
      st
    else
      saved = st.exc
      {d, st} = slot(st)
      st = lower(g, {:dst, [d]}, %{st | exc: fail})
      st = emit(st, {:t_true, {:s, d}, fail})
      %{st | exc: saved}
    end
  end

  # in a guard: try A of <V> -> B catch ... -> H (H mostly 'false'): A's exceptions go to H
  defp lower_guard_try(node, k, st) do
    {h, st} = label(st)
    {done, st} = label(st)
    saved = st.exc
    vars = :cerl.try_vars(node)
    {ds, st} = Enum.reduce(vars, {[], st}, fn _, {ds, st} ->
      {d, st} = slot(st)
      {[d | ds], st}
    end)

    ds = Enum.reverse(ds)
    st = lower(:cerl.try_arg(node), {:dst, ds}, %{st | exc: h})
    st = Enum.zip(vars, ds) |> Enum.reduce(st, fn {v, d}, st -> bind(st, v, d) end)
    st = %{st | exc: saved}
    st = lower(:cerl.try_body(node), k, st)
    st = if k == :ret, do: st, else: emit(st, {:goto, done})
    st = emit(st, {:label, h})
    # the handler's variables (class, reason, trace): not given in a guard
    st = Enum.reduce(:cerl.try_evars(node), st, fn v, st ->
      {d, st} = slot(st)
      bind(emit(st, {:move, d, {:i, :enil}}), v, d)
    end)

    st = lower(:cerl.try_handler(node), k, st)
    emit(st, {:label, done})
  end

  # ---- patterns

  defp match_all(pats, srcs, fail, st) do
    if length(pats) != length(srcs), do: beam!(st, "a clause of #{length(pats)} patterns", hd(pats ++ [nil]))
    Enum.zip(pats, srcs) |> Enum.reduce(st, fn {p, s}, st -> match(p, s, fail, st) end)
  end

  defp match(p, src, fail, st) do
    case :cerl.type(p) do
      :var ->
        case src do
          {:s, s} -> bind(st, p, s)
          imm ->
            {d, st} = slot(st)
            bind(emit(st, {:move, d, imm}), p, d)
        end

      :alias ->
        st = match(:cerl.alias_var(p), src, fail, st)
        match(:cerl.alias_pat(p), src, fail, st)

      :literal ->
        match_literal(:cerl.concrete(p), src, fail, st, p)

      :tuple ->
        es = :cerl.tuple_es(p)
        st = emit(st, {:t_tuple, src, length(es), fail})
        Enum.with_index(es) |> Enum.reduce(st, fn {e, i}, st ->
          {d, st} = slot(st)
          st = emit(st, {:get_elem, d, src, i})
          match(e, {:s, d}, fail, st)
        end)

      :cons ->
        st = emit(st, {:t_cons, src, fail})
        {h, st} = slot(st)
        {t, st} = slot(st)
        st = emit(emit(st, {:get_hd, h, src}), {:get_tl, t, src})
        st = match(:cerl.cons_hd(p), {:s, h}, fail, st)
        match(:cerl.cons_tl(p), {:s, t}, fail, st)

      :map ->
        st = emit(st, {:t_map, src, fail})
        Enum.reduce(:cerl.map_es(p), st, fn pair, st ->
          {ko, st} = op(:cerl.map_pair_key(pair), st)
          {d, st} = slot(st)
          st = emit(st, {:map_find, d, src, ko, fail})
          match(:cerl.map_pair_val(pair), {:s, d}, fail, st)
        end)

      :binary ->
        match_binary(p, src, fail, st)

      t ->
        beam!(st, "a pattern #{t}", p)
    end
  end

  defp match_literal(v, src, fail, st, node) do
    cond do
      imm(v) != nil ->
        emit(st, {:t_eq, src, {:i, imm(v)}, fail})

      is_tuple(v) ->
        es = Tuple.to_list(v)
        st = emit(st, {:t_tuple, src, length(es), fail})
        Enum.with_index(es) |> Enum.reduce(st, fn {e, i}, st ->
          {d, st} = slot(st)
          match_literal(e, {:s, d}, fail, emit(st, {:get_elem, d, src, i}), node)
        end)

      is_list(v) ->
        [h | t] = v
        st = emit(st, {:t_cons, src, fail})
        {hd, st} = slot(st)
        {tl, st} = slot(st)
        st = emit(emit(st, {:get_hd, hd, src}), {:get_tl, tl, src})
        st = match_literal(h, {:s, hd}, fail, st, node)
        match_literal(t, {:s, tl}, fail, st, node)

      is_map(v) and map_size(v) == 0 ->
        emit(st, {:t_map, src, fail})

      true ->
        # a big integer, a binary, a map with keys: compared whole
        {d, st} = slot(st)
        st = literal(v, d, st, node)
        emit(st, {:t_eq, src, {:s, d}, fail})
    end
  end

  # <<...>> patterns of whole bytes: integers of 8..64 bits (sizes literal), binaries of a literal size, the last one
  # also the rest (all)
  defp match_binary(p, src, fail, st) do
    st = emit(st, {:t_bin, src, fail})
    segs = :cerl.binary_segments(p)
    n = length(segs)

    {segs, st} =
      Enum.with_index(segs, 1)
      |> Enum.reduce({[], st}, fn {seg, i}, {acc, st} ->
        {type, size, unit, flags} = seg_info(seg, st)
        val = :cerl.bitstr_val(seg)
        endian = if :little in flags, do: :little, else: :big
        signed = :signed in flags

        lit = if :cerl.is_literal(val), do: :cerl.concrete(val)

        {target, check, st} =
          cond do
            :cerl.type(val) == :var ->
              {d, st} = slot(st)
              {d, nil, bind(st, val, d)}

            is_integer(lit) and type == :integer ->
              {d, st} = slot(st)
              {d, {lit, seg}, st}

            true ->
              beam!(st, "a binary pattern's value", seg)
          end

        seg =
          case {type, size} do
            # an unsigned 64-bit value past 2^63 would be a bigint: in the BEAM
            {:integer, s} when is_integer(s) and s * unit == 64 and not signed ->
              beam!(st, "an unsigned 64-bit binary pattern", seg)

            {:integer, s} when is_integer(s) and rem(s * unit, 8) == 0 and s * unit in 8..64 ->
              {:int, target, s * unit, endian, signed}

            {:binary, :all} when i == n ->
              {:bin, target, :all}

            {:binary, s} when is_integer(s) and rem(s * unit, 8) == 0 ->
              {:bin, target, div(s * unit, 8)}

            _ ->
              beam!(st, "a binary pattern's segment", seg)
          end

        {[{seg, check} | acc], st}
      end)

    segs = Enum.reverse(segs)
    st = emit(st, {:bin_match, src, Enum.map(segs, &elem(&1, 0)), fail})

    Enum.reduce(segs, st, fn
      {_, nil}, st -> st
      # a value too wide for an immediate compared as a built literal
      {{:int, d, _, _, _}, {v, seg}}, st -> match_literal(v, {:s, d}, fail, st, seg)
    end)
  end

  defp seg_info(seg, st) do
    flags = :cerl.concrete(:cerl.bitstr_flags(seg))
    unit = :cerl.concrete(:cerl.bitstr_unit(seg)) || 1
    # the machine's byte order: in the BEAM
    if :native in flags, do: beam!(st, "a native-endian binary segment", seg)
    size = :cerl.bitstr_size(seg)

    size =
      cond do
        :cerl.is_literal(size) ->
          s = :cerl.concrete(size)
          # a fixed size the C's segment table holds (an int)
          if is_integer(s) and s * unit > 0x7FFFFFFF, do: beam!(st, "a binary segment of 2^31 bits or more", seg)
          s

        :cerl.is_c_var(size) -> {:var, size}
        true -> beam!(st, "a binary segment of a computed size", seg)
      end

    {:cerl.concrete(:cerl.bitstr_type(seg)), size, unit, flags}
  end

  # ---- construction

  defp lower_map(node, d, st) do
    arg = :cerl.map_arg(node)

    st =
      if :cerl.is_literal(arg) and :cerl.concrete(arg) == %{} do
        emit(st, {:map_new, d})
      else
        {o, st} = op(arg, st)
        emit(st, {:move, d, o})
      end

    Enum.reduce(:cerl.map_es(node), st, fn pair, st ->
      kind = :cerl.concrete(:cerl.map_pair_op(pair))
      {ko, st} = op(:cerl.map_pair_key(pair), st)
      {vo, st} = op(:cerl.map_pair_val(pair), st)
      emit(st, {:map_put, d, {:s, d}, ko, vo, kind, st.exc})
    end)
  end

  defp lower_binary(node, d, st) do
    {segs, st} =
      Enum.reduce(:cerl.binary_segments(node), {[], st}, fn seg, {acc, st} ->
        {type, size, unit, flags} = seg_info(seg, st)
        {o, st} = op(:cerl.bitstr_val(seg), st)
        endian = if :little in flags, do: :little, else: :big

        {s, st} =
          case {type, size} do
            {:integer, s} when is_integer(s) and rem(s * unit, 8) == 0 and s * unit in 8..64 -> {{:int, o, s * unit, endian}, st}
            {:binary, :all} -> {{:bin, o, :all}, st}
            {:binary, s} when is_integer(s) and rem(s * unit, 8) == 0 -> {{:bin, o, div(s * unit, 8)}, st}
            # a size known when it runs: whole bytes then, else badarg
            {t, {:var, v}} when t in [:integer, :binary] -> {{t, o, {:size, bound!(st, v), unit}, endian}, st}
            _ -> beam!(st, "a binary segment", seg)
          end

        {[s | acc], st}
      end)

    emit(st, {:bin_build, d, Enum.reverse(segs), st.exc})
  end

  # ---- calls

  defp lower_apply(node, k, st) do
    opn = :cerl.apply_op(node)
    args = :cerl.apply_args(node)

    case :cerl.var_name(opn) do
      n when is_map_key(st.lambdas, n) ->
        fun = Map.fetch!(st.lambdas, n)
        {os, st} = ops(args, st)
        st = Enum.zip(:cerl.fun_vars(fun), os) |> Enum.reduce(st, fn {v, o}, st ->
          {{:s, s}, st} = in_slot(o, st)
          bind(st, v, s)
        end)

        lower(:cerl.fun_body(fun), k, st)

      {f, a} ->
        if st.exc, do: beam!(st, "a call in a guard", node)
        {os, st} = ops(args, st)
        {_, cf, _} = key = canon(st.ctx, {st.mod, f, a})

        cond do
          k == :ret and {cf, a} == st.fname ->
            {p, st} = point(st)
            emit(st, {:tail_self, os, p})

          Map.has_key?(st.ctx.index, key) ->
            fid = Map.fetch!(st.ctx.index, key)
            result(k, st, fn d, st ->
              {p, st} = point(st)
              emit(st, {:call, d, fid, os, p, nil})
            end)

          true ->
            # not written as C (a NIF's stub): the runtime's function of that name, as a qualified call
            {m, f, a} = key
            st = %{st | calls: [{st.line, :ext, {m, f, a}} | st.calls]}
            result(k, st, fn d, st ->
              {p, st} = point(st)
              emit(st, {:ext, d, m, f, os, p, st.exc})
            end)
        end

      _ ->
        # a fn's value: erlang:apply(F, Args) in the BEAM
        {fo, st} = op(opn, st)
        {os, st} = ops(args, st)
        {l, st} = slot(st)
        st = Enum.reduce(Enum.reverse(os), emit(st, {:move, l, {:i, :enil}}), fn o, st -> emit(st, {:cons, l, o, {:s, l}}) end)
        callout(k, st, :erlang, :apply, [fo, {:s, l}], "a fn called")
    end
  end

  defp lower_call(node, k, st) do
    m = :cerl.call_module(node)
    f = :cerl.call_name(node)
    args = :cerl.call_args(node)
    a = length(args)

    unless :cerl.is_c_atom(f), do: beam!(st, "a call of a computed name", node)
    f = :cerl.atom_val(f)

    if :cerl.is_c_atom(m) do
      m = :cerl.atom_val(m)
      key = canon(st.ctx, {m, f, a})
      st = by_message(st, {m, f, a}, args)

      cond do
        # GenServer.call(Name, Request, :infinity) on a server placed too, registered by the name of its module: its
        # handle_call/3 run here (the runtime holds its state); else by message
        {m, f, a} == {GenServer, :call, 3} and direct?(st.ctx, args) ->
          if st.exc, do: beam!(st, "a call in a guard", node)
          name = :cerl.concrete(hd(args))
          {req, st} = op(Enum.at(args, 1), st)
          {{:s, lreq}, st} = in_slot(req, st)
          {ls, st} = slot(st)
          {lf, st} = slot(st)
          fid = Map.fetch!(st.ctx.index, Map.fetch!(st.ctx.servers, name))
          st = %{st | calls: [{st.line, :direct, name} | st.calls]}
          result(k, st, fn d, st ->
            {p, st} = point(st)
            emit(st, {:direct, d, name, name, fid, lreq, ls, lf, p})
          end)

        # Process.whereis/1 as Elixir has it: erlang:whereis/1, nil for undefined
        {m, f, a} == {Process, :whereis, 1} ->
          {os, st} = ops(args, st)
          {skip, st} = label(st)
          result(k, st, fn d, st ->
            {p, st} = point(st)
            st = emit(st, {:ext, d, :erlang, :whereis, os, p, st.exc})
            st = emit(st, {:t_eq, {:s, d}, {:i, {:atom, :undefined}}, skip})
            st = emit(st, {:move, d, {:i, {:atom, nil}}})
            emit(st, {:label, skip})
          end)

        # a qualified call reaches exported functions only (a private one: undef, from the BEAM)
        Map.has_key?(st.ctx.index, key) and MapSet.member?(st.ctx.exported, {m, {f, a}}) ->
          if st.exc, do: beam!(st, "a call in a guard", node)
          {os, st} = ops(args, st)
          fid = Map.fetch!(st.ctx.index, key)
          result(k, st, fn d, st ->
            {p, st} = point(st)
            emit(st, {:call, d, fid, os, p, nil})
          end)

        key in [{Map, :get, 2}, {Map, :get, 3}] ->
          {os, st} = ops(args, st)
          [mo, ko | rest] = os
          dflt = case rest do
            [] -> {:i, {:atom, nil}}
            [dv] -> dv
          end

          {[mo, ko, dflt], st} = Enum.reduce([mo, ko, dflt], {[], st}, fn o, {acc, st} ->
            {s, st} = in_slot(o, st)
            {acc ++ [s], st}
          end)

          result(k, st, fn d, st -> emit(st, {:map_get_default, d, mo, ko, dflt, st.exc}) end)

        key in [{:maps, :put, 3}, {:maps, :get, 3}] ->
          # Map.put / Map.get as Elixir inlines them (in AtomVM's estdlib, Erlang): the C's map operations
          {[ko, vo, mo], st} = ops(args, st)

          {[ko, vo, mo], st} = Enum.reduce([ko, vo, mo], {[], st}, fn o, {acc, st} ->
            {s, st} = in_slot(o, st)
            {acc ++ [s], st}
          end)

          case f do
            :put -> result(k, st, fn d, st -> emit(st, {:map_put, d, mo, ko, vo, :assoc, st.exc}) end)
            :get -> result(k, st, fn d, st -> emit(st, {:map_get_default, d, vo, ko, mo, st.exc}) end)
          end

        # a register's number (elixir-hls-dev#250): known to the build, as a literal; else looked up in the C
        key == {:hw_kernels, :reg, 2} and st.ctx.regs != nil ->
          [p, n] = args

          if :cerl.is_literal(p) and :cerl.is_literal(n) do
            {pv, nv} = {:cerl.concrete(p), :cerl.concrete(n)}

            case st.ctx.regs do
              %{^pv => %{^nv => number}} when is_atom(pv) and is_atom(nv) ->
                st = %{st | calls: [{st.line, :reg_const, {pv, nv}} | st.calls]}
                result(k, st, fn d, st -> emit(st, {:move, d, {:i, {:int, number}}}) end)

              _ ->
                raise CompileError,
                  file: source(st.mod), line: st.line,
                  description: ":hw_kernels.reg(#{inspect(pv)}, #{inspect(nv)}): no such register in the build's packages (hw/packages.json)"
            end
          else
            {os, st} = ops(args, st)
            st = %{st | calls: [{st.line, :reg_lookup, nil} | st.calls]}
            result(k, st, fn d, st -> emit(st, {:reg_index, d, os}) end)
          end

        key == {:hw_kernels, :runtime, 0} ->
          # the runtime's module (EHLS.Backend.AtomVM: hwstream)
          result(k, st, fn d, st -> emit(st, {:move, d, {:i, {:atom, :hwstream}}}) end)

        key in [{:erlang, :error, 1}] ->
          {[o], st} = ops(args, st)
          emit(st, {:raise, o})

        true ->
          {os, st} = ops(args, st)
          st = %{st | calls: [{st.line, :ext, {m, f, a}} | st.calls]}
          result(k, st, fn d, st ->
            {p, st} = point(st)
            emit(st, {:ext, d, m, f, os, p, st.exc})
          end)
      end
    else
      if st.exc, do: beam!(st, "a call on a computed module in a guard", node)
      {mo, st} = op(m, st)
      {os, st} = ops(args, st)
      st = %{st | calls: [{st.line, :ext_var, {f, a}} | st.calls]}
      result(k, st, fn d, st ->
        {p, st} = point(st)
        emit(st, {:ext_var, d, mo, f, os, p, nil})
      end)
    end
  end

  # GenServer.call(Name, _, :infinity) on a placed server left to its messages (servers/2): in the report
  defp by_message(st, {GenServer, :call, 3}, [name, _req, timeout]) do
    with true <- :cerl.is_c_atom(name) and :cerl.is_c_atom(timeout) and :cerl.atom_val(timeout) == :infinity,
         {:ok, why} <- Map.fetch(st.ctx.by_message, :cerl.atom_val(name)) do
      %{st | calls: [{st.line, :by_message, {:cerl.atom_val(name), why}} | st.calls]}
    else
      _ -> st
    end
  end

  defp by_message(st, _mfa, _args), do: st

  defp direct?(ctx, [name, _req, timeout]) do
    :cerl.is_c_atom(name) and Map.has_key?(ctx.servers, :cerl.atom_val(name)) and :cerl.is_c_atom(timeout) and
      :cerl.atom_val(timeout) == :infinity and Map.has_key?(ctx.index, Map.fetch!(ctx.servers, :cerl.atom_val(name)))
  end

  defp callout(k, st, m, f, os, why) do
    if st.exc, do: beam!(st, "#{why} in a guard", nil)
    st = %{st | calls: [{st.line, :callout, why} | st.calls]}
    result(k, st, fn d, st ->
      {p, st} = point(st)
      emit(st, {:callout, d, m, f, os, p})
    end)
  end

  defp lower_primop(node, k, st) do
    name = :cerl.atom_val(:cerl.primop_name(node))
    args = :cerl.primop_args(node)

    case {name, args} do
      {:match_fail, [arg]} ->
        reason =
          if :cerl.type(arg) == :tuple and :cerl.is_c_atom(hd(:cerl.tuple_es(arg))) and
               :cerl.atom_val(hd(:cerl.tuple_es(arg))) == :function_clause,
             do: :function_clause

        st =
          if reason do
            emit(st, {:raise, {:i, {:atom, reason}}})
          else
            {o, st} = op(arg, st)
            emit(st, {:raise, o})
          end

        # k gets nothing: the raise does not come back
        case k do
          {:dst, ds} -> Enum.reduce(ds, st, fn d, st -> emit(st, {:move, d, {:i, :enil}}) end)
          :ret -> st
        end

      _ ->
        beam!(st, "the primop #{name}", node)
    end
  end

  # a value made by f(d, st) into k
  defp result(:ret, st, f) do
    {d, st} = slot(st)
    st = f.(d, st)
    emit(st, {:ret, {:s, d}})
  end

  defp result({:dst, [d]}, st, f), do: f.(d, st)
  defp result({:dst, ds}, st, _f), do: beam!(st, "#{length(ds)} values from a call", nil)

  # ---- state

  defp emit(st, i), do: %{st | code: [i | st.code]}

  defp slot(st) do
    n = st.n + 1
    {n, %{st | n: n}}
  end

  defp label(st), do: {st.label + 1, %{st | label: st.label + 1}}
  defp point(st), do: {st.point + 1, %{st | point: st.point + 1}}

  defp bind(st, v, slot), do: %{st | env: Map.put(st.env, :cerl.var_name(v), slot)}

  defp bound!(st, v) do
    case Map.fetch(st.env, :cerl.var_name(v)) do
      {:ok, s} -> {:s, s}
      :error ->
        case :cerl.var_name(v) do
          {f, a} -> beam!(st, "a function #{f}/#{a} as a value", v)
          n -> beam!(st, "the variable #{inspect(n)} unbound", v)
        end
    end
  end

  defp line(nil), do: nil

  defp line(node) do
    Enum.find_value(:cerl.get_ann(node), fn
      l when is_integer(l) -> l
      {l, c} when is_integer(l) and is_integer(c) -> l
      _ -> nil
    end)
  end
end
