defmodule EHLS.CPUMemory do
  @moduledoc false
  # defmem: a function of the CPU that takes memories (`tx :: memory`) as tuples, read with elem and written with
  # put_elem (EHLS.defmem/2). It is the plain Elixir function, elem and put_elem going through EHLS.Memory, so it
  # works on a tuple as written and on a handle to a package's memory (EHLS.Memory.of/2) by reading and writing it.
  # The two agree because of the versions' rule, the one of a memory in a clocked step (EHLS.ClockedMemory) for
  # code that runs in order: put_elem(m, i, v) makes a new version of the memory and the one it was made from is
  # not used again. So a version is only:
  #
  #   * read (elem(m, i)) or written (put_elem(m, i, v), the version it gives bound or passed on),
  #   * bound to a variable (`tx = put_elem(tx, i, v)`, `{tx, n} = fill(tx, pkt)`), the one it came from no more used,
  #   * a memory argument of a defmem function of the module (recursion too), the accumulator of Enum.reduce,
  #   * the value of a branch of if / case / cond where such a value goes, or a memory place of the function's result.
  #
  # A fn passed to an Enum function or a for comprehension reads the versions around it with elem; it writes only the
  # accumulator Enum.reduce gives it. Nothing else holds a version: no list, map, other call, closure kept for later,
  # guard. The result type names the memory places (`:: memory`, `:: {memory, any}`): the k-th of them is the last
  # version of the k-th memory argument.
  #
  # define(head, body, caller) -> the def (elem / put_elem through EHLS.Memory), the signature noted for check!/1,
  # which checks every defmem of the module when it is compiled (all signatures known: calls between them).

  # Enum functions that call their fns before they return and keep none, {name, arity} => the places of the fns
  # they call: a fn given there may read memories (one given elsewhere is a value: Enum.find's default, ...)
  @callbacks %{
    {:map, 2} => [1], {:each, 2} => [1], {:filter, 2} => [1], {:reject, 2} => [1], {:flat_map, 2} => [1],
    {:any?, 2} => [1], {:all?, 2} => [1], {:find, 2} => [1], {:find, 3} => [2], {:find_value, 2} => [1],
    {:find_value, 3} => [2], {:find_index, 2} => [1], {:count, 2} => [1], {:sort, 2} => [1], {:sort_by, 2} => [1],
    {:sort_by, 3} => [1, 2], {:map_reduce, 3} => [2], {:zip_with, 2} => [1], {:zip_with, 3} => [2],
    {:take_while, 2} => [1], {:drop_while, 2} => [1], {:min_by, 2} => [1], {:min_by, 3} => [1, 2],
    {:max_by, 2} => [1], {:max_by, 3} => [1, 2], {:group_by, 2} => [1], {:group_by, 3} => [1, 2],
    {:frequencies_by, 2} => [1], {:sum_by, 2} => [1], {:product_by, 2} => [1], {:uniq_by, 2} => [1],
    {:split_with, 2} => [1], {:map_join, 2} => [1], {:map_join, 3} => [2], {:map_every, 3} => [2],
    {:flat_map_reduce, 3} => [2], {:chunk_by, 2} => [1], {:dedup_by, 2} => [1], {:reduce, 2} => [1],
    {:reduce, 3} => [2], {:reduce_while, 3} => [2], {:scan, 2} => [1], {:scan, 3} => [2], {:with_index, 2} => [1],
    {:map_intersperse, 3} => [2], {:zip_reduce, 3} => [2], {:zip_reduce, 4} => [3], {:split_while, 2} => [1]
  }

  @doc false
  def define({:"::", _, [{name, meta, params}, ret]}, body, caller) when is_atom(name) and is_list(params) do
    who = "defmem #{name}/#{length(params)}"
    line = meta[:line] || caller.line
    body = body |> pipes() |> modules(caller, who, line) |> unpipe()

    {args, mems} =
      params
      |> Enum.with_index()
      |> Enum.map_reduce([], fn
        {{:"::", _, [{v, _, c} = var, {:memory, _, ctx}]}, k}, acc when is_atom(v) and is_atom(c) and is_atom(ctx) ->
          {var, acc ++ [k]}

        {{:"::", _, [_, {:memory, _, ctx}]}, _}, _ when is_atom(ctx) ->
          error(caller, line, "#{who}: a memory argument is a variable, tx :: memory")

        {p, _}, acc ->
          {p, acc}
      end)

    shape = shape(ret)
    # (the head's patterns too: a macro there could bind a memory's name)
    callers!({:__block__, [], [body | params]}, caller, who, line)

    if mems == [], do: error(caller, line, "#{who}: no memory argument (tx :: memory); a function of no memory is a def")

    if slots(shape) != length(mems),
      do: error(caller, line, "#{who}: the result gives #{slots(shape)} memories (memory in its type) for #{length(mems)} " <>
                              "memory arguments: each memory argument's last version comes back, in order")

    defs = Module.get_attribute(caller.module, :hw_mem_defs) || []

    if Enum.any?(defs, &(&1.name == name and &1.arity == length(params))),
      do: error(caller, line, "#{who}: defined twice (a defmem has one clause)")

    entry = %{name: name, arity: length(params), mems: mems, shape: shape, args: args, body: body, line: line}
    Module.put_attribute(caller.module, :hw_mem_defs, defs ++ [entry])

    mem_args = for pos <- mems, do: Enum.at(args, pos)

    # (a handle given is the newest version of its memory, and no memory comes twice: checked when called)
    body = quote(do: (EHLS.Memory.enter!(unquote(mem_args)); unquote(rewrite(body))))

    quote do
      def unquote(name)(unquote_splicing(args)), do: unquote(body)
    end
  end

  def define(head, _body, caller),
    do: error(caller, caller.line, "defmem name(tx :: memory, ...) :: type do ... end, got #{Macro.to_string(head)}")

  # The names the body calls must mean what the check takes them for: elem / put_elem Kernel's, Enum the Elixir
  # module, and no macro but Kernel's (and Bitwise / Integer guards): a macro could reach a memory unseen
  # (var!, binding) or expand to anything.
  @macro_modules [Kernel, Kernel.SpecialForms, Bitwise, Integer]

  defp callers!(body, caller, who, line) do
    Macro.prewalk(body, fn
      # (binding / var! reach variables by name, from anywhere in the body: a fn too)
      {f, meta, args} when f in [:binding, :var!] and is_list(args) ->
        error(caller, meta[:line] || line, "#{who}: #{f} reaches variables by name: a defmem names its memories")

      {{:., _, [{:__aliases__, _, [:Kernel]}, f]}, meta, _} when f in [:binding, :var!] ->
        error(caller, meta[:line] || line, "#{who}: #{f} reaches variables by name: a defmem names its memories")

      {{:., _, [alias, f]}, meta, args} = n when is_atom(f) and is_list(args) and (is_atom(alias) or elem(alias, 0) == :__aliases__) ->
        mod = Macro.expand(alias, caller)

        if is_atom(mod) and mod not in @macro_modules and Code.ensure_loaded?(mod) and macro_exported?(mod, f, length(args)),
          do: error(caller, meta[:line] || line, "#{who}: #{inspect(mod)}.#{f} is a macro: a defmem calls no macro but Kernel's")

        n

      {f, meta, args} = n when is_atom(f) and is_list(args) ->
        case Macro.Env.lookup_import(caller, {f, length(args)}) do
          [{:macro, mod} | _] when mod not in @macro_modules ->
            error(caller, meta[:line] || line, "#{who}: #{f}/#{length(args)} is a macro of #{inspect(mod)}: a defmem calls no macro but Kernel's")

          _ ->
            n
        end

      n ->
        n
    end)

    :ok
  end

  # The modules the body names, as the caller's aliases make them: Kernel and Enum spelled so (Elixir.Kernel, an
  # alias K of Kernel, :"Elixir.Enum" ...), and the names Kernel and Enum meaning those modules. The checks know a
  # call of Kernel or Enum by that spelling.
  defp modules(body, caller, who, line) do
    Macro.prewalk(body, fn
      {f, meta, args} = n when (f == :elem and length(args) == 2) or (f == :put_elem and length(args) == 3) ->
        case Macro.Env.lookup_import(caller, {f, length(args)}) do
          [{:function, Kernel}] -> n
          _ -> error(caller, meta[:line] || line, "#{who}: #{f}/#{length(args)} here is not Kernel's: a defmem reads and writes memories with Kernel's")
        end

      {:__aliases__, meta, parts} = alias ->
        case Macro.expand(alias, caller) do
          Kernel -> {:__aliases__, meta, [:Kernel]}
          Enum -> {:__aliases__, meta, [:Enum]}
          other when parts in [[:Kernel], [:Enum]] ->
            error(caller, meta[:line] || line, "#{who}: #{Enum.join(parts, ".")} is an alias of #{inspect(other)} here: a defmem uses Elixir's")

          _ ->
            alias
        end

      {:., meta, [mod, f]} when mod in [Kernel, Enum] ->
        {:., meta, [{:__aliases__, meta, [mod |> Module.split() |> hd() |> String.to_atom()]}, f]}

      n ->
        n
    end)
  end

  # x |> f(a) as f(x, a), Kernel.elem as elem, &(...&1...) as a fn: what the checks and the rewrite see
  defp pipes(ast) do
    Macro.prewalk(ast, fn
      {:|>, _, [_, _]} = pipe ->
        [{first, 0} | rest] = Macro.unpipe(pipe)
        Enum.reduce(rest, first, fn {call, pos}, acc -> Macro.pipe(acc, call, pos) end)

      n ->
        n
    end)
  end

  defp unpipe(ast) do
    Macro.prewalk(ast, fn
      {:when, meta, args} ->
        {:when, meta,
         Macro.prewalk(args, fn
           {:__aliases__, _, [:Kernel]} -> Kernel
           n -> n
         end)}

      {{:., _, [{:__aliases__, _, [:Kernel]}, f]}, meta, args} when f in [:elem, :put_elem, :if, :unless] ->
        {f, meta, args}

      {:&, meta, [body]} when not is_integer(body) ->
        case body do
          {:/, _, [{f, fm, ctx}, n]} when is_integer(n) and is_atom(ctx) ->
            named_fn({f, fm, []}, n, meta)

          {:/, _, [{f, fm, []}, n]} when is_integer(n) ->
            named_fn({f, fm, []}, n, meta)

          _ ->
            capture_fn(body, meta)
        end

      n ->
        n
    end)
  end

  # &f/n, &M.f/n as fn c1, ..., cn -> f(c1, ..., cn) end
  defp named_fn({f, fm, []}, n, meta) do
    args = for k <- 1..n//1, do: {:"capture#{k}", meta, __MODULE__}
    {:fn, meta, [{:->, meta, [args, {f, fm, args}]}]}
  end

  # &(... &1 ... &2 ...) as fn c1, c2 -> ... end (Elixir's meaning: as many arguments as the highest &n)
  defp capture_fn(body, meta) do
    {body, n} =
      Macro.prewalk(body, 0, fn
        {:&, m, [k]}, acc when is_integer(k) -> {{:"capture#{k}", m, __MODULE__}, max(acc, k)}
        node, acc -> {node, acc}
      end)

    args = for k <- 1..n//1, do: {:"capture#{k}", meta, __MODULE__}
    {:fn, meta, [{:->, meta, [args, body]}]}
  end

  # the result type: :memory, :any or {:tuple, shapes}
  defp shape({:memory, _, ctx}) when is_atom(ctx), do: :memory
  defp shape({:{}, _, es}), do: {:tuple, Enum.map(es, &shape/1)}
  defp shape({a, b}), do: {:tuple, [shape(a), shape(b)]}
  defp shape(_), do: :any

  defp slots(:memory), do: 1
  defp slots({:tuple, ss}), do: ss |> Enum.map(&slots/1) |> Enum.sum()
  defp slots(:any), do: 0

  # elem / put_elem through EHLS.Memory (a tuple as before), not in guards (no remote calls there)
  defp rewrite({:when, _, _} = guard), do: guard

  defp rewrite({f, meta, [_, _ | _] = args}) when f in [:elem, :put_elem] and length(args) in [2, 3] do
    if (f == :elem and length(args) == 2) or (f == :put_elem and length(args) == 3),
      do: {{:., meta, [EHLS.Memory, f]}, meta, Enum.map(args, &rewrite/1)},
      else: {f, meta, Enum.map(args, &rewrite/1)}
  end

  defp rewrite({{:., _, [{:__aliases__, _, [:Enum]}, :reduce]} = dot, meta, [enum, acc, fun]}),
    do: {rewrite(dot), meta, [quote(do: EHLS.Memory.data!(unquote(rewrite(enum)))), rewrite(acc), rewrite(fun)]}

  defp rewrite({:__aliases__, _, [:Kernel]}), do: Kernel
  defp rewrite({:__aliases__, _, [:Enum]}), do: Enum
  defp rewrite({:->, meta, [heads, body]}), do: {:->, meta, [heads, rewrite(body)]}
  defp rewrite({f, meta, args}) when is_list(args), do: {rewrite(f), meta, Enum.map(args, &rewrite/1)}
  defp rewrite({a, b}), do: {rewrite(a), rewrite(b)}
  defp rewrite(list) when is_list(list), do: Enum.map(list, &rewrite/1)
  defp rewrite(other), do: other

  @doc false
  # every defmem of the module (from EHLS.Compiler.before_compile)
  def check!(env) do
    defs = Module.get_attribute(env.module, :hw_mem_defs) || []
    sigs = Map.new(defs, &{{&1.name, &1.arity}, &1})
    macros = MapSet.new(Module.definitions_in(env.module, :defmacro) ++ Module.definitions_in(env.module, :defmacrop))

    for d <- defs do
      who = "defmem #{d.name}/#{d.arity}"

      # (a def clause of the same name and arity would take the memories unchecked)
      case Module.get_definition(env.module, {d.name, d.arity}) do
        {:v1, _, _, [_]} -> :ok
        _ -> error(env, d.line, "#{who}: another clause of #{d.name}/#{d.arity} (def): a defmem is its function's only clause")
      end

      Macro.prewalk({d.body, d.args}, fn
        {f, meta, args} = n when is_atom(f) and is_list(args) ->
          if MapSet.member?(macros, {f, length(args)}),
            do: error(env, meta[:line] || d.line, "#{who}: #{f}/#{length(args)} is a macro of the module: a defmem calls no macro but Kernel's")

          n

        n ->
          n
      end)

      try do
        check_def(d, sigs, who)
      catch
        {:defmem, message, line} -> error(env, line || d.line, message)
      end
    end

    :ok
  end

  # The env while a body is checked:
  #   live: variable => {memory, id}, the versions that may be used (each version its own id)
  #   ro:   variable => {memory, id}, versions a fn reads (those around it)
  #   dead: variable => memory, versions a newer one was made from
  defp check_def(d, sigs, who) do
    n = length(d.mems)
    live = d.mems |> Enum.with_index() |> Map.new(fn {pos, k} -> {key(Enum.at(d.args, pos)), {k, k}} end)
    env = %{live: live, ro: %{}, dead: %{}, sigs: sigs, who: who, next: n}
    env = for({a, pos} <- Enum.with_index(d.args), pos not in d.mems, reduce: env, do: (e -> shadow_pattern(a, e)))
    {kind, _} = value(d.body, env)
    expect!(kind, d.shape, Enum.to_list(0..(n - 1)), d.body, env)
  end

  # ---- kinds: :plain (no memory), {:v, k} (a version of memory k), {:shape, tuple shape, [k]} (a tuple holding some)

  defp norm(:memory), do: :memory
  defp norm({:tuple, ss} = s), do: if(slots(s) == 0, do: :any, else: {:tuple, Enum.map(ss, &norm/1)})
  defp norm(:any), do: :any

  defp kind_of(shape, ks) do
    case norm(shape) do
      :any -> :plain
      :memory -> {:v, hd(ks)}
      s -> {:shape, s, ks}
    end
  end

  defp expect!(kind, shape, ks, ast, env) do
    want = kind_of(shape, ks)

    unless kind == want do
      cond do
        kind_shape(kind) == norm(shape) ->
          fail(ast, "#{env.who}: the result gives the memories in another order than the arguments (the k-th memory " <>
                    "place of the result is the k-th memory argument's last version)")

        true ->
          fail(ast, "#{env.who}: the result is #{show(shape)}, the body gives #{show_kind(kind)}")
      end
    end

    :ok
  end

  defp kind_shape(:plain), do: :any
  defp kind_shape({:v, _}), do: :memory
  defp kind_shape({:shape, s, _}), do: s

  defp show_kind(kind), do: show(kind_shape(kind))

  # ---- statements

  # a match binds; another value is dropped (no version: one dropped would be a lost write)
  defp statement({:=, _, [pattern, rhs]}, env) do
    {kind, env} = value(rhs, env)
    bind(pattern, kind, env, rhs)
  end

  defp statement(ast, env) do
    case value(ast, env) do
      {:plain, env} -> env
      _ -> fail(ast, "#{env.who}: #{Macro.to_string(ast)} gives a version of a memory and drops it: bind it (tx = put_elem(tx, i, v))")
    end
  end

  defp bind(pattern, :plain, env, _rhs), do: shadow_pattern(pattern, env)
  defp bind(pattern, {:v, k}, env, rhs), do: bind_shape(pattern, :memory, [k], env, rhs) |> elem(1)
  defp bind(pattern, {:shape, s, ks}, env, rhs), do: bind_shape(pattern, s, ks, env, rhs) |> elem(1)

  defp bind_shape(pattern, :memory, [k | ks], env, rhs) do
    case pattern do
      {v, _, c} = var when is_atom(v) and is_atom(c) ->
        if String.starts_with?(Atom.to_string(v), "_"),
          do: fail(rhs, "#{env.who}: a version of a memory from #{Macro.to_string(rhs)} dropped (#{v}): bind it to a name and use it")

        {ks, new_version(env, key(var), k)}

      _ ->
        fail(rhs, "#{env.who}: a version of a memory is bound to a variable, not to #{Macro.to_string(pattern)}")
    end
  end

  defp bind_shape(pattern, :any, ks, env, _rhs), do: {ks, shadow_pattern(pattern, env)}

  defp bind_shape(pattern, {:tuple, shapes}, ks, env, rhs) do
    es =
      case pattern do
        {:{}, _, es} when length(es) == length(shapes) -> es
        {a, b} when length(shapes) == 2 -> [a, b]
        _ -> fail(rhs, "#{env.who}: #{Macro.to_string(rhs)} gives #{show({:tuple, shapes})}: match it with a tuple of that size")
      end

    Enum.zip(es, shapes) |> Enum.reduce({ks, env}, fn {p, s}, {ks, env} -> bind_shape(p, s, ks, env, rhs) end)
  end

  # ---- values

  # value(ast, env) -> {kind, env}
  defp value({v, _, c} = var, env) when is_atom(v) and is_atom(c) do
    k = key(var)

    cond do
      Map.has_key?(env.live, k) -> {{:v, elem(env.live[k], 0)}, kill(env, k)}
      Map.has_key?(env.dead, k) -> fail(var, dead_message(v, env))
      Map.has_key?(env.ro, k) -> fail(var, "#{env.who}: #{v} is a memory read here with elem only (in a fn, only Enum.reduce's accumulator is written)")
      true -> {:plain, env}
    end
  end

  defp value({f, _, args} = ast, env) when f in [:binding, :var!] and is_list(args),
    do: fail(ast, "#{env.who}: #{f} reaches variables by name: a defmem names its memories")

  defp value({f, _, args} = ast, env) when f in [:alias, :import, :require, :use] and is_list(args),
    do: fail(ast, "#{env.who}: #{f} in a defmem: put it in the module, before the defmem")

  defp value({{:., _, [{:@, _, _}, _]}, _, _} = ast, env),
    do: fail(ast, "#{env.who}: #{Macro.to_string(ast)}: a module in an attribute: name the module in the call")

  defp value({{:., _, [{:__aliases__, _, [:Kernel]}, f]}, _, _} = ast, env) when f in [:binding, :var!],
    do: fail(ast, "#{env.who}: #{f} reaches variables by name: a defmem names its memories")

  # elem: a read (the version not used up)
  defp value({:elem, _, [target, i]}, env) do
    case target do
      {v, _, c} when is_atom(v) and is_atom(c) ->
        if Map.has_key?(env.dead, key(target)), do: fail(target, dead_message(v, env))

      _ ->
        pure!(target, env)
    end

    {:plain, pure!(i, env)}
  end

  # put_elem: the target, the index and the value evaluated first, then the write
  defp value({:put_elem, _, [target, i, x]} = ast, env) do
    if is_tuple(target) and tuple_size(target) == 3 and is_atom(elem(target, 0)) and is_atom(elem(target, 2)) and
         Map.has_key?(env.ro, key(target)),
       do: fail(ast, "#{env.who}: #{elem(target, 0)} is written in a fn: only the accumulator of Enum.reduce is " <>
                     "(Enum.reduce(enum, #{elem(target, 0)}, fn x, #{elem(target, 0)} -> ... end))")

    {[kt, _, _], env} = operands([target, i, x], [:any, :plain, :plain], env, ast)

    case kt do
      {:v, k} -> {{:v, k}, env}
      :plain -> {:plain, env}
      _ -> fail(ast, "#{env.who}: put_elem of #{Macro.to_string(target)}, a tuple holding memories")
    end
  end

  # a match in an expression: no version in it (bind versions as statements)
  defp value({:=, _, [pattern, rhs]} = ast, env) do
    case value(rhs, env) do
      {:plain, env} ->
        {:plain, shadow_pattern(pattern, env)}

      {kind, env} ->
        # the match's value is the versions it bound, given on (a variable or a tuple of them)
        unless bound_only?(pattern),
          do: fail(ast, "#{env.who}: a version of a memory bound in an expression: bind it as a statement (tx = put_elem(tx, i, v))")

        value(pattern, bind(pattern, kind, env, rhs))
    end
  end

  defp value({:__block__, _, [_ | _] = es}, env) do
    {lead, [last]} = Enum.split(es, -1)
    value(last, Enum.reduce(lead, env, &statement/2))
  end

  # Enum.reduce(enum, version, fn x, acc -> ... end): the fn writes the accumulator, and reads the others
  defp value({{:., _, [{:__aliases__, _, [:Enum]}, :reduce]}, _, [enum, acc, {:fn, _, clauses}]} = ast, env) do
    {[_, ka], env} = operands([enum, acc], [:plain, :any], env, ast)

    case ka do
      {:v, k} ->
        next =
          Enum.reduce(clauses, env.next, fn clause, next ->
            {x, avar, guard, body} =
              case clause do
                {:->, _, [[{:when, _, [x, avar, g]}], body]} -> {x, avar, g, body}
                {:->, _, [[x, avar], body]} -> {x, avar, nil, body}
                _ -> fail(ast, "#{env.who}: Enum.reduce over a memory: fn x, acc -> ... end, the accumulator a variable")
              end

            unless match?({a, _, c} when is_atom(a) and is_atom(c), avar),
              do: fail(ast, "#{env.who}: Enum.reduce over a memory: fn x, acc -> ... end, the accumulator a variable")

            if key(avar) in vars(x),
              do: fail(ast, "#{env.who}: Enum.reduce's fn: #{elem(avar, 0)} names both the element and the accumulator")

            inner = shadow_pattern(x, enter_fn(%{env | next: next}))
            inner = new_version(inner, key(avar), k)
            if guard, do: guard!(guard, inner)

            case value(body, inner) do
              {{:v, ^k}, inner} -> inner.next
              _ -> fail(ast, "#{env.who}: the fn of Enum.reduce gives the accumulator's next version (#{elem(avar, 0)})")
            end
          end)

        {{:v, k}, %{env | next: next}}

      :plain ->
        {:plain, Enum.reduce(clauses, env, &fn_reads(&1, &2, ast))}

      _ ->
        fail(acc, "#{env.who}: Enum.reduce's accumulator, a tuple holding memories")
    end
  end

  # an Enum function that calls its fns before it returns (and keeps none): the fns read the versions around them,
  # the other arguments write nothing
  defp value({{:., _, [{:__aliases__, _, [:Enum]}, f]}, _, args} = ast, env)
       when is_map_key(@callbacks, {f, length(args)}) do
    calls = @callbacks[{f, length(args)}]

    {:plain,
     args
     |> Enum.with_index()
     |> Enum.reduce(env, fn
       {{:fn, _, clauses}, pos}, env -> if(pos in calls, do: Enum.reduce(clauses, env, &fn_reads(&1, &2, ast)), else: pure!({:fn, [], clauses}, env))
       {{:&, _, [b]} = a, pos}, env when not is_integer(b) -> if(pos in calls, do: capture_reads(b, env), else: pure!(a, env))
       {a, _}, env -> pure!(a, env)
     end)}
  end

  # for: reads only
  defp value({:for, _, parts} = ast, env) do
    # (the options: the keyword lists at the end, `reduce: ...` and the do block; a list before is a filter)
    {rev_opts, rev_gens} = parts |> Enum.reverse() |> Enum.split_while(&(is_list(&1) and &1 != [] and Keyword.keyword?(&1)))
    {gens, opts} = {Enum.reverse(rev_gens), rev_opts |> Enum.reverse() |> Enum.concat()}

    if Keyword.has_key?(opts, :reduce) and not match?({:plain, _}, value(opts[:reduce], env)),
      do: fail(ast, "#{env.who}: for reduce: with a memory: use Enum.reduce")

    inner =
      Enum.reduce(gens, enter_fn(env), fn
        {:<-, _, [p, e]}, i -> shadow_pattern(p, readonly!(e, i))
        g, i -> readonly!(g, i)
      end)

    for {k, v} <- opts, k != :do, do: readonly!(v, enter_fn(env))

    case Keyword.get(opts, :do) do
      nil -> :ok
      [{:->, _, _} | _] = clauses -> Enum.each(clauses, &fn_reads(&1, inner, ast))
      body -> readonly!(body, inner)
    end

    {:plain, env}
  end

  # a fn elsewhere may be kept and called later: it holds no memory
  defp value({:fn, _, _} = ast, env), do: {:plain, no_memory!(ast, env, "a fn holding a memory: only a fn given to an Enum function that calls it at once reads one")}
  defp value({:&, _, _} = ast, env), do: {:plain, no_memory!(ast, env, "a capture (&) holding a memory")}

  # a tuple holding versions: a value of that shape (bound to a tuple pattern, a branch's value, the result)
  defp value({:{}, _, es} = ast, env), do: tuple_value(es, env, ast)
  defp value({a, b} = ast, env), do: tuple_value([a, b], env, ast)

  defp value(ast, env) do
    case branches(ast) do
      {pre, outcomes} ->
        env = pre.(env)
        ends = for o <- outcomes, do: (fn {e, start} -> {value(e, start), raises?(e)} end).(outcome(o, env))

        # (a branch that raises, throws or exits gives no value; what it used up stays used up after, as a try
        # around may catch it and go on)
        going = for {e, false} <- ends, do: e
        kinds = if going == [], do: [:plain], else: Enum.map(going, &elem(&1, 0))
        ends = Enum.map(ends, &elem(&1, 0))

        kind =
          case Enum.uniq(kinds) do
            [k] -> k
            _ -> fail(ast, "#{env.who}: the branches give a version of a memory and something else (or other memories)")
          end

        {kind, merge(env, Enum.map(ends, &elem(&1, 1)))}

      nil ->
        case call(ast, env) do
          {sig, args} ->
            roles = for pos <- 0..(length(args) - 1), do: if(pos in sig.mems, do: :memory, else: :plain)
            {kinds, env} = operands(args, roles, env, ast)
            ks = for {:v, k} <- kinds, do: k
            {kind_of(sig.shape, ks), env}

          nil ->
            {:plain, generic(ast, env)}
        end
    end
  end

  defp tuple_value(es, env, ast) do
    {kinds, env} = operands(es, Enum.map(es, fn _ -> :any end), env, ast)
    shape = {:tuple, Enum.map(kinds, &kind_shape/1)}
    ks = Enum.flat_map(kinds, fn :plain -> []; {:v, k} -> [k]; {:shape, _, ks} -> ks end)
    {kind_of(shape, ks), env}
  end

  # anything else: no memory in it but read with elem, nothing written (its parts may bind and branch in ways not
  # followed here: with, try, receive, &&, ...)
  defp generic({:when, _, _} = ast, env), do: guard!(ast, env)
  defp generic({:@, _, _}, env), do: env
  defp generic({:->, _, [heads, body]}, env), do: pure!(body, Enum.reduce(heads, env, &pure!/2))
  defp generic({{:., _, [m, _]}, _, args}, env) when is_atom(m), do: Enum.reduce(args, env, &pure!/2)
  defp generic({{:., _, [{:__aliases__, _, _}, _]}, _, args}, env), do: Enum.reduce(args, env, &pure!/2)
  defp generic({{:., _, parts}, _, args}, env), do: Enum.reduce(parts ++ args, env, &pure!/2)
  defp generic({f, _, args}, env) when is_atom(f) and is_list(args), do: Enum.reduce(args, env, &pure!/2)
  defp generic({f, _, args}, env) when is_list(args), do: Enum.reduce([f | args], env, &pure!/2)
  defp generic({k, v}, env) when is_atom(k), do: pure!(v, env)
  defp generic(list, env) when is_list(list), do: Enum.reduce(list, env, &pure!/2)
  defp generic(_, env), do: env

  # an expression that holds no version and writes nothing (reads with elem are fine): the env as it was
  defp pure!(ast, env) do
    case value(ast, env) do
      {:plain, after_env} ->
        if changed(env, after_env) != [],
          do: fail(ast, "#{env.who}: #{Macro.to_string(ast)} writes a memory (or passes one on) inside an expression: " <>
                        "write it as a statement, tx = put_elem(tx, i, v), and use the new version after it")

        after_env

      _ ->
        fail(ast, "#{env.who}: #{Macro.to_string(ast)} is a memory (or a version of one): read it with elem, write it " <>
                  "with put_elem, pass it to a defmem function or give it in the result")
    end
  end

  # inside a fn or a for: nothing to write, versions only read; a value that is no memory
  defp readonly!(ast, env) do
    case value(ast, env) do
      {:plain, env} -> env
      _ -> fail(ast, "#{env.who}: #{Macro.to_string(ast)} is a memory: in a fn or a for it is only read with elem")
    end
  end

  # The operands of one call (or tuple): each evaluated where the others leave it, as Elixir does, but checked so
  # that the order does not matter: one that writes a memory (a version used up or made) is the only one using that
  # memory; a version given as it is is used up once all are evaluated (others may still read it); the same memory
  # given twice is refused. roles: :plain (no memory, nothing written), :memory (a version), :any.
  defp operands(es, roles, env0, ast) do
    evaluated =
      for {e, role} <- Enum.zip(es, roles) do
        case e do
          {v, _, c} when is_atom(v) and is_atom(c) and is_map_key(env0.live, {v, c}) and role != :plain ->
            %{kind: {:v, elem(env0.live[{v, c}], 0)}, env: env0, writes: [], moves: [key(e)], mentions: mention_ks(e, env0)}

          _ ->
            {kind, env_i} = value(e, env0)

            case {role, kind} do
              {:plain, :plain} -> :ok
              {:plain, _} -> pure!(e, env0)
              {:memory, {:v, _}} -> :ok
              {:memory, _} -> fail(e, "#{env0.who}: a memory goes here, #{Macro.to_string(e)} is none (a memory argument or a version of one)")
              {:any, _} -> :ok
            end

            writes = changed(env0, env_i)
            if role == :plain and writes != [], do: pure!(e, env0)
            %{kind: kind, env: env_i, writes: writes, moves: [], mentions: mention_ks(e, env0)}
        end
      end

    indexed = Enum.with_index(evaluated)

    for {a, i} <- indexed, {b, j} <- indexed, i != j do
      written = for w <- a.writes, do: memory_of(w, env0) || memory_of(w, a.env)

      if Enum.any?(written, &(&1 in b.mentions)),
        do: fail(ast, "#{env0.who}: in #{Macro.to_string(ast)} one part writes a memory another part uses: write it " <>
                      "first, as a statement")

      if i < j and Enum.any?(a.moves, fn m -> m in b.moves or memory_of(m, env0) in Enum.map(b.moves, &memory_of(&1, env0)) end),
        do: fail(ast, "#{env0.who}: #{Macro.to_string(ast)} gives the same memory twice")
    end

    env =
      Enum.reduce(evaluated, env0, fn a, env ->
        env = Enum.reduce(a.writes, env, fn k, env -> apply_change(env, a.env, k) end)
        env = %{env | next: max(env.next, a.env.next)}
        Enum.reduce(a.moves, env, &kill(&2, &1))
      end)

    {Enum.map(evaluated, & &1.kind), env}
  end

  defp memory_of(k, env) do
    case env.live[k] || env.ro[k] do
      {m, _} -> m
      nil -> env.dead[k]
    end
  end

  # the variables whose version changed between two envs (used up, made, bound again)
  defp changed(before, after_env) do
    keys = Map.keys(before.live) ++ Map.keys(after_env.live) ++ Map.keys(after_env.dead)

    keys
    |> Enum.uniq()
    |> Enum.filter(fn k -> before.live[k] != after_env.live[k] or before.dead[k] != after_env.dead[k] end)
  end

  defp apply_change(env, from, k) do
    live = if Map.has_key?(from.live, k), do: Map.put(env.live, k, from.live[k]), else: Map.delete(env.live, k)
    dead = if Map.has_key?(from.dead, k), do: Map.put(env.dead, k, from.dead[k]), else: Map.delete(env.dead, k)
    %{env | live: live, dead: dead}
  end

  # a call of a defmem of the module: {sig, args} or nil
  defp call({name, _, args}, env) when is_atom(name) and is_list(args) do
    case env.sigs[{name, length(args)}] do
      nil -> nil
      sig -> {sig, args}
    end
  end

  defp call(_, _), do: nil

  # if / unless / cond / case: {a function taking the env to the one the branches start from, the branches}
  defp branches({f, _, [c, kw]}) when f in [:if, :unless] and is_list(kw) do
    {&pure!(c, &1), [Keyword.get(kw, :do), Keyword.get(kw, :else)]}
  end

  defp branches({:cond, _, [[do: clauses]]}) do
    {fn env -> Enum.reduce(clauses, env, fn {:->, _, [[c], _]}, e -> pure!(c, e) end) end,
     for({:->, _, [_, e]} <- clauses, do: e)}
  end

  defp branches({:case, _, [subject, [do: clauses]]}) do
    {&pure!(subject, &1),
     for {:->, _, [[head], e]} <- clauses do
       {pattern, guard} = case head, do: ({:when, _, [p, g]} -> {p, g}; p -> {p, nil})
       {:hw__clause, pattern, guard, e}
     end}
  end

  defp branches(_), do: nil

  # a branch and the env it starts from (a case clause's pattern binds, its guard holds no memory)
  defp outcome({:hw__clause, pattern, guard, e}, env) do
    env = shadow_pattern(pattern, env)
    if guard, do: guard!(guard, env)
    {e, env}
  end

  defp outcome(e, env), do: {e, env}

  # the branches' ends joined: a version is still usable after only if no branch used it up or bound its name again;
  # the names bound inside are the branches'
  defp merge(env, ends) do
    {live, dead} =
      Enum.reduce(env.live, {%{}, env.dead}, fn {k, v}, {live, dead} ->
        if Enum.all?(ends, &(&1.live[k] == v)), do: {Map.put(live, k, v), dead}, else: {live, Map.put(dead, k, elem(v, 0))}
      end)

    %{env | live: live, dead: dead, next: Enum.max([env.next | Enum.map(ends, & &1.next)])}
  end

  # a fn (of an Enum function) or a for: the versions around it read only
  defp enter_fn(env), do: %{env | live: %{}, ro: Map.merge(env.ro, env.live)}

  defp fn_reads({:->, _, [heads, body]}, env, _ast) do
    {patterns, guard} =
      case heads do
        [{:when, _, ps}] -> {Enum.drop(ps, -1), List.last(ps)}
        ps -> {ps, nil}
      end

    inner = Enum.reduce(patterns, enter_fn(env), &shadow_pattern/2)
    if guard, do: guard!(guard, inner)
    readonly!(body, inner)
    %{env | next: max(env.next, inner.next)}
  end

  defp fn_reads(_, env, ast), do: fail(ast, "#{env.who}: #{Macro.to_string(ast)}")

  # &expr given to an Enum function that calls it: reads, as a fn does (&1... are no variables)
  defp capture_reads({:/, _, [_, _]} = b, env), do: pure!({:&, [], [b]}, env)

  defp capture_reads(b, env) do
    readonly!(b, enter_fn(env))
    env
  end

  defp raises?({f, _, args}) when f in [:raise, :throw, :exit, :reraise] and is_list(args), do: true
  defp raises?({{:., _, [{:__aliases__, _, [:Kernel]}, f]}, _, _}) when f in [:raise, :throw, :exit, :reraise], do: true
  defp raises?({:__block__, _, [_ | _] = es}), do: raises?(List.last(es))
  defp raises?(_), do: false

  defp bound_only?({v, _, c}) when is_atom(v) and is_atom(c), do: not String.starts_with?(Atom.to_string(v), "_")
  defp bound_only?({:{}, _, es}), do: Enum.all?(es, &bound_only?/1)
  defp bound_only?({a, b}), do: bound_only?(a) and bound_only?(b)
  defp bound_only?(_), do: false

  defp guard!(ast, env), do: no_memory!(ast, env, "a memory in a guard (or a pin): read it with elem in the body")

  defp no_memory!(ast, env, message) do
    if Enum.any?(Map.keys(env.live) ++ Map.keys(env.ro) ++ Map.keys(env.dead), &mentions?(ast, &1)),
      do: fail(ast, "#{env.who}: #{message}")

    env
  end

  defp new_version(env, k, m), do: %{forget(env, k) | next: env.next + 1} |> put_in([:live, k], {m, env.next})
  defp kill(env, k), do: %{env | live: Map.delete(env.live, k), dead: Map.put(env.dead, k, elem(env.live[k], 0))}
  defp forget(env, k), do: %{env | live: Map.delete(env.live, k), dead: Map.delete(env.dead, k), ro: Map.delete(env.ro, k)}

  # a pattern's names bound to plain values (a pin of a memory refused); a memory's name keeps naming its versions
  # (bound again to something else, which name the code after a scope means is easy to mistake)
  defp shadow_pattern(pattern, env) do
    Macro.prewalk(pattern, nil, fn
      {:^, _, _} = pin, acc -> guard!(pin, env); {nil, acc}
      n, acc -> {n, acc}
    end)

    for {v, _} = k <- vars(pattern), Map.has_key?(env.live, k) or Map.has_key?(env.ro, k) or Map.has_key?(env.dead, k),
        do: fail(pattern, "#{env.who}: #{v} names a memory: give the value bound here another name")

    Enum.reduce(vars(pattern), env, &forget(&2, &1))
  end

  defp vars(pattern) do
    Macro.prewalk(pattern, [], fn
      {:^, _, _}, acc -> {nil, acc}
      {v, _, c} = n, acc when is_atom(v) and is_atom(c) and v != :_ -> {n, [key(n) | acc]}
      n, acc -> {n, acc}
    end)
    |> elem(1)
  end

  # the memories whose versions an expression names (read, given or written)
  defp mention_ks(ast, env) do
    Macro.prewalk(ast, [], fn
      {v, _, c} = n, acc when is_atom(v) and is_atom(c) ->
        case env.live[{v, c}] || env.ro[{v, c}] do
          {m, _} -> {n, [m | acc]}
          nil -> {n, acc}
        end

      n, acc ->
        {n, acc}
    end)
    |> elem(1)
    |> Enum.uniq()
  end

  defp mentions?(ast, k) do
    Macro.prewalk(ast, false, fn
      {v, _, c} = n, _ when is_atom(v) and is_atom(c) and {v, c} == k -> {n, true}
      n, acc -> {n, acc}
    end)
    |> elem(1)
  end

  defp key({v, _, c}), do: {v, c}

  defp dead_message(v, env),
    do: "#{env.who}: #{v} is a version of a memory that a newer one was made from (put_elem, or passed on): " <>
          "use the newer one (tx = put_elem(tx, i, v))"

  defp show(:memory), do: "memory"
  defp show(:any), do: "any"
  defp show({:tuple, ss}), do: "{" <> Enum.map_join(ss, ", ", &show/1) <> "}"

  defp fail(ast, message) do
    line = case ast, do: ({_, meta, _} when is_list(meta) -> meta[:line]; _ -> nil)
    throw({:defmem, message, line})
  end

  defp error(env, line, message), do: raise(CompileError, file: env.file, line: line, description: message)
end
