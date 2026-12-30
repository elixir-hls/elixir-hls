defmodule EHLS.Compiler do
  @moduledoc false
  # What `use EHLS` and `definstance` do at compile time: the functions checked and made circuits, the
  # instances placed. Apart from EHLS, which holds what runs on the board (the helpers the generated code calls,
  # `subscribe`, `pack`), so that an application's pack carries none of this.

  # what the generated code calls at run time, and the compiler uses too
  import EHLS, only: [unsigned: 2, wrap: 3, layout: 1, packed_size: 1, runtime: 0]

  @compile {:no_warn_undefined, :hw_kernels}

  # a kernel's ports: values wider than this go in words
  @port 32
  # the longest output list, list(t, n) (the circuit has n places for its elements)
  @max_list 64

  def using(opts, caller) do
    if Module.has_attribute?(caller.module, :hw_nx), do: raise(ArgumentError, EHLS.NxPasses.apart())

    packages =
      case Keyword.get(opts, :blocks, []) do
        :config ->
          :config

        entries ->
          for entry <- entries do
            case entry do
              {:{}, _, [m, o]} -> {Macro.expand(m, caller), o}
              {m, o} when is_list(o) -> {Macro.expand(m, caller), o}
              m -> {Macro.expand(m, caller), []}
            end
          end
      end
      |> EHLS.Blocks.configured(caller)

    blocks = Enum.map(packages, &elem(&1, 0))
    EHLS.Backend.check!()
    EHLS.Blocks.check_soc!(blocks)
    peripherals = EHLS.Blocks.peripherals(blocks, Keyword.get(opts, :peripherals, []))

    # also without an output directory, so that options that cannot work stop the compile
    pkgs = for {m, o} <- packages, do: EHLS.Blocks.describe(m, o, caller.module)

    if dir = EHLS.out_dir(caller.module) do
      File.mkdir_p!(dir)
      base = inspect(caller.module) |> Macro.underscore() |> String.replace("/", "_")
      if pkgs != [], do: File.write!(Path.join(dir, base <> ".packages"), JSON.encode!(pkgs))

      if peripherals != [] do
        list = for {name, gw} <- peripherals, do: %{name: name, gateware: gw}
        File.write!(Path.join(dir, base <> ".peripherals"), JSON.encode!(list))
      end
    end

    # read by definstance while the module body expands
    Module.put_attribute(caller.module, :hw_blocks, blocks)
    Module.put_attribute(caller.module, :hw_packages, for({m, o} <- packages, do: EHLS.Blocks.used(m, o)))
    Module.put_attribute(caller.module, :hw_block_tables, Map.new(pkgs, &{&1.gateware, &1.table}))

    # (a package's wires and pins: only in its own circuits, circuits/0)
    own = fn pkg -> Enum.any?(blocks, &(function_exported?(&1, :gateware, 0) and &1.gateware() == pkg.gateware and
                                         function_exported?(&1, :circuits, 0) and caller.module in &1.circuits())) end

    ports =
      for pkg <- pkgs, {name, port} <- Map.get(pkg, :level_ports, %{}), not ((port[:inner] == true or port[:pad] != nil) and not own.(pkg)),
          reduce: %{} do
        acc ->
          if Map.has_key?(acc, name), do: raise(ArgumentError, "duplicate level endpoint #{inspect(name)}")
          Map.put(acc, name, %{port | ports: Enum.map(port.ports, &%{provider: pkg.gateware, name: &1})})
      end

    Module.put_attribute(caller.module, :hw_endpoint_ports, ports)

    # on: the module's own functions placed on the CPU as C or as Elixir (EHLS.NIF.Module)
    nif_module =
      if Keyword.has_key?(opts, :on),
        do: EHLS.NIF.Module.Wrap.using(Keyword.fetch!(opts, :on), Keyword.get(opts, :direct, false),
                                       Keyword.get(opts, :slice_ms), caller)

    Module.register_attribute(caller.module, :ehls, accumulate: true)

    quote do
      import Bitwise
      import EHLS, only: [definstance: 2, definstance: 3, signed: 2, unsigned: 2]
      @on_definition EHLS.Definition
      @before_compile EHLS
      unquote(nif_module)
    end
  end


  def remember(caller, attr, entry) do
    defs = Module.get_attribute(caller.module, attr) || []
    entry = put_elem(entry, tuple_size(entry) - 1, entry |> elem(tuple_size(entry) - 1) |> EHLS.Then.read(caller) |> unqualify(caller))
    Module.put_attribute(caller.module, attr, [Tuple.insert_at(entry, tuple_size(entry), caller.line) | defs])
    nil
  end

  @stream_fns [:map, :filter, :transform, :zip_with, :chunk_every, :concat, :run, :unzip, :block_ram, :registers]
  @agent_fns %{start_link: :ehls_agent, get_and_update: :ehls_get_and_update, update: :ehls_update, get: :ehls_get}

  @bitwise_calls [band: 2, bor: 2, bxor: 2, bnot: 1, bsl: 2, bsr: 2]

  # EHLS.Stream.map(...) (or through an alias of EHLS.Stream) is map(...): the functions of EHLS.Stream are written in a
  # pipe with or without their module. Those of EHLS.Agent are written with it, as Elixir's Agent's are: marked here
  defp unqualify(ast, caller) do
    Macro.prewalk(ast, fn
      {{:., _, [{:__aliases__, _, _} = mod, f]}, m, args} = call when is_list(args) ->
        case Macro.expand(mod, caller) do
          Bitwise when f in [:band, :bor, :bxor, :bnot, :bsl, :bsr] ->
            {{:., [], [Bitwise, f]}, m, args}

          EHLS.Stream when f in @stream_fns -> {f, m, args}
          EHLS.Memory when f in [:read, :write] -> {f, m, args}
          EHLS.Agent when is_map_key(@agent_fns, f) -> {Map.fetch!(@agent_fns, f), m, args}
          EHLS.PubSub when f in [:broadcast, :subscribe] -> {f, [{:ehls_pubsub, true} | m], args}
          # a module attribute's list read at an index: a table in the circuit
          Enum when f == :at and length(args) == 2 and elem(hd(args), 0) == :@ -> {:hw__at, m, args}
          # any other module named absolutely: the definitions are made, and another module's functions found
          # (import_chains), at the end of the module, where a later alias of the same name would mean another one
          expanded when is_atom(expanded) -> {{:., elem(elem(call, 0), 1), [pin(mod, caller), f]}, m, args}

          _ -> call
        end

      # topics are written with their module, as Phoenix.PubSub's
      {f, m, args} when f in [:broadcast, :subscribe] and is_list(args) ->
        if m[:ehls_pubsub] do
          {f, m, args}
        else
          raise CompileError,
            file: caller.file,
            line: m[:line] || caller.line,
            description: "#{f}(...): a topic's functions are written with their module, EHLS.PubSub.#{f}(...)"
        end

      {f, m, args} = call when is_atom(f) and is_list(args) ->
        arity = length(args)

        if {f, arity} in @bitwise_calls and
             Macro.Env.lookup_import(caller, {f, arity}) == [function: Bitwise] do
          {f, Keyword.put(m, :ehls_bitwise, true), args}
        else
          call
        end

      other ->
        other
    end)
  end

  # Definitions wait for the end of the module (EHLS.__before_compile__/1): clauses of one function come together, and a
  # function can call one defined below it. Tables are read then too, so an attribute set twice has its last value.
  def before_compile(env) do
    # (a `def` with a @spec of EHLS's types is one of them: EHLS.Definition)
    # (without its `then`s, EHLS.Then: what the CPU runs is the `def` as written)
    defs = for {head, body, at} <- EHLS.Definition.read(env), do: {head, EHLS.Then.read(body, env), at}
    instances = Enum.reverse(Module.get_attribute(env.module, :hw_instance_defs) || [])
    # their types, from their @specs (EHLS.InstanceSpec)
    instances = EHLS.InstanceSpec.read(instances, defs, env)
    # how their functions are placed, as Elixir's Stream has it (EHLS.Placed)
    instances = EHLS.Placed.read(instances, defs, env)
    # memories as arguments (EHLS.MemoryArgs): names in the circuits
    {instances, memories, after_memory} = EHLS.MemoryArgs.read(instances, defs, env)
    defs = defs ++ after_memory
    # calls of functions written with Nx (`defn`, EHLS.Nx)
    instances = for {_, _, _, line} = i <- instances, do: EHLS.Error.compile(env.file, line, fn -> EHLS.NxPasses.place(i, env) end)
    # flat_map(steps, fn ... end), instances chosen by a value (EHLS.Calls); each after those it calls
    instances = for {_, _, _, line} = i <- instances, do: EHLS.Error.compile(env.file, line, fn -> EHLS.Calls.read(i, env) end)
    instances = EHLS.Error.compile(env.file, env.line, fn -> EHLS.Calls.in_order(instances, env.module) end)

    # (a helper of a placed function's name with other arguments, which nothing here calls, is Elixir's only)
    defs = EHLS.Definition.called(defs, for({_, _, chain, _} <- instances, do: chain))

    # a `def` no instance places need not be a circuit: what stops one only says so
    optional = not_placed(defs, instances)

    defs =
      Enum.flat_map(defs, fn {head, body, at} ->
        circuit(head_name(head), at.line, optional, env, fn -> [{head, unqualify(body, at), at.line}] end)
      end)

    # a stream function of another module called here (Mod.chain(...)): Mod's functions brought in (import_chains/3)
    {defs, instances} = import_all(defs, instances, optional, env)
    # (the stream functions among them: EHLS.Placed)
    defs =
      Enum.filter(defs, fn {head, body, line} ->
        circuit(head_name(head), line, optional, env, fn -> [EHLS.Placed.check!(head, body, defs, env)] end) != []
      end)

    # functions of several streams, or that make lists of them: written in the instances that call them (EHLS.StreamBody)
    {instances, defs, of_streams} = EHLS.StreamBody.place(instances, defs, env)

    # an instance called with one list, as the function it places (EHLS.ListArgs): one of streams from here on
    instances = EHLS.ListArgs.read(instances, defs, env)
    # values of several shapes, {:add, x} | {:keep, x, y}: plain tuples from here on (EHLS.Tagged)
    by_name = Enum.group_by(defs, fn {head, _, _} -> head_name(head) end)
    defs = defs |> Enum.uniq_by(fn {head, _, _} -> head_name(head) end) |> Enum.flat_map(fn {head, _, _} -> EHLS.Definition.names_once(by_name[head_name(head)]) end)
    with_atoms = defs
    {defs, instances, tagged, tagged_reads} = EHLS.Tagged.circuits(defs, instances, env.module, fn name, line, make -> circuit(name, line, optional, env, make) end)
    Process.put(:ehls_tagged, tagged)
    Process.put(:ehls_tagged_reads, tagged_reads)
    Process.put(:ehls_tagged_fns, if(tagged == %{}, do: %{}, else: EHLS.Tagged.signatures(with_atoms)))
    # (what is written, not made below)
    users = for {head, _, _} <- defs, uniq: true, do: head_name(head)
    # functions of finite lists, where they are placed: functions of an element and a state (EHLS.FiniteList)
    as_brought = with_atoms ++ of_streams
    {instances, defs, list_steps} = EHLS.FiniteList.place(instances, defs, env)

    # (and of those that came with it, the ones only such a function calls)
    optional = not_placed(defs, instances)

    groups =
      EHLS.Error.compile(env.file, env.line, fn ->
        by_name = Enum.group_by(defs, fn {head, _, _} -> head_name(head) end)
        for {head, _, line} <- Enum.uniq_by(defs, fn {head, _, _} -> head_name(head) end), do: {head_name(head), line, by_name[head_name(head)]}
      end)

    # the functions Elixir compiled as they are written (name => module): the CPU runs those
    Module.put_attribute(env.module, :hw_written,
      for({name, _, [{head, _, _} | _]} <- groups, into: %{}, do: {name, EHLS.Definition.mark(head).module}))

    merged =
      Enum.flat_map(groups, fn {name, line, clauses} ->
        circuit(name, line, optional, env, fn ->
          EHLS.Definition.check!(name, clauses, env.module)
          {head, body} = EHLS.Syntax.merge(for {head, body, l} <- clauses, do: {head, EHLS.Definition.body!(body), l})
          [%{name: name, line: line, head: head, body: EHLS.Syntax.resolve_pattern_attributes(body, env.module)}]
        end)
      end)

    # how many elements a function of a state gives (EHLS.Outputs), and that transform and the agents take theirs
    given = EHLS.Outputs.kinds(merged, users)
    Module.put_attribute(env.module, :hw_outputs, Map.new(given, fn {f, kind} -> {f, with({:one, _, _} <- kind, do: :one)} end))
    rets = for %{name: f, head: head} <- merged, into: %{}, do: {f, with({:"::", _, [_, r]} <- with({:when, _, [h, _]} <- head, do: h), do: r)}
    for {head, _, chain, line} <- instances, do: EHLS.Error.compile(env.file, line, fn -> EHLS.Outputs.check!(chain, elem(EHLS.Pipeline.head!(head), 0), given, &rets[&1]) end)

    functions =
      Enum.flat_map(merged, fn %{name: name, line: line} = f ->
        circuit(name, line, optional, env, fn ->
          if stream_head?(f.head), do: EHLS.Outputs.check!(f.body, name, given, &rets[&1])
          {head, body} = plain_form(name, EHLS.Outputs.form(f, given), env.module)
          [%{name: name, line: line, head: head, body: body}]
        end)
      end)

    # (one that calls itself, or calls one that does)
    functions = Enum.filter(functions, fn f -> circuit(f.name, f.line, optional, env, fn -> [callees_first(f, functions)] end) != [] end)

    Module.put_attribute(env.module, :hw_all_fns, Enum.map(functions, & &1.name))
    {streams, words} = Enum.split_with(functions, &stream_head?(&1.head))
    stream_names = Enum.map(streams, & &1.name)

    # words first: a stream function's stages are known by then
    quoted =
      for f <- EHLS.Error.compile(env.file, env.line, fn -> callees_first(words) ++ callees_first(streams) end) do
        circuit(f.name, f.line, optional, env, fn ->
          quoted = define(f.head, f.body, %{env | line: f.line, file: file_of(f.name, env)})
          if f.name in optional, do: [soft_kernel(quoted)], else: [quoted]
        end)
      end

    # agents: `n = agent(init)` and its functions, written as transform with the agent's name (agents/2)
    instances =
      for {head, opts, chain, line} <- instances do
        EHLS.Error.compile(env.file, line, fn -> {head, opts, agents(chain, head, env), line} end)
      end

    # an agent with a name (EHLS.Agent.start_link(init, name: MyApp.Count)): a module of that name says where it is, so
    # that EHLS.Agent.get(MyApp.Count, fun) reads it from the CPU
    named = Module.get_attribute(env.module, :hw_agent_names) || []

    for {name, inst, n} <- named do
      mod = env.module
      # (this module compiled before, as an application's is when mix ehls.compile compiles it again)
      again? = Code.ensure_loaded?(name) and function_exported?(name, :__ehls_agent__, 0) and match?({^mod, _, _}, name.__ehls_agent__()) and
                 Enum.count(named, &(elem(&1, 0) == name)) == 1

      EHLS.Error.compile(env.file, env.line, fn ->
        if (Code.ensure_loaded?(name) and not again?) or Module.open?(name),
          do: raise(ArgumentError, "EHLS.Agent.start_link(..., name: #{inspect(name)}): a module of that name is there already")

        Module.create(name, quote do
          @moduledoc false
          @doc false
          def __ehls_agent__, do: {unquote(mod), unquote(inst), unquote(n)}
        end, Macro.Env.location(env))
      end)
    end

    # where each instance runs: its on:, else the default (EHLS.placement/0). An instance of streams on the CPU is a
    # process, not a circuit (cpu_instance/5, cpu_level_instance/5); the others go on to the cut and the circuits.
    {cpu_instances, instances} =
      EHLS.Error.compile(env.file, env.line, fn ->
        instances
        |> Enum.map(fn {head, opts, chain, line} ->
          {name, _args} = EHLS.Pipeline.head!(head)
          # (what mix ehls.sim --calls calls runs here, whatever it says)
          place = if "#{inspect(env.module)}.#{name}" in called_here(), do: :beam, else: Keyword.get(opts, :on, EHLS.placement())

          unless place in [:cpu, :beam, :nif, :fpga],
            do: raise(ArgumentError, "definstance #{name}: on: is :fpga, :cpu, :beam or :nif, not #{inspect(place)}")

          # on: :beam / :nif: on the CPU, as Elixir / as the generated C (EHLS.cpu_code/0 for on: :cpu)
          opts = Keyword.delete(opts, :on)
          opts = if place in [:beam, :nif], do: Keyword.put(opts, :"$ehls_code", place), else: opts
          {place != :fpga, {head, opts, chain, line}}
        end)
        |> Enum.split_with(&elem(&1, 0))
        |> then(fn {c, f} -> {Enum.map(c, &elem(&1, 1)), Enum.map(f, &elem(&1, 1))} end)
      end)

    functions = Module.get_attribute(env.module, :hw_fns) || %{}
    stream_functions = Module.get_attribute(env.module, :hw_stream_fns) || %{}
    builtin_to_stream? =
      not Map.has_key?(functions, :to_stream) and
        not Map.has_key?(stream_functions, :to_stream) and
        not Enum.any?(cpu_instances ++ instances, fn {head, _, _, _} ->
          match?({:to_stream, _}, EHLS.Pipeline.head!(head))
        end)

    # the instances of levels on the CPU, known to those in the FPGA (compiled first) as such: none can wire one in
    for {_, _, body, line} <- cpu_instances, EHLS.Wiring.wiring?(body) or EHLS.Wiring.stream_bridges?(body, builtin_to_stream?) do
      raise CompileError, file: env.file, line: line, description: "value wiring is FPGA-only (use on: :fpga)"
    end

    cpu_levels = for {h, _, _, _} <- cpu_instances, {n, a} = EHLS.Pipeline.head!(h), EHLS.Level.level?(a), do: {n, %{on: :cpu}}
    Module.put_attribute(env.module, :hw_levels, Map.merge(Map.new(cpu_levels), Module.get_attribute(env.module, :hw_levels) || %{}))

    level_defs =
      for {head, opts, body, _} <- instances, {name, args} = EHLS.Pipeline.head!(head),
          EHLS.Level.level?(args), into: %{}, do: {name, {args, opts, body}}

    describe = fn name, args, body -> EHLS.Level.describe!(name, args, [], body, functions, ret_of(name, env.module), &spec!/1) end
    emit = fn module, function, functions, roms -> emit_combination(module, function, functions, env.module, roms) end
    collect = fn used, wired ->
      unless MapSet.disjoint?(wired, used), do: raise(ArgumentError, "a named level instance is connected more than once")
      MapSet.union(wired, used)
    end

    places? = instances != []

    {instances, _wired} =
      Enum.map_reduce(instances, MapSet.new(), fn {head, opts, body, line} = instance, wired ->
        EHLS.Error.compile(env.file, line, fn ->
          if EHLS.Wiring.wiring?(body) or EHLS.Wiring.stream_bridges?(body, builtin_to_stream?) do
            {name, args} = EHLS.Pipeline.head!(head)
            {remaining, used} = EHLS.Wiring.compile!(name, body, env, functions, level_defs, describe, emit, builtin_to_stream?)

            placed =
              case remaining do
                nil ->
                  if args != [] or opts != [],
                    do: raise(ArgumentError, "definstance #{name}: value wiring takes no CPU arguments or options")
                  nil
                body ->
                  {head, opts, EHLS.Placed.left!(name, body, functions), line}
              end

            {placed, collect.(used, wired)}
          else
            {instance, wired}
          end
        end)
      end)

    instances = Enum.reject(instances, &is_nil/1)

    # (a module of steps places none itself: the module that places them has the marks with them, import_chains/3)
    unread = block_ram_tables(env.module) -- (Module.get_attribute(env.module, :hw_block_ram_read) || [])
    unread = if places?, do: unread, else: unread -- attrs_read(defs)

    for t <- unread do
      raise CompileError, file: env.file, line: env.line,
        description: "@ehls block_ram: #{inspect(t)}: no clocked step of the FPGA wiring reads @#{t} (a stream's function has its tables where its kernel does)"
    end

    # the instances of levels first: an instance wiring one in knows its type and initial value (a function on the CPU too)
    {lvls, instances} = Enum.split_with(instances, fn {head, _, _, _} -> EHLS.Level.level?(elem(EHLS.Pipeline.head!(head), 1)) end)

    placed_lvls =
      for {head, opts, chain, line} <- lvls do
        EHLS.Error.compile(env.file, line, fn -> instance(head, opts, chain, %{env | line: line}) end)
      end

    # a stage on: :cpu cuts its instance in two (EHLS.CpuStage); the driver's functions come with it, and the kernels made for
    # functions on the CPU with levels wired in (EHLS.Level.place, as in the FPGA). After the functions: a stage with state is
    # placed with its initial value, which needs the state's type
    {streams, drivers, cut_kernels} =
      EHLS.Error.compile(env.file, env.line, fn ->
        attr = fn k -> Module.get_attribute(env.module, k) end
        # a function's state: a stateful kernel's, or a plain function's second argument where it is placed with transform
        accs = for {f, %{params: [_, {_, spec} | _]}} <- attr.(:hw_fns) || %{}, into: %{}, do: {f, spec}
        states = Map.merge(accs, attr.(:hw_states) || %{})
        types = attr.(:hw_types) || %{}

        place = fn chain ->
          EHLS.Level.place(chain, attr.(:hw_fns) || %{}, attr.(:hw_levels) || %{}, inspect(env.module), &spec_ast/1, %{},
                           attr.(:hw_kernel_levels) || %{})
        end

        {is, ds, defs} =
          instances
          |> Enum.map(&EHLS.CpuStage.split(&1, env.module, states, types, place))
          |> Enum.reduce({[], [], []}, fn {i, d, k}, {is, ds, ks} -> {is ++ i, ds ++ d, ks ++ k} end)

        kernels =
          for {gname, head, body} <- Enum.uniq_by(defs, &elem(&1, 0)), gname not in (attr.(:hw_circuits) || []),
              do: define(head, body, env)

        {is, ds, kernels}
      end)

    # the module's instances of streams by name: called inside another, a wire to it (build/3)
    Module.put_attribute(env.module, :hw_stream_instances, for({head, _, _, _} <- streams, do: elem(EHLS.Pipeline.head!(head), 0)))

    placed =
      placed_lvls ++
        for {head, opts, chain, line} <- streams do
          caller = %{env | line: line}
          EHLS.Error.compile(env.file, line, fn -> instance(head, opts, chain, caller) end)
        end ++
        # the instances of levels first: one of streams wiring one in knows its type and initial value
        for {head, opts, chain, line} <- Enum.sort_by(cpu_instances, fn {h, _, _, _} -> not EHLS.Level.level?(elem(EHLS.Pipeline.head!(h), 1)) end) do
          caller = %{env | line: line}
          {name, args} = EHLS.Pipeline.head!(head)

          EHLS.Error.compile(env.file, line, fn ->
            if EHLS.Level.level?(args) and opts[:"$ehls_code"] == :nif,
              do: raise(ArgumentError, "definstance #{name}: an instance of levels as C (on: :nif) is not there yet: on: :beam or :cpu")

            if EHLS.Level.level?(args),
              do: cpu_level_instance(name, args, Keyword.delete(opts, :"$ehls_code"), chain, caller),
              else: as_function(cpu_instance(name, args, opts, chain, caller), name, caller)
          end)
        end

    # what another module needs to place this one's stream functions (import_chains/3): the definitions as written (those
    # brought in too), the stream functions' names, the values of the attributes they read
    # (its functions of lists as they are, not those made of them here)
    sources = %{
      defs: as_brought,
      streams: stream_names,
      attrs: for(a <- attrs_read(as_brought), Module.has_attribute?(env.module, a), into: %{}, do: {a, Module.get_attribute(env.module, a)}),
      block_ram: in_block_ram(env.module)
    }

    quote do
      unquote_splicing(EHLS.Definition.types(env))
      unquote_splicing(EHLS.Tagged.functions(with_atoms, tagged, env.module))
      unquote_splicing(list_steps)
      unquote_splicing(List.flatten(quoted))
      unquote_splicing(cut_kernels)
      unquote_splicing(placed)
      unquote_splicing(drivers)
      unquote_splicing(for {name, info} <- memories, do: EHLS.MemoryArgs.wrapper(name, info))
      unquote(
        cond do
          instances != [] or placed != [] or Module.get_attribute(env.module, :ehls_nif_module_on) -> recompile(env, :built_for)
          with_atoms != [] -> recompile(env, :on_host?)
          true -> nil
        end
      )

      @doc false
      def __ehls_sources__, do: unquote(Macro.escape(sources))

      unquote(
        if calls = Module.get_attribute(env.module, :hw_calls) do
          quote do
            @doc false
            def __ehls_calls__, do: unquote(calls)
          end
        end
      )

      @doc false
      def __ehls_instances__, do: unquote(Macro.escape(Module.get_attribute(env.module, :hw_instance_info) || %{}))

      unquote(
        if memories != %{} do
          quote do
            @doc false
            def __ehls_memories__, do: unquote(Macro.escape(memories))
          end
        end
      )
    end
  end

  # the functions no instance places, nor one of those it places calls
  defp not_placed(defs, instances) do
    used = EHLS.Definition.used(for({head, body, _} <- defs, do: {head_name(head), body}), for({_, _, chain, _} <- instances, do: chain))
    for({head, _, _} <- defs, name = head_name(head), name not in used, do: name) |> MapSet.new()
  end

  # Where the instances run and through what is fixed as the module is compiled. Mix asks this at each compile, so that a project
  # compiled for its circuits (EHLS_SOC=litex mix ehls.sim) is compiled again without them, and the other way. Of a module of functions only,
  # what differs is __ehls_calls__/0, on the host alone.
  defp recompile(env, what) do
    # (not in a build of circuits or C, which compiles its files by itself)
    if Process.whereis(Mix.ProjectStack) && Mix.Project.get() && System.get_env("EHLS_OUT_DIR") == nil && not Module.defines?(env.module, {:__mix_recompile__?, 0}) do
      quote do
        @doc false
        def __mix_recompile__?, do: EHLS.Compiler.unquote(what)() != unquote(Macro.escape(apply(__MODULE__, what, [])))
      end
    end
  end

  @doc false
  def built_for, do: {EHLS.placement(), EHLS.Backend.soc(), EHLS.runtime(), EHLS.cpu_code()}

  @doc false
  # compiled for this computer, not for a board's runtime
  def on_host?, do: EHLS.runtime() == nil and System.get_env("EHLS_TARGET") != "cpu"

  # "Module.name" of each instance to run on this computer (EHLS.SimCalls)
  defp called_here, do: "EHLS_CALLED_HERE" |> System.get_env("") |> String.split(",", trim: true)

  # import_chains/3 for the module's definitions, and the attributes it brings set. A name or an attribute that another
  # module's functions have too stops the compile, but where a function that need not be a circuit calls them: that one
  # is left out
  defp import_all(defs, instances, optional, env) do
    {defs, instances, attrs} =
      try do
        EHLS.Error.compile(env.file, env.line, fn ->
          got = import_chains(defs, instances, env)
          if MapSet.size(optional) > 0, do: apart!(got, defs, env)
          got
        end)
      rescue
        e in CompileError ->
          if MapSet.size(optional) == 0, do: reraise(e, __STACKTRACE__)
          names = for({head, _, _} <- defs, do: head_name(head)) |> Enum.uniq()
          among = fn set -> Enum.filter(defs, fn {head, _, _} -> head_name(head) in set end) end
          line = fn name -> Enum.find_value(defs, fn {head, _, line} -> if head_name(head) == name, do: line end) end
          needed = MapSet.new(Enum.reject(names, &(&1 in optional)))
          first = EHLS.Error.compile(env.file, env.line, fn -> import_chains(among.(needed), instances, env) end)

          {_, got} =
            Enum.reduce(Enum.filter(names, &(&1 in optional)), {needed, first}, fn name, {kept, got} ->
              with_it = MapSet.put(kept, name)

              case circuit(name, line.(name), optional, env, fn -> [among.(with_it) |> import_chains(instances, env) |> apart!(defs, env)] end) do
                [] -> {kept, got}
                [more] -> {with_it, more}
              end
            end)

          got
      end

    for {a, v} <- attrs, do: Module.put_attribute(env.module, a, v)
    {defs, instances}
  end

  # a function brought in is one of this module: not beside one of its name that the module imports (Elixir's error
  # comes later, where nothing can be left out)
  defp apart!({all, _, _} = got, defs, env) do
    own = for {head, _, _} <- defs, do: head_name(head)

    for {head, _, _} <- all, head_name(head) not in own, arity <- head_arities(head),
        {from, fs} <- env.functions, {head_name(head), arity} in fs do
      raise ArgumentError, "#{head_name(head)}/#{arity} is imported from #{inspect(from)} and would be a function of this module too"
    end

    got
  end

  # What `make` gives for the function `name`, a list. An error stops the compile, but for a function that need not be a
  # circuit (optional): [] then, nothing of it kept, and a line that says why where circuits are made.
  defp circuit(name, line, optional, env, make) do
    if name in optional do
      attrs = hw_attributes(env.module)

      try do
        make.()
      rescue
        e ->
          for {a, _} <- hw_attributes(env.module), do: Module.delete_attribute(env.module, a)
          for {a, v} <- attrs, do: Module.put_attribute(env.module, a, v)
          no_circuit(env.module, name, line, e)
          []
      end
    else
      EHLS.Error.compile(file_of(name, env), line, make)
    end
  end

  # the file a function is written in, another module's where it is brought in from there: its lines are that file's
  defp file_of(name, env), do: Map.get(Module.get_attribute(env.module, :hw_files) || %{}, name, env.file)

  defp hw_attributes(module) do
    for a <- Module.attributes_in(module), String.starts_with?(Atom.to_string(a), "hw_"), do: {a, Module.get_attribute(module, a)}
  end

  defp no_circuit(module, name, line, e) do
    if EHLS.out_dir(module) do
      why = e |> Exception.message() |> String.split("\n") |> hd() |> String.replace(~r/^#{Regex.escape(to_string(name))}: /, "")
      IO.puts("not a circuit: #{inspect(module)}.#{name} (line #{line}): #{why}")
    end
  end

  # a kernel not placed whose MLIR cannot be made (known when the module body runs) is left out, not an error
  defp soft_kernel(quoted) do
    Macro.prewalk(quoted, fn
      {{:., m, [mod, :__write_kernel__]}, cm, args} -> {{:., m, [mod, :__try_write_kernel__]}, cm, args}
      n -> n
    end)
  end

  @doc false
  def __try_write_kernel__(_file, line, dir, sig, params, result, body, tables) do
    write_kernel(dir, Map.put(sig, :optional, true), params, result, body, tables)
  rescue
    e -> IO.puts("not a circuit: #{sig.module}.#{sig.function} (line #{line}): #{e |> Exception.message() |> String.replace("", "")}")
  end

  # the module of `al` (named absolutely: pin) when f/arity is one of its circuits' functions (a module of `use EHLS` other
  # than this one)
  # a module named absolutely, but those the compiler reads by their name as written (Enum.reduce, Kernel, Tuple,
  # EHLS.GPIO.read) when they are written so
  @by_name [[:Enum], [:Kernel], [:Tuple], [:Bitwise], [:EHLS, :GPIO]]
  defp remote_function({:__aliases__, _, parts} = al, f, arity, caller) do
    mod = Macro.expand(al, caller)

    # (the names left as written, Enum and the like, are no other module's: pin)
    with true <- parts not in @by_name,
         true <- is_atom(mod) and mod != caller.module,
         {:module, ^mod} <- Code.ensure_compiled(mod),
         true <- function_exported?(mod, :__ehls_sources__, 0),
         true <- Enum.any?(mod.__ehls_sources__().defs, fn {head, _, _} -> head_name(head) == f and arity in head_arities(head) end) do
      mod
    else
      _ -> nil
    end
  end

  defp pin({:__aliases__, am, parts} = al, caller) do
    expanded = Macro.expand(al, caller)

    cond do
      not is_atom(expanded) -> al
      parts in @by_name and Module.concat(parts) == expanded -> al
      true -> {:__aliases__, am, [expanded]}
    end
  end

  # A function of another module of `use EHLS`: a stream function, `x |> Mod.chain(k)`, its stages placed here as if
  # written here; a function captured where a definstance places one (`transform(0, &Mod.step/2)`) or called in
  # one (`Mod.f(x)`). Mod's functions (those called, and those they call and its chains place) are brought in as Mod wrote them, with the values of the attributes they read
  # (Mod.__ehls_sources__/0); the call becomes `chain(k)`, `&step/2`, `f(x)`. Modules are named absolutely where the
  # call was written (unqualify), so a later alias does not change which one it is. A name both here and in Mod, one two such
  # modules define differently, or an attribute of another value, stops the compile.
  defp import_chains(defs, instances, env) do
    # another module's function, captured (&Mod.f/n: matched through its &, a division is none), piped into
    # (x |> Mod.f(k): one argument more) or called, becomes local; its module's sources are kept. A capture's or a pipe's
    # call of none is not tried again as a plain call (ehls_checked).
    local = fn al, f, arity, local, checked, acc ->
      case remote_function(al, f, arity, env) do
        nil -> {checked, acc}
        mod -> {local, Map.update(acc, mod, [f], &[f | &1])}
      end
    end

    remote = fn ast, acc ->
      Macro.prewalk(ast, acc, fn
        {:&, cm, [{:/, sm, [{{:., dm, [{:__aliases__, _, _} = al, f]}, m, []}, k]}]}, acc
        when is_atom(f) and is_integer(k) ->
          local.(al, f, k, {:&, cm, [{:/, sm, [{f, m, nil}, k]}]},
                 {:&, cm, [{:/, sm, [{{:., dm, [al, f]}, [{:ehls_checked, true} | m], []}, k]}]}, acc)

        {:|>, pm, [lhs, {{:., dm, [{:__aliases__, _, _} = al, f]}, m, args}]}, acc when is_atom(f) and is_list(args) ->
          local.(al, f, length(args) + 1, {:|>, pm, [lhs, {f, m, args}]},
                 {:|>, pm, [lhs, {{:., dm, [al, f]}, [{:ehls_checked, true} | m], args}]}, acc)

        {{:., _, [{:__aliases__, _, _} = al, f]}, m, args} = n, acc when is_atom(f) and is_list(args) ->
          if m[:ehls_checked], do: {n, acc}, else: local.(al, f, length(args), {f, m, args}, n, acc)

        n, acc ->
          {n, acc}
      end)
    end

    {defs, imports} =
      Enum.map_reduce(defs, %{}, fn {head, body, line}, acc ->
        {body, acc} = remote.(body, acc)
        {{head, body, line}, acc}
      end)

    {instances, imports} =
      Enum.map_reduce(instances, imports, fn {head, opts, chain, line}, acc ->
        {chain, acc} = remote.(chain, acc)
        {{head, opts, chain, line}, acc}
      end)

    # of a module's functions the ones called here and those they use, with the attributes they read
    imports =
      for {mod, called} <- imports do
        src = mod.__ehls_sources__()
        clauses = for {head, body, _} <- src.defs, do: {head_name(head), body}
        used = EHLS.Definition.used(clauses, for(f <- called, do: {f, [], []}))
        defs = Enum.filter(src.defs, fn {head, _, _} -> head_name(head) in used end)
        read = attrs_read(defs)
        {mod, %{defs: defs, attrs: Enum.filter(src.attrs, fn {a, _} -> a in read end), block_ram: for(t <- src.block_ram, t in read, do: t)}}
      end

    # (their tables marked @ehls block_ram: stay so)
    Module.put_attribute(env.module, :hw_block_ram_from, Enum.uniq(for {_, src} <- imports, t <- src.block_ram, do: t))

    # (this module's functions, those of no circuit too)
    own = MapSet.new(defs, fn {head, _, _} -> head_name(head) end)
    own = env.module |> Module.definitions_in() |> Enum.map(&elem(&1, 0)) |> MapSet.new() |> MapSet.union(own)

    {_checked, attrs} =
      for {mod, src} <- Enum.sort_by(imports, fn {mod, _} -> inspect(mod) end), reduce: {%{}, %{}} do
        {acc, attrs} ->
          attrs =
            for {a, v} <- src.attrs, reduce: attrs do
              attrs ->
                has = if is_map_key(attrs, a), do: {:ok, attrs[a]}, else: Module.has_attribute?(env.module, a) && {:ok, Module.get_attribute(env.module, a)}

                if has && has !== {:ok, v},
                  do: raise(ArgumentError, "#{inspect(mod)}'s functions read @#{a}, which #{inspect(env.module)} has of another value")

                if has, do: attrs, else: Map.put(attrs, a, v)
            end

          # (a function's clauses together: two modules may bring the same one, not two of a name)
          {src.defs
          |> Enum.group_by(fn {head, _, _} -> head_name(head) end, fn {head, body, _line} -> as_written({head, body}) end)
          |> Enum.reduce(acc, fn {name, clauses}, acc ->
            cond do
              name in own ->
                raise ArgumentError,
                      "#{inspect(mod)}'s functions used here come with its other ones, and #{inspect(env.module)} has #{name} too"

              Map.has_key?(acc, name) and Map.fetch!(acc, name) !== clauses ->
                raise ArgumentError, "#{name} comes from two modules whose functions are used here"

              true ->
                Map.put(acc, name, clauses)
            end
          end), attrs}
      end

    # Mod's definitions first, in its order (its clauses together), then this module's
    imported = imports |> Enum.flat_map(fn {_, src} -> src.defs end) |> Enum.uniq_by(fn {head, body, _} -> as_written({head, body}) end)
    all = imported ++ defs

    # two functions whose circuits would have one name (pick? and pick!: kernel_name)
    all
    |> Enum.map(fn {head, _, _} -> head_name(head) end)
    |> Enum.uniq()
    |> Enum.group_by(&kernel_name(env.module, &1))
    |> Enum.each(fn
      {_, [_]} -> :ok
      {circuit, names} ->
        raise ArgumentError, "#{Enum.map_join(names, " and ", &to_string/1)} would make circuits of one name, #{circuit}: rename one"
    end)

    files =
      for {mod, src} <- imports, file = mod.module_info(:compile)[:source], {head, _, _} <- src.defs, into: %{}, do: {head_name(head), to_string(file)}

    Module.put_attribute(env.module, :hw_files, files)
    {all, instances, attrs}
  end

  # (a definition without where it was written: two modules may have the same one on other lines)
  defp as_written(ast), do: Macro.prewalk(ast, &Macro.update_meta(&1, fn _ -> [] end))

  # the arity a head is made with
  defp head_arities({:when, _, [h, _]}), do: head_arities(h)
  defp head_arities({:"::", _, [{_, _, params}, _]}) when is_list(params), do: [length(params)]

  defp head_arities(_), do: []

  # the attributes a module's definitions read (@t, @k), for another module bringing them in
  defp attrs_read(defs) do
    defs
    |> Enum.map(fn {head, body, _line} -> {head, body} end)
    |> Macro.prewalk([], fn
      {:@, _, [{a, _, c}]} = n, acc when is_atom(a) and is_atom(c) -> {n, [a | acc]}
      n, acc -> {n, acc}
    end)
    |> elem(1)
    |> Enum.uniq()
  end

  # writes the function's circuit; gives the body it is made of (nil when no circuit is made), its tables read in
  # logic, and those in block RAM (EHLS.Table.place: each read an input of the circuit after its parameters). placed: of a
  # clocked step %{tables: its memories, known: what they hold, who: what the errors name}, to which the module's tables
  # are added that the step reads at a field of its state, the large ones and those of @ehls block_ram: (EHLS.Placement);
  # with check: true only whether the memories can be, :ok or {:error, why}. [] of a function without a state
  defp emit_combination(_name, function, functions, module, %{check: true, tables: ts, known: known, who: who}) do
    try do
      {_, placed} = placer(lowered(:check, function, functions), function, module, who, known).(ts)
      %{params: [_, {_, state} | _]} = function
      declared = EHLS.Range.leaves(state)

      # (an index of another type is an error for one marked, EHLS.Wiring's rom_node)
      Enum.find_value(placed, :ok, fn %{table: t, field: field, values: values} ->
        {w, signed} = Enum.at(declared, field)

        if signed or w > EHLS.Table.address_width(length(values)),
          do: {:error, "#{known[t].name} is read at a field of type #{if signed, do: "s", else: "u"}#{w}: an index of a memory is unsigned, " <>
                         "at most #{EHLS.Table.address_width(length(values))} bits for its #{length(values)} words"}
      end)
    rescue
      e in ArgumentError -> {:error, String.replace_prefix(Exception.message(e), "#{who}: ", "")}
    end
  end

  defp emit_combination(name, function, functions, module, placed) do
    dir = EHLS.out_dir(module)
    {roms, who} = if placed == [], do: {[], "value circuit #{name}"}, else: {placed.tables, placed.who}
    known = if placed == [], do: %{}, else: Map.get(placed, :known, %{})

    asked = in_block_ram(module)

    if dir || placed != [] || asked != [] do
      lowered = lowered(name, function, functions)

      if placed == [] do
        for t <- tables_read(lowered, known), t in asked,
            do: raise(ArgumentError, "@#{t} is asked for in block RAM (@ehls block_ram: #{inspect(t)}), and is read here by a function without a state: " <>
                                       "a memory's word comes a clock after its address, which only the state of a transform holds")
      end

      roms =
        if placed == [],
          do: [],
          else: roms ++ tables_placed(tables_read(lowered, known), asked, placer(lowered, function, module, who, known), who, module)

      {placed_body, placed} =
        case function.params do
          [_, {state, state_type} | _] -> EHLS.Table.place(lowered, roms, state, state_type, module, who, known)
          _ -> {lowered, []}
        end

      constants = fn body ->
        body
        |> EHLS.Table.lut(module, who, known)
        |> Macro.prewalk(fn
          {:@, _, [{a, _, c}]} when is_atom(a) and is_atom(c) ->
            case Module.get_attribute(module, a) do
              n when is_integer(n) -> n
              _ -> raise ArgumentError, "value circuit attribute @#{a} must be an integer or a list of integers read with Enum.at"
            end
          node -> node
        end)
      end

      if dir do
        params = function.params ++ Enum.map(placed, &{&1.var, &1.type})
        {mlir, nil} = EHLS.MLIR.function(name, params, function.ret, constants.(placed_body), [], 64, :comb)
        File.mkdir_p!(dir)
        File.write!(Path.join(dir, name <> ".comb.mlir"), mlir)
        # (which arguments each output comes from: EHLS.Wiring's check of loops through a package's wires)
        Process.put({EHLS.MLIR, :lane_inputs, name}, EHLS.MLIR.lane_inputs(mlir))
        # the body as the CPU reads it (the placed tables read in logic, a memory's write index its value), for
        # EHLS.Range
        range_body =
          Macro.prewalk(constants.(lowered), fn
            {:hw__index, _, [i, _n]} -> i
            node -> node
          end)

        {range_body, placed}
      else
        {nil, placed}
      end
    else
      {nil, []}
    end
  end

  defp lowered(name, function, functions),
    do: function.body |> EHLS.Syntax.lower() |> EHLS.Inline.calls(name, functions, [])

  # tables of a step -> its body with their reads made inputs (EHLS.Table.place)
  defp placer(lowered, %{params: [_, {state, state_type} | _]}, module, who, known),
    do: &EHLS.Table.place(lowered, &1, state, state_type, module, who, known)

  # the tables of the module a step reads, not at a constant index only: [{name, entries}]
  defp tables_read(body, known) do
    {_, ts} =
      Macro.prewalk(body, [], fn
        {:hw__at, _, [{:@, _, [{t, _, _}]}, i]} = n, ts when not is_integer(i) and not is_map_key(known, t) -> {n, [t | ts]}
        n, ts -> {n, ts}
      end)

    ts |> Enum.reverse() |> Enum.uniq()
  end

  # those of them in block RAM: the ones asked for, and the large ones the step reads at one field of its state
  defp tables_placed(ts, asked, place, who, module) do
    Enum.filter(ts, fn t ->
      values = EHLS.Table.values!(module, t, who)
      {bits, _} = EHLS.Table.type(values)

      cond do
        t in asked ->
          Module.put_attribute(module, :hw_block_ram_read, [t | Module.get_attribute(module, :hw_block_ram_read) || []])
          true

        EHLS.Placement.large?(length(values), bits) ->
          try do
            place.([t])
            true
          rescue
            e in ArgumentError ->
              EHLS.Placement.note(module, Exception.message(e))
              false
          end

        true ->
          false
      end
    end)
  end

  # those and the ones marked in the modules whose steps are placed here
  defp in_block_ram(module), do: Enum.uniq(block_ram_tables(module) ++ (Module.get_attribute(module, :hw_block_ram_from) || []))

  # @ehls block_ram: :art, or a list of them: the module's tables that are in block RAM, whatever their size
  defp block_ram_tables(module) do
    for entry <- Module.get_attribute(module, :ehls) || [], option <- List.wrap(entry) do
      case option do
        {:block_ram, ts} ->
          for t <- List.wrap(ts) do
            unless is_atom(t) and match?([_ | _], Module.get_attribute(module, t)),
              do: raise(ArgumentError, "@ehls block_ram: #{inspect(ts)}: the name of a table of the module, @art a list of integers, as :art")

            t
          end

        other ->
          raise ArgumentError, "@ehls #{inspect(other)}: the one option is block_ram: :art, the table @art in block RAM"
      end
    end
    |> List.flatten()
    |> Enum.uniq()
  end

  # A function is written as plain Elixir: one of an accumulator returns the tuple it returns, {output, next_acc}, as for
  # Stream.transform, and an output that may be missing is a list of at most one ({[y], acc} / {[], acc}). Which argument is
  # the state is said where the function is placed (transform, get_and_update: the kernel is made then, EHLS.Level.place),
  # except for a function that has a memory or returns a list: stateful from its definition, its second argument the state.
  # Such a function is given here the compiler's own form: the state's type marked, the result the output's (a list:
  # list(t, n), [t] being list(t, 1)).
  defp plain_form(name, {head, body}, module) do
    if stream_head?(head) do
      {head, body}
    else
      {h, guard} = case head, do: ({:when, _, [h, g]} -> {h, g}; h -> {h, nil})
      {:"::", hm, [{^name, nm, params}, ret]} = h
      # x |> f(y): f(x, y)
      body = Macro.prewalk(body, fn {:|>, _, [x, call]} -> Macro.pipe(x, call, 0); n -> n end)

      for p <- params do
        t = case p, do: ({:\\, _, [{:"::", _, [_, t]}, _]} -> t; {:"::", _, [_, t]} -> t; _ -> nil)
        if match?({:state, _, [_]}, t),
          do: raise(ArgumentError, "#{name}: a state is an argument of its type (n :: u16) and the result {output, next_state}; transform(init, &#{name}/2) says it is the state")
      end

      if match?({:emit, _, [_]}, ret),
        do: raise(ArgumentError, "#{name}: an output that may be missing, or several, is a list: :: {[type], state_type} (at most one) or {list(type, n), state_type} (at most n), returning {[y], next}, {[], next}, {[a, b], next}")

      Macro.prewalk(body, fn
        {f, _, a} when f in [:emit, :skip] and is_list(a) ->
          raise ArgumentError, "#{name}: an output that may be missing, or several, is a list: {[y], next}, {[], next}, {[a, b], next}"

        n ->
          n
      end)

      if Enum.any?(params, &match?({:"::", _, [_, {:memory, _, _}]}, &1)),
        do: raise(ArgumentError, "#{name}: a memory is a tuple in the state: {pos, hist} :: {u8, tuple(s16, 256)}, elem(hist, i), put_elem(hist, i, v)")

      listed? = list_result?(ret)
      ret_o = case ret, do: ({[o], st} -> {{:list, [], [o, 1]}, st}; r -> r)

      # a function whose state holds a tuple: kept as written, for a memory where it is placed
      # (EHLS.Level and EHLS.TupleState)
      # the state is the second argument (Stream.transform's function); a chunk, w :: tuple(t, n), is no state
      state = Enum.at(params, 1)
      tuple_state? = state != nil and tuple_typed?(state)

      # its source, for a memory where it is placed; a whole state of one type written out, {s16, s16, s16}, is one too
      if tuple_state? or one_type_state?(state) do
        tuples = Module.get_attribute(module, :hw_tuple_sources) || %{}
        Module.put_attribute(module, :hw_tuple_sources,
          Map.put(tuples, name, %{params: params, ret: ret, ret_o: ret_o, body: body, guard: guard, listed?: listed?}))
      end

      # a pattern in the head ({pos, hist} :: {u8, tuple(s16, 8)}): one variable, matched at the start of the body
      {params, body} = unpattern(params, body)
      head = {:"::", hm, [{name, nm, params}, ret]}
      head = if guard, do: {:when, [], [head, guard]}, else: head
      # a function whose state holds a tuple is a plain function, its output a list or not: its kernel is made where it
      # is placed (with transform, its state in registers, or its large tuples as EHLS.TupleState makes them)
      if tuple_state?, do: {head, body}, else: plain_form_state(name, head, body, h, hm, nm, params, ret, guard, listed?)
    end
  end

  defp one_type_state?({:"::", _, [_, t]}) do
    case tuple_items(t) do
      [a | _] = ts -> length(ts) > 1 and Enum.all?(ts, &(&1 == a or Macro.to_string(&1) == Macro.to_string(a))) and tuple_items(a) == []
      [] -> false
    end
  end

  defp one_type_state?(_), do: false

  # a state holding a tuple: tuple(t, n), or a tuple written out inside the state's tuple, {pos, {s16, s16, s16}}
  defp tuple_typed?({:"::", _, [_, t]}), do: has_tuple_n?(t) or Enum.any?(tuple_items(t), &(tuple_items(&1) != []))
  defp tuple_typed?(_), do: false

  defp tuple_items({a, b}), do: [a, b]
  defp tuple_items({:{}, _, ts}), do: ts
  defp tuple_items(_), do: []

  defp has_tuple_n?(t), do: elem(Macro.prewalk(t, false, fn {:tuple, _, [_, _]} = n, _ -> {n, true}; n, a -> {n, a} end), 1)

  defp unpattern(params, body) do
    {params, binds} =
      params
      |> Enum.with_index()
      |> Enum.map_reduce([], fn
        {{:"::", _, [{v, _, c}, _]} = p, _}, acc when is_atom(v) and is_atom(c) ->
          {p, acc}

        {{:"::", m, [pat, t]}, k}, acc ->
          var = {:"hw__p#{k}", [], nil}
          {{:"::", m, [var, t]}, acc ++ [{:=, [], [pat, var]}]}

        {p, _}, acc ->
          {p, acc}
      end)

    body =
      case {binds, body} do
        {[], b} -> b
        {bs, {:__block__, m, es}} -> {:__block__, m, bs ++ es}
        {bs, b} -> {:__block__, [], bs ++ [b]}
      end

    {params, body}
  end

  # a result whose output is a list: {[t], s} (at most one) or {list(t, n), s}
  defp list_result?({[_], _}), do: true
  defp list_result?({{:list, _, [_, _]}, _}), do: true
  defp list_result?(_), do: false

  defp plain_form_state(name, head, body, _h, hm, nm, params, ret, guard, listed?) do
      if listed? do
        {out, state_t} =
          case ret do
            {[o], st} -> {{:list, [], [o, 1]}, st}
            {o, st} -> {o, st}
            _ -> raise ArgumentError, "#{name}: with a memory, the result is {output, next_state}"
          end

        params =
          case params do
            [x, {:"::", pm, [sv, t]} | rest] ->
              unless Macro.to_string(t) == Macro.to_string(state_t),
                do: raise(ArgumentError, "#{name}: the state #{Macro.to_string(sv)} is #{Macro.to_string(t)} and the result gives #{Macro.to_string(state_t)} as the next one")

              [x, {:"::", pm, [sv, {:state, [], [t]}]} | rest]

            _ ->
              raise ArgumentError, "#{name}: the second argument is the state (a memory or a list in the result needs one)"
          end

        h = {:"::", hm, [{name, nm, params}, out]}
        {if(guard, do: {:when, [], [h, guard]}, else: h), body}
      else
        {head, body}
      end
  end

  # An agent (EHLS.Agent, as Elixir's Agent): `{:ok, n} = EHLS.Agent.start_link(init)` one state;
  # `x |> EHLS.Agent.get_and_update(n, &f/2)` each element through f(x, state) -> {output, next state}, its output going
  # on; `EHLS.Agent.update(n, &f/2)` the same, ending the pipe (marked :ehls_agent, :ehls_get_and_update, :ehls_update by
  # unqualify). Written here as transform(init, &f/2, agent: n), the first also name: n when the agent has a name (EHLS.Agent.get(Name, fun),
  # `inst(:get, :n)`): the circuit shares one state among them (hls_litex Agent), one element at a time.
  defp agents(chain, head, env) do
    module = env.module
    exprs = case chain, do: ({:__block__, _, es} -> es; e -> [e])

    for e <- exprs do
      Macro.prewalk(e, fn
        {f, _, args} when f in [:agent, :get_and_update, :update] and is_list(args) ->
          what = if f == :agent, do: "start_link", else: f
          raise ArgumentError, "definstance: #{f}(...): an agent's functions are written with their module, EHLS.Agent.#{what}(...)"

        {:=, _, [{_, _, c}, {:ehls_agent, _, _}]} when is_atom(c) ->
          raise ArgumentError, "definstance: EHLS.Agent.start_link(initial) gives {:ok, agent}: {:ok, n} = EHLS.Agent.start_link(initial)"

        n ->
          n
      end)
    end

    {decls, rest} =
      Enum.split_with(exprs, &match?({:=, _, [{:ok, {_, _, c}}, {:ehls_agent, _, [_ | _]}]} when is_atom(c), &1))

    {inst, _} = EHLS.Pipeline.head!(head)

    # the agents with a name are read from the CPU: the circuit for reading them is made
    readable =
      for {:=, _, [{:ok, {n, _, _}}, {:ehls_agent, _, [_ | opts]}]} <- decls, into: MapSet.new() do
      case opts do
        [] ->
          nil

        [[name: alias]] ->
          name = Macro.expand(alias, env)

          unless is_atom(name) and String.starts_with?(Atom.to_string(name), "Elixir."),
            do: raise(ArgumentError, "definstance: EHLS.Agent.start_link(initial, name: Name): the name is a module name, as MyApp.Count")

          names = Module.get_attribute(module, :hw_agent_names) || []
          Module.put_attribute(module, :hw_agent_names, names ++ [{name, inst, n}])
          n

        other ->
          raise ArgumentError, "definstance: EHLS.Agent.start_link(initial, name: Name), got the options #{Macro.to_string(other)}"
      end
    end
    |> MapSet.delete(nil)

    if decls == [] do
      for e <- exprs, uses_agent?(e),
          do: raise(ArgumentError, "definstance: EHLS.Agent.get_and_update / update need an agent: {:ok, n} = EHLS.Agent.start_link(initial)")

      chain
    else
      table = Map.new(decls, fn {:=, _, [{:ok, {n, _, _}}, {:ehls_agent, _, [init | _]}]} -> {n, init} end)
      # a function's state: a kernel's (a memory or a list in its result), or a plain function's second argument
      fns = Module.get_attribute(module, :hw_fns) || %{}

      states =
        Map.merge(
          for({f, %{params: [_, {_, s} | _]}} <- fns, into: %{}, do: {f, s}),
          Module.get_attribute(module, :hw_states) || %{}
        )

      for {n, _} <- table, not Enum.any?(rest, &uses?(&1, n)),
          do: raise(ArgumentError, "definstance: the agent #{n} is used by no EHLS.Agent.get_and_update / update")
      # named: the agents whose first function is written (it carries name:); their state types, %{n => {f, spec}}
      {rest, {_, kept}} =
        Enum.map_reduce(rest, {MapSet.new(), %{}}, fn e, named ->
          # from the outside in: the pipe ending in update before update itself
          Macro.prewalk(e, named, fn
            {:|>, m, [lhs, {:ehls_update, um, args}]}, named ->
              {t, named} = agent_stage(um, args, {table, readable}, states, named, "update")
              {{:|>, m, [{:|>, m, [lhs, t]}, {:run, um, []}]}, named}

            {:ehls_get_and_update, m, args}, named ->
              agent_stage(m, args, {table, readable}, states, named, "get_and_update")

            {:ehls_update, _, [_, _]}, _named ->
              raise ArgumentError, "definstance: EHLS.Agent.update(agent, &f/2) ends a pipe: x |> EHLS.Agent.update(n, &f/2)"

            {:ehls_get, _, [{n, _, c} | _]}, _named when is_atom(c) and is_map_key(table, n) ->
              raise ArgumentError, "definstance: EHLS.Agent.get(#{n}, ...), an agent's state as a level, is not there yet"

            node, named ->
              {node, named}
          end)
        end)

      # (what the CPU reads an agent with a name as: agent_gets/3)
      Module.put_attribute(module, :hw_agent_states, Map.put(Module.get_attribute(module, :hw_agent_states) || %{}, inst, Map.new(kept, fn {n, {_, spec}} -> {n, spec} end)))

      case rest, do: ([e] -> e; es -> {:__block__, [], es})
    end
  end

  defp agent_stage(m, [{n, _, c}, f], {table, readable}, states, named, what) when is_atom(c) do
    init = Map.get(table, n) || raise(ArgumentError, "definstance: EHLS.Agent.#{what}(#{n}, ...): #{n} is no agent of this instance ({:ok, n} = EHLS.Agent.start_link(initial))")

    fun =
      case f do
        {:&, _, [{:/, _, [{g, _, _}, 2]}]} when is_atom(g) -> g
        _ -> raise ArgumentError, "definstance: EHLS.Agent.#{what}(#{n}, &f/2): f a function of the element and the state, with a @spec of EHLS's types"
      end

    spec = Map.get(states, fun) || raise(ArgumentError, "definstance: EHLS.Agent.#{what}(#{n}, &#{fun}/2): #{fun} takes no state")

    {named, specs} = named

    # the agent's functions all take the one state
    case Map.get(specs, n) do
      nil -> :ok
      {_, ^spec} -> :ok
      {other, s} -> raise ArgumentError, "definstance: #{fun} and #{other} share the agent #{n}, but their states are #{EHLS.type_name(spec)} and #{EHLS.type_name(s)}"
    end

    opts = if MapSet.member?(named, n) or not MapSet.member?(readable, n), do: [agent: n], else: [agent: n, name: n]
    {{:transform, m, [init, f, opts]}, {MapSet.put(named, n), Map.put_new(specs, n, {fun, spec})}}
  end

  defp agent_stage(_m, args, _tables, _states, _named, what),
    do: raise(ArgumentError, "definstance: EHLS.Agent.#{what}(agent, &f/2), got EHLS.Agent.#{what}(#{Enum.map_join(args, ", ", &Macro.to_string/1)})")

  defp uses_agent?(e),
    do: elem(Macro.prewalk(e, false, fn {f, _, _} = n, _acc when f in [:ehls_get_and_update, :ehls_update] -> {n, true}; n, acc -> {n, acc} end), 1)

  defp uses?(e, n),
    do: elem(Macro.prewalk(e, false, fn {f, _, [{^n, _, _} | _]} = x, _acc when f in [:ehls_get_and_update, :ehls_update] -> {x, true}; x, acc -> {x, acc} end), 1)

  defp head_name({:when, _, [h, _]}), do: head_name(h)
  defp head_name({:"::", _, [{name, _, _}, _]}) when is_atom(name), do: name
  defp head_name(head), do: elem(parse_head(head), 0)

  # in source order, each after the functions it calls
  defp callees_first(functions) do
    by_name = Map.new(functions, &{&1.name, &1})
    {order, _} = Enum.reduce(functions, {[], MapSet.new()}, fn f, acc -> visit(f, by_name, [], acc) end)
    Enum.reverse(order)
  end

  # f after the functions it calls
  defp callees_first(f, functions) do
    {order, _} = visit(f, Map.new(functions, &{&1.name, &1}), [], {[], MapSet.new()})
    Enum.reverse(order)
  end

  defp visit(f, by_name, path, {order, done}) do
    cond do
      f.name in done ->
        {order, done}

      f.name in path ->
        EHLS.Error.at(f.line, fn ->
          raise ArgumentError, "#{f.name}: it calls itself, through #{Enum.join(path, ", ")}: a circuit has a fixed size"
        end)

      true ->
        callees = called(f.body, by_name) -- [f.name]
        {order, done} = Enum.reduce(callees, {order, done}, &visit(Map.fetch!(by_name, &1), by_name, [f.name | path], &2))
        {[f | order], MapSet.put(done, f.name)}
    end
  end

  defp called(body, by_name) do
    {_, names} =
      Macro.prewalk(body, [], fn
        {f, _, args} = n, acc when is_atom(f) and is_list(args) ->
          {n, if(Map.has_key?(by_name, f), do: [f | acc], else: acc)}

        n, acc ->
          {n, acc}
      end)

    names |> Enum.uniq() |> Enum.reverse()
  end

  defp instance(head, opts, chain, caller) do
    {name, args} = EHLS.Pipeline.head!(head)

    if EHLS.Level.level?(args),
      do: level_instance(name, args, opts, chain, caller),
      else: as_function(stream_instance(name, args, opts, chain, caller), name, caller)
  end

  # (EHLS.ListArgs)
  defp as_function(quoted, name, caller) do
    case Module.get_attribute(caller.module, :hw_list_args) do
      %{^name => lists} -> EHLS.ListArgs.wrapper(quoted, name, EHLS.FiniteList.output?(caller.module, name), lists)
      _ -> quoted
    end
  end

  # An instance of streams placed on the CPU (EHLS.Pipeline, "Placement"): its body compiled to code over lists, one
  # list per stream for each call, the stages' states (and a join's waiting elements, a hold's value) kept between calls
  # by a process (EHLS.CpuInstance). Each pipe between joins is analysed as a circuit's is (cpu_segment/4) and run as a
  # stream function runs on lists. A stream named and used twice is a fork: the same list to both. Not yet: blocks
  # other than ticks, hold and run, instances called inside, a pin's level, on: :fpga inside.
  # inst(:get, n), behind EHLS.Agent.get(Name, fun): the state of each agent of the instance with a name; any other
  # is not read (no circuit reads it). `read.(n, zeros)`: the code that reads it, zeros the shape of its state
  defp agent_gets(inst, caller, read) do
    readable = for {_, ^inst, n} <- Module.get_attribute(caller.module, :hw_agent_names) || [], do: n
    kept = Map.get(Module.get_attribute(caller.module, :hw_agent_states) || %{}, inst, %{})

    gets =
      for n <- readable do
        quote do
          def unquote(inst)(:get, unquote(n)), do: unquote(read_back(read.(n, Macro.escape(zero_value(kept[n]))), inst, :state, n))
        end
      end

    quote do
      unquote_splicing(gets)

      # a transform's state is its function's own
      def unquote(inst)(:state, name) when is_atom(name), do: EHLS.Placement.no_state!(unquote(inst), name)

      def unquote(inst)(:get, agent) when is_atom(agent) do
        raise ArgumentError,
              "#{unquote(inst)}(:get, #{inspect(agent)}): no agent read from the CPU is #{inspect(agent)}; an agent is read " <>
                "when it has a name, EHLS.Agent.start_link(initial, name: Name), with EHLS.Agent.get(Name, fun)"
      end
    end
  end

  defp cpu_instance(name, args, opts, body, caller) do
    module = inspect(caller.module)
    key = String.to_atom("#{module}.#{name}")
    not_yet = fn what -> raise ArgumentError, "definstance #{name}: #{what} does not run on the CPU yet: place it in the FPGA (on: :fpga)" end

    if name in (Module.get_attribute(caller.module, :hw_all_fns) || []),
      do: raise(ArgumentError, "definstance #{name}: a function of this module has that name; the name tells an instance from a function")

    for {k, _} <- opts, k not in [:buffer, :overflow, :"$ehls_code"], do: raise(ArgumentError, "definstance #{name}: unknown option #{k}")

    unless Keyword.get(opts, :overflow, :wait) in [:wait, :drop],
      do: raise(ArgumentError, "definstance #{name}: overflow is :wait or :drop, got #{inspect(Keyword.get(opts, :overflow))}")

    arg_names =
      for a <- args do
        case a do
          {v, _, c} when is_atom(v) and is_atom(c) -> v
          _ -> raise ArgumentError, "definstance #{name}: an argument of an instance of streams is a name"
        end
      end

    exprs =
      case cpu_stages!(body, name) do
        {:__block__, _, es} -> es
        e -> [e]
      end

    # every join made explicit, as for the circuit; a name given to a stream counts as a stream after it
    {exprs, _} =
      Enum.map_reduce(exprs, MapSet.new(arg_names), fn
        {:=, _, [{y, _, c}, e]}, streams when is_atom(y) and is_atom(c) -> {{y, EHLS.Join.normalize(e, streams)}, MapSet.put(streams, y)}
        {:=, m, _}, _ -> EHLS.Error.at(m[:line], fn -> raise ArgumentError, "definstance #{name}: a stream is named by a variable, v = ..." end)
        e, streams -> {{nil, EHLS.Join.normalize(e, streams)}, streams}
      end)

    inputs = Map.new(arg_names, fn a -> {a, Macro.unique_var(:"hw_in_#{a}", __MODULE__)} end)

    specs = end_specs(name, caller)
    env = %{name: name, key: key, module: module, caller: caller, not_yet: not_yet, args: arg_names, specs: specs,
            cpu: Module.get_attribute(caller.module, :hw_cpu) || %{}, code: opts[:"$ehls_code"]}

    ctx = %{steps: [], svars: [], firsts: [], reads: [], kernels: [], vars: Map.new(inputs, fn {a, v} -> {a, {:arg, v}} end),
            used: MapSet.new(), in_types: Map.new(arg_names, &{&1, specs.args[&1]}), source: nil, src_var: Macro.unique_var(:hw_src, __MODULE__),
            exact: MapSet.new(), agents: %{}, reached: []}

    last = length(exprs) - 1

    {output, ctx} =
      exprs
      |> Enum.with_index()
      |> Enum.reduce({nil, ctx}, fn {{y, e}, i}, {_, ctx} ->
        {res, ctx} = cpu_expr(e, env, ctx)

        ctx =
          case {y, res} do
            {nil, _} -> ctx
            {y, {:list, v, t}} -> %{ctx | vars: Map.put(ctx.vars, y, {:named, v, t})}
            {y, :sunk} -> raise ArgumentError, "definstance #{name}: #{y} = ... ends in a sink: there is no stream to name"
          end

        if i < last and y == nil and res != :sunk,
          do: raise(ArgumentError, "definstance #{name}: only the last expression goes to the CPU; one before it ends in a sink (hold, run) or names its stream (y = ...)")

        {res, ctx}
      end)

    for a <- arg_names, a not in ctx.used, do: raise(ArgumentError, "definstance #{name}: nothing happens to #{a}")
    if arg_names == [] and ctx.source == nil, do: raise(ArgumentError, "definstance #{name}: an instance without an argument starts with a source (ticks)")

    {out_var, out_spec} =
      case output do
        {:list, v, t} -> {v, t}
        _ -> {nil, nil}
      end

    # (an argument as the output: beside what else takes it, as any stream used twice)
    out_spec =
      with {:arg, a} <- out_spec do
        taken? = exprs |> Enum.drop(-1) |> Macro.prewalk(false, fn n, t -> {n, t or match?({^a, _, c} when is_atom(c), n)} end) |> elem(1)
        if not taken?, do: raise(ArgumentError, "definstance #{name}: nothing happens to #{a}")
        specs.args[a]
      end

    out_spec = out_type!(name, out_spec, output != :sunk, EHLS.FiniteList.output?(caller.module, name), specs)

    instance_info(caller.module, name, %{inputs: for(a <- arg_names, do: {a, ctx.in_types[a]}), output: out_spec, gives: nil,
      lists: Enum.any?(arg_names, &EHLS.FiniteList.input?(caller.module, name, &1)), gives_lists: EHLS.FiniteList.output?(caller.module, name)})

    stream_cpu_instance(name, opts, inputs, arg_names, out_var, out_spec, key, caller, ctx)
  end

  defp stream_cpu_instance(name, opts, inputs, arg_names, out_var, out_spec, key, caller, ctx) do
    output? = out_var != nil
    source = ctx.source
    svars = ctx.svars
    in_layouts = for a <- arg_names, do: Macro.escape(layout(Map.fetch!(ctx.in_types, a)))
    out_layout = Macro.escape(if output?, do: layout(out_spec), else: 32)
    pack = runtime() || EHLS.Packing
    y = Macro.unique_var(:hw_y, __MODULE__)

    # what the step takes: one list, a tuple of lists for several arguments, or the counts of a source
    input_pattern =
      case arg_names do
        [] -> ctx.src_var
        [a] -> Map.fetch!(inputs, a)
        as -> {:{}, [], Enum.map(as, &Map.fetch!(inputs, &1))}
      end

    # the output wrapped to its type, unless it is already: what the NIF stages give is unpacked as that type (and on
    # 32-bit AtomVM a wrap to 32 bits works on a boxed integer, the most of a NIF call's time)
    result =
      cond do
        not output? -> []
        MapSet.member?(ctx.exact, out_var) -> out_var
        # (a module with functions the CPU runs as written: not cut either, but where the runtime packs it)
        (Module.get_attribute(caller.module, :hw_written) || %{}) != %{} -> out_var
        true -> quote(do: :lists.map(fn unquote(y) -> unquote(wrap_code(y, out_spec)) end, unquote(out_var)))
      end

    # an output of lists: one not ended yet is the next call's
    had = Macro.unique_var(:hw_had, __MODULE__)
    lists? = output? and EHLS.FiniteList.output?(caller.module, name)
    {svars, firsts} = if lists?, do: {svars ++ [had], ctx.firsts ++ [[]]}, else: {svars, ctx.firsts}
    whole = if lists?, do: [quote(do: {unquote(out_var), unquote(had)} = EHLS.CpuInstance.ended(unquote(had), unquote(out_var)))], else: []

    reads =
      ctx.reads ++
        [quote do
           def unquote(:"__cpu_read_#{name}__")(_states, what, n),
             do: :erlang.error({if(what == :value, do: :no_hold_stage, else: :no_agent), unquote(key), n})
         end]

    datas = Macro.generate_arguments(length(arg_names), __MODULE__)

    data_calls =
      if arg_names == [] do
        []
      else
        guard = Enum.reduce(datas, true, fn d, acc -> quote(do: unquote(acc) and (is_list(unquote(d)) or is_binary(unquote(d)))) end)
        lists =
          for {d, l, a} <- Enum.zip([datas, in_layouts, arg_names]) do
            if EHLS.FiniteList.input?(caller.module, name, a) do
              {:tuple, [t, _, _]} = Map.fetch!(ctx.in_types, a)
              d = if tagged_of(t), do: quote(do: :lists.map(fn one -> unquote(given(quote(do: one), t)) end, unquote(d))), else: d
              quote(do: EHLS.__lists__(unquote(d), unquote(Macro.escape(zero_value(t))), unquote(Macro.escape(layout(t))), unquote(pack)))
            else
              t = Map.fetch!(ctx.in_types, a)
              quote(do: if(is_binary(unquote(d)), do: unquote(pack).unpack(unquote(d), unquote(l)), else: unquote(given(d, t))))
            end
          end

        arg = if length(datas) == 1, do: hd(lists), else: {:{}, [], lists}

        # with memories a call is whole: a list too many would go to the next one, into another memory (as the circuit's function: many_calls)
        given = Map.new(Enum.zip(arg_names, datas))

        pairs =
          if is_map_key(Module.get_attribute(caller.module, :hw_memory_info) || %{}, name) do
            for {a, b} <- EHLS.FiniteList.pairs(caller.module, name), is_map_key(given, a) and is_map_key(given, b), do: quote(do: EHLS.MemoryArgs.as_many!(unquote(name), unquote(a), unquote(given[a]), unquote(b), unquote(given[b])))
          else
            []
          end

        [quote do
           # a list in, a list out; a binary in, a binary out (as: says otherwise); the states go on. With several
           # arguments, one list or binary for each, their elements taken together as they come
           def unquote(name)(unquote_splicing(datas)) when unquote(guard), do: unquote(name)(unquote_splicing(datas), [])

           def unquote(name)(unquote_splicing(datas), opts) when unquote(guard) and is_list(opts) do
             unquote_splicing(pairs)

             case EHLS.CpuInstance.call(unquote(key), __MODULE__, unquote(name), unquote(arg), opts) do
               {:ok, out} ->
                 if unquote(output?) do
                   unquote(cpu_out(caller, name, quote(do: out), quote(do: is_list(unquote(hd(datas)))), pack, out_spec))
                 else
                   # it ends in a sink: nothing comes back, as from an instance in the FPGA
                   :ok
                 end

               error ->
                 error
             end
           end
         end]
      end

    quote do
      unquote_splicing(ctx.kernels)

      @doc false
      def unquote(:"__cpu_step_#{name}__")(unquote(input_pattern), {unquote_splicing(svars)}) do
        unquote_splicing(ctx.steps)
        unquote_splicing(whole)
        {unquote(result), {unquote_splicing(svars)}}
      end

      @doc false
      def unquote(:"__cpu_init_#{name}__")(), do: {unquote_splicing(firsts)}

      @doc false
      def unquote(:"__cpu_source_#{name}__")(), do: unquote(Macro.escape(source))

      @doc false
      def unquote(:"__cpu_apart_#{name}__")(), do: unquote(Enum.any?(ctx.reached, fn {how, place, _} -> how == :read and Enum.any?(ctx.reached, &match?({:write, ^place, _}, &1)) end))

      @doc false
      def unquote(:"__cpu_buffer_#{name}__")(), do: unquote(if Keyword.get(opts, :buffer, 0) > 0, do: Keyword.get(opts, :buffer), else: 4096)

      @doc false
      def unquote(:"__cpu_overflow_#{name}__")(), do: unquote(Keyword.get(opts, :overflow, :wait))

      @doc false
      def unquote(:"__cpu_pack_#{name}__")(list), do: unquote(pack).pack(list, unquote(out_layout))

      @doc false
      unquote_splicing(reads)

      # the latest element that reached hold(h)
      def unquote(name)(:value, h) when is_atom(h), do: unquote(read_back(quote(do: EHLS.CpuInstance.read(unquote(key), __MODULE__, unquote(name), [:value, h])), name, :value, quote(do: h)))
      # an agent's state, as Agent.get: only of an agent with a name (the circuit to read it is made for those)
      unquote(agent_gets(name, caller, fn n, _ -> quote(do: EHLS.CpuInstance.read(unquote(key), __MODULE__, unquote(name), [:state, unquote(n)])) end))

      def unquote(name)(:start), do: EHLS.CpuInstance.control(unquote(key), __MODULE__, unquote(name), :start)
      def unquote(name)(:stop) do
        done = EHLS.CpuInstance.control(unquote(key), __MODULE__, unquote(name), :stop)
        unquote(let_go(name, caller))
        done
      end

      unquote_splicing(if source, do: source_calls(name, key, output?, pack, out_spec, caller), else: [])
      unquote_splicing(data_calls)
    end
  end

  # One expression of an instance on the CPU: {:list, var, type} (a stream: the variable holding its list for this call,
  # its element type, or {:arg, a} while an argument's type is not known), or :sunk; and the context with its code.
  defp cpu_expr({v, _, c}, env, ctx) when is_atom(v) and is_atom(c) do
    case Map.fetch(ctx.vars, v) do
      {:ok, {:arg, var}} ->
        {{:list, var, {:arg, v}}, %{ctx | used: MapSet.put(ctx.used, v)}}

      {:ok, {:named, var, t}} ->
        {{:list, var, t}, ctx}

      :error ->
        raise ArgumentError, "definstance #{env.name}: #{v} is neither an argument nor a stream named before"
    end
  end

  # a join: one element of each side, together, through f; what one side has more waits for the next call
  defp cpu_expr({:zip_with, m, [a, b, fun]}, env, ctx) do
    EHLS.Error.at(m[:line], fn ->
      f =
        case fun do
          {:&, _, [{:/, _, [{f, _, _}, 2]}]} when is_atom(f) -> f
          other -> raise ArgumentError, "definstance #{env.name}: zip_with takes &f/2, not #{Macro.to_string(other)}"
        end

      {ra, ctx} = cpu_expr(a, env, ctx)
      {rb, ctx} = cpu_expr(b, env, ctx)

      for r <- [ra, rb], r == :sunk, do: raise(ArgumentError, "definstance #{env.name}: a side of zip_with ends in a sink")

      %{params: [{_, ta}, {_, tb}], ret: ret} =
        Map.get(Module.get_attribute(env.caller.module, :hw_fns) || %{}, f) ||
          raise(ArgumentError, "definstance #{env.name}: zip_with's #{f} is not a function of two arguments, with a @spec of EHLS's types, of #{env.module}")

      {:list, la, ka} = ra
      {:list, lb, kb} = rb
      ctx = ctx |> cpu_type(ka, ta, f, env) |> cpu_type(kb, tb, f, env)
      qa = Macro.unique_var(:hw_qa, __MODULE__)
      qb = Macro.unique_var(:hw_qb, __MODULE__)
      out = Macro.unique_var(:hw_zip, __MODULE__)
      x = Macro.unique_var(:hw_x, __MODULE__)
      yv = Macro.unique_var(:hw_y, __MODULE__)

      step =
        quote do
          {unquote(out), unquote(qa), unquote(qb)} =
            EHLS.CpuInstance.zip_with(unquote(qa) ++ unquote(la), unquote(qb) ++ unquote(lb), fn unquote(x), unquote(yv) -> unquote(f)(unquote(x), unquote(yv)) end)
        end

      {{:list, out, ret}, %{ctx | steps: ctx.steps ++ [step], svars: ctx.svars ++ [qa, qb], firsts: ctx.firsts ++ [[], []]}}
    end)
  end

  # instances chosen by a step's value, as written: Enum.flat_map, each call the instance's own
  defp cpu_expr({:hw__calls, m, [steps, clauses]}, env, ctx) do
    EHLS.Error.at(m[:line], fn ->
      {r, ctx} = cpu_expr(steps, env, ctx)
      if r == :sunk, do: raise(ArgumentError, "definstance #{env.name}: flat_map's steps end in a sink")
      {:list, l, k} = r
      k = with({:arg, a} <- k, do: env.specs.args[a])
      calls_step!({0, k, nil}, env.name)
      targets = EHLS.Calls.targets(clauses)
      if targets == [], do: raise(ArgumentError, "definstance #{env.name}: no clause of flat_map calls an instance")
      infos = Map.new(targets, &{&1, EHLS.Calls.info!(&1, env.caller.module, env.name)})
      unread = EHLS.Calls.unread(clauses)

      clauses =
        Macro.prewalk(clauses, fn
          {:hw__call, cm, args} ->
            {mod, f} = t = cm[:target]
            EHLS.Calls.check!(t, infos[t], args, env.name)
            args = Enum.map(args, &[&1]) ++ [[timeout: :infinity]]
            call = if mod == env.caller.module, do: {f, [], args}, else: {{:., [], [mod, f]}, [], args}
            EHLS.Tagged.given(call, infos[t].output, if(mod == env.caller.module, do: tagged(), else: EHLS.Tagged.types_of(mod)))

          n ->
            n
        end)

      out = Macro.unique_var(:hw_calls, __MODULE__)
      # (the steps with their atoms again: the clauses are as written)
      l = with({:tuple, _} = t <- k, do: back(l, t), else: (_ -> l))
      step = quote(do: unquote(out) = :lists.flatmap(unquote({:fn, [], clauses}), unquote(l)))
      type = output_of!(targets, for(t <- targets, do: infos[t]), unread, env.caller.module, env.name)
      {{:list, out, type}, %{ctx | steps: ctx.steps ++ [step]}}
    end)
  end

  # data of a memory (by the name the instance has it by), as the block of the circuit reads it
  defp cpu_expr({:hw__read, m, [ranges, name, t]}, env, ctx) do
    EHLS.Error.at(m[:line], fn ->
      {r, ctx} = cpu_expr(ranges, env, ctx)
      if r == :sunk, do: raise(ArgumentError, "definstance #{env.name}: read's ranges end in a sink")
      {:list, l, k} = r
      ctx = cpu_type(ctx, k, {:tuple, [{32, false}, {32, false}]}, :read, env)
      t = spec!(t)
      out = Macro.unique_var(:hw_read, __MODULE__)

      {apart, ctx} = apart(ctx, :read, name, l, t, env)

      step =
        quote do
          unquote(apart)
          unquote(out) = EHLS.MemoryPlace.__read__(unquote(l), unquote(name), unquote(Macro.escape(layout(t))), unquote(Macro.escape(zero_value(t))))
        end

      {{:list, out, {:tuple, [t, {1, false}, {1, false}]}}, %{ctx | steps: ctx.steps ++ [step]}}
    end)
  end

  # each list without its last part where that is one element, as the block of the circuit
  defp cpu_expr({:hw__whole, m, [a, t, n]}, env, ctx) do
    EHLS.Error.at(m[:line], fn ->
      {r, ctx} = cpu_expr(a, env, ctx)
      {:list, l, k} = r
      token = {:tuple, [spec!(t), {1, false}, {1, false}]}
      ctx = cpu_type(ctx, k, token, :map, env)
      [out, had] = for v <- [:hw_whole, :hw_whole_had], do: Macro.unique_var(v, __MODULE__)
      step = quote(do: {unquote(out), unquote(had)} = EHLS.CpuInstance.whole(unquote(had), unquote(l), unquote(n)))
      {{:list, out, token}, %{ctx | steps: ctx.steps ++ [step], svars: ctx.svars ++ [had], firsts: ctx.firsts ++ [{0, []}]}}
    end)
  end

  # {a value, how many} as many times, as the block of the circuit
  defp cpu_expr({:hw__times, m, [a, t, _concat?]}, env, ctx) do
    EHLS.Error.at(m[:line], fn ->
      {{:list, l, _}, ctx} = cpu_expr(a, env, ctx)
      out = Macro.unique_var(:hw_times, __MODULE__)
      step = quote(do: unquote(out) = EHLS.CpuInstance.times(unquote(l)))
      {{:list, out, times_type(t)}, %{ctx | steps: ctx.steps ++ [step]}}
    end)
  end

  # lists into the places of their ranges, as the block of the circuit writes them
  defp cpu_expr({:hw__write, m, [lists, ranges, name, several?]}, env, ctx) do
    EHLS.Error.at(m[:line], fn ->
      {rl, ctx} = cpu_expr(lists, env, ctx)
      {rr, ctx} = cpu_expr(ranges, env, ctx)
      if rr == :sunk, do: raise(ArgumentError, "definstance #{env.name}: write's ranges end in a sink")
      {:list, l, {:tuple, [t, _, _]}} = rl
      {:list, r, k} = rr
      ctx = cpu_type(ctx, k, ranges_type(several?), :write, env)
      [out, ql, qr, to] = for v <- [:hw_write, :hw_ql, :hw_qr, :hw_to], do: Macro.unique_var(v, __MODULE__)
      {apart, ctx} = apart(ctx, :write, name, to, t, env)

      step =
        quote do
          unquote(to) = unquote(qr) ++ unquote(r)
          unquote(apart)

          {unquote(out), unquote(ql), unquote(qr)} =
            EHLS.MemoryPlace.__write__(unquote(ql) ++ unquote(l), unquote(to), unquote(name), unquote(Macro.escape(layout(t))), unquote(several?))
        end

      {{:list, out, {32, false}}, %{ctx | steps: ctx.steps ++ [step], svars: ctx.svars ++ [ql, qr], firsts: ctx.firsts ++ [[], []]}}
    end)
  end

  # two streams of lists in turns (EHLS.FiniteList), as the block of the circuit: the elements beyond the last whole turn wait
  defp cpu_expr({:hw__turns, m, [a, b, ta, tb]}, env, ctx) do
    EHLS.Error.at(m[:line], fn ->
      {ra, ctx} = cpu_expr(a, env, ctx)
      {rb, ctx} = cpu_expr(b, env, ctx)
      for r <- [ra, rb], r == :sunk, do: raise(ArgumentError, "definstance #{env.name}: a side of zip_with ends in a sink")
      {:list, la, ka} = ra
      {:list, lb, kb} = rb
      bit = {1, false}
      [ta, tb] = Enum.map([ta, tb], &spec!/1)
      ctx = ctx |> cpu_type(ka, {:tuple, [ta, bit, bit]}, :zip_with, env) |> cpu_type(kb, {:tuple, [tb, bit, bit]}, :zip_with, env)
      [out, qa, qb, which] = for v <- [:hw_turns, :hw_qa, :hw_qb, :hw_which], do: Macro.unique_var(v, __MODULE__)
      [za, zb] = Enum.map([ta, tb], &Macro.escape(zero_value(&1)))

      step =
        quote do
          {unquote(out), unquote(which), unquote(qa), unquote(qb)} =
            EHLS.CpuInstance.turns(unquote(which), unquote(qa) ++ unquote(la), unquote(qb) ++ unquote(lb), unquote(za), unquote(zb))
        end

      {{:list, out, {:tuple, [bit, ta, tb, bit, bit]}},
       %{ctx | steps: ctx.steps ++ [step], svars: ctx.svars ++ [which, qa, qb], firsts: ctx.firsts ++ [0, [], []]}}
    end)
  end

  # two streams of lists in step: one element of each, to the end of the shorter list
  defp cpu_expr({:hw__pairs, m, [a, b, ta, tb]}, env, ctx) do
    EHLS.Error.at(m[:line], fn ->
      {ra, ctx} = cpu_expr(a, env, ctx)
      {rb, ctx} = cpu_expr(b, env, ctx)
      for r <- [ra, rb], r == :sunk, do: raise(ArgumentError, "definstance #{env.name}: a side of zip_with ends in a sink")
      {:list, la, ka} = ra
      {:list, lb, kb} = rb
      bit = {1, false}
      [ta, tb] = Enum.map([ta, tb], &spec!/1)
      ctx = ctx |> cpu_type(ka, {:tuple, [ta, bit, bit]}, :zip_with, env) |> cpu_type(kb, {:tuple, [tb, bit, bit]}, :zip_with, env)
      [out, qa, qb, over] = for v <- [:hw_pairs, :hw_qa, :hw_qb, :hw_over], do: Macro.unique_var(v, __MODULE__)

      step =
        quote do
          {unquote(out), unquote(over), unquote(qa), unquote(qb)} = EHLS.CpuInstance.pairs(unquote(over), unquote(qa) ++ unquote(la), unquote(qb) ++ unquote(lb))
        end

      {{:list, out, {:tuple, [{:tuple, [ta, tb]}, bit, bit]}}, %{ctx | steps: ctx.steps ++ [step], svars: ctx.svars ++ [over, qa, qb], firsts: ctx.firsts ++ [0, [], []]}}
    end)
  end

  # each list twice
  defp cpu_expr({:hw__again, m, [a, t, _n]}, env, ctx) do
    EHLS.Error.at(m[:line], fn ->
      {r, ctx} = cpu_expr(a, env, ctx)
      if r == :sunk, do: raise(ArgumentError, "definstance #{env.name}: what a function of lists takes ends in a sink")
      {:list, l, k} = r
      bit = {1, false}
      t = spec!(t)
      ctx = cpu_type(ctx, k, {:tuple, [t, bit, bit]}, :map, env)
      [out, had] = for v <- [:hw_again, :hw_had], do: Macro.unique_var(v, __MODULE__)
      step = quote(do: {unquote(out), unquote(had)} = EHLS.CpuInstance.again(unquote(had), unquote(l)))
      {{:list, out, {:tuple, [bit, t, bit, bit]}}, %{ctx | steps: ctx.steps ++ [step], svars: ctx.svars ++ [had], firsts: ctx.firsts ++ [[]]}}
    end)
  end

  # a value beside each element of its list
  defp cpu_expr({:hw__beside, m, [v, e, tv, te, depth, twice?]}, env, ctx) do
    EHLS.Error.at(m[:line], fn ->
      {rv, ctx} = cpu_expr(v, env, ctx)
      {re, ctx} = cpu_expr(e, env, ctx)
      for r <- [rv, re], r == :sunk, do: raise(ArgumentError, "definstance #{env.name}: what a function of lists takes ends in a sink")
      {:list, lv, kv} = rv
      {:list, le, ke} = re
      [tv, te] = Enum.map([tv, te], &spec!/1)
      ctx = ctx |> cpu_type(kv, tv, :zip_with, env) |> cpu_type(ke, te, :zip_with, env)
      [out, qv, qe] = for v <- [:hw_beside, :hw_qa, :hw_qb], do: Macro.unique_var(v, __MODULE__)

      step =
        quote do
          {unquote(out), unquote(qv), unquote(qe)} = EHLS.CpuInstance.beside(unquote(qv) ++ unquote(lv), unquote(qe) ++ unquote(le), unquote(depth), unquote(twice?))
        end

      {{:list, out, {:tuple, [tv, te]}}, %{ctx | steps: ctx.steps ++ [step], svars: ctx.svars ++ [qv, qe], firsts: ctx.firsts ++ [[], []]}}
    end)
  end

  # a part's elements beside one of the other list, then the places of the accumulator
  defp cpu_expr({:hw__rows, m, [a, b, size, ta, tb, tsize, bits]}, env, ctx) do
    EHLS.Error.at(m[:line], fn ->
      {ra, ctx} = cpu_expr(a, env, ctx)
      {rb, ctx} = cpu_expr(b, env, ctx)
      {rn, ctx} = if tsize, do: cpu_expr(size, env, ctx), else: {{:list, [], nil}, ctx}
      for r <- [ra, rb, rn], r == :sunk, do: raise(ArgumentError, "definstance #{env.name}: what a function of lists takes ends in a sink")
      {:list, la, ka} = ra
      {:list, lb, kb} = rb
      {:list, ln, kn} = rn
      bit = {1, false}
      [ta, tb] = Enum.map([ta, tb], &spec!/1)
      ctx = ctx |> cpu_type(ka, {:tuple, [ta, bit, bit]}, :zip_with, env) |> cpu_type(kb, {:tuple, [tb, bit, bit]}, :zip_with, env)
      ctx = if tsize, do: cpu_type(ctx, kn, spec!(tsize), :zip_with, env), else: ctx
      [out, at, qa, qb, qn] = for v <- [:hw_rows, :hw_at, :hw_qa, :hw_qb, :hw_qn], do: Macro.unique_var(v, __MODULE__)
      [za, zb] = Enum.map([ta, tb], &Macro.escape(zero_value(&1)))

      step =
        quote do
          {unquote(out), unquote(at), unquote(qa), unquote(qb), unquote(qn)} =
            EHLS.CpuInstance.rows(unquote(at), unquote(qa) ++ unquote(la), unquote(qb) ++ unquote(lb), unquote(qn) ++ unquote(ln), unquote(if(!tsize, do: size)), unquote(za), unquote(zb))
        end

      {{:list, out, rows_type(ta, tb, tsize, bits)}, %{ctx | steps: ctx.steps ++ [step], svars: ctx.svars ++ [at, qa, qb, qn], firsts: ctx.firsts ++ [nil, [], [], []]}}
    end)
  end

  defp cpu_expr(e, env, ctx) do
    [head | stages] = unpipe_stages(e)

    {r, ctx} =
      case head do
        {:ticks, _, [rate]} when is_integer(rate) and rate > 0 ->
          if env.args != [] or ctx.source != nil,
            do: env.not_yet.("a source besides the instance's argument, or two sources")

          {{:list, ctx.src_var, {32, false}}, %{ctx | source: {:ticks, rate}}}

        {:ticks, _, _} ->
          raise ArgumentError, "definstance #{env.name}: ticks(rate), rate a positive integer (per second)"

        {v, _, c} when is_atom(v) and is_atom(c) ->
          cpu_expr(head, env, ctx)

        {joined, _, _} when joined in [:zip_with, :hw__turns, :hw__pairs, :hw__whole, :hw__again, :hw__beside, :hw__rows, :hw__times, :hw__read, :hw__write, :hw__calls] ->
          cpu_expr(head, env, ctx)

        {s, _, _} ->
          env.not_yet.("the source #{s}")
      end

    {stages, sink} =
      case List.last(stages) do
        {:hold, _, [h]} when is_atom(h) -> {Enum.drop(stages, -1), {:hold, h}}
        {:run, _, []} -> {Enum.drop(stages, -1), :run}
        _ -> {stages, nil}
      end

    {:list, in_var, in_type} = r

    {res, ctx} =
      if stages == [] do
        {r, ctx}
      else
        cpu_segment(repipe_stages([{:hw__seg, [], nil} | stages]), in_var, in_type, env, ctx)
      end

    case {sink, res} do
      {nil, _} ->
        {res, ctx}

      {:run, _} ->
        {:sunk, ctx}

      {{:hold, h}, {:list, v, t}} ->
        if match?({:arg, _}, t), do: raise(ArgumentError, "definstance #{env.name}: hold(#{h}) of an argument: put a function before it")
        hv = Macro.unique_var(:hw_hold, __MODULE__)
        step = quote(do: unquote(hv) = if(unquote(v) == [], do: unquote(hv), else: :lists.last(unquote(v))))
        pos = length(ctx.svars) + 1

        read =
          quote do
            def unquote(:"__cpu_read_#{env.name}__")(states, :value, unquote(h)), do: :erlang.element(unquote(pos), states)
          end

        {:sunk, %{ctx | steps: ctx.steps ++ [step], svars: ctx.svars ++ [hv], firsts: ctx.firsts ++ [Macro.escape(zero_value(t))], reads: ctx.reads ++ [read]}}
    end
  end

  # the ranges (a variable) of a read or a write of this name, and the code that compares them with those of the instance's others: what a
  # call reads must not be what it writes (nothing where the name is only read or only written). In whichever order they stand: a read of what the
  # same call wrote is refused too
  defp apart(ctx, how, name, ranges, t, env) do
    others = for {h, ^name, one} <- ctx.reached, h != how, do: one
    mine = {ranges, Macro.escape(layout(t))}
    {reads, writes} = if how == :read, do: {[mine], others}, else: {others, [mine]}
    code = if others != [], do: quote(do: EHLS.MemoryPlace.__apart__(unquote(reads), unquote(writes), unquote(name), unquote(env.name)))
    {code, %{ctx | reached: ctx.reached ++ [{how, name, mine}]}}
  end

  # what a stream gives into what takes it: its values must stay as they are there (a widening), as at a link of the circuit
  defp cpu_type(ctx, {:arg, a}, spec, f, env) do
    taken!(env.name, a, spec, "#{f}", env.specs, env.caller)
    ctx
  end

  defp cpu_type(ctx, given, spec, f, env) do
    unless given == :any or spec == :any or EHLS.Pipeline.widens?(given, spec),
      do: raise(ArgumentError, "definstance #{env.name}: #{type_name(given)} goes into #{f}, which takes #{type_name(spec)}: that would change the value")

    ctx
  end

  # A pipe of functions between joins (`hw__seg |> map(&f/1) |> ...`), analysed as a circuit's is and run as a stream
  # function runs on lists, from the list in `in_var`, each stage with state from its state variable.
  defp cpu_segment(chain, in_var, in_type, env, ctx) do
    %{name: name, caller: caller, not_yet: not_yet, module: module} = env
    packages = Module.get_attribute(caller.module, :hw_packages) || []
    blocks = EHLS.Blocks.table(packages)
    windows = Module.get_attribute(caller.module, :hw_windows) || %{}
    known = Module.get_attribute(caller.module, :hw_stream_fns) || %{}
    all_fns = Module.get_attribute(caller.module, :hw_all_fns) || []
    others = Module.get_attribute(caller.module, :hw_stream_instances) || []

    # latest(n) on the CPU: every element passes (the consumer is never slower here)
    chain =
      if :latest in all_fns do
        chain
      else
        [input | rest] = unpipe_stages(chain)

        case Enum.reject(rest, &match?({:latest, _, [_]}, &1)) do
          [] -> not_yet.("a pipe of latest only")
          kept -> Enum.reduce(kept, input, fn st, acc -> {:|>, [], [acc, st]} end)
        end
      end

    chain = chain |> EHLS.Pipeline.stream_body!(name, :hw__seg) |> EHLS.Pipeline.expand(known)

    for {b, _, a} <- unpipe_stages(chain) do
      cond do
        is_list(a) and Enum.any?(a, &stream_ref?/1) -> not_yet.("a join inside #{b}")
        b in others or match?({:__aliases__, _, _}, b) -> not_yet.("an instance called inside (#{b})")
        # the packages' blocks, and the SoC's built-in ones by name (they are in the table only with a SoC backend)
        (Map.has_key?(blocks, b) or b in [:ticks, :hold, :run]) and b not in all_fns and not Map.has_key?(windows, b) ->
          not_yet.("the block #{b} in the middle of a pipe")
        true -> :ok
      end
    end

    hls_fns = Module.get_attribute(caller.module, :hw_circuits) || []

    # filter(&f/1): a kernel made for it, as in the FPGA
    {chain, filtered} = EHLS.Pipeline.filters(chain, Module.get_attribute(caller.module, :hw_fns) || %{}, &spec_ast/1)

    {placed_chain, at_levels} =
      EHLS.Level.place(chain, Module.get_attribute(caller.module, :hw_fns) || %{}, Module.get_attribute(caller.module, :hw_levels) || %{},
                       module, &spec_ast/1, %{}, Module.get_attribute(caller.module, :hw_kernel_levels) || %{})

    # generated kernels (a filter's, a level's, a window's) are defined once in the module, however many segments use them
    defined_already = Module.get_attribute(caller.module, :hw_cpu_defined) || MapSet.new()
    at_levels = filtered ++ at_levels
    level_kernels = for {gname, head, kbody} <- Enum.uniq_by(at_levels, &elem(&1, 0)), gname not in hls_fns, gname not in defined_already,
                        do: define(head, kbody, caller)
    hls_fns = hls_fns ++ Enum.map(at_levels, &elem(&1, 0))
    {fused, generated, gen_names} = EHLS.Pipeline.fuse(placed_chain, windows)
    window_kernels = window_kernels(generated, caller)
    # read after the kernels are defined: theirs are in it then
    cpu = Module.get_attribute(caller.module, :hw_cpu) || %{}
    Module.put_attribute(caller.module, :hw_cpu_defined, MapSet.union(defined_already, MapSet.new(Enum.map(at_levels, &elem(&1, 0)) ++ gen_names)))
    states = Map.drop(Module.get_attribute(caller.module, :hw_states) || %{}, gen_names)
    stages = EHLS.Pipeline.stages(fused, caller.module, hls_fns ++ gen_names, states, blocks, true)
    types = EHLS.Pipeline.types!(stages, Module.get_attribute(caller.module, :hw_types) || %{}, EHLS.Blocks.types(packages))
    {in_spec, _} = hd(types)
    {_, out_spec} = List.last(types)
    ctx = cpu_type(ctx, in_type, in_spec, hd(stages).name, env)
    list = Macro.unique_var(:hw_list, __MODULE__)
    xv = Macro.unique_var(:hw_x, __MODULE__)
    ctx = %{ctx | steps: ctx.steps ++ [quote(do: unquote(list) = unquote(in_var))], kernels: ctx.kernels ++ level_kernels ++ window_kernels}

    if cpu_code(env) == :nif do
      cpu_segment_nif(stages, types, fused, states, cpu, list, env, ctx)
    else
      cpu_segment_elixir(stages, fused, cpu, list, xv, out_spec, env, ctx)
    end
  end

  # how the stages of an instance on the CPU run: on: :beam / :nif as said (:nif as Elixir without a runtime with NIFs:
  # mix test on the host), on: :cpu as EHLS.cpu_code/0
  defp cpu_code(env) do
    cond do
      Map.get(env, :code) == :beam -> :beam
      Map.get(env, :code) == :nif -> if(runtime(), do: :nif, else: :beam)
      true -> EHLS.cpu_code()
    end
  end

  # what a level wired into a stage is on the CPU: an integer, or g(:value) read at the call
  defp cpu_defaults(stage, info, not_yet) do
    case stage[:wires] do
      nil ->
        info.args

      wires ->
        for w <- wires do
          cond do
            Map.has_key?(w, :const) ->
              w.const

            Map.has_key?(w, :from) ->
              [mod, lname] = String.split(w.from, ~r/\.(?=[^.]+$)/)
              quote(do: apply(unquote(Module.concat([mod])), unquote(String.to_atom(lname)), [:value]))

            true ->
              not_yet.("a pin wired into #{stage.name}")
          end
        end
    end
  end

  # the levels read once per call, before the stage, not for every element: {binds, values}
  defp cpu_binds(defaults) do
    {binds, defaults} =
      defaults
      |> Enum.map(fn
        d when is_integer(d) ->
          {nil, d}

        d ->
          v = Macro.unique_var(:hw_lv, __MODULE__)
          {quote(do: unquote(v) = unquote(d)), v}
      end)
      |> Enum.unzip()

    {Enum.reject(binds, &is_nil/1), defaults}
  end

  # The stages as C (cpu: :nif): the list packed once, each stage's kernel run on the bytes through the runtime's NIF
  # (EHLS.NIFRun, in chunks), its state a binary; where one stage gives another type than the next takes (a widening
  # the circuit does for free) the elements are packed again; the bytes made a list at the end.
  defp cpu_segment_nif(stages, types, fused, states, cpu, list, env, ctx) do
    %{name: name, module: module, not_yet: not_yet} = env
    pack = runtime() || raise(ArgumentError, "definstance #{name}: cpu: :nif runs the stages through a runtime backend's NIF (EHLS_RUNTIME=EHLS.Runtime.AtomVM)")
    bin = Macro.unique_var(:hw_bin, __MODULE__)
    {first_in, _} = hd(types)
    ctx = %{ctx | steps: ctx.steps ++ [quote(do: unquote(bin) = unquote(pack).pack(unquote(list), unquote(Macro.escape(layout(first_in)))))]}

    {ctx, last_out} =
      Enum.zip([stages, types, EHLS.Pipeline.initial_states(fused)])
      |> Enum.reduce({ctx, nil}, fn {stage, {tin, tout}, init}, {ctx, prev_out} ->
        info = Map.fetch!(cpu, stage.name)
        {binds, defaults} = cpu_binds(cpu_defaults(stage, info, not_yet))

        repack =
          if prev_out != nil and layout(prev_out) != layout(tin),
            do: [quote(do: unquote(bin) = unquote(pack).pack(unquote(pack).unpack(unquote(bin), unquote(Macro.escape(layout(prev_out)))), unquote(Macro.escape(layout(tin)))))],
            else: []

        if stage[:agent], do: not_yet.("an agent's functions as C (cpu: :nif)")
        kernel = String.to_atom("#{module}.#{stage.name}")
        # a NIF state word holds 64 bits: the value's bits as the circuit has them
        words = if info.state? and init != nil, do: EHLS.__init_words__(init, Map.fetch!(states, stage.name), :own)
        sv = Macro.unique_var(:hw_n, __MODULE__)

        step =
          quote do
            {unquote(bin), unquote(sv)} = EHLS.NIFRun.run(unquote(sv), unquote(bin), [unquote_splicing(defaults)])
          end

        first = quote(do: EHLS.NIFRun.init(unquote(kernel), unquote(words)))
        pos = length(ctx.svars) + 1

        # transform(.., name: n): the state's words from the front of the kernel's state binary, made the state's value
        reads =
          case stage[:state_name] do
            nil ->
              []

            n ->
              spec = Map.fetch!(states, stage.name)
              specs = flat(spec)
              ws = Macro.generate_arguments(length(specs), __MODULE__)
              {value, []} = nif_state_value(spec, Enum.zip(ws, specs))

              [quote do
                 def unquote(:"__cpu_read_#{name}__")(states, :state, unquote(n)) do
                   {_k, bin} = :erlang.element(unquote(pos), states)
                   [unquote_splicing(ws)] = EHLS.CpuInstance.words(bin, unquote(length(specs)))
                   unquote(value)
                 end
               end]
          end

        {%{ctx | steps: ctx.steps ++ binds ++ repack ++ [step], svars: ctx.svars ++ [sv], firsts: ctx.firsts ++ [first], reads: ctx.reads ++ reads}, tout}
      end)

    ctx = %{ctx | steps: ctx.steps ++ [quote(do: unquote(list) = unquote(pack).unpack(unquote(bin), unquote(Macro.escape(layout(last_out)))))],
                 exact: MapSet.put(ctx.exact, list)}
    {{:list, list, last_out}, ctx}
  end

  # the value of a state from its words (each wrapped to its type), tuples as the state's type has them
  defp nif_state_value({:tuple, specs}, ws) do
    {items, rest} = Enum.map_reduce(specs, ws, &nif_state_value/2)
    {{:{}, [], items}, rest}
  end

  defp nif_state_value({w, sg}, [{v, _} | rest]), do: {quote(do: EHLS.wrap(unquote(v), unquote(w), unquote(sg))), rest}

  defp cpu_segment_elixir(stages, fused, cpu, list, xv, out_spec, env, ctx) do
    %{name: name, not_yet: not_yet} = env

    ctx =
      Enum.zip(stages, EHLS.Pipeline.initial_states(fused))
      |> Enum.reduce(ctx, fn {stage, init}, ctx ->
        info = Map.fetch!(cpu, stage.name)
        fname = stage.name
        {binds, defaults} = cpu_binds(cpu_defaults(stage, info, not_yet))

        # an agent's function: the state the agent's first function made, one variable for all of them
        shared = stage[:agent] && Map.get(ctx.agents, stage[:agent])

        if info.state? and shared do
          st = Macro.unique_var(:hw_st, __MODULE__)

          step =
            quote do
              {unquote(list), unquote(shared)} =
                EHLS.run_cpu(fn unquote(xv), unquote(st) -> unquote(fname)(unquote(xv), unquote(st), unquote_splicing(defaults)) end, unquote(list), unquote(shared))
            end

          %{ctx | steps: ctx.steps ++ binds ++ [step]}
        else if info.state? do
          sv = Macro.unique_var(:hw_s, __MODULE__)
          st = Macro.unique_var(:hw_st, __MODULE__)
          pos = length(ctx.svars) + 1
          ctx = if stage[:agent], do: %{ctx | agents: Map.put(ctx.agents, stage[:agent], sv)}, else: ctx

          first =
            cond do
              init == nil -> quote(do: unquote(zero_name(fname))())
              info[:layout] -> __tuple_init__(init, {:layout, info.layout, nil})
              info.memories? -> quote(do: :erlang.setelement(1, unquote(zero_name(fname))(), unquote(init)))
              true -> init
            end

          step =
            quote do
              {unquote(list), unquote(sv)} =
                EHLS.run_cpu(fn unquote(xv), unquote(st) -> unquote(fname)(unquote(xv), unquote(st), unquote_splicing(defaults)) end, unquote(list), unquote(sv))
            end

          reads =
            case stage[:state_name] do
              nil ->
                []

              n ->
                [quote do
                   def unquote(:"__cpu_read_#{name}__")(states, :state, unquote(n)) do
                     st = :erlang.element(unquote(pos), states)
                     unquote(state_part(quote(do: st), info))
                   end
                 end]
            end

          %{ctx | steps: ctx.steps ++ binds ++ [step], svars: ctx.svars ++ [sv], firsts: ctx.firsts ++ [first], reads: ctx.reads ++ reads}
        else
          step = quote(do: unquote(list) = :lists.map(fn unquote(xv) -> unquote(fname)(unquote(xv), unquote_splicing(defaults)) end, unquote(list)))
          %{ctx | steps: ctx.steps ++ binds ++ [step]}
        end
        end
      end)

    {{:list, list, out_spec}, ctx}
  end

  # An instance of levels placed on the CPU: a call computes its body (the generated function, as in the FPGA) and holds
  # the result, which `f(:value)` reads and a stage wired to it reads once per call. The held result is the process's
  # state (EHLS.CpuInstance), from `initial:` (0 when not given) at the start.
  defp cpu_level_instance(name, args, opts, body, caller) do
    module = inspect(caller.module)

    if name in (Module.get_attribute(caller.module, :hw_all_fns) || []),
      do: raise(ArgumentError, "definstance #{name}: a function of this module has that name; the name tells an instance from a function")

    fns = Module.get_attribute(caller.module, :hw_fns) || %{}
    lvl = EHLS.Level.describe!(name, args, attr_values(opts, caller.module), body, fns, ret_of(name, caller.module), &spec!/1)
    levels = Module.get_attribute(caller.module, :hw_levels) || %{}
    Module.put_attribute(caller.module, :hw_levels, Map.put(levels, name, Map.take(lvl, [:ret, :initial])))
    gname = :"#{name}__level"
    {gen_head, gen_body} = EHLS.Level.kernel_def(gname, lvl, &spec_ast/1)
    defined = define(gen_head, gen_body, caller)
    key = String.to_atom("#{module}.#{name}")
    vars = Macro.generate_arguments(length(lvl.args), __MODULE__)
    t = Macro.unique_var(:hw_t, __MODULE__)

    quote do
      unquote(defined)

      @doc false
      def unquote(:"__cpu_step_#{name}__")(list, held) do
        # the generated function takes the one argument, or the arguments as one tuple
        out = :lists.map(fn unquote(t) -> unquote(gname)(unquote(if length(lvl.args) == 1, do: quote(do: :erlang.element(1, unquote(t))), else: t)) end, list)
        {out, if(out == [], do: held, else: :lists.last(out))}
      end

      @doc false
      def unquote(:"__cpu_init_#{name}__")(), do: unquote(Macro.escape(lvl.initial))
      @doc false
      def unquote(:"__cpu_read_#{name}__")(held, :value, _), do: held
      @doc false
      def unquote(:"__cpu_source_#{name}__")(), do: nil
      @doc false
      def unquote(:"__cpu_buffer_#{name}__")(), do: 1
      @doc false
      def unquote(:"__cpu_apart_#{name}__")(), do: false
      @doc false
      def unquote(:"__cpu_overflow_#{name}__")(), do: :wait
      @doc false
      def unquote(:"__cpu_pack_#{name}__")(list), do: list

      def unquote(name)(:start), do: EHLS.CpuInstance.control(unquote(key), __MODULE__, unquote(name), :start)
      def unquote(name)(:stop), do: EHLS.CpuInstance.control(unquote(key), __MODULE__, unquote(name), :stop)
      # the result held now
      def unquote(name)(:value), do: unquote(back_one(quote(do: EHLS.CpuInstance.read(unquote(key), __MODULE__, unquote(name), [:value, nil])), lvl.ret))
      # computes with these arguments and holds the result; gives it back (wait: false: :ok)
      def unquote(name)(unquote_splicing(vars)), do: unquote(name)(unquote_splicing(vars), [])

      def unquote(name)(unquote_splicing(vars), opts) when is_list(opts) do
        case EHLS.CpuInstance.call(unquote(key), __MODULE__, unquote(name), [{unquote_splicing(vars)}], opts) do
          {:ok, [r]} -> if EHLS.CpuInstance.opt(opts, :wait, true), do: unquote(back_one(quote(do: r), lvl.ret)), else: :ok
          error -> error
        end
      end
    end
  end

  # what an instance on the CPU gave, as `as:` says, else a list or a binary (list?)
  defp cpu_out(caller, name, out, list?, pack, out_spec) do
    if EHLS.FiniteList.output?(caller.module, name) do
      {:tuple, [t, _, _]} = out_spec
      back_lists(quote(do: EHLS.__cpu_lists_out__(unquote(pack), unquote(out), opts, unquote(list?), unquote(Macro.escape(layout(t))))), t)
    else
      quote do
        case EHLS.CpuInstance.opt(opts, :as, if(unquote(list?), do: :list, else: :binary)) do
          :list -> unquote(back(out, out_spec))
          :binary -> unquote(pack).pack(unquote(out), unquote(Macro.escape(layout(out_spec))))
        end
      end
    end
  end

  # (the message has the elements as they come, which are no lists yet)
  defp no_request(name) do
    said = "#{name}(:request, :out, n): the output is lists, which #{name}(:out, n) gives; end the instance in concat() to get their elements in a message"
    quote(do: :erlang.error(ArgumentError.exception(unquote(said)), [n]))
  end

  # an instance on the CPU whose stream comes from a source: what comes out, taken by f(:out, n) or f(:request, :out, n)
  defp source_calls(name, key, output?, pack, out_spec, caller) do
    if output? do
      [quote do
         # the next n elements, waiting for them: a binary (as: :list for a list)
         def unquote(name)(:out, n) when is_integer(n), do: unquote(name)(:out, n, [])

         def unquote(name)(:out, n, opts) when is_integer(n) and n >= 0 and is_list(opts) do
           case EHLS.CpuInstance.out(unquote(key), __MODULE__, unquote(name), n, opts) do
             {:ok, out} ->
               unquote(cpu_out(caller, name, quote(do: out), false, pack, out_spec))

             error ->
               error
           end
         end

         # {name, :out, binary} comes when n elements are there
         def unquote(name)(:request, :out, n) when is_integer(n) and n >= 0,
           do: unquote(if EHLS.FiniteList.output?(caller.module, name), do: no_request(name), else: quote(do: EHLS.CpuInstance.request(unquote(key), __MODULE__, unquote(name), n, :out)))
       end]
    else
      []
    end
  end

  # on: :cpu goes (the instance is on the CPU already); on: :fpga in an instance on the CPU is later (mixed, step 4)
  defp cpu_stages!(chain, name) do
    Macro.prewalk(chain, fn
      {f, m, args} = node when f in [:map, :transform] and is_list(args) ->
        case List.last(args) do
          opts when is_list(opts) and opts != [] ->
            if Keyword.keyword?(opts) and Keyword.has_key?(opts, :on) do
              case Keyword.get(opts, :on) do
                :cpu ->
                  rest = Keyword.delete(opts, :on)
                  {f, m, Enum.drop(args, -1) ++ if(rest == [], do: [], else: [rest])}

                other ->
                  raise ArgumentError,
                        "definstance #{name}: on: #{inspect(other)} in an instance on the CPU is not there yet (a stage in the FPGA between two on the CPU)"
              end
            else
              node
            end

          _ ->
            node
        end

      node ->
        node
    end)
  end

  defp repipe_stages([first | rest]), do: Enum.reduce(rest, first, fn st, acc -> {:|>, [], [acc, st]} end)

  defp unpipe_stages({:|>, _, [lhs, rhs]}), do: unpipe_stages(lhs) ++ [rhs]
  defp unpipe_stages(first), do: [first]

  defp stream_ref?({v, _, c}) when is_atom(v) and is_atom(c), do: true
  defp stream_ref?({:|>, _, _}), do: true
  defp stream_ref?(_), do: false

  # an instance whose arguments and result are levels (EHLS.Level): one kernel, a generated
  # function of its body, fired by the CPU's writes, its result held
  defp level_instance(name, args, opts, body, caller) do
    module = inspect(caller.module)

    if name in (Module.get_attribute(caller.module, :hw_all_fns) || []),
      do: raise(ArgumentError, "definstance #{name}: a function of this module has that name; the name tells a circuit from a function")

    fns = Module.get_attribute(caller.module, :hw_fns) || %{}
    lvl = EHLS.Level.describe!(name, args, attr_values(opts, caller.module), body, fns, ret_of(name, caller.module), &spec!/1)
    levels = Module.get_attribute(caller.module, :hw_levels) || %{}
    Module.put_attribute(caller.module, :hw_levels, Map.put(levels, name, Map.take(lvl, [:ret, :initial])))
    gname = :"#{name}__level"
    {gen_head, gen_body} = EHLS.Level.kernel_def(gname, lvl, &spec_ast/1)
    defined = define(gen_head, gen_body, caller)
    kernel = kernel_name(module, gname)
    key = String.to_atom("#{module}.#{name}")
    init = Enum.zip(flat_values(lvl.initial), flat(lvl.ret)) |> Enum.map(fn {v, {w, _}} -> unsigned(v, w) end)

    if dir = EHLS.out_dir(caller.module) do
      File.mkdir_p!(dir)

      pipe = %{module: module, name: name, pipeline: kernel_name(module, name), stages: [%{kernel: kernel}], links: [],
               inputs: [], output: nil, output_type: nil,
               level: %{args: Enum.map(lvl.args, &elem(&1, 0)), arg_types: Enum.map(lvl.args, &spec_name(elem(&1, 1))),
                        ret: spec_name(lvl.ret), initial: init}}

      File.write!(Path.join(dir, "#{kernel_name(module, name)}.pipeline"), JSON.encode!(pipe))
    end

    vars = Macro.generate_arguments(length(lvl.args), __MODULE__)
    in_specs = Enum.flat_map(lvl.args, &flat(elem(&1, 1)))
    out_specs = flat(lvl.ret)
    lane = if Enum.any?(in_specs ++ out_specs, &wider_than_port?/1), do: 64, else: 32
    shape = lvl.ret

    control =
      if rt = EHLS.runtime() do
        info = quote(do: {:hw_kernels.level(unquote(key)), unquote(lane), unquote(Macro.escape(in_specs)), unquote(Macro.escape(out_specs)), unquote(Macro.escape(shape))})
        pipe = quote(do: :hw_kernels.pipeline(unquote(key)))

        quote do
          def unquote(name)(:start), do: unquote(rt).pipe_enable(unquote(pipe), true)
          def unquote(name)(:stop) do
            done = unquote(rt).pipe_enable(unquote(pipe), false)
            EHLS.__turn_over__(unquote(pipe))
            done
          end

          # the result held now
          def unquote(name)(:value), do: unquote(back_one(quote(do: EHLS.__level_value__(unquote(rt), unquote(info))), lvl.ret))
          # writes the arguments; waits for that write's result, and gives it back
          def unquote(name)(unquote_splicing(vars)), do: unquote(name)(unquote_splicing(vars), [])

          def unquote(name)(unquote_splicing(vars), opts) when is_list(opts),
            do: unquote(back_one(quote(do: EHLS.__level_call__(unquote(rt), unquote(pipe), unquote(info), [unquote_splicing(vars)], opts)), lvl.ret))
        end
      else
        no_hw = "#{inspect(caller.module)}.#{name}: an instance runs on a board, with a runtime backend (EHLS_RUNTIME); on this computer, check it with mix ehls.sim"

        for n <- Enum.uniq([1, length(vars), length(vars) + 1]) do
          quote do
            def unquote(name)(unquote_splicing(Macro.generate_arguments(n, __MODULE__))), do: raise(ArgumentError, unquote(no_hw))
          end
        end
        |> then(&{:__block__, [], &1})
      end

    quote do
      unquote(defined)
      unquote(control)
    end
  end

  # the compiler's own blocks: the join of zip_with and a fork (hls_litex.py Zip, Fork)
  @own_blocks %{hw__stream_hold: {:sink, 1, "hw__internal"}, hw__zip: {:block, 3, "hw__internal"}, hw__fork: {:block, 3, "hw__internal"},
                hw__turns: {:block, 2, "hw__internal"}, hw__pairs: {:block, 2, "hw__internal"}, hw__whole: {:block, 2, "hw__internal"}, hw__again: {:block, 2, "hw__internal"}, hw__beside: {:block, 2, "hw__internal"}, hw__rows: {:block, 3, "hw__internal"}, hw__times: {:block, 3, "hw__internal"}, hw__read: {:block, 2, "hw__internal"}, hw__write: {:block, 2, "hw__internal"}, hw__choose: {:block, 2, "hw__internal"}}

  # The instance's graph from its body (EHLS.Join.normalize'd): each pipe between joins made stages by
  # segment/6, the joins linked between them. Returns the accumulator with `out`: {:arg, name} for an
  # argument nothing has taken yet, else {stage, type, rate} of what the expression gives.
  defp build({:zip_with, m, [a, b, fun]}, ctx, acc) do
    EHLS.Error.at(m[:line], fn ->
      f =
        case fun do
          {:&, _, [{:/, _, [{f, _, _}, 2]}]} when is_atom(f) -> f
          other -> raise ArgumentError, "definstance: zip_with(a, b, &f/2), a function of two arguments, got #{Macro.to_string(other)}"
        end

      module = inspect(ctx.caller.module)
      fns = Module.get_attribute(ctx.caller.module, :hw_fns) || %{}

      info =
        case Map.fetch(fns, f) do
          {:ok, info} -> info
          :error -> raise ArgumentError, "definstance: zip_with(a, b, &#{f}/2): #{f} is no function of two arguments, with a @spec of EHLS's types and no state, of #{module}"
        end

      gname = :"#{f}__zip"
      {head, kbody} = EHLS.Join.kernel_def(gname, info, &spec_ast/1)
      [{_, t1}, {_, t2}] = info.params
      acc = build(a, ctx, acc)
      out_a = acc.out
      acc = build(b, ctx, acc)
      out_b = acc.out
      # (write takes a list of ranges whole too)
      kept = fn at, stage -> for(%{from: f, to: ^at, port: port} <- acc.links, port == 0 or stage[:several], do: f) end
      common = MapSet.intersection(carried(acc, out_a), carried(acc, out_b))

      # (a list taken whole before the first element comes out, while one stream forked into both gives to both sides together)
      whole? = fn {at, stage} ->
        stage[:block] == "hw__again" or (stage[:block] in ["hw__turns", "hw__write"] and not MapSet.disjoint?(carried(acc, kept.(at, stage), MapSet.new()), common))
      end

      between = apart(acc, out_a, out_b)

      forked = forked(acc, common, [out_a, out_b], ctx)

      # (seen by itself; whether the circuit can wait for itself says the whole of it: waits!)
      why =
        cond do
          :value in forked and Enum.any?(between, &list_as_values?/1) ->
            "the two streams of zip_with come from one, a value for each list, and one of them is the elements of these lists: the value is not given on before its list has gone, compute with it in the function of the list"

          :list in forked and Enum.any?(between, whole?) and not each_a_value?(acc, between, forked, [out_a, out_b], ctx) ->
            "the two streams of zip_with come from one, and one of them through a function that takes its whole list before it gives the first element: the other cannot wait that long"

          true ->
            nil
        end

      acc = if why, do: %{acc | doubts: acc.doubts ++ [{m[:line], why}]}, else: acc

      defs = if gname in acc.hls_fns, do: [], else: [define(head, kbody, ctx.caller)]
      acc = %{acc | defs: acc.defs ++ defs, hls_fns: [gname | acc.hls_fns]}
      lane = if Enum.any?(flat(t1) ++ flat(t2), &wider_than_port?/1), do: 64, else: 32
      zargs = [lane, length(flat(t1)), length(flat(t2))]
      zm = Keyword.take(m, [:line])
      chain = {:|>, [], [{:hw__zip, zm, zargs}, {:map, zm, [{:&, [], [{:/, [], [{gname, [], nil}, 1]}]}]}]}

      extra = %{blocks: %{hw__zip: {:block, 3, "hw__internal"}}, types: %{hw__zip: {t1, {:tuple, [t1, t2]}}}}
      seg = segment(chain, true, ctx.caller, acc.hls_fns, ctx.packages, extra)
      at = length(acc.stages)
      stages = List.update_at(seg.stages, 0, &Map.put(&1, :fields, fields(t1) ++ fields(t2)))
      acc = add_segment(acc, %{seg | stages: stages}, at)
      acc = feed(acc, out_a, at, 0, t1, "#{f}'s first argument", ctx)
      acc = feed(acc, out_b, at, 1, t2, "#{f}'s second argument", ctx)
      {_, out} = List.last(seg.types)
      rate = case out_a, do: ({:arg, _} -> {1, 1}; {_, _, r} -> r)
      %{acc | out: {at + 1, out, rate}}
    end)
  end

  # two streams of lists, one list of a, then one of b: {which, a's element, b's, some, last} (EHLS.FiniteList)
  defp build({:hw__turns, m, [a, b, ta, tb]}, ctx, acc) do
    [ta, tb] = Enum.map([ta, tb], &spec!/1)
    bit = {1, false}
    [la, lb] = for t <- [ta, tb], do: {:tuple, [t, bit, bit]}
    acc = build(a, ctx, acc)
    out_a = acc.out
    acc = build(b, ctx, acc)
    out_b = acc.out
    # one stream forked into both would wait for itself: its elements go to both sides together, the lists one after the other
    if not MapSet.disjoint?(carried(acc, out_a), carried(acc, out_b)),
      do: raise(ArgumentError, "definstance #{ctx.name}: the two lists of zip_with come from one stream: one list is taken after the other, and the stream cannot go on for the second while the first waits")

    out = {:tuple, [bit, ta, tb, bit, bit]}
    lane = if Enum.any?(flat(ta) ++ flat(tb), &wider_than_port?/1), do: 64, else: 32
    stage = %{block: "hw__turns", name: :hw__turns, args: [lane, length(flat(ta)), length(flat(tb))], line: m[:line], fields: fields(out)}
    at = length(acc.stages)
    acc = %{acc | stages: acc.stages ++ [stage]}
    acc = feed(acc, out_a, at, 0, la, "the list kept", ctx)
    acc = feed(acc, out_b, at, 1, lb, "the list gone through", ctx)
    %{acc | out: {at, out, nil}}
  end

  # two streams of lists in step: {{a's element, b's}, some, last}
  defp build({:hw__pairs, m, [a, b, ta, tb]}, ctx, acc) do
    [ta, tb] = Enum.map([ta, tb], &spec!/1)
    bit = {1, false}
    [la, lb] = for t <- [ta, tb], do: {:tuple, [t, bit, bit]}
    acc = build(a, ctx, acc)
    out_a = acc.out
    acc = build(b, ctx, acc)
    out_b = acc.out
    # (one stream forked into both gives an element to both sides together, and a link holds only a few)
    if Enum.any?(apart(acc, out_a, out_b), fn {_, stage} -> stage[:block] not in [nil, "hw__fork", "hw__pairs"] or Map.has_key?(stage, :init) end),
      do: raise(ArgumentError, "definstance #{ctx.name}: the two lists of zip_with come from one stream, and one of them through a function that does not give an element for each it takes: the other cannot wait that long")

    out = {:tuple, [{:tuple, [ta, tb]}, bit, bit]}
    lane = if Enum.any?(flat(ta) ++ flat(tb), &wider_than_port?/1), do: 64, else: 32
    stage = %{block: "hw__pairs", name: :hw__pairs, args: [lane, length(flat(ta)), length(flat(tb))], line: m[:line], fields: fields(out)}
    at = length(acc.stages)
    acc = %{acc | stages: acc.stages ++ [stage]}
    acc = feed(acc, out_a, at, 0, la, "the first list", ctx)
    acc = feed(acc, out_b, at, 1, lb, "the second list", ctx)
    %{acc | out: {at, out, nil}}
  end

  # each list of up to n elements, and once more: {which, x, some, last}
  defp build({:hw__again, m, [a, t, n]}, ctx, acc) do
    acc = build(a, ctx, acc)
    from = acc.out
    t = spec!(t)
    bit = {1, false}
    out = {:tuple, [bit, t, bit, bit]}
    at = length(acc.stages)
    acc = %{acc | stages: acc.stages ++ [%{block: "hw__again", name: :hw__again, args: [n], line: m[:line], fields: fields(out)}]}
    acc = feed(acc, from, at, 0, {:tuple, [t, bit, bit]}, "a list", ctx)
    %{acc | out: {at, out, nil}}
  end

  # a list in parts, each with an element of a second one, then the places of the list the parts go into
  defp build({:hw__rows, m, [a, b, size, ta, tb, tsize, bits]}, ctx, acc) do
    [ta, tb] = Enum.map([ta, tb], &spec!/1)
    bit = {1, false}
    acc = build(a, ctx, acc)
    out_a = acc.out
    acc = build(b, ctx, acc)
    out_b = acc.out

    if not MapSet.disjoint?(carried(acc, out_a), carried(acc, out_b)),
      do: raise(ArgumentError, "definstance #{ctx.name}: the list in parts and the other one come from one stream: an element of the one goes with a whole part of the other, and the stream cannot go on for the one alone")

    acc = if tsize, do: build(size, ctx, acc), else: acc
    out_n = if tsize, do: acc.out
    for e <- [out_a, out_b], tsize, do: not_from_its_list!(acc, out_n, e, ctx)

    out = rows_type(ta, tb, tsize, bits)
    lane = if Enum.any?(flat(ta) ++ flat(tb), &wider_than_port?/1), do: 64, else: 32
    stage = %{block: "hw__rows", name: :hw__rows, args: [lane, length(flat(ta)), length(flat(tb)), if(!tsize, do: size), bits], line: m[:line], fields: fields(out)}
    at = length(acc.stages)
    acc = %{acc | stages: acc.stages ++ [stage]}
    acc = feed(acc, out_a, at, 0, {:tuple, [ta, bit, bit]}, "the list in parts", ctx)
    acc = feed(acc, out_b, at, 1, {:tuple, [tb, bit, bit]}, "the other list", ctx)
    acc = if tsize, do: feed(acc, out_n, at, 2, spec!(tsize), "the parts' size", ctx), else: acc
    %{acc | out: {at, out, nil}}
  end

  # a value and the elements of its list: {v, element}, v taken with the last one
  defp build({:hw__beside, m, [v, e, tv, te, depth, twice?]}, ctx, acc) do
    [tv, te] = Enum.map([tv, te], &spec!/1)
    acc = build(v, ctx, acc)
    out_v = acc.out
    acc = build(e, ctx, acc)
    out_e = acc.out

    not_from_its_list!(acc, out_v, out_e, ctx)
    out = {:tuple, [tv, te]}
    lane = if Enum.any?(flat(tv) ++ flat(te), &wider_than_port?/1), do: 64, else: 32
    # where the element says that its list comes a second time
    which = if twice?, do: Enum.reduce(1..depth//1, {0, te}, fn _, {n, {:tuple, [t, rest]}} -> {n + length(flat(t)), rest} end) |> elem(0)
    stage = %{block: "hw__beside", name: :hw__beside, args: [lane, length(flat(tv)), length(flat(te)), which], line: m[:line], fields: fields(out)}
    at = length(acc.stages)
    acc = %{acc | stages: acc.stages ++ [stage]}
    acc = feed(acc, out_v, at, 0, tv, "a value for each list", ctx)
    acc = feed(acc, out_e, at, 1, te, "a list", ctx)
    %{acc | out: {at, out, nil}}
  end

  # {x, some, last}: each list without its last part of n where that is one element
  defp build({:hw__whole, m, [a, t, n]}, ctx, acc) do
    acc = build(a, ctx, acc)
    from = acc.out
    t = spec!(t)
    out = {:tuple, [t, {1, false}, {1, false}]}
    lane = if Enum.any?(flat(t), &wider_than_port?/1), do: 64, else: 32
    at = length(acc.stages)
    acc = %{acc | stages: acc.stages ++ [%{block: "hw__whole", name: :hw__whole, args: [lane, length(flat(t)), n], line: m[:line], fields: fields(out)}]}
    acc = feed(acc, from, at, 0, out, "a list", ctx)
    %{acc | out: {at, out, nil}}
  end

  # {a value, how many}: {the value, i, some, last} so many times
  defp build({:hw__times, m, [a, t, concat?]}, ctx, acc) do
    acc = build(a, ctx, acc)
    from = acc.out
    out = {:tuple, [tv | _]} = times_type(t)
    at = length(acc.stages)
    # (a range of u32s may have 2^32 elements, and one before them)
    stage = %{block: "hw__times", name: :hw__times, args: [64, length(flat(tv))], line: m[:line], fields: fields(out)}
    acc = %{acc | stages: acc.stages ++ [if(concat?, do: Map.put(stage, :concat, true), else: stage)]}
    acc = feed(acc, from, at, 0, {:tuple, [tv, {33, false}]}, "a value and how many", ctx)
    %{acc | out: {at, out, nil}}
  end

  # ranges {at, count} into lists of the elements there, {x, some, last}, by the circuit's own reads (EHLS.Memory)
  defp build({:hw__read, m, [ranges, name, t]}, ctx, acc) do
    acc = build(ranges, ctx, acc)
    from = acc.out
    t = spec!(t)
    storage!(m, "read(ranges, #{inspect(name)})", ctx)
    out = {:tuple, [t, {1, false}, {1, false}]}
    at = length(acc.stages)
    acc = %{acc | stages: acc.stages ++ [%{block: "hw__read", name: :read, args: [name], line: m[:line], fields: fields(out)}]}
    acc = feed(acc, from, at, 0, {:tuple, [{32, false}, {32, false}]}, "a range {at, count}", ctx)
    %{acc | out: {at, out, nil}}
  end

  # lists {x, some, last} into the places of their ranges, by the circuit's own writes (EHLS.Memory): how many elements each had, once they are there
  defp build({:hw__write, m, [lists, ranges, name, several?]}, ctx, acc) do
    acc = build(lists, ctx, acc)
    {_, {:tuple, [t, _, _]} = type, _} = given = acc.out
    acc = build(ranges, ctx, acc)
    from = acc.out
    storage!(m, "write(lists, ranges, #{inspect(name)})", ctx)
    # (no element is taken before the range is there)
    EHLS.Error.at(m[:line], fn ->
      not_from_its_list!(acc, from, given, ctx)

      # (also where what is read depends on the whole of that list)
      if several? and :list in forked(acc, MapSet.intersection(before(acc, from), before(acc, given)), [from, given], ctx),
        do: raise(ArgumentError, "definstance #{ctx.name}: write's ranges and its lists come from one list, which cannot go on for the one alone: make the ranges from a value of their own")
    end)

    out = {32, false}
    at = length(acc.stages)
    stage = %{block: "hw__write", name: :write, args: [name], line: m[:line], element: fields(t), fields: fields(out)}
    acc = %{acc | stages: acc.stages ++ [if(several?, do: Map.put(stage, :several, true), else: stage)]}
    acc = feed(acc, given, at, 0, type, "a list", ctx)
    acc = feed(acc, from, at, 1, ranges_type(several?), if(several?, do: "a list of ranges {at, count}", else: "a range {at, count}"), ctx)
    %{acc | out: {at, out, nil}}
  end

  # Instances chosen by a step's value (EHLS.Calls): the clauses as a function that gives {the instance's number, the arguments' values}, and
  # the block that calls it. A number past the instances': none, nothing comes out; the one after that: no clause, the step is never done
  defp build({:hw__calls, m, [steps, clauses]}, ctx, acc) do
    acc = build(steps, ctx, acc)

    EHLS.Error.at(m[:line], fn ->
      step = calls_step!(with({:arg, v} <- acc.out, do: {0, ctx.specs.args[v], nil}), ctx.name)
      module = ctx.caller.module
      targets = EHLS.Calls.targets(clauses)
      if targets == [], do: raise(ArgumentError, "definstance #{ctx.name}: no clause of flat_map calls an instance")
      infos = for t <- targets, do: EHLS.Calls.info!(t, module, ctx.name)

      for {{mod, f}, i} <- Enum.zip(targets, infos), i.gives == nil,
        do: raise(ArgumentError, "definstance #{ctx.name}: how many come out of #{inspect(mod)}.#{f} for one step depends on more than the step: nothing says when it is done")

      {slots, places} = infos |> Enum.map(fn i -> Enum.flat_map(i.inputs, &flat(elem(&1, 1))) end) |> EHLS.Calls.slots()
      n = length(targets)
      which = {length(Integer.digits(n + 1, 2)), false}
      ret = {:tuple, [which | slots]}
      result = fn i, at -> {:{}, [], [i | for(k <- 0..(length(slots) - 1), do: Map.get(at, k, 0))]} end

      clauses = EHLS.Tagged.step_clauses(EHLS.Definition.clauses_once(clauses), step, tagged(), target_types(targets, infos, module), Process.get(:ehls_tagged_fns, %{}))

      arms =
        for {:->, cm, [[pattern], {:__block__, _, es} = body]} <- clauses do
          {stmts, [last]} = Enum.split(es, -1)

          {binds, value} =
            case last do
              [] ->
                {[], result.(n, %{})}

              {:hw__call, _, args} ->
                t = EHLS.Calls.target_of(body)
                i = Enum.find_index(targets, &(&1 == t))
                info = Enum.at(infos, i)
                EHLS.Calls.check!(t, info, args, ctx.name)
                vars = for {{_, type}, a} <- Enum.zip(info.inputs, Enum.with_index(args)), do: tuple_vars(type, "a#{elem(a, 1)}")
                leaves = Enum.flat_map(vars, &tuple_leaves/1)
                {for({v, a} <- Enum.zip(vars, args), do: {:=, [], [v, a]}), result.(i, Map.new(Enum.zip(Enum.at(places, i), leaves)))}
            end

          {:->, cm, [[pattern], {:__block__, [], stmts ++ binds ++ [value]}]}
        end

      any? = Enum.any?(clauses, &match?({:->, _, [[{v, _, c}], _]} when is_atom(v) and is_atom(c), &1))
      arms = if any?, do: arms, else: arms ++ [{:->, [], [[{:_, [], nil}], result.(n + 1, %{})]}]
      x = {:hw__step, [], nil}
      gname = :"#{ctx.name}__calls#{Enum.count(acc.stages, &(&1[:block] == "hw__choose")) |> then(&if(&1 > 0, do: &1 + 1, else: ""))}"
      head = {:"::", [], [{gname, [], [{:"::", [], [x, spec_ast(step)]}]}, spec_ast(ret)]}
      body = EHLS.Syntax.resolve_pattern_attributes({:case, [], [x, [do: arms]]}, module)
      kernel = define_uncut(head, body, ctx.caller)
      acc = %{acc | defs: acc.defs ++ [kernel], hls_fns: [gname | acc.hls_fns]}
      acc = pipe_segment(acc, [{:map, m, [{:&, [], [{:/, [], [{gname, [], nil}, 1]}]}]}], ctx)

      out = output_of!(targets, infos, EHLS.Calls.unread(clauses), module, ctx.name)
      wide = fn t -> if(Enum.any?(flat(t), &wider_than_port?/1), do: 64, else: 32) end

      calls =
        for {{{mod, f}, info}, at} <- infos |> then(&Enum.zip(targets, &1)) |> Enum.zip(places) do
          %{call: "#{inspect(mod)}.#{f}", places: at, gives: info.gives, inputs: for({v, t} <- info.inputs, do: %{name: v, type: type_name(t)}), output_type: type_name(info.output)}
        end

      # (as many from each step, or the compile does not know how many)
      gives = Enum.uniq(Enum.map(infos, & &1.gives) ++ if(Enum.any?(clauses, &(EHLS.Calls.target_of(elem(&1, 2) |> List.last()) == nil)), do: [0], else: []))

      stage = %{block: "hw__choose", name: :flat_map, gives: gives, args: [wide.(ret), wide.(out)], calls: calls, line: m[:line], fields: fields(out)}
      at = length(acc.stages)
      given = acc.out
      acc = feed(%{acc | stages: acc.stages ++ [stage]}, given, at, 0, ret, "an instance's arguments", ctx)
      rate = if match?([_], gives), do: times(elem(given, 2), {hd(gives), 1})
      %{acc | out: {at, out, rate}}
    end)
  end

  # A body of several statements: `v = expr` names a stream, a statement before the last ends in
  # something taking the stream away (a sink), the last is the instance's output.
  defp build({:__block__, _, stmts}, ctx, acc) do
    {init, [last]} = Enum.split(stmts, -1)

    acc =
      Enum.reduce(init, acc, fn
        {:=, m, [{v, _, c}, expr]}, acc when is_atom(v) and is_atom(c) ->
          EHLS.Error.at(m[:line], fn ->
            if MapSet.member?(ctx.streams, v), do: raise(ArgumentError, "definstance #{ctx.name}: #{v} is an argument already")
            if Map.has_key?(acc.env, v), do: raise(ArgumentError, "definstance #{ctx.name}: #{v} is bound twice")
            if Map.get(ctx.uses, v, 0) == 0, do: raise(ArgumentError, "definstance #{ctx.name}: nothing happens to #{v}")
            acc = build(expr, ctx, acc)
            if match?({:arg, _}, acc.out), do: raise(ArgumentError, "definstance #{ctx.name}: #{v} = an argument: use the argument")

            # (a stream that ends in a sink gives nothing to name)
            with {at, _, _} <- acc.out,
                 %{block: block} = st <- Enum.at(acc.stages, stage_at(at)),
                 false <- Map.has_key?(st, :call),
                 {:sink, _, _} <- Map.merge(EHLS.Blocks.table(ctx.packages), @own_blocks)[String.to_atom(block)] do
              raise ArgumentError, "definstance #{ctx.name}: #{v} = ... ends in #{st.name}, a sink: it gives no stream to name"
            end
            %{acc | env: Map.put(acc.env, v, acc.out)}
          end)

        {:=, m, _}, _acc ->
          EHLS.Error.at(m[:line], fn -> raise ArgumentError, "definstance #{ctx.name}: a stream is named by a variable, v = ..." end)

        stmt, acc ->
          acc = build(stmt, ctx, acc)
          line = if match?({_, m, _} when is_list(m), stmt), do: elem(stmt, 1)[:line]

          EHLS.Error.at(line, fn ->
            case acc.out do
              {:arg, v} ->
                raise ArgumentError, "definstance #{ctx.name}: nothing happens to #{v} here"

              {at, _, _} ->
                st = Enum.at(acc.stages, stage_at(at))

                # an instance called last: its output stays its own, read with its own calls
                if not Map.has_key?(st, :call) and EHLS.Pipeline.output?([st], Map.merge(EHLS.Blocks.table(ctx.packages), @own_blocks)),
                  do: raise(ArgumentError, "definstance #{ctx.name}: a stream nobody takes: only the last expression goes to the CPU; end this one in a sink (run(), hold(name), ...)")
            end
          end)

          acc
      end)

    build(last, ctx, acc)
  end

  defp build({v, m, c}, ctx, acc) when is_atom(v) and is_atom(c) do
    cond do
      Map.has_key?(acc.env, v) ->
        use_bound(v, m, ctx, acc)

      MapSet.member?(ctx.streams, v) ->
        if Map.get(ctx.uses, v, 0) > 1, do: use_argument(v, m, ctx, acc), else: %{acc | out: {:arg, v}}

      true ->
        EHLS.Error.at(m[:line], fn -> raise ArgumentError, "definstance #{ctx.name}: #{v} is no argument of #{ctx.name} and no stream bound before" end)
    end
  end

  defp build(expr, ctx, acc) do
    case unpipe_all(expr) do
      [{joined, _, _} = z | rest] when joined in [:zip_with, :hw__turns, :hw__pairs, :hw__whole, :hw__again, :hw__beside, :hw__rows, :hw__times, :hw__read, :hw__write, :hw__calls] ->
        acc = build(z, ctx, acc)
        if rest == [], do: acc, else: pipe_on(acc, rest, ctx)

      [{v, vm, c} | rest] when is_atom(v) and is_atom(c) and rest != [] ->
        acc = build({v, vm, c}, ctx, acc)
        pipe_on(acc, rest, ctx)

      [first | rest] = all ->
        if instance_call?(first, ctx) do
          # an instance giving a stream of its own, called here
          acc = call(first, ctx, %{acc | out: nil})
          if rest == [], do: acc, else: pipe_on(acc, rest, ctx)
        else
          source_pipe(all, ctx, acc)
        end
    end
  end

  # a source and what follows it (up to an instance called in it)
  defp source_pipe(all, ctx, acc) do
    case Enum.split_while(all, &(not instance_call?(&1, ctx))) do
      {src, []} -> source_segment(src, ctx, acc)
      {src, rest} -> pipe_on(source_segment(src, ctx, acc), rest, ctx)
    end
  end

  defp source_segment(all, ctx, acc) do
    {all, extra} = level_source(all, ctx)

    case all do
      [first | _] ->
        # a source and what follows it
        seg = segment(EHLS.Join.repipe(all), false, ctx.caller, acc.hls_fns, ctx.packages, extra)
        seg = subscribed_type(seg, ctx)
        at = length(acc.stages)
        acc = add_segment(acc, seg, at)
        {_, out} = List.last(seg.types)
        src = if match?({s, _, _} when is_atom(s), first), do: elem(first, 0)
        %{acc | out: {at + length(seg.stages) - 1, out, seg.rate}, sources: [src | acc.sources]}
    end
  end

  # changes(k_hw(:value)) first (an instance of values, here or Other.k_hw): a source giving the new value each
  # time it changes, the compiler's block hw__changes wired to it (gen_manifest.py); its type the instance's
  # when it is of this module, else given by what takes it (gives_to)
  defp level_source([{:changes, m, [src]} | rest] = all, ctx) do
    from =
      case src do
        {name, _, [:value]} when is_atom(name) -> {inspect(ctx.caller.module), name}
        {{:., _, [{:__aliases__, _, _} = al, name]}, _, [:value]} when is_atom(name) -> {inspect(Macro.expand(al, ctx.caller)), name}
        _ -> nil
      end

    case from do
      nil ->
        {all, nil}

      {mod, name} ->
        levels = Module.get_attribute(ctx.caller.module, :hw_levels) || %{}

        type =
          if mod == inspect(ctx.caller.module) do
            case Map.fetch(levels, name) do
              {:ok, %{ret: {w, _} = ret}} when is_integer(w) and w <= 32 -> ret
              {:ok, _} -> EHLS.Error.at(m[:line], fn -> raise ArgumentError, "definstance #{ctx.name}: changes(#{name}(:value)): its value is one value up to 32 bits" end)
              :error -> EHLS.Error.at(m[:line], fn -> raise ArgumentError, "definstance #{ctx.name}: #{name} is no instance of values of #{mod}" end)
            end
          end

        stage = {:hw__changes, Keyword.put(m, :ehls_from, "#{mod}.#{name}"), []}
        extra = %{blocks: %{hw__changes: {:source, 0, "hw__internal"}}, types: %{hw__changes: {nil, type}}}
        {[stage | rest], extra}
    end
  end

  defp level_source([{:hw__event_stream, meta, _} | _] = all, _ctx) do
    extra = %{
      blocks: %{hw__event_stream: {:source, 3, "hw__internal"}},
      types: %{hw__event_stream: {nil, Keyword.fetch!(meta, :event_type)}}
    }

    {all, extra}
  end

  defp level_source(all, _ctx), do: {all, nil}

  # subscribe(topic) first: the events' type is the topic's, known when the circuits are put together, so
  # what takes them says its type (gives_to) for gen_manifest.py to check; something must take them
  defp subscribed_type(%{stages: [%{block: b} = st | rest]} = seg, ctx) when b in ["subscribe", "hw__changes"] do
    _ = ctx

    case {rest, seg.types} do
      # alone (bound to a name, used later): what takes it says the type there (feed/7)
      {[], _} ->
        seg

      {[next | _], [_, {in_, _} | _]} ->
        type = Map.get(next, :declared_in, in_)
        gives = if type in [nil, :any], do: %{}, else: %{gives_to: type_name(type)}
        %{seg | stages: [Map.merge(st, gives) | rest]}
    end
  end

  defp subscribed_type(seg, _ctx), do: seg

  # Another instance of streams called in this one: `x |> fir_hw()`, `Other.fir_hw()`. The instance exists
  # once: the stream before goes into its input and its output comes out here, so neither is the
  # CPU's. Resolved when the circuits are put together (gen_manifest.py), as its types are its own.
  defp instance_call?({f, m, args}, ctx) when is_atom(f) and args in [[], nil] do
    if f == ctx.name, do: EHLS.Error.at(m[:line], fn -> raise ArgumentError, "definstance #{ctx.name}: it calls itself: a loop of streams" end)
    Enum.member?(Module.get_attribute(ctx.caller.module, :hw_stream_instances) || [], f)
  end

  defp instance_call?({{:., _, [{:__aliases__, _, _}, f]}, _, []}, _ctx) when is_atom(f), do: true
  defp instance_call?(_, _), do: false

  defp call(stage, ctx, acc) do
    {target, f, m} =
      case stage do
        {{:., _, [{:__aliases__, _, _} = alias_, f]}, m, []} -> {"#{inspect(Macro.expand(alias_, ctx.caller))}.#{f}", f, m}
        {f, m, _} -> {"#{inspect(ctx.caller.module)}.#{f}", f, m}
      end

    # (of an instance not known here gen_manifest.py says that the types do not fit)
    if info_of(stage, f, ctx)[:called_as_function] do
      EHLS.Error.at(m[:line], fn ->
        raise ArgumentError, "definstance #{ctx.name}: #{f} is called as a function, from the CPU: put its functions here"
      end)
    end

    if info_of(stage, f, ctx)[:gives_lists] do
      EHLS.Error.at(m[:line], fn ->
        raise ArgumentError, "definstance #{ctx.name}: #{f} gives lists, which go to the CPU only: end #{f} in concat(), which gives their elements, or put its functions here"
      end)
    end

    with {:arg, v} <- acc.out do
      EHLS.Error.at(m[:line], fn ->
        raise ArgumentError,
              "definstance #{ctx.name}: #{v} goes straight into #{f}, an instance: put a function before it, or call #{f} from the CPU"
      end)
    end

    at = length(acc.stages)
    acc = %{acc | stages: acc.stages ++ [%{call: target, name: f, line: m[:line]}]}
    acc = if acc.out, do: feed(acc, acc.out, at, 0, nil, "#{f}", ctx), else: acc
    # what it gives is not known here: the next function takes it, gen_manifest.py checks the types
    %{acc | out: {at, nil, nil}}
  end

  # what is known of the instance a stage calls, here or in another module
  defp info_of({{:., _, [alias_, _]}, _, _}, f, ctx) do
    mod = Macro.expand(alias_, ctx.caller)

    if mod != ctx.caller.module and Code.ensure_loaded?(mod) and function_exported?(mod, :__ehls_instances__, 0),
      do: mod.__ehls_instances__()[f] || %{},
      else: %{}
  end

  # (one of this module further down is not compiled yet)
  defp info_of(_, f, ctx) do
    module = ctx.caller.module
    (Module.get_attribute(module, :hw_instance_info) || %{})[f] || %{called_as_function: EHLS.ListArgs.one?(module, f)}
  end

  # A bound stream: as it is when used once; used n times, a fork of n outputs after it, the next one
  # each time (the fork moves on once every branch took the element: no buffer)
  defp use_bound(v, _m, ctx, acc) do
    {from, type, rate} = Map.fetch!(acc.env, v)
    n = Map.fetch!(ctx.uses, v)

    if n > 1 and type == nil,
      do: raise(ArgumentError, "definstance #{ctx.name}: #{v}'s type is known only when the circuits are put together, so it cannot be used twice yet: put a function after it")

    if n == 1 do
      %{acc | out: {from, type, rate}}
    else
      {at, acc} =
        case Map.fetch(acc.forks, v) do
          {:ok, {at, _}} ->
            {at, acc}

          :error ->
            at = length(acc.stages)
            lane = if Enum.any?(flat(type), &wider_than_port?/1), do: 64, else: 32
            fork = %{block: "hw__fork", args: [lane, length(flat(type)), n], gateware: "hw__internal", name: :hw__fork, fields: fields(type)}
            acc = %{acc | stages: acc.stages ++ [fork]}
            acc = feed(acc, {from, type, rate}, at, 0, type, "a fork", ctx)
            {at, %{acc | forks: Map.put(acc.forks, v, {at, 0})}}
        end

      {^at, port} = Map.fetch!(acc.forks, v)
      %{acc | out: {{at, port}, type, rate}, forks: Map.put(acc.forks, v, {at, port + 1})}
    end
  end

  # An argument used n times: one input, and a fork behind it
  defp use_argument(v, m, ctx, acc) do
    type = ctx.specs.args[v]

    acc =
      if Map.has_key?(acc.forks, v) do
        acc
      else
        at = length(acc.stages)
        lane = if Enum.any?(flat(type), &wider_than_port?/1), do: 64, else: 32
        fork = %{block: "hw__fork", args: [lane, length(flat(type)), Map.fetch!(ctx.uses, v)], gateware: "hw__internal", name: :hw__fork, line: m[:line], fields: fields(type), of: v}
        %{acc | stages: acc.stages ++ [fork], inputs: acc.inputs ++ [%{name: v, type: type, to: at, port: 0}], forks: Map.put(acc.forks, v, {at, 0})}
      end

    {at, port} = Map.fetch!(acc.forks, v)
    %{acc | out: {{at, port}, type, {1, 1}}, forks: Map.put(acc.forks, v, {at, port + 1})}
  end

  # ---- the types at an instance's ends, those of its @spec (EHLS.InstanceSpec)

  # %{args: name => type, lists: which of them are streams of lists, ret: type | :ok | nil, list?: a stream of lists comes out}. nil where nothing is said:
  # what an instance without arguments gives, and between the parts of one that is cut (EHLS.CpuStage)
  defp end_specs(name, caller) do
    spec = EHLS.InstanceSpec.of(caller.module, name) || %{args: [], ret: nil}
    of = fn t -> with({:stream, _, [e]} <- t, do: end_type(e, name)) end

    %{args: for({v, t} <- spec.args, t != nil, not match?({:memory, _, _}, t), into: %{}, do: {v, of.(t)}),
      lists: for({v, {:stream, _, [e]}} <- spec.args, EHLS.InstanceSpec.list?(e), do: v),
      ret: of.(spec.ret), list?: match?({:stream, _, [_]}, spec.ret) and EHLS.InstanceSpec.list?(hd(elem(spec.ret, 2))),
      written: Map.new(spec.args) |> Map.put(:out, spec.ret), called?: EHLS.ListArgs.one?(caller.module, name)}
  end

  @doc false
  def type_of(t), do: end_type(t, nil)

  # a type as the @spec has it, of a list its elements' over a link
  defp end_type(t, name) do
    case EHLS.InstanceSpec.element(t) do
      {e, _} -> {:tuple, [end_type(e, name), {1, false}, {1, false}]}
      nil -> with(nil <- EHLS.Tagged.of_ast(t, tagged()), do: spec!(t))
    end
  end

  defp ret_of(name, module), do: with(%{ret: t} <- EHLS.InstanceSpec.of(module, name), do: end_type(t, name))

  # the argument v goes into f, which takes `type`: every value of its @spec's must be one there
  defp taken!(name, v, type, f, specs, caller) do
    # (a stage of EHLS's own beside the function has no name the program knows)
    f = with("hw" <- f |> String.split("__") |> hd(), do: "the function it goes into")
    given = specs.args[v]
    text = fn -> if(specs.called?, do: specs.written[v] |> elem(2) |> hd(), else: specs.written[v]) |> Macro.to_string() end
    takes = fn list? -> if(list?, do: type |> elem(1) |> hd(), else: type) |> type_text() |> then(&if(list? and specs.called?, do: "list(#{&1})", else: &1)) end
    list? = EHLS.FiniteList.input?(caller.module, name, v)

    cond do
      given == nil or type in [nil, :any] ->
        :ok

      list? and v not in specs.lists ->
        raise ArgumentError, "definstance #{name}: #{v} is #{text.()} in its @spec, and #{f} takes a list: #{if specs.called?, do: "list(..)", else: "stream(list(..))"}"

      not list? and v in specs.lists ->
        raise ArgumentError, "definstance #{name}: #{v} is #{text.()} in its @spec, and #{f} takes a value, no list"

      not EHLS.Pipeline.widens?(given, type) ->
        raise ArgumentError, "definstance #{name}: #{v} is #{text.()} in its @spec, and #{f} takes #{takes.(list?)}, which would change the value"

      true ->
        :ok
    end
  end

  # what comes out, in the @spec's type
  defp out_type!(name, given, output?, lists?, specs) do
    text = fn -> with({:stream, _, [t]} when specs.called? <- specs.written.out, do: t) |> Macro.to_string() end
    shown = fn -> t = if(lists?, do: given |> elem(1) |> hd(), else: given) |> type_text(); t = if(lists?, do: "list(#{t})", else: t); if(specs.called?, do: t, else: "stream(#{t})") end

    cond do
      specs.ret == nil -> given
      specs.ret == :ok and output? -> raise ArgumentError, "definstance #{name}: its @spec says `:: :ok`, and #{shown.()} comes out: end it in run(), or say so, `:: #{shown.()}`"
      specs.ret == :ok -> given
      not output? -> raise ArgumentError, "definstance #{name}: its @spec says `:: #{text.()}`, and nothing comes out: `:: :ok`"
      given in [nil, :any] -> specs.ret
      lists? != specs.list? or not EHLS.Pipeline.widens?(given, specs.ret) ->
        raise ArgumentError, "definstance #{name}: its @spec says `:: #{text.()}`, and its functions give #{shown.()}#{if lists? == specs.list?, do: ", which would change the value"}"
      true -> specs.ret
    end
  end

  # a stage, or a fork's output {stage, output}
  defp stage_at({at, _port}), do: at
  defp stage_at(at), do: at

  defp calls_step!({_, type, _}, name) when type in [nil, :any], do: raise(ArgumentError, "definstance #{name}: flat_map takes steps whose type nothing says: a function before it")
  defp calls_step!({_, type, _}, _), do: type

  defp tuple_vars({:tuple, ts}, n), do: {:{}, [], for({t, i} <- Enum.with_index(ts), do: tuple_vars(t, "#{n}_#{i}"))}
  defp tuple_vars(_, n), do: {:"hw__#{n}", [], nil}
  defp tuple_leaves({:{}, _, vs}), do: Enum.flat_map(vs, &tuple_leaves/1)
  defp tuple_leaves(v), do: [v]

  # How many come out of an instance for one element of each argument, a list one: nil where that depends on the values, or on more than one
  # element
  defp gives(g, out_at, ctx) do
    with steps when steps != nil <- gives_at(g, out_at, ctx), do: of_each(steps)
  end

  # so many of each, whatever came before it: nil where one comes out of several
  defp of_each(steps), do: Enum.reduce(steps, 1, fn {a, 1, 0}, n when n != nil -> n * a; _, _ -> nil end)

  # (steps, [{a, b, c}]: of n come (n * a + c) / b, one step after the other; EHLS.__goes_on__/5)
  defp gives_at(g, at, ctx) do
    stage = Enum.at(g.stages, at)

    # (where several meet, as many of each)
    before =
      case Enum.uniq(for(l <- g.links, l.to == at, do: gives_at(g, l.from, ctx)) ++ for(i <- g.inputs, i.to == at, do: [])) do
        [n] -> n
        _ -> nil
      end

    with [_ | _] = own <- own_gives(stage, ctx), true <- before != nil, do: before ++ own, else: ([] -> before; _ -> nil)
  end

  # The arguments whose lists are as long as those an instance gives (several: as the shortest of them), nil where that depends on more
  defp as_long(g, at, ctx) do
    stage = Enum.at(g.stages, at)

    case stage[:block] do
      b when b in ["hw__fork", "hw__again"] -> as_long(g, at, 0, ctx)
      # (the value, the list kept: port 0)
      b when b in ["hw__beside", "hw__turns"] -> as_long(g, at, 1, ctx)
      "hw__pairs" -> with([_ | _] = a <- as_long(g, at, 0, ctx), [_ | _] = b <- as_long(g, at, 1, ctx), do: Enum.uniq(a ++ b), else: (_ -> nil))
      nil -> if(EHLS.FiniteList.as_long?(ctx.caller.module, stage[:name]), do: as_long(g, at, 0, ctx))
      _ -> nil
    end
  end

  defp as_long(g, at, port, ctx) do
    port? = &(&1.to == at and (&1[:port] || 0) == port)

    case {Enum.find(g.links, port?), Enum.find(g.inputs, port?)} do
      {%{from: from}, _} -> as_long(g, stage_at(from), ctx)
      {nil, %{name: name}} -> if(EHLS.FiniteList.input?(ctx.caller.module, ctx.name, name), do: [name])
      _ -> nil
    end
  end

  # chunk_every(n) (EHLS.FiniteList)
  defp chunks_of(stage), do: with([_, n] <- Regex.run(~r/__chunks(\d+)/, "#{stage[:name]}"), do: String.to_integer(n))

  # the same of one stage; a list counts as one
  defp own_gives(stage, ctx) do
    cond do
      # (a list's elements)
      stage[:concat] -> nil
      stage[:block] == "hw__choose" -> with([n] <- stage.gives, do: [{n, 1, 0}], else: (_ -> nil))
      stage[:block] in ["hw__fork", "hw__zip", "hw__turns", "hw__pairs", "hw__whole", "hw__again", "hw__beside", "hw__rows", "hw__times", "hw__read", "hw__write"] -> []
      stage[:block] != nil or Map.has_key?(stage, :call) -> nil
      # chunk_every(n, k, :discard): the first with the n-th, then one for every k
      window = (Module.get_attribute(ctx.caller.module, :hw_window_steps) || %{})[stage[:name]] -> [window]
      n = chunks_of(stage) -> if(n == 1, do: [], else: [{1, n, 0}])
      String.contains?("#{stage.name}", "__list_concat") -> nil
      String.contains?("#{stage.name}", "__list") -> []
      true -> with({a, b} <- (Module.get_attribute(ctx.caller.module, :hw_rates) || %{})[stage.name], do: if({a, b} == {1, 1}, do: [], else: [{a, b, 0}]))
    end
  end

  # the stages after what acc.out gives, fed by it (an instance called among them: a wire to it)
  defp pipe_on(acc, rest, ctx) do
    case Enum.split_while(rest, &(not instance_call?(&1, ctx))) do
      {[], [c | after_]} -> acc |> then(&call(c, ctx, &1)) |> then(&if(after_ == [], do: &1, else: pipe_on(&1, after_, ctx)))
      {before, []} -> pipe_segment(acc, before, ctx)
      {before, after_} -> acc |> pipe_segment(before, ctx) |> pipe_on(after_, ctx)
    end
  end

  defp pipe_segment(acc, rest, ctx) do
    # the type coming in, for a block that gives what comes in (latest) first in the segment
    incoming = case acc.out, do: ({:arg, v} -> ctx.specs.args[v]; {_, t, _} -> t)
    seg = segment(EHLS.Join.repipe(rest), true, ctx.caller, acc.hls_fns, ctx.packages, nil, incoming)
    at = length(acc.stages)
    acc = add_segment(acc, seg, at)
    {in_, _} = hd(seg.types)
    {_, out} = List.last(seg.types)
    first = hd(seg.stages)
    acc = feed(acc, acc.out, at, 0, Map.get(first, :declared_in, in_), "#{first.name}'s argument", ctx)
    rate = case acc.out, do: ({:arg, _} -> seg.rate; {_, _, r} -> times(r, seg.rate))
    %{acc | out: {at + length(seg.stages) - 1, out, rate}}
  end

  defp times(nil, _), do: nil
  defp times(_, nil), do: nil
  defp times({a, b}, {c, d}), do: {a * c, b * d}

  # a segment's stages at `at`, its own links
  defp add_segment(acc, seg, at) do
    inner = for l <- EHLS.Pipeline.links(seg.stages, seg.types), do: %{l | from: l.from + at, to: l.to + at}
    %{acc | stages: acc.stages ++ seg.stages, links: acc.links ++ inner, defs: acc.defs ++ seg.defs, hls_fns: acc.hls_fns ++ seg.names}
  end

  defp storage!(m, call, ctx) do
    rt = EHLS.Backend.runtime()

    if rt && not (function_exported?(rt, :storage?, 0) and rt.storage?()) do
      EHLS.Error.at(m[:line], fn ->
        raise ArgumentError, "definstance #{ctx.name}: #{call}: the runtime #{inspect(rt)} puts no data into the board's memory for circuits (EHLS.Memory)"
      end)
    end
  end

  # the stages between where one stream is forked into both and each of the two: {at, stage}
  defp apart(acc, out_a, out_b) do
    {a, b} = {carried(acc, out_a), carried(acc, out_b)}
    common = MapSet.intersection(a, b)
    for at <- MapSet.difference(MapSet.union(a, b), common), not MapSet.disjoint?(carried(acc, [at], MapSet.new()), common), do: {at, Enum.at(acc.stages, at)}
  end

  # f |> concat() of a list: as many values as it had elements
  defp list_as_values?({_, %{concat: true}}), do: true
  defp list_as_values?({_, stage}), do: stage[:block] == nil and Map.has_key?(stage, :init) and String.contains?("#{stage[:name]}", "__list_concat")

  # Each of the streams `outs` gives one value for each list, once it has taken the list: what one gives waits for the other's without
  # keeping any of the list from it. With a second list forked into both, one could wait for that list while the other waits for the first;
  # and where a function gives none for some lists, the values of one would wait for a list to come.
  defp each_a_value?(acc, between, forked, outs, ctx) do
    Enum.count(forked, &(&1 == :list)) == 1 and Enum.all?(between, fn {_, stage} -> own_gives(stage, ctx) == [] end) and
      Enum.all?(outs, fn {from, _, _} -> not gives_a_list?(acc, stage_at(from), ctx) end)
  end

  # A circuit that waits for itself stands still once a list is longer than its links hold (EHLS.Standstill); where that is not known, what a
  # zip_with looked like by itself decides
  defp waits!(g, ctx) do
    inputs = for i <- g.inputs, do: %{to: i.to, port: i.port, list?: EHLS.FiniteList.input?(ctx.caller.module, ctx.name, i.name)}
    gives_list? = fn at -> EHLS.FiniteList.gives_list?(ctx.caller.module, Enum.at(g.stages, at).name) end
    one? = fn at -> EHLS.FiniteList.gives_one?(ctx.caller.module, Enum.at(g.stages, at).name) end

    case EHLS.Standstill.check(g.stages, g.links, inputs, gives_list?, one?, &(own_gives(&1, ctx) == [])) do
      :runs -> :ok
      :unknown when g.doubts == [] -> :ok
      _ when g.doubts != [] ->
        [{line, why} | _] = g.doubts
        EHLS.Error.at(line, fn -> raise ArgumentError, "definstance #{ctx.name}: #{why}" end)
      {:stands, fork, to} ->
        # (a block before a function is the function's)
        named = fn at -> g.stages |> Enum.drop(at) |> Enum.find(Enum.at(g.stages, at), &(&1[:block] == nil or not String.starts_with?(&1.block, "hw__"))) |> then(&hd(String.split("#{&1.name}", "__"))) end
        of = Enum.find_value(g.links, fn l -> if l.to == fork, do: "the list #{named.(l.from)} gives" end) || "a list"

        EHLS.Error.at(Enum.at(g.stages, to || 0)[:line], fn ->
          raise ArgumentError, "definstance #{ctx.name}: the circuit would wait for itself: #{of} goes to several functions at once, and #{named.(to || 0)} takes none of it before it has what " <>
            "another of them makes of the whole list: compute that in the function of the list (Enum.reduce first), or let the list come twice, as two arguments"
        end)
    end
  end

  # what the streams `outs` have where they part, of the stages `common` to them: the elements of lists (:list), or :value, one for each list, which
  # needs no room for a list on the side that waits. (What else is made of a common stage is none of theirs)
  defp forked(acc, common, outs, ctx) do
    ends = for {from, _, _} <- outs, do: stage_at(from)
    apart = outs |> Enum.map(&carried(acc, &1)) |> Enum.reduce(&MapSet.union/2) |> MapSet.difference(common)

    for at <- common, at in ends or Enum.any?(acc.links, &(&1.from == at and &1.to in apart)), do: if(gives_a_list?(acc, at, ctx), do: :list, else: :value)
  end

  defp gives_a_list?(acc, at, ctx) do
    case Enum.at(acc.stages, at) do
      %{block: "hw__fork"} ->
        Enum.any?(acc.links, &(&1.to == at and gives_a_list?(acc, &1.from, ctx))) or
          Enum.any?(acc.inputs, &(&1.to == at and EHLS.FiniteList.input?(ctx.caller.module, ctx.name, &1.name)))
      %{block: "hw__write"} -> false
      %{block: b} when b != nil -> true
      stage -> EHLS.FiniteList.gives_list?(ctx.caller.module, stage.name)
    end
  end

  # the stages a stream's own elements come through: a list read from the memory begins at its read, whatever the ranges come from
  defp carried(_acc, {:arg, _}), do: MapSet.new()
  defp carried(acc, {from, _, _}), do: carried(acc, [stage_at(from)], MapSet.new())
  defp carried(_acc, [], seen), do: seen

  defp carried(acc, [at | rest], seen) do
    cond do
      at in seen -> carried(acc, rest, seen)
      Enum.at(acc.stages, at)[:block] == "hw__read" -> carried(acc, rest, MapSet.put(seen, at))
      true -> carried(acc, for(%{from: f, to: ^at} <- acc.links, do: f) ++ rest, MapSet.put(seen, at))
    end
  end

  # .. and what the ranges come from
  defp before(_acc, {:arg, _}), do: MapSet.new()
  defp before(acc, {from, _, _}), do: before(acc, [stage_at(from)], MapSet.new())
  defp before(_acc, [], seen), do: seen
  defp before(acc, [at | rest], seen), do: before(acc, if(at in seen, do: rest, else: for(%{from: f, to: ^at} <- acc.links, do: f) ++ rest), MapSet.put(seen, at))

  # what write takes its places from: a range for each list, or a list of them
  defp ranges_type(false), do: {:tuple, [{32, false}, {32, false}]}
  defp ranges_type(true), do: {:tuple, [ranges_type(false), {1, false}, {1, false}]}

  # {the value, i, some, last}: EHLS.FiniteList
  defp times_type(t), do: {:tuple, [spec!(t), {33, false}, {1, false}, {1, false}]}

  # {which, size, x, p, some_x, some_p, row, place, first, last}: EHLS.FiniteList
  defp rows_type(ta, tb, tsize, bits) do
    bit = {1, false}
    {:tuple, [bit] ++ if(tsize, do: [spec!(tsize)], else: []) ++ [ta, tb, bit, bit, bit, {bits, false}, bit, bit]}
  end

  # (one stream forked into both: its list waits for the value, which comes only when that list has gone)
  defp not_from_its_list!(acc, out_v, out_e, ctx) do
    side = carried(acc, out_v)
    of_list? = fn {_, stage} -> stage[:block] in ["hw__again", "hw__write"] or (Map.has_key?(stage, :init) and String.contains?("#{stage[:name]}", "__list")) end

    if Enum.any?(apart(acc, out_v, out_e), fn {at, _} = s -> at in side and of_list?.(s) end),
      do: raise(ArgumentError, "definstance #{ctx.name}: a value is computed from the list it goes with, which cannot wait for it: compute it in the function of the list (Enum.reduce first)")
  end

  # what `out` gives into input `port` of stage `at`, which takes `type`: an argument becomes a CPU input
  defp feed(acc, {:arg, v}, at, port, type, _what, ctx) do
    stage = Enum.at(acc.stages, at)
    EHLS.Error.at(stage[:line], fn -> taken!(ctx.name, v, type, "#{stage[:name]}", ctx.specs, ctx.caller) end)
    %{acc | inputs: acc.inputs ++ [%{name: v, type: ctx.specs.args[v] || type, to: at, port: port}]}
  end

  defp feed(acc, {from, out, _rate}, at, port, type, what, ctx) do
    # from an instance called here, or events whose type is the topic's: what the next function takes, for
    # gen_manifest.py to check
    producer = Enum.at(acc.stages, stage_at(from))
    consumer = Enum.at(acc.stages, at)
    EHLS.Error.at(consumer[:line], fn -> EHLS.Pipeline.check_stream_hold_type!(consumer.name, out) end)

    # (a sink gives nothing: what follows it, or takes it as an argument, has no stream)
    with %{block: block} <- producer,
         {:sink, _, _} <- Map.merge(EHLS.Blocks.table(ctx.packages), @own_blocks)[String.to_atom(block)] do
      EHLS.Error.at(consumer[:line], fn ->
        raise ArgumentError, "definstance #{ctx.name}: #{producer.name} is a sink: it gives no stream to #{what}"
      end)
    end

    acc =
      if out == nil and (Map.has_key?(producer, :call) or producer[:block] in ["subscribe", "hw__changes"]) and type not in [nil, :any],
        do: %{acc | stages: List.update_at(acc.stages, stage_at(from), &Map.merge(&1, with_shapes(%{gives_to: type_name(type)}, :gives_to_shapes, type)))},
        else: acc

    unless type in [:any, nil] or out == nil or EHLS.Pipeline.widens?(out, type) do
      # (an argument that goes to several is a fork of it)
      if v = producer[:of], do: taken!(ctx.name, v, type, what |> String.split("'s ") |> hd(), ctx.specs, ctx.caller)

      raise ArgumentError,
            "definstance #{ctx.name}: #{producer.name} gives #{type_text(out)} and #{what} is #{type_text(type)}, which would change the value: write what you mean as a function, map(&f/1)"
    end

    link = with_shapes(%{from: stage_at(from), to: at, port: port, kind: :stream, type: type_name(out)}, :shapes, out)
    link = if is_tuple(from), do: Map.put(link, :from_port, elem(from, 1)), else: link
    %{acc | links: acc.links ++ [link]}
  end

  defp unpipe_all({:|>, _, [lhs, rhs]}), do: unpipe_all(lhs) ++ [rhs]
  defp unpipe_all(e), do: [e]

  # One pipe of an instance as its stages: stream functions expanded, functions placed with levels and
  # windows made kernels (defined here), each stage's types checked. `extra`: the compiler's own blocks
  # (the join), %{blocks, types}.
  defp segment(chain, input?, caller, hls_fns, packages, extra, incoming \\ nil) do
    attr = fn k -> Module.get_attribute(caller.module, k) end
    windows = attr.(:hw_windows) || %{}
    chain = EHLS.Pipeline.expand(chain, attr.(:hw_stream_fns) || %{})
    {chain, filtered} = EHLS.Pipeline.filters(chain, attr.(:hw_fns) || %{}, &spec_ast/1)
    filter_kernels = for {gname, head, body} <- filtered, gname not in hls_fns, do: define(head, body, caller)
    hls_fns = hls_fns ++ Enum.map(filtered, &elem(&1, 0))

    {chain, at_levels} =
      EHLS.Level.place(chain, attr.(:hw_fns) || %{}, attr.(:hw_levels) || %{}, inspect(caller.module), &spec_ast/1, %{},
                       attr.(:hw_kernel_levels) || %{})

    level_kernels = for {gname, head, body} <- at_levels, gname not in hls_fns, do: define(head, body, caller)
    placed = Enum.map(at_levels, &elem(&1, 0))
    blocks = Map.merge(EHLS.Blocks.table(packages), (extra && extra.blocks) || %{})

    hold_type =
      Enum.find_value(unpipe_all(chain), fn
        {:hw__stream_hold, meta, [_]} -> meta[:ehls_in]
        _ -> nil
      end)

    blocks = if hold_type, do: Map.put(blocks, :hw__stream_hold, @own_blocks.hw__stream_hold), else: blocks
    # the rates of the kernels just defined too; a join keeps its first input's
    rates = Map.merge(attr.(:hw_rates) || %{}, if(extra, do: %{hw__zip: {1, 1}}, else: %{}))
    rate = EHLS.Pipeline.rate(chain, rates, windows, blocks)
    {fused, generated, gen_names} = EHLS.Pipeline.fuse(chain, windows)
    wk = window_kernels(generated, caller)
    steps = for {gname, {n, k}} <- EHLS.Pipeline.windows(chain, windows), into: Module.get_attribute(caller.module, :hw_window_steps) || %{}, do: {gname, {1, k, k - n}}
    Module.put_attribute(caller.module, :hw_window_steps, steps)
    # a generated window kernel is a stage as it is, its state belongs to the window
    states = Map.drop(attr.(:hw_states) || %{}, gen_names)
    stages = EHLS.Pipeline.stages(fused, caller.module, hls_fns ++ placed ++ gen_names, states, blocks, input?)
    for st <- stages, st[:state_name], do: EHLS.Error.at(st.line, fn -> named_state!(st.state_name, states[st.name]) end)
    block_types = Map.merge(EHLS.Blocks.types(packages), (extra && extra.types) || %{})
    block_types = if hold_type, do: Map.put(block_types, :hw__stream_hold, {hold_type, nil}), else: block_types
    types = EHLS.Pipeline.types!(stages, attr.(:hw_types) || %{}, block_types, incoming)
    # a block giving what comes in (latest): its values' widths, as a fork's; a source of a package written in
    # elixir-hls (a FIFO of the circuit's events, as to_stream's): its fields
    circuit_gateware = EHLS.Blocks.circuit_gateware(packages)
    stages =
      for {st, {_, out}} <- Enum.zip(stages, types) do
        if st[:block] == "hw__event_stream" or st[:gateware] in circuit_gateware or
             (Map.has_key?(st, :block) and match?({_, :same}, block_types[st.name]) and out not in [nil, :any]),
          do: Map.put(st, :fields, fields(out)),
          else: st
      end

    %{chain: chain, stages: stages, types: types, rate: rate, defs: filter_kernels ++ level_kernels ++ wk,
      names: Enum.map(filtered, &elem(&1, 0)) ++ placed ++ gen_names, blocks: blocks}
  end

  # an agent with a name is read by the CPU while it runs, in 32-bit words
  defp named_state!(state, spec) do
    for {w, s} <- flat(spec), w > 32 do
      raise ArgumentError, "the agent #{state} holds a value of #{spec_name({w, s})}: the CPU reads a state in 32-bit words, so an agent with a name holds values up to 32 bits"
    end
  end

  defp type_text(t), do: EHLS.Pipeline.type_text(t)

  # [[bits, signed]] of a type's values, in order
  defp fields(spec), do: for({w, s} <- flat(spec), do: [w, s])

  # what a flat_map that calls it must know (EHLS.Calls.info!/3)
  defp instance_info(module, name, info) do
    info = Map.put(info, :called_as_function, EHLS.ListArgs.one?(module, name))
    Module.put_attribute(module, :hw_instance_info, Map.put(Module.get_attribute(module, :hw_instance_info) || %{}, name, info))
  end

  # the memories an instance had by its arguments are not its any more once it stopped (EHLS.MemoryArgs)
  defp let_go(name, caller) do
    with %{^name => %{slots: slots}} <- Module.get_attribute(caller.module, :hw_memory_info) do
      quote(do: EHLS.Memory.__let_go__(unquote(for {_, slot, more} <- slots, n <- [slot | more], do: n)))
    else
      _ -> nil
    end
  end

  defp stream_instance(name, args, opts, chain, caller) do
    module = inspect(caller.module)
    hls_fns = Module.get_attribute(caller.module, :hw_circuits) || []

    if name in (Module.get_attribute(caller.module, :hw_all_fns) || []),
      do: raise(ArgumentError, "definstance #{name}: a function of this module has that name; the name tells a circuit from a function")

    packages = Module.get_attribute(caller.module, :hw_packages) || []
    streams = for {v, _, c} <- args, is_atom(v) and is_atom(c), into: MapSet.new(), do: v
    if :out in streams, do: raise(ArgumentError, "definstance #{name}: an argument cannot be called out, the name of the result")

    for a <- args, not match?({v, _, c} when is_atom(v) and is_atom(c), a),
        do: raise(ArgumentError, "definstance #{name}: an argument is a name")

    # every join explicit, zip_with(a, b, &f/2), its operands pipes or arguments (EHLS.Join)
    body =
      case chain do
        {:__block__, m, stmts} ->
          # a name bound to a stream is a stream too, where it is used
          named = for {:=, _, [{v, _, c}, _]} <- stmts, is_atom(v) and is_atom(c), into: streams, do: v

          normalized =
            for st <- stmts do
              case st do
                {:=, sm, [v, e]} -> {:=, sm, [v, EHLS.Join.normalize(e, named)]}
                e -> EHLS.Join.normalize(e, named)
              end
            end

          {:__block__, m, normalized}

        _ ->
          EHLS.Join.normalize(chain, streams)
      end

    # how often each name is used (a bound one used twice is a fork)
    uses =
      body
      |> Macro.prewalk(%{}, fn
        {:=, _, [{_, _, c}, e]}, acc when is_atom(c) -> {{:__ehls_bound__, [], [e]}, acc}
        # &v/1: a function's name, not the stream's
        {:&, _, [{:/, _, [{_, _, c}, arity]}]}, acc when is_atom(c) and is_integer(arity) -> {arity, acc}
        # (the names in a flat_map's clauses are values)
        {:hw__calls, _, [steps, _]}, acc -> {{:__ehls_bound__, [], [steps]}, acc}
        {v, _, c} = n, acc when is_atom(v) and is_atom(c) -> {n, Map.update(acc, v, 1, &(&1 + 1))}
        n, acc -> {n, acc}
      end)
      |> elem(1)

    specs = end_specs(name, caller)
    ctx = %{name: name, caller: caller, packages: packages, streams: streams, uses: uses, specs: specs}
    g = build(body, ctx, %{stages: [], links: [], inputs: [], defs: [], hls_fns: hls_fns, sources: [], out: nil, env: %{}, forks: %{}, doubts: []})

    # (an output nothing takes would stop the circuit at the second element)
    for {v, {_, taken}} <- g.forks, taken != Map.fetch!(uses, v),
      do: raise(ArgumentError, "definstance #{name}: #{v} is used #{taken} times and was counted #{Map.fetch!(uses, v)} times: an error of elixir-hls")

    {out_at, out_port, out_type, rate} =
      case g.out do
        {:arg, v} -> raise ArgumentError, "definstance #{name}: nothing happens to #{v}"
        {{at, port}, type, rate} -> {at, port, type, rate}
        {at, type, rate} -> {at, nil, type, rate}
      end

    last = Enum.at(g.stages, out_at)

    if out_type == nil and last[:block] in ["subscribe", "hw__changes"],
      do: raise(ArgumentError, "definstance #{name}: it ends in #{last.name}, whose type is known only when the circuits are put together: a function after it")

    with %{call: call} <- last,
         mod = call |> String.replace_suffix(".#{last.name}", "") |> List.wrap() |> Module.concat(),
         true <- mod != caller.module,
         why = EHLS.Pipeline.not_there(mod, "instance #{last.name}"),
         # (of a module with use EHLS it may be an instance)
         false <- function_exported?(mod, :__ehls_sources__, 0),
         do: raise(ArgumentError, "definstance #{name}: #{call}() is no stage: #{why}")

    if Map.has_key?(last, :call),
      do: raise(ArgumentError, "definstance #{name}: it ends in #{Enum.at(g.stages, out_at).name}, an instance: its output is that instance's; end in a function after it, or read it from that instance")

    waits!(g, ctx)

    blocks = Map.merge(EHLS.Blocks.table(packages), @own_blocks)
    output? = EHLS.Pipeline.output?(Enum.slice(g.stages, 0..out_at), blocks)
    out_type = out_type!(name, out_type, output?, EHLS.FiniteList.output?(caller.module, name), specs)

    instance_info(caller.module, name, %{
      inputs: for({v, _, _} <- args, i = Enum.find(g.inputs, &(&1.name == v)), do: {v, i.type}),
      output: out_type,
      gives: gives(g, out_at, ctx),
      lists: Enum.any?(g.inputs, &EHLS.FiniteList.input?(caller.module, name, &1.name)),
      gives_lists: EHLS.FiniteList.output?(caller.module, name)
    })

    names = Enum.map(g.inputs, & &1.name)

    for n <- names -- Enum.uniq(names),
        do: raise(ArgumentError, "definstance #{name}: #{n} goes in twice: one stream used twice is a fork, not there yet")

    for {v, _, c} <- args, is_atom(c), v not in names,
        do: raise(ArgumentError, "definstance #{name}: nothing happens to #{v}")

    if output? and Enum.any?(g.stages, &(&1[:block] == "hw__stream_hold")),
      do: raise(ArgumentError, "definstance #{name}: a stream beside a stream conversion is unconnected; end it in a sink")

    # (a source of a package written in elixir-hls waits if it has ready: in endpoints/1)
    endpoint_ports = Module.get_attribute(caller.module, :hw_endpoint_ports) || %{}
    cannot_wait? = Enum.any?(g.sources, &(not EHLS.Blocks.waits?(packages, &1, endpoint_ports)))
    output = EHLS.Pipeline.options!(name, opts, output?, cannot_wait?)
    tables = Module.get_attribute(caller.module, :hw_block_tables) || %{}
    EHLS.Blocks.check_stages!(g.stages, packages, tables)
    stages = EHLS.Blocks.stage_tables(g.stages, packages, tables)
    links = g.links
    inputs = g.inputs
    level_kernels = g.defs
    window_kernels = []
    key = String.to_atom("#{module}.#{name}")

    if dir = EHLS.out_dir(caller.module) do
      File.mkdir_p!(dir)
      pipe = %{module: module, name: name, pipeline: kernel_name(module, name), stages: Enum.map(stages, &Map.drop(&1, [:line, :name, :of, :declared_in, :declared_out])),
              links: links, inputs: Enum.map(inputs, &Map.merge(&1, if(EHLS.FiniteList.input?(caller.module, name, &1.name), do: %{type: type_name(&1.type), lists: true}, else: with_shapes(%{type: type_name(&1.type)}, :shapes, &1.type)))), output: output, output_from: out_at, output_port: out_port,
              output_type: output && type_name(out_type)}
      pipe = with_shapes(pipe, :output_shapes, output && out_type)
      # (EHLS.MemoryArgs: the names of its memories, and those the instances called have the same by)
      same = for {_, slot, more} <- get_in(Module.get_attribute(caller.module, :hw_memory_info) || %{}, [name, :slots]) || [], do: [slot | more]
      pipe = if same != [], do: Map.put(pipe, :same, same), else: pipe
      File.write!(Path.join(dir, "#{kernel_name(module, name)}.pipeline"), JSON.encode!(pipe))
    end

    # the hardware control, with a runtime backend (without one, calls that raise)
    control =
      if rt = EHLS.runtime() do
        pipe = quote(do: :hw_kernels.pipeline(unquote(key)))
        end_of = fn n -> quote(do: :hw_kernels.cpu_end(unquote(key), unquote(n))) end
        # one input: the calls as before; two (a join): f(a, b), f(a, b, opts), :send per input
        input = if length(inputs) == 1, do: hd(inputs).name
        ein = end_of.(input)
        eout = end_of.(:out)
        # the CPU ends it has in the build: an input or output wired to another instance has none
        to_cancel = quote(do: :hw_kernels.cpu_ends(unquote(key)))
        {num, den} = rate || {0, 0}
        in_type = if inputs != [], do: hd(inputs).type
        out_size = packed_size(out_type)
        # (escaped: a tuple of 3 or more values is no AST, as the CPU instances' layouts)
        out_layout = Macro.escape(layout(out_type))
        # (in the order of the instance's arguments, whatever that of its streams)
        many = if length(inputs) > 1, do: Enum.sort_by(inputs, fn i -> Enum.find_index(args, &(elem(&1, 0) == i.name)) end), else: []
        datas = Macro.generate_arguments(length(many), __MODULE__)

        # an input of lists (EHLS.FiniteList) takes a list of them, each a list or a binary: its length and its elements
        lists? = &EHLS.FiniteList.input?(caller.module, name, &1)
        # (how much comes out of lists is known to the caller only: out: n)
        {num, den} = if Enum.any?(inputs, &lists?.(&1.name)), do: {0, 0}, else: {num, den}

        # an output of lists: put together from its elements, {x, some, last}
        given_out = fn list? ->
          if EHLS.FiniteList.output?(caller.module, name) do
            {:tuple, [t, _, _]} = out_type
            back_lists(quote(do: EHLS.__lists_out__(unquote(rt), out, opts, unquote(list?), unquote(out_layout), unquote(packed_size(t)))), t)
          else
            back(quote(do: EHLS.__as__(unquote(rt), out, opts, unquote(list?), unquote(out_layout))), out_type)
          end
        end

        # an element's bytes at the CPU end: of a list, without `some` and `last`
        bytes = fn inp ->
          case inp.type do
            {:tuple, [t, _, _]} -> if(lists?.(inp.name), do: packed_size(t), else: packed_size(inp.type))
            t -> packed_size(t)
          end
        end

        in_size = if inputs == [], do: packed_size(nil), else: bytes.(hd(inputs))

        packed = fn data, inp ->
          l = Macro.escape(layout(inp.type))

          if lists?.(inp.name) do
            {:tuple, [t, _, _]} = inp.type
            data = if tagged_of(t), do: quote(do: :lists.map(fn one -> unquote(given(quote(do: one), t)) end, unquote(data))), else: data
            quote(do: EHLS.__packed_lists__(unquote(rt), unquote(data), unquote(Macro.escape(layout(t))), unquote(packed_size(t))))
          else
            quote(do: EHLS.__packed__(unquote(rt), unquote(given(data, inp.type)), unquote(l)))
          end
        end

        # lists as long as an argument's
        as_long = if EHLS.FiniteList.output?(caller.module, name), do: as_long(g, out_at, ctx)

        # how many come out of what goes in (gives_at): of lists goes in, and comes out, one after the other. Several arguments: as many elements of
        # each, which the call sees to
        steps = if output && (match?([_], inputs) or not Enum.any?(inputs, &lists?.(&1.name))), do: if(num != 0, do: gives_at(g, out_at, ctx) || [{num, den, 0}], else: gives_at(g, out_at, ctx))
        gives_lists? = EHLS.FiniteList.output?(caller.module, name)

        # how many to ask the output for: `out:`, or as many as there are of these, where that is known (data_of, bytes_of: an argument's data and
        # its elements' bytes)
        asked = fn data_of, bytes_of ->
          v = gives_lists? && EHLS.FiniteList.lists_of(caller.module, name)

          {v, n} =
            cond do
              is_map_key(data_of, v) -> {v, 1}
              # (one of each goes in, and one list comes out)
              gives_lists? and EHLS.ListArgs.one?(caller.module, name) -> {hd(inputs).name, 1}
              true -> {hd(inputs).name, steps && of_each(steps)}
            end

          if gives_lists? and n != nil,
            do: quote(do: EHLS.__out_lists__(opts, unquote(data_of[v]), unquote(bytes_of[v]), unquote(n))),
            else: quote(do: EHLS.__out_size__(opts, unquote(data_of[v]), unquote(bytes_of[v]), unquote(n)))
        end

        # one comes out of several: what is over at the end of a call goes on with the next (EHLS.__goes_on__/5)
        each_of? = as_long != nil or Enum.any?(inputs, &(&1.name in [EHLS.FiniteList.each(caller.module, name), EHLS.FiniteList.lists_of(caller.module, name)]))

        goes_on =
          if steps && of_each(steps) == nil && not each_of? do
            each = if gives_lists?, do: chunks_of(Enum.at(g.stages, out_at)) || :lists, else: 1
            Macro.escape({steps, each, gives_lists?})
          end

        # a value for each list of an argument, or lists as long as its lists: as many come out (EHLS.FiniteList)
        each = fn opts, data_of ->
          case EHLS.FiniteList.each(caller.module, name) do
            _ when as_long != nil ->
              datas = for v <- as_long, do: {data_of[v], bytes.(Enum.find(inputs, &(&1.name == v)))}
              quote(do: EHLS.__out_as_long__(unquote(opts), unquote(datas)))

            v when is_map_key(data_of, v) ->
              size = bytes.(Enum.find(inputs, &(&1.name == v)))
              quote(do: EHLS.__out_each__(unquote(opts), unquote(data_of[v]), unquote(size)))

            _ -> opts
          end
        end

        packed_in = if input, do: packed.(quote(do: data), hd(inputs))

        # `made`, a call that sends `datas` and asks for `n`: that many by itself, or what is over before and after it seen to
        call = fn inputs, datas, n, asked, made ->
          if goes_on do
            data = for {d, inp} <- Enum.zip(datas, inputs), do: {if(lists?.(inp.name), do: d, else: packed.(d, inp)), bytes.(inp)}
            quote(do: EHLS.__goes_on__(unquote(pipe), opts, unquote(goes_on), unquote(data), fn unquote(datas), unquote(n) -> unquote(made) end))
          else
            quote do
              unquote(n) = unquote(if output, do: asked.(), else: 0)
              unquote(made)
            end
          end
        end

        # what goes in without a call for what comes out: `made` sends `data`
        goes_in = fn inputs, inp, timeout, made ->
          if goes_on do
            at = Enum.find_index(inputs, &(&1.name == inp.name)) + 1
            quote(do: EHLS.__goes_in__(unquote(pipe), unquote(goes_on), unquote(at), unquote(length(inputs)), unquote(if(lists?.(inp.name), do: quote(do: data), else: packed.(quote(do: data), inp))), unquote(bytes.(inp)), unquote(timeout), fn data -> unquote(made) end))
          else
            made
          end
        end

        goes_in_one = fn inputs, inp ->
          {e, value, l} = {end_of.(inp.name), given_one(quote(do: value), inp.type), Macro.escape(layout(inp.type))}

          if goes_on do
            at = Enum.find_index(inputs, &(&1.name == inp.name)) + 1
            quote(do: EHLS.__goes_in_one__(unquote(rt), unquote(pipe), unquote(goes_on), unquote(at), unquote(length(inputs)), unquote(e), unquote(value), unquote(l), unquote(bytes.(inp))))
          else
            quote(do: EHLS.__push__(unquote(rt), unquote(pipe), unquote(e), unquote(value), unquote(l)))
          end
        end

        many_calls =
          if many == [] do
            []
          else
            ins =
              for {inp, d} <- Enum.zip(many, datas) do
                quote do
                  {unquote(end_of.(inp.name)), unquote(inp.name), unquote(packed.(d, inp)), unquote(bytes.(inp))}
                end
              end

            guard = Enum.reduce(datas, true, fn d, acc -> quote(do: unquote(acc) and (is_binary(unquote(d)) or is_list(unquote(d)))) end)
            first = hd(datas)
            data_of = Map.new(Enum.zip(Enum.map(many, & &1.name), datas))
            bytes_of = Map.new(many, &{&1.name, bytes.(&1)})

            pairs =
              for {a, b} <- EHLS.FiniteList.pairs(caller.module, name), is_map_key(data_of, a) and is_map_key(data_of, b),
                do: quote(do: EHLS.__as_many__(unquote(data_of[a]), unquote(bytes_of[a]), unquote(data_of[b]), unquote(bytes_of[b])))

            [quote do
               # the inputs together, as many elements each (a join takes one of each); the output as
               # f(data) gives it
               def unquote(name)(unquote_splicing(datas)) when unquote(guard), do: unquote(name)(unquote_splicing(datas), [])

               def unquote(name)(unquote_splicing(datas), opts) when unquote(guard) and is_list(opts) do
                 unquote_splicing(pairs)
                 opts = unquote(each.(quote(do: opts), data_of))

                 out =
                   unquote(
                     call.(many, datas, quote(do: n), fn -> asked.(data_of, bytes_of) end, quote do
                       EHLS.__all__(unquote(rt), unquote(pipe), [unquote_splicing(ins)], unquote(if output, do: eout, else: nil), unquote(name), n, unquote(out_size), opts, unquote(goes_on == nil and not Enum.any?(many, &lists?.(&1.name))))
                     end)
                   )

                 unquote(if output, do: given_out.(quote(do: is_list(unquote(first)))), else: quote(do: out))
               end
             end] ++
              for inp <- many do
                quote do
                  # {name, input, :sent}, once the DMA has read it
                  def unquote(name)(:send, unquote(inp.name), data) when is_binary(data) or is_list(data),
                    do: unquote(goes_in.(many, inp, nil, quote(do: EHLS.__send__(unquote(rt), unquote(pipe), unquote(end_of.(inp.name)), unquote(name), unquote(inp.name),
                                      unquote(packed.(quote(do: data), inp)), unquote(bytes.(inp))))))

                  unquote_splicing(
                    if lists?.(inp.name),
                      do: [],
                      else: [
                        quote do
                          def unquote(name)(:send, unquote(inp.name), value) when unquote(one_value(quote(do: value), inp.type)),
                            do: unquote(goes_in_one.(many, inp))
                        end
                      ]
                  )
                end
              end
          end

        quote do
          unquote_splicing(many_calls)

          def unquote(name)(:start) do
            unquote(if goes_on, do: quote(do: EHLS.__goes_anew__(unquote(pipe), :start)))
            unquote(rt).pipe_enable(unquote(pipe), true)
          end

          # what is in flight is cancelled; what the links and the buffer hold is dropped
          def unquote(name)(:stop) do
            for e <- unquote(to_cancel), do: unquote(rt).end_cancel(e)
            done = unquote(rt).pipe_enable(unquote(pipe), false)
            EHLS.__turn_over__(unquote(pipe))
            unquote(if goes_on, do: quote(do: EHLS.__goes_anew__(unquote(pipe), :stop)))
            unquote(let_go(name, caller))
            done
          end

          unquote_splicing(
            if input do
              [quote do
                 def unquote(name)(data) when is_binary(data) or is_list(data), do: unquote(name)(data, [])
               end]
            else
              []
            end
          )

          # the latest word that reached a hold(name) stage
          def unquote(name)(:value, hold) when is_atom(hold) do
            {base, types, zeros} = :hw_kernels.hold(unquote(key), hold)
            unquote(read_back(quote(do: EHLS.__state__(unquote(rt), base, types, zeros)), name, :value, quote(do: hold)))
          end

          # an agent's state, as Agent.get: only of an agent with a name (the circuit to read it is made for those)
          unquote(
            agent_gets(name, caller, fn n, zeros ->
              quote do
                {base, types} = :hw_kernels.state(unquote(key), unquote(n))
                EHLS.__state__(unquote(rt), base, types, unquote(zeros))
              end
            end)
          )

          unquote_splicing(
            cond do
              input && output ->
                [quote do
                   # a list in, a list out; a binary in, a binary out; `as:` says otherwise
                   def unquote(name)(data, opts) when (is_binary(data) or is_list(data)) and is_list(opts) do
                     opts = unquote(each.(quote(do: opts), %{input => quote(do: data)}))

                     out =
                       unquote(
                         call.(inputs, [quote(do: data)], quote(do: n), fn -> asked.(%{input => quote(do: data)}, %{input => in_size}) end, quote do
                           EHLS.__both__(unquote(rt), unquote(pipe), unquote(ein), unquote(eout), unquote(name), unquote(input), unquote(packed_in), unquote(in_size), n, unquote(out_size), opts)
                         end)
                       )

                     unquote(given_out.(quote(do: is_list(data))))
                   end
                 end]

              input ->
                [quote do
                   def unquote(name)(data, opts) when (is_binary(data) or is_list(data)) and is_list(opts),
                     do: EHLS.__in__(unquote(rt), unquote(pipe), unquote(ein), unquote(name), unquote(input), unquote(packed_in), unquote(in_size), opts)
                 end]

              true ->
                []
            end
          )

          unquote_splicing(
            if input do
              [quote do
                 def unquote(name)(:in, data) when is_binary(data) or is_list(data), do: unquote(name)(:in, data, [])
               end]
            else
              []
            end
          )

          unquote_splicing(
            if output do
              [quote do
                 def unquote(name)(:out, n) when is_integer(n), do: unquote(name)(:out, n, [])
               end]
            else
              []
            end
          )

          unquote_splicing(
            if input do
              [quote do
                 def unquote(name)(:in, data, opts) when (is_binary(data) or is_list(data)) and is_list(opts),
                   do: unquote(goes_in.(inputs, hd(inputs), quote(do: EHLS.CpuInstance.opt(opts, :timeout, 5000)), quote(do: EHLS.__in__(unquote(rt), unquote(pipe), unquote(ein), unquote(name), unquote(input), unquote(packed_in), unquote(in_size), opts))))

                 # {name, input, :sent}, once the DMA has read it
                 def unquote(name)(:send, unquote(input), data) when is_binary(data) or is_list(data),
                   do: unquote(goes_in.(inputs, hd(inputs), nil, quote(do: EHLS.__send__(unquote(rt), unquote(pipe), unquote(ein), unquote(name), unquote(input), unquote(packed_in), unquote(in_size)))))

                 unquote_splicing(
                   if lists?.(input),
                     do: [],
                     else: [
                       quote do
                         # one element, without DMA: :ok once it is in the input's FIFO, {:error, :full} without room
                         def unquote(name)(:send, unquote(input), value) when unquote(one_value(quote(do: value), in_type)),
                           do: unquote(goes_in_one.(inputs, hd(inputs)))
                       end
                     ]
                 )
               end]
            else
              []
            end
          )

          unquote_splicing(
            if output do
              [quote do
                 # a binary, or a list with `as: :list`
                 def unquote(name)(:out, n, opts) when is_integer(n) and is_list(opts) do
                   out = EHLS.__out__(unquote(rt), unquote(pipe), unquote(eout), unquote(name), n, unquote(out_size), opts)
                   unquote(given_out.(false))
                 end

                 # {name, :out, binary}, once n elements have arrived
                 def unquote(name)(:request, :out, n) when is_integer(n),
                   do: unquote(if EHLS.FiniteList.output?(caller.module, name), do: no_request(name), else: quote(do: EHLS.__request__(unquote(rt), unquote(pipe), unquote(eout), unquote(name), n, unquote(out_size))))
               end]
            else
              []
            end
          )
        end
      else
        # without a runtime backend (on a computer) the calls exist, so that a module calling its
        # instance compiles anywhere, and they say where the instance runs
        no_hw = "#{inspect(caller.module)}.#{name}: an instance runs on a board, with a runtime backend (EHLS_RUNTIME); on this computer, check it with mix ehls.sim"

        for n <- Enum.uniq([1, 2, 3, length(inputs), length(inputs) + 1]) do
          quote do
            def unquote(name)(unquote_splicing(Macro.generate_arguments(n, __MODULE__))), do: raise(ArgumentError, unquote(no_hw))
          end
        end
        |> then(&{:__block__, [], &1})
      end

    quote do
      unquote_splicing(level_kernels)
      unquote_splicing(window_kernels)
      unquote(control)
    end
  end


  # the module's types with atoms, at an instance's ends on the CPU (EHLS.Tagged)
  defp tagged, do: Process.get(:ehls_tagged, %{})
  defp tagged_of(spec), do: EHLS.Tagged.of(spec, tagged())
  defp given(x, spec), do: EHLS.Tagged.given(x, spec, tagged())
  defp given_one(x, spec), do: EHLS.Tagged.given_one(x, spec, tagged())
  defp back(x, spec), do: EHLS.Tagged.back(x, spec, tagged())
  # of lists of them (given back in binaries, as they are)
  defp back_lists(x, t), do: if(tagged_of(t), do: quote(do: :lists.map(fn one -> unquote(back(quote(do: one), t)) end, unquote(x))), else: x)
  defp back_one(x, spec), do: EHLS.Tagged.back_one(x, spec, tagged())

  defp read_back(x, name, what, n), do: EHLS.Tagged.read_back(x, Process.get(:ehls_tagged_reads, %{})[name], what, n)

  defp one_value(x, spec) do
    one = quote(do: is_integer(unquote(x)) or is_tuple(unquote(x)))
    if tagged_of(spec), do: quote(do: unquote(one) or is_atom(unquote(x))), else: one
  end

  # beside a type as the circuits have it, how the parts with atoms are written: what an instance of another module takes and gives must be of the
  # same (gen_manifest.py)
  defp with_shapes(map, key, spec), do: with(shapes when shapes != nil <- EHLS.Tagged.shapes(spec, tagged()), do: Map.put(map, key, shapes), else: (_ -> map))

  # the types with atoms of the instances' arguments, and of what they give
  defp target_types(targets, infos, module) do
    types = fn mod -> if mod == module, do: tagged(), else: EHLS.Tagged.types_of(mod) end
    for {{mod, _} = t, i} <- Enum.zip(targets, infos), into: %{}, do: {t, for({_, spec} <- i.inputs, do: EHLS.Tagged.known_of(spec, types.(mod)))}
  end

  # What the instances called in flat_map give: with atoms, all of them one type, which this module has too.
  defp output_of!(targets, infos, unread, module, name) do
    given =
      for {{mod, f}, i} <- Enum.zip(targets, infos) do
        theirs = if mod == module, do: tagged(), else: EHLS.Tagged.types_of(mod)
        {"#{inspect(mod)}.#{f}", EHLS.Tagged.here(i.output, theirs, tagged()), EHLS.Tagged.shapes(i.output, theirs), EHLS.Tagged.written(i.output, theirs) || type_text(i.output)}
      end

    for {f, _, shapes, text} <- given, {g, _, other, other_text} <- given, shapes != other,
      do: raise(ArgumentError, "definstance #{name}: #{f} gives #{text} and #{g} gives #{other_text}: the instances called in flat_map give one type")

    for {f, spec, shapes, text} <- given, shapes != EHLS.Tagged.shapes(spec, tagged()),
      do: raise(ArgumentError, "definstance #{name}: #{f} gives #{text}: a function with that type in its @spec, placed after flat_map, says it in this module too")

    types = for {_, spec, _, _} <- given, do: spec

    # (what nobody looks at, how many were written, may be cut: into 32 bits it is not)
    case for({t, spec} <- Enum.zip(targets, types), t not in unread, do: spec) do
      [] -> EHLS.Calls.output!(types, name)
      read -> with({w, _} when is_integer(w) and w >= 32 <- EHLS.Calls.output!(read, name), do: EHLS.Calls.output!(read, name), else: (_ -> EHLS.Calls.output!(types, name)))
    end
  end

  defp stream_head?({:"::", _, [{_, _, params}, _]}) when is_list(params),
    do: Enum.any?(params, &match?({:"::", _, [_, {:stream, _, _}]}, &1))

  defp stream_head?({:when, _, [h, _]}), do: stream_head?(h)
  defp stream_head?(_), do: false

  # A function of a stream: a chain of stages with a name. In an instance its stages are expanded in place
  # (EHLS.Pipeline.expand/2); the CPU runs the function as it is written.
  defp stream_fn({:"::", _, [{name, _, [{:"::", _, [{x, _, ctx}, {:stream, _, [in_type]}]} | level_args]}, {:stream, _, [out_type]}]}, body, caller)
       when is_atom(x) and is_atom(ctx) do
    # levels after the stream: plain arguments with a type, given where the function is placed
    level_args =
      for a <- level_args do
        case a do
          {:"::", _, [{k, _, kc}, t]} when is_atom(k) and is_atom(kc) ->
            spec = spec!(t)
            unless match?({w, _} when is_integer(w) and w <= 32, spec),
              do: raise(ArgumentError, "#{name}: a level argument #{k} is one value up to 32 bits")
            {k, spec}

          _ ->
            raise ArgumentError, "#{name}: after the stream come levels, arguments with a type (k :: u9)"
        end
      end

    in_spec = spec!(in_type)
    out_spec = spec!(out_type)
    packages = Module.get_attribute(caller.module, :hw_packages) || []
    blocks = EHLS.Blocks.table(packages)
    windows = Module.get_attribute(caller.module, :hw_windows) || %{}
    known = Module.get_attribute(caller.module, :hw_stream_fns) || %{}
    chain = body |> EHLS.Pipeline.normalize() |> EHLS.Pipeline.stream_body!(name, x) |> EHLS.Pipeline.expand(known)
    {chain, filtered} = EHLS.Pipeline.filters(chain, Module.get_attribute(caller.module, :hw_fns) || %{}, &spec_ast/1)
    known_fns = Module.get_attribute(caller.module, :hw_circuits) || []
    filter_kernels = for {gname, head, kbody} <- filtered, gname not in known_fns, do: define(head, kbody, caller)
    EHLS.Pipeline.no_blocks!(chain, name, blocks, Module.get_attribute(caller.module, :hw_all_fns) || [], windows)
    hls_fns = Module.get_attribute(caller.module, :hw_circuits) || []

    # functions of several arguments, placed with integers, levels or the level arguments (EHLS.Level.place)
    {placed_chain, at_levels} =
      EHLS.Level.place(chain, Module.get_attribute(caller.module, :hw_fns) || %{}, Module.get_attribute(caller.module, :hw_levels) || %{},
                       inspect(caller.module), &spec_ast/1, Map.new(level_args),
                       Module.get_attribute(caller.module, :hw_kernel_levels) || %{})

    level_kernels = for {gname, head, kbody} <- at_levels, gname not in hls_fns, do: define(head, kbody, caller)
    hls_fns = hls_fns ++ Enum.map(at_levels, &elem(&1, 0))
    {fused, generated, gen_names} = EHLS.Pipeline.fuse(placed_chain, windows)
    window_kernels = window_kernels(generated, caller)
    states = Map.drop(Module.get_attribute(caller.module, :hw_states) || %{}, gen_names)
    stages = EHLS.Pipeline.stages(fused, caller.module, hls_fns ++ gen_names, states, blocks, true)
    types = EHLS.Pipeline.types!(stages, Module.get_attribute(caller.module, :hw_types) || %{}, EHLS.Blocks.types(packages))
    EHLS.Pipeline.check_ends!(name, in_spec, out_spec, types)

    Module.put_attribute(caller.module, :hw_stream_fns,
      Map.put(known, name, %{chain: chain, in: in_spec, out: out_spec, levels: Enum.map(level_args, &elem(&1, 0))}))

    for %{wires: wires} when wires != nil <- stages, w <- wires, not Map.has_key?(w, :var) and not Map.has_key?(w, :const) do
      raise ArgumentError,
            "#{name}: a stream function takes its levels as arguments (k :: u9), given where it is placed (#{name}(samples, k_hw(:value)))"
    end

    {:__block__, [], filter_kernels ++ level_kernels ++ window_kernels}
  end

  # the kernels `window(n) |> every(k) |> map(&f/1)` become; two uses share the definition
  defp window_kernels(generated, caller) do
    for {{:"::", _, [{gname, _, _}, _]} = gen_head, gen_body} <- generated,
        gname not in (Module.get_attribute(caller.module, :hw_circuits) || []) do
      define(gen_head, gen_body, caller)
    end
  end

  # a function made here whose values Elixir does not cut: one its type does not hold is found in the simulation
  defp define_uncut(head, body, caller) do
    cpu = Process.put(:ehls_cpu_values, :written)

    try do
      define_word(head, body, caller)
    after
      Process.put(:ehls_cpu_values, cpu)
    end
  end

  defp define(head, body, caller) do
    written = Module.get_attribute(caller.module, :hw_written) || %{}
    name = head_name(head)
    cpu = Process.put(:ehls_cpu_values, cpu_values(name, body, written))

    try do
      EHLS.Error.compile(caller.file, caller.line, fn ->
        quoted = if stream_head?(head), do: stream_fn(head, body, caller), else: define_word(head, body, caller)
        if is_map_key(written, name), do: as_written(quoted, name, hd(head_arities(head)), written[name], caller.module), else: quoted
      end)
    after
      Process.put(:ehls_cpu_values, cpu)
    end
  end

  # What the CPU's function does with the values of the types (cut/2, cut_state/2). A function that is written
  # (EHLS.Definition), and a kernel EHLS makes that calls one, f__m_hist: nothing, so that a value that leaves its type
  # is a mismatch in the simulation. A chunk's kernel, f_c32_s4: its state is the compiler's own, and cut. Any other
  # kernel EHLS makes: cut to them, as the circuit does.
  defp cpu_values(name, body, written) do
    text = Atom.to_string(name)
    of = fn f -> text == Atom.to_string(f) or String.starts_with?(text, "#{f}__") end
    chunk? = Enum.any?(written, fn {f, _} -> text =~ ~r/^#{Regex.escape(Atom.to_string(f))}_c\d+_s\d+(__|$)/ end)

    cond do
      written == %{} -> :cut
      chunk? -> :cut_state
      Enum.any?(written, fn {f, _} -> of.(f) end) or called(body, written) != [] -> :written
      true -> :cut
    end
  end

  defp cut(ast, spec), do: if(Process.get(:ehls_cpu_values, :cut) == :cut, do: wrap_code(ast, spec), else: ast)
  defp cut_state(ast, spec), do: if(Process.get(:ehls_cpu_values, :cut) == :written, do: ast, else: wrap_code(ast, spec))

  # {output, next state}
  defp cut_step(ast, out_spec, state_spec) do
    case Process.get(:ehls_cpu_values, :cut) do
      :cut ->
        wrap_code(ast, {:tuple, [out_spec, state_spec]})

      :written ->
        ast

      :cut_state ->
        {y, s} = {Macro.unique_var(:hw_y, __MODULE__), Macro.unique_var(:hw_s, __MODULE__)}
        quote do
          {unquote(y), unquote(s)} = unquote(ast)
          {unquote(y), unquote(wrap_code(s, state_spec))}
        end
    end
  end

  # What define makes of a function that is written: all but the function. One of another module, brought in, is called there
  defp as_written(quoted, name, arity, module, here) do
    quoted =
      Macro.prewalk(quoted, fn
        {:def, _, [{:when, _, [{^name, _, _}, _]} | _]} -> nil
        {:def, _, [{^name, _, _} | _]} -> nil
        n -> n
      end)

    # (f__t is this module's own: EHLS.Tagged)
    if module == here do
      quoted
    else
      vars = Macro.generate_arguments(arity, __MODULE__)
      quote do
        unquote(quoted)
        @doc false
        def unquote(name)(unquote_splicing(vars)), do: unquote(module).unquote(name)(unquote_splicing(vars))
      end
    end
  end

  # the state from zeros, of a function on the CPU
  defp zero_name(f), do: :"__hw_zero_#{f}__"

  defp define_word(head, body, caller) do
    EHLS.Error.compile(caller.file, caller.line, fn ->
      case parse_head(head) do
        {name, [{wvar, {:tuple, _, [etype, n]}, nil}], ret_type} ->
          window_fn(name, wvar, etype, n, ret_type, body, caller)

        {name, params, ret_type} ->
          # several arguments: only for calling from other functions
          if Enum.all?(params, &plain_arg?/1) and length(params) > 1,
            do: helper(name, params, ret_type, body, caller),
            else: kernel(head, body, caller)
      end
    end)
  end

  defp wider_than_port?({:tuple, specs}), do: Enum.any?(specs, &wider_than_port?/1)
  defp wider_than_port?({:list, _, spec}), do: wider_than_port?(spec)
  defp wider_than_port?({w, _}) when is_integer(w), do: w > @port
  defp wider_than_port?(_), do: false

  # after the first argument: a level (a plain type, or a generated kernel's hw__level), not a state or a memory
  defp level_arg?({:hw__level, _, [_]}), do: true
  defp level_arg?({t, _, [_, _]}) when t in [:memory, :tuple], do: false
  defp level_arg?({:state, _, _}), do: false
  defp level_arg?(_), do: true

  defp params({:"::", _, [{_, _, ps}, _]}), do: ps
  defp params({:when, _, [h, _]}), do: params(h)

  # what each argument after the first is, in order
  defp rest_order(ps) do
    for p <- tl(ps) do
      t =
        case p do
          {:\\, _, [{:"::", _, [_, t]}, _]} -> t
          {:"::", _, [_, t]} -> t
        end

      if level_arg?(t), do: :level, else: :other
    end
  end

  # an argument with a type and nothing else: not a state, a param or a memory
  defp plain_arg?({_var, {:memory, _, [_, _]}, nil}), do: false
  defp plain_arg?({_var, {:state, _, _}, nil}), do: false
  defp plain_arg?({_var, _type, nil}), do: true
  defp plain_arg?(_), do: false

  # A function of several arguments: a kernel takes one element, so this one is only for
  # calling from other functions, its body inside the caller's (EHLS.Inline).
  defp helper(name, params, ret_type, body, caller) do
    ret = ret_spec!(ret_type)
    if match?({:list, _, _}, ret), do: raise(ArgumentError, "#{name}: a list as the output ({[y], s} / {[], s}) goes with a state")
    specs = for {var, type, nil} <- params, do: {var, spec!(type)}
    params = for {{v, _, _}, s} <- specs, do: {v, s}
    hw = inlined(body, name, caller)
    register_fn(caller, name, params, ret, hw)
    write_call(caller, name, params, ret, hw, body: body)
  end

  # the body as the circuit sees it: the calls of other functions replaced
  defp inlined(body, name, caller) do
    fns = Module.get_attribute(caller.module, :hw_fns) || %{}
    others = (Module.get_attribute(caller.module, :hw_all_fns) || []) -- Map.keys(fns)
    body |> EHLS.Syntax.lower() |> EHLS.Inline.calls(name, fns, others)
  end

  defp register_fn(caller, name, params, ret, body) do
    fns = Module.get_attribute(caller.module, :hw_fns) || %{}
    Module.put_attribute(caller.module, :hw_fns, Map.put(fns, name, EHLS.Inline.describe(params, ret, body)))
  end

  defp port_spec({:memory, _, [e, _]}), do: spec!(e)
  defp port_spec({:hw__level, _, [t]}), do: spec!(t)
  defp port_spec({:state, _, [t]}), do: spec!(t)
  defp port_spec(t), do: spec!(t)

  # an instance's options with the module's attributes read (initial: @k), as Elixir reads them
  defp attr_values(opts, module) do
    Macro.prewalk(opts, fn
      {:@, _, [{a, _, c}]} when is_atom(a) and is_atom(c) -> Macro.escape(Module.get_attribute(module, a))
      n -> n
    end)
  end

  # the attributes read as values (@n), not as tables
  defp attrs_of(body) do
    body
    |> Macro.prewalk([], fn
      # a table's name is a table; its index is read on
      {:hw__at, m, [{:@, _, [{_, _, _}]}, i]}, acc -> {{:hw__at, m, [:hw__table, i]}, acc}
      {:@, _, [{a, _, c}]} = n, acc when is_atom(a) and is_atom(c) -> {n, [a | acc]}
      n, acc -> {n, acc}
    end)
    |> elem(1)
    |> Enum.uniq()
    |> Enum.reverse()
  end

  defp tables_of(body) do
    body
    |> Macro.prewalk([], fn
      {:hw__at, _, [{:@, _, [{t, _, _}]}, _]} = n, acc -> {n, [t | acc]}
      n, acc -> {n, acc}
    end)
    |> elem(1)
    |> Enum.uniq()
    |> Enum.reverse()
  end

  # A function of a chunk, `@spec f(tuple(t, n)) :: r`: a pure function of n stream elements, the oldest first
  # (`elem(w, i)`), as chunk_every gives them, or of one element that is such a tuple, where another function calls it;
  # not a kernel by itself: a pipeline turns
  # `chunk_every(n, k, :discard) |> map(&f/1)` into one (EHLS.Pipeline). Here: the definition for the pipeline (@hw_windows), its
  # elem(w, i) as w[i].
  defp window_fn(name, {wv, _, _}, etype, n, ret_type, body, caller) do
    ret_spec = ret_spec!(ret_type)
    spec!(etype)
    unless is_integer(n) and n >= 1, do: raise(ArgumentError, "#{name}: tuple(type, n), n an integer")
    # and one that others may call, as helper's are
    params = [{wv, spec!({:tuple, [], [etype, n]})}]
    hw = inlined(body, name, caller)
    register_fn(caller, name, params, ret_spec, hw)
    write_call = write_call(caller, name, params, ret_spec, hw, body: body)

    body =
      Macro.prewalk(body, fn
        {:elem, _, [{^wv, _, _} = v, i]} ->
          {{:., [], [Access, :get]}, [], [v, i]}

        {{:., _, [Access, :get]}, _, [{^wv, _, _}, _]} ->
          raise ArgumentError, "#{name}: #{wv} is a tuple: elem(#{wv}, i)"

        {{:., _, [{:__aliases__, _, [:Enum]}, :at]}, _, [{^wv, _, _}, _]} ->
          raise ArgumentError, "#{name}: #{wv} is a tuple: elem(#{wv}, i)"

        other ->
          other
      end)

    windows = Module.get_attribute(caller.module, :hw_windows) || %{}

    Module.put_attribute(caller.module, :hw_windows,
      Map.put(windows, name, %{var: wv, etype: etype, n: n, ret: ret_type, body: body}))

    write_call
  end

  # what f(:get, n) reads of a stage's CPU state: a state holding tuples is read whole; the memory of the generated kernels' ring buffers (chunk_every) is not read
  defp state_part(st, %{layout: %{}}), do: st
  defp state_part(st, %{memories?: true}), do: quote(do: :erlang.element(1, unquote(st)))
  defp state_part(st, _), do: st

  # The CPU's function of a state holding tuples: the one written, its state as written (EHLS.TupleState). The values
  # are cut to their types: the element, the levels, the output, the next state's values, and each value put_elem
  # writes, to its tuple's element type. f(:zero), and __hw_init_f__(words) the state from the circuit's state words (the
  # tuples zeros), for the simulation.
  defp tuple_cpu(name, t, arg_spec, ret_spec, lvars, lwraps, tab_fun) do
    [{:"::", _, [var, _]}, {:"::", _, [pat, stype]} | _] = t.params
    var = case var, do: ({:\\, _, [v, _]} -> v; v -> v)
    elems = for {v, et, _} <- t.layout.mems, into: %{}, do: {v, spec!(et)}
    {cpu_body, _} = cpu_tables(t.body, tab_fun)

    # the tuple each name is a version of (put_elem, or another name for one), for the element type of a put_elem
    es = case cpu_body, do: ({:__block__, _, es} -> es; e -> [e])

    bases =
      Enum.reduce(es, Map.new(elems, fn {v, _} -> {v, v} end), fn
        {:=, _, [{v, _, c}, rhs]}, acc when is_atom(c) ->
          case base_of(rhs, acc), do: (nil -> acc; b -> Map.put(acc, v, b))

        _, acc ->
          acc
      end)

    cpu_body =
      Macro.prewalk(cpu_body, fn
        {:put_elem, m, [a, i, v]} = n ->
          case base_of(a, bases) do
            nil -> n
            b -> {:put_elem, m, [a, i, cut(v, Map.fetch!(elems, b))]}
          end

        n ->
          n
      end)

    guard = if match?({:tuple, _}, arg_spec), do: quote(do: is_tuple(unquote(var))), else: quote(do: is_integer(unquote(var)))
    state_spec = tuple_spec(stype, t.layout.shape)
    {zero, init_fn} = tuple_zero(t.layout, state_spec)

    quote do
      def unquote(name)(unquote(var), unquote(pat), unquote_splicing(lvars)) when unquote(guard) do
        unquote(var) = unquote(cut(var, arg_spec))
        unquote_splicing(lwraps)
        unquote(cut_step(cpu_body, ret_spec, state_spec))
      end

      def unquote(name)(:zero), do: unquote(zero)

      @doc false
      def unquote(zero_name(name))(), do: unquote(zero)

      @doc false
      def unquote(:"__hw_init_#{name}__")(words), do: unquote(init_fn).(words)

      @doc false
      # the memories of a state, [{name, tuple}]: what the circuit's memories hold (the tests read them)
      def unquote(:"__hw_mems_#{name}__")(st), do: unquote(mems_of(t.layout))
    end
  end

  # (a tuple of tuples: a memory for each value of an element, EHLS.TupleState.leaves/2)
  defp mems_of(%{shape: :whole, mems: [{v, et, _}]}), do: [mem_of(v, et, quote(do: st))] |> flat_mems()

  defp mems_of(%{shape: shape, mems: mems}) do
    types = for {v, et, _} <- mems, into: %{}, do: {v, et}
    for({{:mem, v, _}, i} <- Enum.with_index(shape, 1), do: mem_of(v, types[v], quote(do: :erlang.element(unquote(i), st)))) |> flat_mems()
  end

  defp mem_of(v, et, value) do
    names = for {m, _} <- EHLS.TupleState.leaves(v, et), do: m
    quote(do: EHLS.TupleState.columns(unquote(names), unquote(value)))
  end

  defp flat_mems(lists), do: quote(do: :lists.append(unquote(lists)))

  defp base_of({v, _, c}, bases) when is_atom(v) and is_atom(c), do: Map.get(bases, v)
  defp base_of({:put_elem, _, [a, _, _]}, bases), do: base_of(a, bases)
  defp base_of(_, _), do: nil

  # a state type with tuple(t, n): {:mem, n, spec} in it
  # the state's spec on the CPU: a memory's tuple {:mem, n, t} (put_elem cuts what it writes), the other parts cut
  # whole each step, a tuple in registers too
  defp tuple_spec(stype, :whole), do: tuple_spec(stype)
  defp tuple_spec(stype, shape), do: {:tuple, for({p, ty} <- Enum.zip(shape, tuple_items(stype)), do: (case p, do: ({:mem, _, _} -> tuple_spec(ty); _ -> spec!(ty))))}

  defp tuple_spec({:tuple, _, [t, n]}), do: {:mem, n, spec!(t)}
  defp tuple_spec({a, b}), do: tuple_spec({:{}, [], [a, b]})
  defp tuple_spec({:{}, _, ts}), do: {:tuple, Enum.map(ts, &tuple_spec/1)}
  defp tuple_spec(t), do: spec!(t)

  # the state from zeros, and from the circuit's state words (the values in order, the tuples zeros)
  defp tuple_zero(%{shape: :whole, mems: [{_, et, n}]}, _spec) do
    zeros = mem_zeros(et, n)
    {zeros, quote(do: fn _ -> unquote(zeros) end)}
  end

  defp tuple_zero(%{shape: shape, mems: mems}, {:tuple, specs}) do
    zeros = for {v, et, n} <- mems, into: %{}, do: {v, mem_zeros(et, n)}
    zero = {:{}, [], for({p, s} <- Enum.zip(shape, specs), do: (case p, do: ({:mem, v, _} -> zeros[v]; _ -> Macro.escape(zero_value(s)))))}
    vals = for {{:val, _}, s} <- Enum.zip(shape, specs), do: s
    mems = for {{:mem, v, _}, i} <- Enum.with_index(shape), do: {i, zeros[v]}

    # (of memories alone, the kernel's one state word is no part of it)
    init =
      quote do
        fn words ->
          {vs, _} = EHLS.TupleState.fill(unquote(Macro.escape(Enum.map(vals, &zero_value/1))), words)
          EHLS.TupleState.assemble(vs, unquote(mems), unquote(length(shape)))
        end
      end

    {zero, init}
  end

  # (n zeros of the element's type)
  defp mem_zeros(et, n), do: quote(do: :erlang.make_tuple(unquote(n), unquote(Macro.escape(zero_value(spec!(et))))))

  # table(@attr, i) -> a call of the table's function; also returns the tables used
  # (a `def`'s as written: Elixir's Enum.at)
  defp cpu_tables(body, tab_fun) do
    if Process.get(:ehls_cpu_values, :cut) == :cut, do: table_calls(body, tab_fun), else: {plain_tables(body), []}
  end

  defp plain_tables(body) do
    Macro.prewalk(body, fn
      {:hw__at, _, [{:@, _, _} = t, i]} -> quote(do: Enum.at(unquote(t), unquote(i)))
      n -> n
    end)
  end

  defp table_calls(body, tab_fun) do
    Macro.prewalk(body, [], fn
      {:hw__at, _, [{:@, _, [{t, _, _}]}, i]}, acc -> {quote(do: unquote(tab_fun.(t))(unquote(i))), [t | acc]}
      n, acc -> {n, acc}
    end)
    |> then(fn {b, ts} -> {b, ts |> Enum.uniq() |> Enum.reverse()} end)
  end

  # one function clause per entry (immediates only, see wrap_code); the attribute is read
  # when the module body runs
  defp table_funs(tables, tab_fun, name) do
    for t <- tables do
      quote bind_quoted: [f: tab_fun.(t), values: {:@, [], [{t, [], nil}]}, t: t, name: name] do
        unless is_list(values) and values != [] and Enum.all?(values, &is_integer/1),
          do: raise(ArgumentError, "#{name}: @#{t} must be a list of integers")

        for {v, i} <- Enum.with_index(values), do: defp(unquote(f)(unquote(i)), do: unquote(v))

        # other indices wrap to the table's address bits, as in hardware (0 past its end)
        len = length(values)
        mask = Bitwise.bsl(1, length(Integer.digits(max(len - 1, 1), 2))) - 1

        defp unquote(f)(i) do
          j = Bitwise.band(i, unquote(mask))
          if j < unquote(len), do: unquote(f)(j), else: 0
        end
      end
    end
  end

  defp kernel(head, body, caller) do
    {name, head_params, ret_type} = parse_head(head)
    [{var, arg_type, _} | rest] = head_params
    # a level is one value up to 32 bits; a state's values up to 64 (one read by its name up to 32, gen_manifest.py); a
    # memory's elements up to 64 (its words as wide as the widest: two 18-bit values in one block RAM word, say)
    for {_, t, _} <- rest, level_arg?(t), wider_than_port?(port_spec(t)) do
      raise ArgumentError, "#{name}: a level is up to 32 bits; the argument, the state and the result can be up to 64"
    end

    kept = for {_, {:state, _, _} = t, _} <- rest, do: port_spec(t)

    for {_, {:memory, _, _} = t, _} <- rest, {w, _} = port_spec(t), w > 64,
        do: raise(ArgumentError, "#{name}: a memory's elements are up to 64 bits")
    arg_spec = spec!(arg_type)
    ret_spec = ret_spec!(ret_type)
    # the ports of the kernel: 32 bits, or 64 when its argument, its result or its state has a wider value
    lane = if Enum.any?([arg_spec, ret_spec | kept], &wider_than_port?/1), do: 64, else: 32
    {arg, _, _} = var
    module = inspect(caller.module)
    kernel = kernel_name(module, name)
    hls_fns = Module.get_attribute(caller.module, :hw_circuits) || []
    Module.put_attribute(caller.module, :hw_circuits, [name | hls_fns])

    for {{pv, _, _}, t, d} <- rest, d != nil, level_arg?(t), not match?({:hw__level, _, _}, t) do
      raise ArgumentError,
            "#{name}: #{pv} has a default: a level has none, it is given where #{name} is placed, and so is a state's initial value: transform(init, &#{name}/2)"
    end

    # levels: plain arguments with a type after the state and the memories, inputs the kernel reads when
    # it takes a value, given where it is placed (EHLS.Level.place); an extra argument on the CPU. A
    # generated kernel's (`p :: hw__level(t) \\ value`) come with the value it is checked at.
    {level_args, rest} = Enum.split_with(rest, fn {_, t, _} -> level_arg?(t) end)

    if Enum.drop_while(rest_order(params(head)), &(&1 != :level)) |> Enum.any?(&(&1 != :level)),
      do: raise(ArgumentError, "#{name}: the levels (plain arguments with a type) come last, after the state and the memories")

    level_args =
      for {{pv, _, _} = pvar, t, default} <- level_args do
        t = with({:hw__level, _, [inner]} <- t, do: inner)
        spec = spec!(t)
        unless match?({w, _} when is_integer(w), spec), do: raise(ArgumentError, "#{name}: a level #{pv} is one value up to 32 bits")
        {pv, pvar, spec, if(default == nil, do: 0, else: init_value!(default, spec))}
      end

    Module.put_attribute(caller.module, :hw_kernel_levels,
      Map.put(Module.get_attribute(caller.module, :hw_kernel_levels) || %{}, name, for({pv, _, spec, _} <- level_args, do: {pv, spec})))

    lvars = for {_, pvar, _, _} <- level_args, do: pvar
    lwraps = for {_, pvar, spec, _} <- level_args, do: quote(do: unquote(pvar) = unquote(cut(pvar, spec)))

    {state, memories} = Enum.split_with(rest, fn {_, t, _} -> not match?({:memory, _, _}, t) end)

    {state_var, state_spec, init} =
      case state do
        [] -> {nil, nil, nil}
        [{sv, {:state, _, [st]}, nil}] -> {sv, spec!(st), zero_value(spec!(st))}
        [{{sv, _, _}, _, _}] -> raise ArgumentError, "#{name}: #{sv} is the state, its initial value given where #{name} is placed: transform(init, &#{name}/2)"
        _ -> raise ArgumentError, "#{name}: one input, at most one state, then memories"
      end

    # memories: {name, var, size, element spec}; after a state
    memories =
      for {{mv, _, _} = mvar, {:memory, _, [etype, size]}, nil} <- memories do
        unless is_integer(size) and size > 0 and Bitwise.band(size, size - 1) == 0,
          do: raise(ArgumentError, "#{name}: memory sizes are powers of two")

        {mv, mvar, size, spec!(etype)}
      end

    if memories != [] and state_var == nil, do: raise(ArgumentError, "#{name}: memories need a state")

    # tables: table(@attr, i) with @attr a list of integers of the module; its value is read
    # when the module body runs (after the attribute was set), not when this macro expands
    tables = tables_of(body)
    hw = inlined(body, name, caller)
    # a function of one word without state can be called from other functions too
    if state_var == nil and memories == [] and level_args == [] and not match?({:list, _, _}, ret_spec),
      do: register_fn(caller, name, [{arg, arg_spec}], ret_spec, hw)

    hw_tables = tables_of(hw)

    # the module's attributes the circuit reads: tables (table(@t, i)) and integers (@n, a constant), their values
    # when the module body runs
    tables_ast = for t <- hw_tables ++ (attrs_of(hw) -- hw_tables), do: {t, {:@, [], [{t, [], nil}]}}

    # an output list: at most n elements an input (list(t, n))
    list_n = with({:list, n, _} <- ret_spec, do: n, else: (_ -> nil))
    elem_spec = with({:list, _, r} <- ret_spec, do: r)

    # a tuple input / output: several values of one stream element
    in_words = length(flat(arg_spec))
    out_words = length(flat(elem_spec))
    guard = if match?({:tuple, _}, arg_spec), do: quote(do: is_tuple(unquote(var))), else: quote(do: is_integer(unquote(var)))
    if list_n && state_var == nil, do: raise(ArgumentError, "#{name}: a list as the output ({[y], s} / {[], s}) goes with a state")
    rates = Module.get_attribute(caller.module, :hw_rates) || %{}
    Module.put_attribute(caller.module, :hw_rates, Map.put(rates, name, if(list_n, do: nil, else: {1, 1})))
    cpu = Module.get_attribute(caller.module, :hw_cpu) || %{}
    # a state holding tuples (EHLS.TupleState): the CPU's function is the one written, its state as written
    tuple = (Module.get_attribute(caller.module, :hw_tuple_states) || %{})[name]
    layout = tuple && tuple.layout

    Module.put_attribute(caller.module, :hw_cpu, Map.put(cpu, name, %{state?: state_var != nil, memories?: memories != [] and layout == nil,
      layout: layout, args: for({_, _, _, d} <- level_args, do: d)}))
    fn_types = Module.get_attribute(caller.module, :hw_types) || %{}
    Module.put_attribute(caller.module, :hw_types, Map.put(fn_types, name, {arg_spec, elem_spec}))

    if state_var do
      states = Module.get_attribute(caller.module, :hw_states) || %{}
      spec = if layout, do: {:layout, layout, state_spec}, else: state_spec
      Module.put_attribute(caller.module, :hw_states, Map.put(states, name, spec))
    end

    # the CPU clauses: an output list as written, a memory is a tuple, a table a function
    mem_size = Map.new(memories, fn {mv, _, size, spec} -> {mv, {size, spec}} end)
    tab_fun = fn t -> String.to_atom("__hw_table_#{name}_#{t}") end

    own_tables? = Process.get(:ehls_cpu_values, :cut) == :cut
    body = if own_tables?, do: body, else: plain_tables(body)
    tables = if own_tables?, do: tables, else: []

    cpu_body =
      Macro.prewalk(body, fn
        # hw__word / hw__put_word: a memory's word, the index cut to its size (the generated kernels' ring buffers)
        {:hw__word, _, [{mv, _, _} = m, i]} ->
          {size, _} = Map.fetch!(mem_size, mv)
          quote do: :erlang.element(Bitwise.band(unquote(i), unquote(size - 1)) + 1, unquote(m))

        {:hw__put_word, _, [{mv, _, _} = m, i, v]} ->
          {size, {w, s}} = Map.fetch!(mem_size, mv)
          quote do: :erlang.setelement(Bitwise.band(unquote(i), unquote(size - 1)) + 1, unquote(m), unquote(cut(v, {w, s})))

        {:hw__at, _, [{:@, _, [{t, _, _}]}, i]} ->
          quote do: unquote(tab_fun.(t))(unquote(i))

        other ->
          other
      end)

    table_funs = table_funs(tables, tab_fun, name)

    # what a module placed as C calls as typed C: f(x) or f(x, s) -> {y, s}, without levels, memories or an output list
    # (the others only described, with the reason)
    cpu_arity = 1 + if(state_var, do: 1, else: 0) + length(level_args)

    write_call =
      cond do
        tuple != nil -> write_call(caller, name, [], ret_spec, nil, skip: "a state holding memories", arity: cpu_arity)
        memories != [] -> write_call(caller, name, [], ret_spec, nil, skip: "memories in its state", arity: cpu_arity)
        level_args != [] -> write_call(caller, name, [], ret_spec, nil, skip: "level arguments", arity: cpu_arity)
        state_var -> write_call(caller, name, [{arg, arg_spec}, {elem(state_var, 0), state_spec}], {:tuple, [ret_spec, state_spec]}, hw, body: body)
        true -> write_call(caller, name, [{arg, arg_spec}], ret_spec, hw, body: body)
      end

    write_hw =
      if dir = EHLS.out_dir(caller.module) do
        mem_params = for {mv, _, size, spec} <- memories, do: {mv, {:memory, size, spec}}
        l_params = for {pv, _, spec, _} <- level_args, do: {pv, spec}

        # a pure function with tables (a memory space) or tuples runs in the hardware as a
        # a function with a 1-bit state that stays 0: the stream adapter wires the memory
        # space and takes / gives the values of an element
        pure = state_var == nil and (hw_tables != [] or in_words > 1 or out_words > 1)

        {params_mlir, result_spec, hw_body} =
          cond do
            state_var ->
              {[{arg, arg_spec}, {elem(state_var, 0), state_spec}] ++ l_params ++ mem_params,
               {:tuple, [ret_spec, state_spec]}, hw}

            pure ->
              {[{arg, arg_spec}, {:hw__pure, {1, false}}] ++ l_params, {:tuple, [ret_spec, {1, false}]}, {hw, 0}}

            true ->
              {[{arg, arg_spec}] ++ l_params, ret_spec, hw}
          end

        sig = %{
          module: module,
          function: name,
          kernel: kernel,
          arg: spec_name(arg_spec),
          ret: spec_name(ret_spec),
          state: cond(do: (state_var -> Enum.map(flat(state_spec), &spec_name/1); pure -> ["u1"]; true -> [])),
          init: cond(do: (state_var -> Enum.map(flat_values(init), &unsigned(&1, lane)); pure -> [0]; true -> [])),
          pure: pure,
          in_words: in_words,
          out_words: out_words,
          lane: lane,
          args: for({pv, _, spec, d} <- level_args, do: %{name: pv, type: spec_name(spec), kind: "level", default: d}),
          memories: for({mv, _, size, spec} <- memories, do: %{name: mv, size: size, elem: spec_name(spec)})
        }

        # its Elixir function does not cut: the checks compare its values as they are
        sig = if Process.get(:ehls_cpu_values, :cut) == :cut, do: sig, else: Map.put(sig, :written, true)
        # an output list: at most `list` elements an input, the circuit giving their count first
        sig = if list_n, do: Map.put(sig, :list, list_n), else: sig
        bounds = EHLS.FiniteList.bounds(caller.module, name)
        sig = if bounds, do: Map.put(sig, :lists, bounds), else: sig

        quote do
          EHLS.__write_kernel__(
            unquote(caller.file),
            unquote(caller.line),
            unquote(dir),
            unquote(Macro.escape(sig)),
            unquote(Macro.escape(params_mlir)),
            unquote(Macro.escape(result_spec)),
            unquote(Macro.escape(hw_body)),
            unquote(tables_ast)
          )
        end
      end

    cond do
      tuple ->
        quote do
          unquote(write_hw)
          unquote(write_call)
          unquote(tuple_cpu(name, tuple, arg_spec, ret_spec, lvars, lwraps, tab_fun))
          unquote_splicing(table_funs)
        end

      memories != [] ->
        # CPU: one step with the state and the memories (tuples), {output, {state, memory..}};
        # FPGA: in pipelines
        mvars = for {_, mvar, _, _} <- memories, do: mvar
        sizes = for {_, _, size, _} <- memories, do: size
        {stmts, last} = split_body(cpu_body)

        quote do
          unquote(write_hw)
          unquote(write_call)

          def unquote(name)(unquote(var), {unquote(state_var), unquote_splicing(mvars)}, unquote_splicing(lvars)) when unquote(guard) do
            unquote(var) = unquote(cut(var, arg_spec))
            unquote_splicing(lwraps)
            unquote(state_var) = unquote(cut_state(state_var, state_spec))
            unquote_splicing(stmts)
            {hw_out, hw_state} = unquote(cut_step(last, ret_spec, state_spec))
            {hw_out, {hw_state, unquote_splicing(mvars)}}
          end

          def unquote(name)(:zero), do: unquote(zero_name(name))()

          @doc false
          def unquote(zero_name(name))(),
            do: {unquote(Macro.escape(init)), unquote_splicing(for n <- sizes, do: quote(do: :erlang.make_tuple(unquote(n), 0)))}

          unquote_splicing(table_funs)
        end

      state_var ->
        quote do
          unquote(write_hw)
          unquote(write_call)

          # CPU: one step, {output, next state}
          def unquote(name)(unquote(var), unquote(state_var), unquote_splicing(lvars)) when unquote(guard) do
            unquote(var) = unquote(cut(var, arg_spec))
            unquote_splicing(lwraps)
            unquote(state_var) = unquote(cut_state(state_var, state_spec))
            unquote(cut_step(cpu_body, ret_spec, state_spec))
          end

          def unquote(name)(:zero), do: unquote(Macro.escape(init))

          @doc false
          def unquote(zero_name(name))(), do: unquote(Macro.escape(init))

          unquote_splicing(table_funs)
        end

      true ->
        quote do
          unquote(write_hw)
          unquote(write_call)

          def unquote(name)(unquote(var), unquote_splicing(lvars)) when unquote(guard) do
            unquote(var) = unquote(cut(var, arg_spec))
            unquote_splicing(lwraps)
            unquote(cut(cpu_body, ret_spec))
          end

          unquote_splicing(table_funs)
        end
    end
  end

  # A function that a module placed as C (EHLS.NIF.Module) calls as typed C, what its circuit computes (elixir-hls-dev#247,
  # #392): with the CPU target (mix ehls.compile --target cpu), its MLIR with every argument a parameter, and its description, in
  # <dir>/calls/. Written for every function with a @spec of EHLS's types of the pass; EHLS.NIF.Module.Gen makes C of the ones a
  # placed module reaches. Not for the kernels EHLS makes, nor for a function brought in from another module, which has its own.
  # opts: body, as written, its calls in it; skip (a reason: only the description, with it) and arity (the CPU function's, when params
  # do not give it)
  defp write_call(caller, name, params, ret, hw, opts) do
    dir = EHLS.out_dir(caller.module)
    written = Module.get_attribute(caller.module, :hw_written) || %{}
    unseen = unseen(caller, name, opts[:body], written)

    # (on the host, where the tests run, kept for EHLS.TypeCheck: which functions are such C)
    host? = dir == nil and on_host?()

    if written[name] == caller.module and (host? or (dir != nil and System.get_env("EHLS_TARGET") == "cpu")) do
      hw_tables = if hw, do: tables_of(hw), else: []
      tables_ast = if hw, do: for(t <- hw_tables ++ (attrs_of(hw) -- hw_tables), do: {t, {:@, [], [{t, [], nil}]}}), else: []
      module = inspect(caller.module)
      specs = [ret | Enum.map(params, &elem(&1, 1))]

      desc = %{
        module: module,
        function: name,
        arity: opts[:arity] || length(params),
        kernel: call_name(module, name, opts[:arity] || length(params)),
        args: Enum.map(params, fn {_, s} -> spec_name(s) end),
        ret: spec_name(ret),
        lane: if(Enum.any?(specs, &wider_than_port?/1), do: 64, else: 32)
      }

      one? = (Module.get_attribute(caller.module, :hw_outputs) || %{})[name] == :one
      skip = opts[:skip] || if(unseen, do: "it calls #{unseen}") || if(one?, do: "a list (an output list)")
      desc = if skip, do: Map.put(desc, :skip, skip), else: desc

      if host? do
        kept = {:erlang.term_to_binary({desc, params, ret, hw}, [:compressed]), tables_ast}
        unless skip, do: Module.put_attribute(caller.module, :hw_calls, [kept | Module.get_attribute(caller.module, :hw_calls) || []])
        nil
      else
        quote do
          EHLS.__write_call__(
            unquote(Path.join(dir, "calls")),
            unquote(Macro.escape(desc)),
            unquote(Macro.escape(params)),
            unquote(Macro.escape(ret)),
            unquote(Macro.escape(hw)),
            unquote(tables_ast)
          )
        end
      end
    end
  end

  # What `name` calls, itself or through others, that the comparison of its C with Elixir (EHLS.NIF.check_calls/3) cannot follow, as
  # text, or nil: there a value outside its type would look like a fault of the C. The functions one may not call so are kept as
  # they come, those called before those that call them.
  defp unseen(caller, name, body, written) do
    known = Module.get_attribute(caller.module, :hw_unseen) || %{}

    own =
      cond do
        name in inlined_by_erlang(caller.module, written[name]) -> "#{name}, which @compile inlines"
        name |> Atom.to_string() |> String.ends_with?("__t") -> "#{name |> Atom.to_string() |> String.replace_suffix("__t", "")}, whose values have several shapes"
        true -> nil
      end

    called = Enum.find_value(if(body, do: called(body, known), else: []), &known[&1])
    if why = own || called, do: Module.put_attribute(caller.module, :hw_unseen, Map.put(known, name, why))
    called
  end

  # the functions of `module`, being compiled (here) or another one, that its @compile inlines
  defp inlined_by_erlang(here, module) do
    options = if module in [here, nil], do: Module.get_attribute(here, :compile) || [], else: module.module_info(:compile)[:options] || []
    for {:inline, fs} <- List.flatten(List.wrap(options)), {f, _} <- List.wrap(fs), do: f
  end

  # more leaves of the arguments or of the result than this stay C on terms: each is a variable of the C (a tuple(t, 1024) read at an
  # index a choice of all of them), on the stack of a small CPU
  @call_leaves 64

  @doc false
  # Runs while the module body is evaluated: a callable's MLIR (<kernel>.mlir) and its description (<kernel>.json).
  # One that cannot be typed C (a list, a u64 value, a table that stays a table, MLIR the function does not lower to)
  # gets only the description, with the reason in "skip": its callers run it as term-level C. It never stops the
  # compile: the function is a circuit's or the BEAM's as before.
  def __write_call__(dir, desc, params, result, body, attrs) do
    File.mkdir_p!(dir)
    {mlir, desc} = call(desc, params, result, body, attrs)
    if mlir, do: File.write!(Path.join(dir, "#{desc.kernel}.mlir"), mlir)
    File.write!(Path.join(dir, "#{desc.kernel}.json"), JSON.encode!(desc))
  end

  @doc false
  # The functions of a module compiled on the host that are typed C in a build for the CPU target, each {{name, arity}, the
  # arguments' types, which of their leaves it reads, the result's type}
  def typed_calls(module) do
    for {kept, tables} <- module.__ehls_calls__(),
        {desc, params, ret, hw} = :erlang.binary_to_term(kept),
        {_, %{used: used}} <- [call(desc, params, ret, hw, tables)] do
      {{desc.function, desc.arity}, Enum.map(params, &elem(&1, 1)), used, ret}
    end
  end

  # {the MLIR, the description with :used}, or {nil, the description with :skip, the reason}
  defp call(desc, params, result, body, attrs) do
    skip =
      cond do
        desc[:skip] -> desc.skip
        flat(result) == [] -> "an empty result (no value in it)"
        Enum.any?([result | Enum.map(params, &elem(&1, 1))], &has_list?/1) -> "a list (an output list)"
        Enum.any?([result | Enum.map(params, &elem(&1, 1))], &has_u64?/1) -> "a u64 value (AtomVM's int64 holds less)"
        (n = max(length(flat(result)), length(Enum.flat_map(params, &flat(elem(&1, 1)))))) > @call_leaves -> "#{n} values in its arguments or its result, more than #{@call_leaves}"
        true -> nil
      end

    if skip do
      {nil, Map.put(desc, :skip, skip)}
    else
      try do
        {body, tables} = attr_tables(body, attrs)

        case EHLS.MLIR.function(desc.kernel, params, result, body, tables, desc.lane, :call, length(params)) do
          {mlir, nil} -> {mlir, Map.put(desc, :used, read_arguments(mlir, length(Enum.flat_map(params, &flat(elem(&1, 1))))))}
          {_, _space} -> {nil, Map.put(desc, :skip, "a table that stays a table (a memory space)")}
        end
      rescue
        e -> {nil, Map.put(desc, :skip, "no MLIR: " <> (Exception.message(e) |> String.split("\n") |> hd()))}
      end
    end
  end

  # of each of the n arguments' leaves, whether the function reads it (one written _ or _x may be anything): %arg<i>, but where it is only
  # cut to its type
  defp read_arguments(mlir, n) do
    [_header | lines] = mlir |> String.split("func.func") |> List.last() |> String.split("\n")
    uses = fn v -> Enum.filter(lines, &(&1 =~ ~r/#{v}\b(?! = )/)) end

    for i <- 0..(n - 1)//1 do
      case uses.("%arg#{i}") do
        [line] -> with([_, cut] <- Regex.run(~r/(%\w+) = arith\.trunci /, line), do: uses.(cut) != [], else: (_ -> true))
        lines -> lines != []
      end
    end
  end

  # a callable's C name: the kernel's, with the arity and a hash of the function's identity, so that two never meet
  # (Foo.bar_baz and FooBar.baz have one kernel name) nor meet a kernel's, whatever the order of the compiles
  defp call_name(module, name, arity) do
    id = :crypto.hash(:sha256, "#{module}.#{name}/#{arity}") |> Base.encode16(case: :lower) |> binary_part(0, 8)
    "#{kernel_name(module, name)}__c#{arity}_#{id}"
  end

  defp has_list?({:tuple, specs}), do: Enum.any?(specs, &has_list?/1)
  defp has_list?({:list, _, _}), do: true
  defp has_list?(_), do: false

  defp has_u64?({:tuple, specs}), do: Enum.any?(specs, &has_u64?/1)
  defp has_u64?({64, false}), do: true
  defp has_u64?(_), do: false

  # the module's attributes a body reads: an integer is a constant where the body reads it, a list a table
  defp attr_tables(body, attrs) do
    {consts, tables} = Enum.split_with(attrs, fn {_, v} -> is_integer(v) end)
    consts = Map.new(consts)

    body =
      Macro.prewalk(body, fn
        {:@, _, [{a, _, c}]} = n when is_atom(a) and is_atom(c) -> Map.get(consts, a, n)
        n -> n
      end)

    {tables, others} = Enum.split_with(tables, fn {_, v} -> is_list(v) end)

    for {a, v} <- others,
        do: raise(ArgumentError, "@#{a} is #{inspect(v)}: the circuit takes an integer (a constant) or a list of integers (a table)")

    {body, tables}
  end

  @doc false
  # Runs while the module body is evaluated (table attributes are set by then): the kernel's
  # MLIR and its description (.sig, JSON) for mix ehls.compile.
  def __write_kernel__(file, line, dir, sig, params, result, body, tables) do
    EHLS.Error.compile(file, line, fn -> write_kernel(dir, sig, params, result, body, tables) end)
  end

  defp write_kernel(dir, sig, params, result, body, attrs) do
    File.mkdir_p!(dir)
    {body, tables} = attr_tables(body, attrs)
    cut = if(sig[:written], do: 0, else: 1)

    # a pure function whose tables all folded to constants (unrolled) needs no memory space,
    # so no dummy state either (unless it takes or makes tuples)
    {sig, {mlir, space}} =
      with true <- sig.pure and sig.in_words == 1 and sig.out_words == 1,
           [p, _dummy | ps] = params,
           {:tuple, [r, _]} = result,
           {b, 0} = body,
           {_, nil} = plain <- EHLS.MLIR.function(sig.kernel, [p | ps], r, b, tables, sig.lane, :function, cut) do
        {%{sig | pure: false, state: [], init: []}, plain}
      else
        _ -> {sig, EHLS.MLIR.function(sig.kernel, params, result, body, tables, sig.lane, :function, cut)}
      end

    File.write!(Path.join(dir, "#{sig.kernel}.mlir"), mlir)

    space =
      space &&
        %{space | regions: Enum.map(space.regions, fn r ->
          r
          |> Map.take([:kind, :name, :base, :size])
          |> Map.put(:values, Enum.map(Map.get(r, :values, []), &unsigned(&1, 32)))
          # a memory's words are as wide as its element (the kernel uses only those bits)
          |> Map.put(:width, if(r.kind == :ram, do: elem(r.elem, 0), else: 32))
        end)}

    sig = Map.put(sig, :space, space)
    File.write!(Path.join(dir, "#{sig.kernel}.sig"), JSON.encode!(sig))
  end

  # the statements of a body before its last expression, and the last expression: spliced
  # into the CPU clause so that `mem = write(mem, ...)` at the top level stays visible
  defp split_body({:__block__, _, exprs}), do: {Enum.drop(exprs, -1), List.last(exprs)}
  defp split_body(e), do: {[], e}

  # compile time: the initial state
  defp wrap_value(x, {n, s}) when is_integer(x) and is_integer(n), do: wrap(x, n, s)

  defp wrap_value(t, {:tuple, specs}) when is_tuple(t) and tuple_size(t) == length(specs),
    do: t |> Tuple.to_list() |> Enum.zip(specs) |> Enum.map(fn {x, s} -> wrap_value(x, s) end) |> List.to_tuple()

  # a list of at most n: each element cut to its type; a longer one is an error, as the circuit has n places
  defp wrap_code(ast, {:list, n, spec}) do
    v = Macro.unique_var(:hw_elem, __MODULE__)
    l = Macro.unique_var(:hw_list, __MODULE__)

    quote do
      case unquote(ast) do
        unquote(l) when is_list(unquote(l)) and length(unquote(l)) <= unquote(n) ->
          :lists.map(fn unquote(v) -> unquote(wrap_code(v, spec)) end, unquote(l))

        unquote(l) when is_list(unquote(l)) ->
          raise ArgumentError, "a list of #{length(unquote(l))} elements as the output, of type list(_, #{unquote(n)})"

        unquote(l) ->
          raise ArgumentError, "the output, of type list(_, #{unquote(n)}), is a list, got #{inspect(unquote(l))}"
      end
    end
  end

  # a tuple(t, n) of a state: its values were cut as put_elem wrote them
  defp wrap_code(ast, {:mem, _, _}), do: ast
  defp wrap_code(ast, {n, s}) when is_integer(n), do: quote(do: EHLS.wrap(unquote(ast), unquote(n), unquote(s)))

  # a large tuple of one type (tuple(t, n)): each element cut at run time (a pattern of hundreds of variables is more
  # than the Erlang compiler takes)
  defp wrap_code(ast, {:tuple, [{w, sg} | _] = specs}) when length(specs) > 16 and is_integer(w) do
    if Enum.all?(specs, &(&1 == {w, sg})) do
      quote do
        t = unquote(ast)
        unquote(length(specs)) = :erlang.tuple_size(t)
        :erlang.list_to_tuple(:lists.map(&EHLS.wrap(&1, unquote(w), unquote(sg)), :erlang.tuple_to_list(t)))
      end
    else
      wrap_tuple(ast, specs)
    end
  end

  defp wrap_code(ast, {:tuple, specs}), do: wrap_tuple(ast, specs)

  defp wrap_tuple(ast, specs) do
    vars = for _ <- specs, do: Macro.unique_var(:hw_elem, __MODULE__)
    elems = for {v, s} <- Enum.zip(vars, specs), do: wrap_code(v, s)

    quote do
      {unquote_splicing(vars)} = unquote(ast)
      {unquote_splicing(elems)}
    end
  end

  # KernelDemo + stream_kernel -> kernel_demo_stream_kernel (an SV module name)
  @doc false
  def kernel_name(module, name) do
    base = module |> Macro.underscore() |> String.replace(~r/[^a-z0-9_]/, "_")
    "#{base}_#{name}" |> String.replace(~r/[^a-z0-9_]/, "_")
  end

  # name(x :: t) :: r   or   name(x :: t, st :: state(t)) :: r
  defp parse_head({:"::", _, [{name, _, params}, ret]}) when is_atom(name) and is_list(params) do
    {name, Enum.map(params, &parse_param/1), ret}
  end

  defp parse_head(head) do
    raise ArgumentError,
          "a circuit's function is `name(arg :: type) :: type` or `name(arg :: type, st :: state(type)) :: type`, got: #{Macro.to_string(head)}"
  end

  defp parse_param({:"::", _, [var, {:memory, _, _} = type]}), do: {var, type, nil}
  defp parse_param({:"::", _, [var, {:tuple, _, [_, _]} = type]}), do: {var, type, nil}
  defp parse_param({:"::", _, [var, type]}), do: {var, type, nil}
  defp parse_param({:\\, _, [{:"::", _, [var, type]}, init]}), do: {var, type, init}
  defp parse_param(p), do: raise(ArgumentError, "bad parameter #{Macro.to_string(p)}")

  # a result {list, s}: the output a list of at most n, list(t, n), [t] meaning list(t, 1); a list is no type anywhere else
  defp ret_spec!({[t], st}), do: {:tuple, [{:list, 1, spec!(t)}, spec!(st)]}
  defp ret_spec!({{:list, _, [_, _]} = l, st}), do: {:tuple, [list_spec!(l), spec!(st)]}
  # the compiler's own form (a function with a memory or a list, EHLS.Level): the output's type alone
  defp ret_spec!({:list, _, [_, _]} = l), do: list_spec!(l)
  defp ret_spec!(t), do: spec!(t)

  defp list_spec!({:list, _, [t, n]}) when is_integer(n) and n >= 1 and n <= @max_list, do: {:list, n, spec!(t)}

  defp list_spec!({:list, _, [t, n]}),
    do: raise(ArgumentError, "list(#{Macro.to_string(t)}, #{Macro.to_string(n)}): the bound is an integer from 1 to #{@max_list}")

  # type AST -> spec: u16 -> {16, false}; {s16, s16} -> {:tuple, [...]}
  defp spec!({:list, _, [t, n]}),
    do: raise(ArgumentError, "list(#{Macro.to_string(t)}, #{Macro.to_string(n)}) is the type of an output only: {list(t, n), state_type}")

  defp spec!({:memory, _, _} = m), do: m
  defp spec!({a, b}), do: spec!({:{}, [], [a, b]})
  defp spec!({:{}, _, types}), do: {:tuple, Enum.map(types, &spec!/1)}
  # tuple(t, n): n values of type t, as {t, t, ...}
  defp spec!({:tuple, _, [t, n]}) when is_integer(n) and n >= 1, do: {:tuple, List.duplicate(spec!(t), n)}
  defp spec!({t, _, ctx}) when is_atom(t) and is_atom(ctx), do: type!(t)
  defp spec!(t), do: raise(ArgumentError, "bad type #{Macro.to_string(t)}")

  @doc false
  # a type as it is written, for messages and the description; :any and nil pass through
  def type_name(nil), do: nil
  def type_name(:any), do: "any"
  def type_name(spec), do: spec_name(spec)

  @doc false
  # a block's declared type: :u8, or a tuple of them
  # :same (latest/1): the type that comes in
  def block_type(t) when t in [nil, :any, :same], do: t
  def block_type(t) when is_atom(t), do: type!(t)
  def block_type(t) when is_tuple(t), do: {:tuple, t |> Tuple.to_list() |> Enum.map(&block_type/1)}

  # spec -> type AST, as it is written in a head
  defp spec_ast({:tuple, specs}), do: {:{}, [], Enum.map(specs, &spec_ast/1)}
  defp spec_ast({:list, n, spec}), do: {:list, [], [spec_ast(spec), n]}
  defp spec_ast({n, s}), do: {:"#{if s, do: "s", else: "u"}#{n}", [], nil}

  defp spec_name({:list, _, spec}), do: spec_name(spec)
  defp spec_name({:tuple, specs}), do: Enum.map(specs, &spec_name/1)
  defp spec_name({n, s}), do: "#{if s, do: "s", else: "u"}#{n}"

  defp flat({:tuple, specs}), do: Enum.flat_map(specs, &flat/1)
  defp flat(spec), do: [spec]

  defp flat_values(t) when is_tuple(t), do: t |> Tuple.to_list() |> Enum.flat_map(&flat_values/1)
  defp flat_values(x), do: [x]

  defp zero_value({:tuple, specs}), do: specs |> Enum.map(&zero_value/1) |> List.to_tuple()
  # a tuple(t, n) of the state that is no memory: registers, n zeros
  defp zero_value({:mem, n, spec}), do: :erlang.make_tuple(n, zero_value(spec))
  defp zero_value(_), do: 0

  @doc false
  # transform(init, ...): the initial state of a stage as its state words, for its adapter
  # bits: a word's (32, or a wider value's own width), or :own, each value cut to its own width, one of 64 bits as
  # the int64 of the same bits (AtomVM holds no more)
  def __init_words__(ast, spec, bits \\ 32)

  # a state holding tuples (EHLS.TupleState): the circuit's state is its values, the tuples start from zeros
  def __init_words__(ast, {:layout, layout, spec}, bits), do: __init_words__(layout_init(ast, layout), spec, bits)

  def __init_words__(ast, spec, :own) do
    ast |> init_value!(spec) |> flat_values() |> Enum.zip(flat(spec)) |> Enum.map(fn {v, {w, _}} -> v |> unsigned(w) |> EHLS.signed(64) end)
  end

  def __init_words__(ast, spec, bits) do
    ast |> init_value!(spec) |> flat_values() |> Enum.zip(flat(spec)) |> Enum.map(fn {v, {w, _}} -> unsigned(v, max(bits, w)) end)
  end

  @doc false
  # the initial value of a state holding tuples, as the CPU takes it (each tuple a literal), and the values of it
  # (layout_init/2), as the circuit's state takes them
  def __tuple_init__(ast, {:layout, layout, _}) do
    value = eval_init!(ast)
    _ = layout_parts!(value, layout)
    Macro.escape(value)
  end

  defp layout_init(ast, layout) do
    case layout_parts!(eval_init!(ast), layout) do
      [] -> 0
      [v] -> Macro.escape(v)
      vs -> Macro.escape(List.to_tuple(vs))
    end
  end

  defp eval_init!(ast) do
    {value, _} = Code.eval_quoted(ast)
    value
  rescue
    e -> raise ArgumentError, "the initial state is a literal of its type (a tuple(t, n) one too, Tuple.duplicate(0, n)): #{Exception.message(e)}"
  end

  # the values of the state, each tuple checked: n zeros
  defp layout_parts!(value, %{shape: :whole, mems: [{_, et, n}]}) do
    zeros!(value, et, n)
    []
  end

  defp layout_parts!(value, %{shape: shape, mems: mems}) do
    unless is_tuple(value) and tuple_size(value) == length(shape),
      do: raise(ArgumentError, "the initial state has #{length(shape)} parts, got #{inspect(value, limit: 8)}")

    for {part, v} <- Enum.zip(shape, Tuple.to_list(value)), reduce: [] do
      acc ->
        case part do
          {:mem, m, n} -> zeros!(v, elem(List.keyfind(mems, m, 0), 1), n) && acc
          {:val, _} -> acc ++ [v]
        end
    end
  end

  defp zeros!(v, et, n) do
    zero = zero_value(spec!(et))

    unless v == :erlang.make_tuple(n, zero),
      do: raise(ArgumentError, "a tuple(t, #{n}) of the state starts from zeros, Tuple.duplicate(#{inspect(zero, limit: 8)}, #{n}), got #{inspect(v, limit: 8)}")

    true
  end

  defp init_value!(ast, spec) do
    {value, _} = Code.eval_quoted(ast)
    wrap_value(value, spec)
  rescue
    e -> raise ArgumentError, "the initial state must be a literal of its type: #{Exception.message(e)}"
  end

  # u1..u64 / s1..s64 (a kernel's ports: 32 or 64 bits)
  defp type!(t) do
    case Regex.run(~r/^([us])(\d+)$/, Atom.to_string(t)) do
      [_, k, n] when n != "0" ->
        n = String.to_integer(n)
        if n > 64, do: raise(ArgumentError, "#{t}: up to 64 bits")
        {n, k == "s"}

      _ ->
        raise ArgumentError, "unknown type #{t} (u1..u64, s1..s64)"
    end
  end
end
