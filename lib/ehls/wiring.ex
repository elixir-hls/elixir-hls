defmodule EHLS.Wiring do
  @moduledoc false

  @event_value_error "an event must be converted with to_value(initial: ...) before use as a value"

  def wiring?(body) do
    {_, found?} =
      Macro.prewalk(body, false, fn
        {:|>, _, [_, {:output, _, [_]}]} = node, _ -> {node, true}
        {:output, _, [_, _]} = node, _ -> {node, true}
        {:output, _, [_, _, [{:when, _}]]} = node, _ -> {node, true}
        {:clock_domain, _, [_, _]} = node, _ -> {node, true}
        node, found? -> {node, found? or accept_conversion?(unpipe_call(node))}
      end)

    found?
  end

  defp unpipe_call({:|>, _, [_, {name, _, args}]} = node)
       when name in [:to_value, :to_event, :to_clocked] and is_list(args),
       do: unpipe(node)

  defp unpipe_call(node), do: node

  defp accept_conversion?({:to_value, _, [_, options]}) when is_list(options),
    do: Keyword.keyword?(options) and Keyword.has_key?(options, :type)

  defp accept_conversion?({:to_clocked, _, [_, _ | _]}), do: true

  defp accept_conversion?({:to_event, _, [_, options]}) when is_list(options),
    do: Keyword.keyword?(options) and Keyword.get(options, :on) == :accept

  defp accept_conversion?(_), do: false

  defp contains_accept_conversion?(expression) do
    {_, found?} =
      Macro.prewalk(expression, false, fn node, found? ->
        {node, found? or accept_conversion?(unpipe_call(node))}
      end)

    found?
  end

  def stream_bridges?(body, builtin_to_stream?) do
    {_, found?} =
      Macro.prewalk(body, false, fn
        {:to_stream, _, [_, _]} = node, _ when builtin_to_stream? -> {node, true}
        {:|>, _, [_, {:to_stream, _, [_]}]} = node, _ when builtin_to_stream? -> {node, true}
        {:changes, _, [source, _]} = node, _ when not is_atom(source) -> {node, true}
        {:|>, _, [source, {:changes, _, [_]}]} = node, _ when not is_atom(source) -> {node, true}
        node, found? -> {node, found?}
      end)

    found?
  end

  def compile!(name, body, caller, functions, instances, describe, emit, builtin_to_stream?) do
    ctx = Map.put(context(name, caller, functions, instances, describe, emit), :builtin_to_stream?, builtin_to_stream?)

    statements =
      case body do
        {:__block__, _, expressions} -> expressions
        expression -> [expression]
      end

    {stream, ctx} =
      Enum.flat_map_reduce(statements, ctx, fn ast, ctx ->
        {remaining, ctx} = statement(ast, ctx)
        {ctx.pending ++ List.wrap(remaining), %{ctx | pending: []}}
      end)

    has_hold? = Enum.any?(ctx.nodes, &(&1.op == :stream_hold))

    if ctx.taps == [] and ctx.outputs == [] do
      if has_hold?, do: error(ctx, "stream conversion result must feed a value output or another stream conversion")
      {body, MapSet.new()}
    else
      stream = Enum.reject(stream, &is_nil/1)

      if ctx.taps == [] and not has_hold? and stream != [],
        do: error(ctx, "expected an output connection, a named level, or a stream converted from a level or event")

      check_ready_reads(ctx)
      write(ctx)
      remaining = if stream == [], do: nil, else: {:__block__, [], stream}
      {remaining, ctx.used}
    end
  end

  # (`::` binds looser than `=`: `c = 7500 :: u16` is `(c = 7500) :: u16`, a constant bound to a name)
  defp statement({:"::", tm, [{:=, meta, [{var, _, scope} = target, literal]}, type]}, ctx)
       when is_atom(var) and is_atom(scope),
       do: statement({:=, meta, [target, {:"::", tm, [literal, type]}]}, ctx)

  defp statement({:=, meta, [{var, _, scope} = target, expression]}, ctx)
       when is_atom(var) and is_atom(scope) do
    hold? = contains_accept_conversion?(expression)
    {converted, ctx} = if hold?, do: {expression, ctx}, else: stream_bridges(expression, ctx)

    if hold? or (converted == expression and level_expression?(expression, ctx)) do
      {ref, type, ctx} = value(expression, ctx)
      {nil, put_in(ctx.vars[var], {ref, type})}
    else
      {{:=, meta, [target, converted]}, %{ctx | vars: Map.delete(ctx.vars, var)}}
    end
  end

  defp statement(expression, ctx) do
    case unpipe(expression) do
      {:clock_domain, meta, [name, options]} ->
        {nil, EHLS.Error.at(meta[:line], fn -> declare_domain(name, options, ctx) end)}

      {:output, _, [source, target]} -> {nil, connect(source, target, [], ctx)}
      {:output, meta, [source, target, options]} -> {nil, EHLS.Error.at(meta[:line], fn -> connect(source, target, options, ctx) end)}
      _ -> stream_bridges(expression, ctx)
    end
  end

  defp stream_bridges(body, ctx) do
    {body, ctx} = if ctx.builtin_to_stream?, do: event_stream_source(body, ctx), else: {body, ctx}

    body =
      Macro.prewalk(body, fn
        {:|>, _, [_, {:changes, _, [_]}]} = node ->
          unpipe(node)
        node -> node
      end)

    Macro.prewalk(body, ctx, fn
      {:to_stream, m, [_, _]}, %{builtin_to_stream?: true} = ctx ->
        nested_event_stream(m, ctx)

      {:|>, _, [_, {:to_stream, m, [_]}]}, %{builtin_to_stream?: true} = ctx ->
        nested_event_stream(m, ctx)

      {:changes, m, [source, edge]} = node, ctx ->
        if level_expression?(source, ctx) do
          unless edge in [:rising, :falling, :both],
            do: error(ctx, "unknown edge #{inspect(edge)}")

          {ref, type, ctx} = level(source, ctx)
          if type != {1, false}, do: error(ctx, "changes currently takes a u1 level")
          if not in_domain?(ref, :sys, ctx), do: error(ctx, "changes requires a :sys input; use cdc")

          unless Enum.at(ctx.nodes, ref).synchronous,
            do:
              error(
                ctx,
                "changes requires a synchronized level; use sync(:sys) on asynchronous inputs"
              )

          tap = tap_name(ctx)

          {{:level_changes, m, [tap, edge]},
           %{ctx | taps: ctx.taps ++ [%{name: tap, source: ref}]}}
        else
          {node, ctx}
        end

      node, ctx ->
        {node, ctx}
    end)
  end

  defp event_stream_source({:|>, _, [_, {:to_stream, _, [_]}]} = ast, ctx),
    do: event_stream_source(unpipe(ast), ctx)

  defp event_stream_source({:|>, meta, [source, stage]}, ctx) do
    {source, ctx} = event_stream_source(source, ctx)
    {{:|>, meta, [source, stage]}, ctx}
  end

  defp event_stream_source({:to_stream, m, [source, options]}, ctx) do
    EHLS.Error.at(m[:line], fn ->
      {depth, predicate} =
        with true <- is_list(options) and Keyword.keyword?(options),
             {:ok, opts} <- Keyword.validate(options, [:buffer, :overflow, :when]),
             :drop <- opts[:overflow],
             depth when is_integer(depth) and depth > 0 <- constant(opts[:buffer], ctx) do
          {depth, Keyword.fetch(opts, :when)}
        else
          _ -> error(ctx, "to_stream requires a positive buffer: depth and overflow: :drop")
        end

      unless level_expression?(source, ctx),
        do: error(ctx, "to_stream requires an FPGA event source or a clocked signal")

      {ref, type, ctx} = value(source, ctx)
      {tap, payload, ctx} = stream_tap(ref, type, predicate, ctx)
      signed = match?({_, true}, payload)
      name = tap_name(ctx)
      stage = {:hw__event_stream, Keyword.put(m, :event_type, payload), [name, depth, signed]}
      {stage, %{ctx | taps: ctx.taps ++ [Map.merge(tap, %{name: name, source: ref})]}}
    end)
  end

  defp event_stream_source(ast, ctx), do: {ast, ctx}

  # sys_only: to_stream's (a package's source takes a tap in any domain: the tap's domain:, if not :sys)
  defp stream_tap(ref, given, predicate, ctx, sys_only \\ true)

  defp stream_tap(ref, {:event, type}, :error, ctx, sys_only) do
    check_stream_fields(type, ctx)
    domain = domain(ref, ctx)
    if sys_only and domain != :sys, do: error(ctx, "cross the event to :sys with cdc before to_stream")
    {tap_domain(%{}, domain), type, ctx}
  end

  defp stream_tap(_ref, {:event, _}, {:ok, _}, ctx, _),
    do: error(ctx, "to_stream when: selects cycles on a clocked signal; omit when: for an event")

  defp stream_tap(ref, type, {:ok, predicate}, ctx, sys_only) do
    check_stream_fields(type, ctx)
    clock = Enum.at(ctx.nodes, ref)[:clock]

    unless clock == :sys or (clock != nil and not sys_only),
      do: error(ctx, "to_stream when: requires a clocked signal; use to_clocked(:sys)")

    {condition, ctx} =
      case predicate do
        {:&, _, _} ->
          function = stream_predicate(predicate, type, ctx)
          module = circuit_name(ctx)
          ctx.emit.(module, function, ctx.functions, [])
          node = %{op: :comb, module: module, source: ref, input_fields: field_widths(type, ctx)}
          {condition, _, ctx} = add(ctx, node, {1, false})
          {condition, ctx}

        # a u1 signal of the same clock: the cycles it is 1 in (e.g. a valid beside the data)
        signal ->
          {condition, given, ctx} = value(signal, ctx)

          unless given == {1, false} and (Enum.at(ctx.nodes, condition)[:clock] == clock or constant?(condition, ctx)),
            do: error(ctx, "when: a &predicate/1 or a u1 clocked signal of #{inspect(clock)}, got #{show(given)}")

          {condition, ctx}
      end

    {tap_domain(%{condition: condition}, clock), type, ctx}
  end

  defp stream_tap(ref, type, :error, ctx, _) do
    check_stream_fields(type, ctx)
    if Enum.at(ctx.nodes, ref)[:clock] == :sys,
      do: error(ctx, "to_stream from a clocked signal requires when: &predicate/1")

    error(ctx, "to_stream requires an FPGA event source or a clocked signal")
  end

  defp tap_domain(tap, :sys), do: tap
  defp tap_domain(tap, domain), do: Map.put(tap, :domain, domain)

  # the ready: levels read (input(name[, clock: domain])), each where its source is output
  # (ref: the input node about to be added)
  defp ready_reads(names, domain, ctx) do
    reads = for name <- List.flatten([names]), match?(%{ready: _}, ctx.ports[name]), do: {name, domain, length(ctx.nodes)}
    %{ctx | ready_reads: ctx.ready_reads ++ reads}
  end

  # the nodes a node's value comes from, itself included
  defp ancestors(ref, ctx, seen \\ MapSet.new())
  defp ancestors(nil, _ctx, seen), do: seen

  defp ancestors(ref, ctx, seen) do
    if MapSet.member?(seen, ref) do
      seen
    else
      node = Enum.at(ctx.nodes, ref)
      Enum.reduce([node[:source] | List.wrap(node[:sources])], MapSet.put(seen, ref), &ancestors(&1, ctx, &2))
    end
  end

  defp check_ready_reads(ctx) do
    # a source that waits: the circuits that output to it hold the word until it is taken, so they read its ready, and
    # what they offer (the word or its when:) comes from it
    for {name, %{source: %{ready: ready}, ports: [port]}} <- ctx.ports, ready != nil,
        tap = Enum.find(ctx.taps, &(&1.name == source_tap(port))) do
      reaches = ancestors(tap.source, ctx, ancestors(tap[:condition], ctx))

      unless Enum.any?(ctx.ready_reads, fn {n, _, ref} -> n == ready and MapSet.member?(reaches, ref) end),
        do: error(ctx, "the source #{inspect(name)} waits (ready: #{inspect(ready)}): read input(#{inspect(ready)}) where it is output, " <>
                       "and hold the word until it is 1 (the word or its when: from it)")
    end

    for {name, domain, _} <- ctx.ready_reads do
      source = ctx.ports[name].ready
      tap = Enum.find(ctx.taps, &(&1.name == source_tap(hd(ctx.ports[source].ports))))

      cond do
        tap == nil ->
          error(ctx, "input(#{inspect(name)}), the ready: of the source #{inspect(source)}: read it in the definstance that outputs to #{inspect(source)}")

        Map.get(tap, :domain, :sys) != domain ->
          error(ctx, "input(#{inspect(name)}) is read in #{inspect(domain)}, the source #{inspect(source)} is output in " <>
                       "#{inspect(Map.get(tap, :domain, :sys))}: read it there (clock: #{inspect(Map.get(tap, :domain, :sys))})")

        true ->
          :ok
      end
    end
  end

  defp check_stream_fields(type, ctx) do
    if Enum.any?(field_widths(type, ctx), &(&1 > 32)),
      do: error(ctx, "to_stream supports scalar payloads up to 32 bits and tuples of those fields")
  end

  defp stream_predicate({:&, _, [{:/, _, [{name, _, scope}, 1]}]}, type, ctx)
       when is_atom(name) and is_atom(scope) do
    case ctx.functions[name] do
      %{params: [{_, ^type}], ret: {1, false}} = function -> function
      _ -> error(ctx, "to_stream predicate must accept #{show(type)} and return u1")
    end
  end

  defp stream_predicate(_predicate, _type, ctx),
    do: error(ctx, "to_stream when: expects a local &predicate/1")

  defp nested_event_stream(meta, ctx) do
    EHLS.Error.at(meta[:line], fn ->
      error(ctx, "bind the result of to_stream to a stream variable before using it as an argument")
    end)
  end

  defp tap_name(ctx), do: :"#{inspect(ctx.caller.module)}.#{ctx.name}.#{length(ctx.taps)}"

  defp level_expression?(expression, ctx) do
    {_, found?} =
      Macro.prewalk(expression, false, fn
        {:input, _, args} = node, _ when length(args) in [1, 2] ->
          {node, true}

        {:reset, _, [clock]} = node, _ when is_atom(clock) ->
          {node, true}

        {:"::", _, [_, _]} = node, _ ->
          {node, true}

        {var, _, scope} = node, found? when is_atom(var) and is_atom(scope) ->
          {node, found? or Map.has_key?(ctx.vars, var)}

        node, found? ->
          {node, found? or accept_conversion?(unpipe_call(node))}
      end)

    found?
  end

  defp context(name, caller, functions, instances, describe, emit) do
    %{
      caller: caller,
      functions: functions,
      instances: instances,
      describe: describe,
      emit: emit,
      ports: Module.get_attribute(caller.module, :hw_endpoint_ports) || %{},
      nodes: [],
      outputs: [],
      input_names: %{},
      taps: [],
      # the ready: levels of sources the circuits read: [{name, domain}] (checked against the sources' outputs)
      ready_reads: [],
      pending: [],
      domains: %{},
      # a declared domain's clock endpoint (for cdc mode: :related: the package's related clocks)
      domain_clocks: %{},
      vars: %{},
      used: MapSet.new(),
      name: name
    }
  end

  defp write(ctx) do
    if dir = EHLS.out_dir(ctx.caller.module) do
      module = inspect(ctx.caller.module)
      key = EHLS.kernel_name(module, ctx.name)
      File.mkdir_p!(dir)

      File.write!(
        Path.join(dir, key <> ".wiring"),
        JSON.encode!(%{
          name: "#{module}.#{ctx.name}",
          merge_registers: EHLS.merge_registers?(),
          domains: ctx.domains,
          nodes: ctx.nodes,
          outputs: ctx.outputs,
          taps: ctx.taps
        })
      )
    end
  end

  defp unpipe({:|>, _, [left, right]}), do: Macro.pipe(left, right, 0)
  defp unpipe(other), do: other

  defp connect(source, target, options, ctx) do
    case is_atom(target) && ctx.ports[target] do
      %{source: spec, ports: [port]} ->
        source_connect(source, target, port, spec, options, ctx)

      _ ->
        if options != [], do: error(ctx, "output #{inspect(target)} takes no options (when: is for a package's source)")
        level_connect(source, target, ctx)
    end
  end

  # a package's source block (EHLS.Blocks endpoints/1): the events go into its FIFO, the pipeline that names the
  # block takes them (the SoC backend finds the tap by the package's name and the block's)
  defp source_connect(source, target, port, %{fields: fields} = spec, options, ctx) do
    ready = spec[:ready]

    predicate =
      case Keyword.keyword?(options) && Keyword.validate(options, [:when]) do
        {:ok, opts} -> Keyword.fetch(opts, :when)
        _ -> error(ctx, "output #{inspect(target)}: the only option is when: &predicate/1")
      end

    type = case Enum.map(fields, &List.to_tuple/1) do
      [one] -> one
      many -> {:tuple, many}
    end

    if Enum.any?(ctx.taps, &(&1.name == source_tap(port))),
      do: error(ctx, "the source #{inspect(target)} is already driven")

    {ref, given, ctx} = value(source, ctx)

    case {given, predicate} do
      # (an event cannot wait: it is gone the next cycle)
      {{:event, _}, _} when ready != nil ->
        error(ctx, "output #{inspect(target)}, a source that waits (ready: #{inspect(ready)}), takes a clocked signal with when:, held until it is taken, not an event")

      {{:event, _}, _} -> :ok
      {_, {:ok, _}} -> :ok
      _ -> error(ctx, "output #{inspect(target)}, a source block, takes an event (to_event), or a clocked signal with when: &predicate/1, got #{show(given)}")
    end

    # (in another domain than :sys: the source's FIFO crosses it)
    {tap, payload, ctx} = stream_tap(ref, given, predicate, ctx, false)

    unless flat_fields(payload) == flat_fields(type),
      do: error(ctx, "output #{inspect(target)} takes events of #{show(type)}, got #{show(payload)}")

    %{ctx | taps: ctx.taps ++ [Map.merge(tap, %{name: source_tap(port), source: ref})]}
  end

  defp flat_fields({:tuple, fields}), do: Enum.flat_map(fields, &flat_fields/1)
  defp flat_fields(scalar), do: [scalar]

  defp source_tap(%{provider: provider, name: name}), do: :"#{provider}.#{name}"

  defp level_connect(source, target, ctx) do
    {ref, type, ctx} = level(source, ctx)
    {ports, width, _} = ports(target, :out, ctx)

    # an output read in :sys (a package's register the CPU reads) takes a value of :sys, synchronized
    for name <- List.flatten([target]), ctx.ports[name][:clock] == :sys do
      cond do
        not in_domain?(ref, :sys, ctx) -> error(ctx, "output #{inspect(name)} is read in :sys; cross the value with cdc(:sys, ...)")
        not Enum.at(ctx.nodes, ref).synchronous -> error(ctx, "output #{inspect(name)} is read in :sys; synchronize the value with sync(:sys)")
        true -> :ok
      end
    end

    unless type == {width, false} or (match?({:tuple, _}, type) and packed_width(type, ctx) == width),
      do: error(ctx, "output #{inspect(target)} expects u#{width}, got #{show(type)}")

    # a tuple spread over a list with endpoints wider than a bit: its fields (or all its scalars) one endpoint
    # each, in order (single-bit pins take the packed bits, as a group does)
    with {:tuple, fields} <- type,
         [_ | _] <- target,
         widths = Enum.map(target, fn name -> elem(ports(name, :out, ctx), 1) end),
         true <- Enum.any?(widths, &(&1 > 1)) do
      unless Enum.map(fields, &packed_width(&1, ctx)) == widths or field_widths(type, ctx) == widths,
        do: error(ctx, "output #{inspect(target)} takes #{Enum.map_join(widths, ", ", &"u#{&1}")} in order, got #{show(type)}")
    end

    for name <- List.flatten([target]), is_atom(name), ctx.ports[name][:pad] != nil, not constant?(ref, ctx),
        do: pad_domain!(name, domain(ref, ctx), ctx)
    output = %{ports: ports, source: ref}

    # a wire (EHLS.Blocks endpoints/1) is read on its driver's clock, in the same cycle: what drives it is clocked
    # there; the wires it is from, in the same cycle, for gen_manifest's check of loops
    output =
      if Enum.any?(List.flatten([target]), &match?(%{inner: true}, ctx.ports[&1])) do
        node = Enum.at(ctx.nodes, ref)

        unless node.synchronous,
          do: error(ctx, "output #{inspect(target)} drives a wire: give it a clocked signal (to_clocked, a step's output)")

        # (each endpoint its bits of the value, in order: the wires each is from)
        {through, _} =
          Enum.map_reduce(ports, 0, fn %{name: name}, at ->
            {_, width, _} = ports(name, :out, ctx)
            {wires, _} = wires_through(ref, {at, at + width}, ctx, MapSet.new())
            {Enum.uniq(wires), at + width}
          end)

        # (a constant: read on any clock)
        if constant?(ref, ctx),
          do: Map.merge(output, %{constant: true, through: through}),
          else: Map.merge(output, %{domain: domain(ref, ctx), through: through})
      else
        output
      end

    %{ctx | outputs: ctx.outputs ++ [output]}
  end

  # the wires bits lo..hi-1 of a node's value come from in the same cycle: back through what has no register, by the bits
  # of tuples and the fields of a step with output: :comb its logic gives from its input
  defp wires_through(ref, {lo, hi} = bits, ctx, seen) do
    if MapSet.member?(seen, {ref, bits}) do
      {[], seen}
    else
      seen = MapSet.put(seen, {ref, bits})
      node = Enum.at(ctx.nodes, ref)
      whole = fn source -> {0, Enum.at(ctx.nodes, source).width} end

      op = if node.op == :clocked_transform and node[:output] == :comb, do: :comb_step, else: node.op

      case op do
        :input ->
          {wires, _} =
            # (by the endpoints the input names, each its width: a wire or a pad is one port of its own name)
            Enum.flat_map_reduce(ctx.input_names[ref], 0, fn name, at ->
              %{width: width} = endpoint = ctx.ports[name]
              {if(match?(%{inner: true}, endpoint) and at < hi and lo < at + width, do: [hd(endpoint.ports)], else: []), at + width}
            end)

          {wires, seen}

        :tuple ->
          {parts, _} =
            Enum.zip(node.sources, node.fields)
            |> Enum.map_reduce(0, fn {source, width}, at ->
              part = if at < hi and lo < at + width, do: [{source, {max(lo, at) - at, min(hi, at + width) - at}}], else: []
              {part, at + width}
            end)

          through(List.flatten(parts), ctx, seen)

        op when op in [:to_clocked, :to_value] ->
          through([{node.source, bits}], ctx, seen)

        :comb when is_map_key(node, :from_input) ->
          from_fields(node, bits, ctx, seen)

        op when op in [:to_event, :comb] ->
          through([{node.source, whole.(node.source)}], ctx, seen)

        :comb_step ->
          from_fields(node, bits, ctx, seen)

        _ ->
          {[], seen}
      end
    end
  end

  # (a function or step: the bits of its input the overlapped fields of its output come from)
  defp from_fields(node, {lo, hi}, ctx, seen) do
    starts = Enum.scan([0 | node.input_fields], &+/2)

    {fields, _} =
      Enum.zip(node.output_fields, node.from_input)
      |> Enum.flat_map_reduce(0, fn {width, from}, at -> {if(at < hi and lo < at + width, do: from, else: []), at + width} end)

    parts = for k <- Enum.uniq(fields), do: {node.source, {Enum.at(starts, k), Enum.at(starts, k) + Enum.at(node.input_fields, k)}}
    through(parts, ctx, seen)
  end

  # the input fields (by index) each output field of an emitted module comes from (EHLS.MLIR.lane_inputs, its arguments
  # the input's fields first): all of them if not known
  defp input_lanes(module, outputs, inputs) do
    case Process.delete({EHLS.MLIR, :lane_inputs, module}) do
      lanes when is_list(lanes) and length(lanes) >= outputs ->
        for lane <- Enum.take(lanes, outputs), do: lane |> Enum.filter(&(&1 < inputs)) |> Enum.sort()

      _ ->
        List.duplicate(Enum.to_list(0..(inputs - 1)//1), outputs)
    end
  end

  defp through(parts, ctx, seen) do
    Enum.reduce(parts, {[], seen}, fn {source, bits}, {acc, seen} ->
      {more, seen} = wires_through(source, bits, ctx, seen)
      {acc ++ more, seen}
    end)
  end

  defp value({:|>, _, _} = ast, ctx), do: value(unpipe(ast), ctx)

  defp value({:input, _, [names]}, ctx) do
    pad_read!(names, :sys, ctx)
    {ports, width, synchronous} = ports(names, :in, ctx)
    {ref, type, ctx} = add(ready_reads(names, :sys, ctx), %{op: :input, ports: ports, synchronous: synchronous}, {width, false})
    {ref, type, put_in(ctx.input_names[ref], List.flatten([names]))}
  end

  defp value({:input, meta, [names, [clock: clock]]}, ctx) do
    EHLS.Error.at(meta[:line], fn ->
      require_domain(clock, ctx)
      pad_read!(names, clock, ctx)
      {ports, width, synchronous} = ports(names, :in, ctx)

      # a port in :sys (e.g. a package's register) is not another domain's: cross it with cdc
      for name <- List.flatten([names]), clock != :sys, ctx.ports[name][:clock] == :sys,
          do: error(ctx, "input #{inspect(name)} is in :sys; cross it to #{inspect(clock)} with cdc")

      if clock == :sys and not synchronous,
        do: error(ctx, "input clock: :sys requires a port already synchronized to :sys; use sync(:sys)")
      {ref, type, ctx} =
        add(ready_reads(names, clock, ctx), %{op: :input, ports: ports, domain: clock, synchronous: true}, {width, false})

      {ref, type, put_in(ctx.input_names[ref], List.flatten([names]))}
    end)
  end

  defp value({:{}, meta, [_, _ | _] = members}, ctx),
    do: EHLS.Error.at(meta[:line], fn -> tuple_value(members, ctx) end)

  defp value({first, second}, ctx), do: tuple_value([first, second], ctx)

  defp value({:cdc, meta, [source, clock, options]}, ctx) do
    EHLS.Error.at(meta[:line], fn -> crossing(source, clock, options, ctx) end)
  end

  defp value({:transform, _, [source, reset, {:&, _, [{:/, _, [{name, _, scope}, 2]}]} | options]}, ctx)
       when is_atom(name) and is_atom(scope) do
    {ref, input, ctx} = value(source, ctx)
    input_fields = transform_input_fields(input, ctx)

    clock = Enum.at(ctx.nodes, ref)[:clock]
    unless clock, do: error(ctx, "clocked transform requires a clocked signal; use to_clocked for a synchronized value")

    # memory: [:bank], tuples of the state in block RAM (EHLS.ClockedMemory): the step as the circuit sees it
    {mems, shared, options} = memory_option(options, ctx)
    {function, reset, memories} = clocked_memories(ctx.functions[name], mems, shared, reset, name, ctx)

    case function do
      %{params: [{_, ^input}, {_, state}],
        ret: {:tuple, [output, state]}} = function ->
        module = circuit_name(ctx)
        state_reset = reset_value(reset, state, "initial state", ctx)
        {comb?, options} = transform_output(options, ctx)
        no_reset_to_follow!(options, clock, "transform", ctx)
        {kept?, options} = transform_reset(options, ctx)
        {roms, options} = rom_option(options, ctx)
        output_reset = initial(options, output, ctx)
        known = Map.new(memories, &{&1.attr, %{values: &1.init, type: &1.type}})

        roms =
          if roms == [] and memories == [],
            do: [],
            # (a memory the step only writes, shared with the CPU, is no table of it)
            else: %{tables: roms ++ for(m <- memories, m.shared == nil or m.shared.mode == :w, do: m.attr), known: known,
                    who: "definstance #{ctx.name}: transform(&#{name}/2, #{transform_places(roms, mems, shared)})"}

        {body, placed} = ctx.emit.(module, function, ctx.functions, roms)
        # a memory's write {we, addr, data} drives its write port (never a register): read whole, at its declared widths
        writes = memory_writes(memories, state)
        {stored, stored_reset} = state_registers(module, body, function, state, state_reset, ctx, Map.keys(writes.leaves))

        # (output: :comb: the input fields each output field comes from in the same cycle, by the step's logic)
        from_input = input_lanes(module, length(field_widths(output, ctx)), length(input_fields))

        node = %{
          op: :clocked_transform,
          source: ref,
          clock: clock,
          module: module,
          from_input: from_input,
          initial: output_reset,
          state_width: Enum.sum(stored),
          state_fields: stored,
          output_fields: field_widths(output, ctx),
          input_fields: input_fields,
          state_initial: stored_reset
        }

        leaves = EHLS.Range.leaves(state)

        node =
          if placed == [],
            do: node,
            else: Map.put(node, :roms, Enum.map(placed, &rom_node(&1, leaves, stored, writes, memories, ctx)))
        # the memories shared with the CPU: the package's memory, a read port or a write port in the step's domain
        # (a read is in roms too, an input of the step's circuit); field: the leaf of the part's write {we, addr, data}
        node =
          case for(%{shared: %{} = e, name: m} <- memories,
                   do: %{provider: e.provider, name: e.endpoint, side: (if e.mode == :w, do: :read, else: :write),
                         field: writes.at[m].field}) do
            [] -> node
            list -> Map.put(node, :shared, list)
          end

        node = if comb?, do: Map.put(node, :output, :comb), else: node
        add(ctx, if(kept?, do: Map.put(node, :reset, false), else: node), output)

      _ ->
        error(ctx, "clocked transform expects a typed #{name}/2 step returning {output, next_state}")
    end
  end

  defp value({:transform, _, [_, _, _ | _]}, ctx),
    do: error(ctx, "clocked transform expects an initial state, a local &step/2, and optional initial: output")

  defp value({:to_value, _, [source]}, %{functions: functions, instances: instances} = ctx)
       when not is_map_key(functions, :to_value) and not is_map_key(instances, :to_value) do
    {ref, type, ctx} = level(source, ctx)

    unless Enum.at(ctx.nodes, ref)[:clock],
      do: error(ctx, "to_value() requires a clocked signal")

    add(ctx, %{op: :to_value, source: ref}, type)
  end

  defp value({:to_clocked, meta, [source, clock | args]}, ctx) do
    EHLS.Error.at(meta[:line], fn ->
      require_domain(clock, ctx)

      case args do
        [options] when is_list(options) ->
          if Keyword.keyword?(options) and Keyword.has_key?(options, :type) do
            if clock != :sys, do: error(ctx, "stream to_clocked uses :sys; cross with cdc")
            stream_hold(source, options, meta, :clocked, ctx)
          else
            clock_value_or_event(source, clock, args, ctx)
          end

        [] ->
          clock_value_or_event(source, clock, args, ctx)

        _ ->
          error(ctx, "to_clocked expects a domain and an options keyword list")
      end
    end)
  end

  defp value({:to_event, meta, [source, options]}, ctx) do
    EHLS.Error.at(meta[:line], fn ->
      if is_list(options) and Keyword.keyword?(options) and options[:on] == :accept do
        stream_hold(source, Keyword.delete(options, :on), meta, :event, ctx)
      else
        change_event(source, options, ctx)
      end
    end)
  end

  defp value({:to_value, meta, [source, options]}, ctx) when is_list(options) do
    if Keyword.keyword?(options) and Keyword.has_key?(options, :type) do
      EHLS.Error.at(meta[:line], fn -> stream_hold(source, options, meta, :value, ctx) end)
    else
      sampled_or_event_value(source, options, meta, ctx)
    end
  end

  defp value({:to_value, meta, [source, options]}, ctx),
    do: sampled_or_event_value(source, options, meta, ctx)

  defp value({:sync, _, [source, :sys]}, ctx) do
    {ref, type, ctx} = level(source, ctx)
    if type != {1, false}, do: error(ctx, "sync(:sys) requires a single-bit level")
    if not in_domain?(ref, :sys, ctx), do: error(ctx, "use cdc(:sys, mode: :bit) to cross a named domain")
    add(ctx, %{op: :sync, source: ref, clock: :sys, synchronous: true}, type)
  end

  defp value({:reg, meta, [source, clock | options]}, ctx) do
    EHLS.Error.at(meta[:line], fn ->
      require_domain(clock, ctx)
      {ref, type, ctx} = level(source, ctx)
      if not in_domain?(ref, clock, ctx), do: error(ctx, "reg cannot cross clock domains; use cdc")
      no_reset_to_follow!(options, clock, "reg", ctx)
      {reset?, options} = reg_reset(options, ctx)

      # (in a domain without a reset there is no reset to wait for: reset: false is what every register there is)
      if not reset? and resets?(clock, ctx) and Enum.at(ctx.nodes, ref)[:clock],
        do: error(ctx, "reg reset: false takes a value; a clocked signal is available again only after reset")
      node = %{op: :reg, source: ref, initial: initial(options, type, ctx)}
      # (a constant's register is in the domain named)
      node = if constant?(ref, ctx) and clock != :sys, do: Map.put(node, :domain, clock), else: node
      add(ctx, if(reset?, do: node, else: Map.put(node, :reset, false)), type)
    end)
  end

  # an integer constant as a level, with its type: 7500 :: u16, {0, 0} :: {u1, u7} (a module attribute too). A
  # constant (this, a function of constants, a tuple of them) is in every domain: in_domain?/3
  defp value({:"::", meta, [literal, type_ast]}, ctx) do
    EHLS.Error.at(meta[:line], fn ->
      type =
        constant_type(type_ast) ||
          error(ctx, "#{Macro.to_string(type_ast)}: a constant's type is u1..u64 or s1..s64, or a tuple of them")

      bits = reset_value(literal, type, "the constant #{Macro.to_string(literal)}", ctx)
      add(ctx, %{op: :const, value: bits, synchronous: true, constant: true}, type)
    end)
  end

  # a domain's reset as a level of that domain (1 while it is in reset), for a step that keeps part of its state
  # through the reset (reset: false) and clears the rest itself
  defp value({:reset, meta, [clock]}, ctx) when is_atom(clock) do
    EHLS.Error.at(meta[:line], fn ->
      require_domain(clock, ctx)
      unless resets?(clock, ctx), do: error(ctx, "reset(#{inspect(clock)}): the domain has no reset")
      node = if clock == :sys, do: %{op: :reset}, else: %{op: :reset, domain: clock}
      add(ctx, Map.put(node, :synchronous, true), {1, false})
    end)
  end

  defp value({:sample, _, [{:ticks, _, [rate]}, source | options]}, ctx),
    do: sampled_value(level(source, ctx), rate, options)

  defp value({name, _, [source]}, ctx) when is_atom(name) do
    {ref, type, ctx} = level(source, ctx)

    {f, ctx} =
      case ctx.instances do
        %{^name => {args, [], body}} ->
          if MapSet.member?(ctx.used, name),
            do: error(ctx, "named level instance #{name} is already connected")

          lvl = ctx.describe.(name, args, body)

          case lvl do
            %{args: [{arg, arg_type, _, _}], ret: ret} ->
              {EHLS.Inline.describe([{arg, arg_type}], ret, lvl.body),
               %{ctx | used: MapSet.put(ctx.used, name)}}

            _ ->
              error(ctx, "#{name}/1 must take one scalar level")
          end

        _ ->
          {ctx.functions[name] ||
             error(ctx, "#{name}/1 is not a combinational function or a pure level instance"),
           ctx}
      end

    case f do
      %{params: [{_, ^type}], ret: ret} ->
        module = circuit_name(ctx)
        ctx.emit.(module, f, ctx.functions, [])
        inputs = field_widths(type, ctx)
        outputs = field_widths(ret, ctx)

        node = %{op: :comb, module: module, source: ref, input_fields: inputs, output_fields: outputs,
                 from_input: input_lanes(module, length(outputs), length(inputs))}
        add(ctx, node, ret)

      %{params: [{_, expected}]} ->
        error(
          ctx,
          "#{name}/1 expects #{show(expected)}, got #{show(type)}"
        )

      _ ->
        error(ctx, "#{name}/1 must take and return one value")
    end
  end

  defp value({name, _, scope}, ctx) when is_atom(name) and is_atom(scope) do
    {ref, type} = ctx.vars[name] || error(ctx, "unknown level #{name}")
    {ref, type, ctx}
  end

  defp value(ast, ctx), do: error(ctx, "cannot use #{Macro.to_string(ast)} as a level")

  # transform's rom: [:t, ...] (the tables the step reads in block RAM) taken out of its options
  defp rom_option([opts], ctx) when is_list(opts) do
    case Keyword.fetch(opts, :rom) do
      :error ->
        {[], [opts]}

      {:ok, ts} ->
        opts = Keyword.delete(opts, :rom)

        unless is_list(ts) and ts != [] and Enum.all?(ts, &is_atom/1) and ts == Enum.uniq(ts),
          do: error(ctx, "rom: takes the tables by name, rom: [:art]")

        {ts, [opts]}
    end
  end

  defp rom_option(options, _ctx), do: {[], options}

  # a table in block RAM, for the backend: the state's field its address, its words (two's complement), and the
  # width of its address (the field's low bits, as the table's index wraps). The step reads the field's register
  # zero-extended to its declared type: a signed field kept whole is then sign-extended to the address, as on the CPU
  # (-1 reads the last entry of a power of two); one narrowed (EHLS.Range) holds no sign to extend.
  defp rom_node(%{table: t, type: {width, _}, field: field, values: values}, declared, stored, writes, memories, ctx) do
    {w, signed} = Enum.at(declared, field)
    memory = Enum.find(memories, &(&1.attr == t))
    label = if memory, do: memory.name, else: t

    # a memory's read index never past its tuple (in registers such a read is no word of it; on the CPU it raises)
    if memory && (signed or w > memory.address_width),
      do: error(ctx, "transform(..., memory: [:#{label}]): #{label} is read at a field of type #{if signed, do: "s", else: "u"}#{w}: " <>
                     "an index of a memory is unsigned, at most #{memory.address_width} bits for its #{memory.depth} words")

    node =
      %{name: "#{inspect(ctx.caller.module)}.#{ctx.name}.#{label}", field: field, width: width,
        depth: length(values), address_width: EHLS.Table.address_width(length(values)),
        sign_extend: signed and Enum.at(stored, field) == w,
        init: Enum.map(values, &EHLS.unsigned(&1, width))}

    # a memory: written from the step's next state, at its leaves {we, addr, data}; one shared with the CPU is the
    # package's (read only: the CPU writes it)
    cond do
      memory && memory.shared -> Map.put(node, :shared, %{provider: memory.shared.provider, name: memory.shared.endpoint})
      memory -> Map.put(node, :write, writes.at[memory.name])
      true -> node
    end
  end

  # memory: [:bank, tx: :tx_buf, ...]: the names of tuples of the state to place in block RAM; part: endpoint, one
  # shared with the CPU (a memory endpoint of a package, EHLS.Blocks endpoints/1)
  defp memory_option([opts], ctx) when is_list(opts) do
    case Keyword.fetch(opts, :memory) do
      :error ->
        {[], %{}, [opts]}

      {:ok, ms} ->
        valid? = fn
          m when is_atom(m) -> true
          {m, e} -> is_atom(m) and is_atom(e)
          _ -> false
        end

        names = if is_list(ms), do: Enum.map(ms, fn {m, _} -> m; m -> m end), else: []

        unless is_list(ms) and ms != [] and Enum.all?(ms, valid?) and names == Enum.uniq(names),
          do: error(ctx, "memory: takes the state's tuples by name, memory: [:bank], or a memory of a package, memory: [tx: :tx_buf]")

        shared = for {m, e} <- ms, into: %{}, do: {m, e}
        {names, shared, [Keyword.delete(opts, :memory)]}
    end
  end

  defp memory_option(options, _ctx), do: {[], %{}, options}

  defp clocked_memories(function, [], _shared, reset, _name, _ctx), do: {function, reset, []}
  defp clocked_memories(nil, _mems, _shared, reset, _name, _ctx), do: {nil, reset, []}

  defp clocked_memories(function, mems, shared, reset, name, ctx) do
    who = "transform(&#{name}/2, memory: #{inspect(Enum.map(mems, &if(e = shared[&1], do: {&1, e}, else: &1)))})"

    shared =
      Map.new(shared, fn {m, e} ->
        case ctx.ports[e] do
          %{memory: mem, ports: [%{provider: provider}]} ->
            blocks = Module.get_attribute(ctx.caller.module, :hw_blocks) || []
            package = Enum.find(blocks, &(function_exported?(&1, :gateware, 0) and &1.gateware() == provider))

            unless package && function_exported?(package, :circuits, 0) && ctx.caller.module in package.circuits(),
              do: error(ctx, "#{who}: the memory #{inspect(e)} is #{inspect(package)}'s: a part of a step of its own circuits (circuits/0)")

            {m, Map.merge(mem, %{endpoint: e, provider: provider})}

          nil ->
            error(ctx, "#{who}: no memory #{inspect(e)} among the packages' endpoints")

          _ ->
            error(ctx, "#{who}: the endpoint #{inspect(e)} is no memory ({:memory, mode, type, depth} in endpoints/1)")
        end
      end)

    try do
      EHLS.ClockedMemory.lower(function, mems, reset, ctx.caller.module, who, shared)
    rescue
      e in ArgumentError -> error(ctx, Exception.message(e))
    end
  end

  defp transform_places(roms, mems, shared) do
    mems = Enum.map(mems, &if(e = shared[&1], do: {&1, e}, else: &1))
    [rom: roms, memory: mems] |> Enum.reject(&(elem(&1, 1) == [])) |> Enum.map_join(", ", fn {k, v} -> "#{k}: #{inspect(v)}" end)
  end

  # each memory's write {we, addr, data}: the leaf of its we among the state's scalars; leaves: those three
  defp memory_writes(memories, {:tuple, parts}) do
    at =
      Map.new(memories, fn %{name: m, part: k} ->
        before = parts |> Enum.take(k) |> Enum.map(&length(EHLS.Range.leaves(&1))) |> Enum.sum()
        {m, %{field: before}}
      end)

    leaves = for {_, %{field: f}} <- at, k <- f..(f + 2), into: %{}, do: {k, true}
    %{at: at, leaves: leaves}
  end

  defp memory_writes([], _state), do: %{at: %{}, leaves: %{}}

  defp clock_value_or_event(source, clock, options, ctx) do
    case value(source, ctx) do
      {ref, {:event, type}, ctx} ->
        if not in_domain?(ref, clock, ctx), do: error(ctx, "to_clocked cannot cross clock domains; use cdc")
        result = {:tuple, [{1, false}, type]}
        node = %{op: :clock_event, source: ref, clock: clock, initial: initial(options, type, ctx)}
        add(ctx, node, result)

      {ref, type, ctx} when options in [[], [[]]] ->
        node = Enum.at(ctx.nodes, ref)

        unless node.synchronous and in_domain?(ref, clock, ctx),
          do: error(ctx, "to_clocked requires a synchronized value in that domain; use sync or cdc")

        cond do
          node[:clock] == clock -> {ref, type, ctx}
          # (a constant, clocked in the domain named)
          constant?(ref, ctx) and clock != :sys -> add(ctx, %{op: :to_clocked, source: ref, clock: clock, domain: clock}, type)
          true -> add(ctx, %{op: :to_clocked, source: ref, clock: clock}, type)
        end

      _ ->
        error(ctx, "to_clocked takes no options for synchronized values; a stream requires type:")
    end
  end

  # {a, b, ...}: values of one domain side by side, the first field in the least-significant bits; clocked
  # when every field is clocked, available when every field is
  defp tuple_value(members, ctx) do
    {fields, ctx} =
      Enum.map_reduce(members, ctx, fn member, ctx ->
        {ref, type, ctx} = level(member, ctx)
        {{ref, type}, ctx}
      end)

    nodes = Enum.map(fields, fn {ref, _} -> Enum.at(ctx.nodes, ref) end)
    # (a constant is in every domain, and no clocked signal: the other fields decide both; a tuple of constants is one)
    signals = for {{ref, _}, node} <- Enum.zip(fields, nodes), node[:constant] != true, do: {ref, node}

    domain =
      case Enum.uniq(Enum.map(signals, fn {ref, _} -> domain(ref, ctx) end)) do
        [] -> :sys
        [domain] -> domain
        _ -> error(ctx, "the fields of a tuple must be in one clock domain; cross with cdc")
      end

    node = %{op: :tuple, sources: Enum.map(fields, &elem(&1, 0)),
             fields: Enum.map(fields, fn {_, type} -> packed_width(type, ctx) end),
             synchronous: Enum.all?(nodes, & &1.synchronous)}
    node = if domain == :sys, do: node, else: Map.put(node, :domain, domain)
    node = if signals == [], do: Map.put(node, :constant, true), else: node

    node =
      case Enum.uniq(Enum.map(signals, fn {_, n} -> n[:clock] end)) do
        [clock] when clock != nil -> Map.put(node, :clock, clock)
        _ -> node
      end

    add(ctx, node, {:tuple, Enum.map(fields, &elem(&1, 1))})
  end

  defp change_event(source, options, ctx) do
    edge =
      case options do
        [on: edge] when edge in [:change, :rising, :falling] -> edge
        _ -> error(ctx, "to_event expects on: :change, :rising, or :falling")
      end

    {ref, type, ctx} = level(source, ctx)

    unless Enum.at(ctx.nodes, ref).synchronous,
      do: error(ctx, "to_event requires a synchronized value")

    if edge != :change and type != {1, false},
      do: error(ctx, "rising and falling events require a u1 value")

    {event, _, ctx} = add(ctx, %{op: :to_event, source: ref, edge: edge}, type)
    {event, {:event, type}, ctx}
  end

  # reset: false, a register outside its domain's reset: it keeps capturing through reset, initial: only its value
  # at power-on (pad registers)
  defp reg_reset([opts], ctx) when is_list(opts) do
    unless Keyword.keyword?(opts), do: error(ctx, "reg options must be a keyword list")

    case Keyword.pop(opts, :reset, true) do
      {reset, rest} when is_boolean(reset) -> {reset, [rest]}
      {other, _} -> error(ctx, "reg reset: is true or false, got #{inspect(other)}")
    end
  end

  defp reg_reset(options, _ctx), do: {true, options}

  # output: :comb (the output from the current input and state, only the state registered) or :reg (the default)
  defp transform_output([opts], ctx) when is_list(opts) do
    unless Keyword.keyword?(opts), do: error(ctx, "transform options must be a keyword list")

    case Keyword.pop(opts, :output, :reg) do
      {:reg, rest} -> {false, [rest]}
      {:comb, rest} -> {true, [rest]}
      {other, _} -> error(ctx, "transform output: is :reg or :comb, got #{inspect(other)}")
    end
  end

  defp transform_output(options, _ctx), do: {false, options}

  # reset: false, the state outside the domain's reset (its initial value at power-on only)
  defp transform_reset([opts], ctx) when is_list(opts) do
    case Keyword.pop(opts, :reset, true) do
      {true, rest} -> {false, [rest]}
      {false, rest} -> {true, [rest]}
      {other, _} -> error(ctx, "transform reset: is true or false, got #{inspect(other)}")
    end
  end

  defp transform_reset(options, _ctx), do: {false, options}

  defp transform_input_fields({:event, _}, ctx), do: error(ctx, @event_value_error)
  defp transform_input_fields(type, ctx), do: field_widths(type, ctx)

  defp field_widths({width, signed}, _ctx) when width in 1..64 and is_boolean(signed), do: [width]

  defp field_widths({:tuple, [_ | _] = fields}, ctx),
    do: Enum.flat_map(fields, &field_widths(&1, ctx))

  defp field_widths(type, ctx),
    do: error(ctx, "expected a scalar or nonempty tuple of scalar fields, got #{inspect(type)}")

  defp packed_width(type, ctx), do: Enum.sum(field_widths(type, ctx))

  defp stream_hold(source, options, meta, mode, ctx) do
    keys = if mode == :event, do: [:type], else: [:type, :initial]

    with true <- is_list(options) and Keyword.keyword?(options),
         {:ok, opts} <- Keyword.validate(options, keys),
         {:ok, type} <- stream_type(opts[:type]) do
      {stream, ctx} = stream_bridges(source, ctx)

      if stream == source and level_expression?(source, ctx),
        do: error(ctx, "this conversion requires a stream source")

      name = :"#{inspect(ctx.caller.module)}.#{ctx.name}.hold.#{length(ctx.nodes)}"
      reset = initial([Keyword.delete(opts, :type)], type, ctx)
      metadata = Keyword.put(meta, :ehls_in, type)
      sink = {:|>, meta, [stream, {:hw__stream_hold, metadata, [name]}]}
      ctx = %{ctx | pending: ctx.pending ++ [sink]}
      node = %{op: :stream_hold, name: name, initial: reset, synchronous: true}
      node = if match?({:tuple, _}, type), do: Map.put(node, :fields, field_widths(type, ctx)), else: node
      node = if mode == :value, do: node, else: Map.put(node, :mode, mode)

      {ref, _, ctx} =
        add(ctx, if(mode == :clocked, do: Map.put(node, :clock, :sys), else: node), type)

      result =
        case mode do
          :value -> type
          :event -> {:event, type}
          :clocked -> {:tuple, [{1, false}, type]}
        end

      {ref, result, ctx}
    else
      {:error, _} when mode == :event ->
        error(ctx, "to_event(on: :accept) accepts only the type: option")

      _ ->
        error(ctx, "stream conversion requires type: for a scalar of up to 32 bits or a tuple of those fields")
    end
  end

  defp constant_type({name, _, scope}) when is_atom(name) and is_atom(scope) do
    with [_, sign, digits] <- Regex.run(~r/^([us])([1-9][0-9]?)$/, Atom.to_string(name)),
         width when width in 1..64 <- String.to_integer(digits) do
      {width, sign == "s"}
    else
      _ -> nil
    end
  end

  defp constant_type({:{}, _, [_ | _] = types}), do: constant_tuple_type(types)
  defp constant_type({a, b}), do: constant_tuple_type([a, b])
  defp constant_type(_), do: nil

  defp constant_tuple_type(types) do
    fields = Enum.map(types, &constant_type/1)
    if Enum.all?(fields), do: {:tuple, fields}
  end

  defp stream_type(type) when is_atom(type) do
    with [_, sign, digits] <- Regex.run(~r/^([us])([1-9][0-9]?)$/, Atom.to_string(type)),
         width when width in 1..32 <- String.to_integer(digits) do
      {:ok, {width, sign == "s"}}
    else
      _ -> :error
    end
  end

  defp stream_type({:{}, _, types}), do: stream_tuple_type(types)
  defp stream_type({a, b}), do: stream_tuple_type([a, b])
  defp stream_type(_), do: :error

  defp stream_tuple_type([_ | _] = types) do
    fields = Enum.map(types, &stream_type/1)

    if Enum.all?(fields, &match?({:ok, _}, &1)),
      do: {:ok, {:tuple, Enum.map(fields, &elem(&1, 1))}},
      else: :error
  end

  defp stream_tuple_type([]), do: :error

  defp sampled_or_event_value(source, options, meta, ctx) do
    EHLS.Error.at(meta[:line], fn ->
      with true <- Keyword.keyword?(options),
           {:ok, options} <- Keyword.validate(options, [:on, :initial]) do
        case Keyword.fetch(options, :on) do
          {:ok, {:ticks, _, [rate]}} ->
            reset = Keyword.delete(options, :on)
            input =
              level(source, ctx, "to_value with on: ticks(rate) requires a value; hold the event with to_value(initial: ...) first")

            {ref, type, ctx} = sampled_value(input, rate, [reset])
            add(ctx, %{op: :to_value, source: ref}, type)

          :error ->
            # Resolve the source type first so invalid upstream wiring keeps its diagnostic.
            case value(source, ctx) do
              {ref, {:event, type}, ctx} ->
                add(ctx, %{op: :event_hold, source: ref, initial: initial([options], type, ctx)}, type)

              _ when options != [] ->
                error(ctx, "initial: requires on: ticks(rate) or an event; use to_value() for a direct read")

              _ ->
                error(ctx, "use to_value() for a direct read or pass on: ticks(rate)")
            end

          _ ->
            error(ctx, "to_value expects on: ticks(rate)")
        end
      else
        _ -> error(ctx, "to_value accepts only on: and initial:")
      end
    end)
  end

  defp level(source, ctx) do
    level(source, ctx, @event_value_error)
  end

  defp level(source, ctx, event_error) do
    case value(source, ctx) do
      {_, {:event, _}, _} ->
        error(ctx, event_error)

      result ->
        result
    end
  end

  defp sampled_value({ref, type, ctx}, rate, options) do
    rate = constant(rate, ctx)

    unless is_integer(rate) and rate > 0,
      do: error(ctx, "ticks expects a positive integer rate")

    if not in_domain?(ref, :sys, ctx), do: error(ctx, "system ticks require a :sys input; use cdc")

    add(ctx, %{op: :sample, source: ref, rate: rate, initial: initial(options, type, ctx)}, type)
  end

  defp circuit_name(ctx),
    do: EHLS.kernel_name(inspect(ctx.caller.module), :"#{ctx.name}__wire_#{length(ctx.nodes)}")

  defp initial(options, type, ctx) do
    options =
      case options do
        [] -> []
        [opts] when is_list(opts) -> Keyword.validate!(opts, [:initial])
        _ -> error(ctx, "expected initial: integer")
      end

    case Keyword.fetch(options, :initial) do
      {:ok, value} -> reset_value(value, type, "initial", ctx)
      :error -> 0
    end
  end

  # The widths of the state's registers, field by field, and their packed reset: each field as wide as the values the
  # step can store in it, or the bits of it that are read (EHLS.Range). The step's circuit keeps the declared types;
  # it reads a field zero-extended and the register keeps the low bits of the next value. <module>.state.log says
  # why. EHLS_NARROW_STATE=0 keeps the declared widths (to compare).
  defp state_registers(module, body, function, state, packed, ctx, full) do
    declared = field_widths(state, ctx)
    leaves = EHLS.Range.leaves(state)

    {values, _} =
      Enum.map_reduce(leaves, packed, fn {w, s}, rest ->
        bits = Bitwise.band(rest, Bitwise.bsl(1, w) - 1)
        {if(s, do: EHLS.signed(bits, w), else: bits), Bitwise.bsr(rest, w)}
      end)

    report =
      cond do
        body == nil -> nil
        System.get_env("EHLS_NARROW_STATE") in ["0", "false"] -> {:kept, "EHLS_NARROW_STATE=0"}
        true ->
          %{params: [input, {state_var, _}], ret: {:tuple, [output, _]}} = function
          EHLS.Range.state(body, [input, {state_var, state}], output, values, full) |> elem(1)
      end

    widths = if is_list(report), do: Enum.map(report, & &1.width), else: declared

    if report do
      dir = EHLS.out_dir(ctx.caller.module)
      File.write!(Path.join(dir, module <> ".state.log"), state_log(report, leaves))
    end

    {reset, _} =
      Enum.zip(values, widths)
      |> Enum.reduce({0, 0}, fn {v, w}, {acc, at} -> {acc + Bitwise.bsl(EHLS.unsigned(v, w), at), at + w} end)

    {widths, reset}
  end

  defp state_log({:kept, why}, leaves),
    do: "declared widths kept (#{why}): #{Enum.map_join(leaves, ", ", &show/1)}\n"

  defp state_log(report, _leaves) do
    report
    |> Enum.with_index()
    |> Enum.map_join(fn {r, i} ->
      range = case r.range do {lo, hi} -> "#{lo}..#{hi}"; _ -> "-" end
      "field #{i}: #{show(r.declared)} -> #{r.width} bits (values #{range}, low bits read #{r.observed})\n"
    end)
  end

  defp reset_value(value, {:tuple, fields} = type, label, ctx) do
    case constant(value, ctx) do
      0 -> 0
      {:{}, _, members} -> pack_reset(members, fields, type, label, ctx)
      tuple when is_tuple(tuple) -> pack_reset(Tuple.to_list(tuple), fields, type, label, ctx)
      _ -> error(ctx, "#{label} must match #{show(type)}")
    end
  end

  defp reset_value(value, {width, signed}, label, ctx) do
    n = constant(value, ctx)

    range =
      if signed,
        do: -Bitwise.bsl(1, width - 1)..(Bitwise.bsl(1, width - 1) - 1),
        else: 0..(Bitwise.bsl(1, width) - 1)

    unless is_integer(n) and n in range,
      do: error(ctx, "#{label} must fit in #{show({width, signed})}")

    EHLS.unsigned(n, width)
  end

  defp pack_reset(values, fields, type, label, ctx) do
    unless length(values) == length(fields),
      do: error(ctx, "#{label} must match #{show(type)}")

    {packed, _} =
      Enum.zip(values, fields)
      |> Enum.reduce({0, 0}, fn {member, field}, {packed, offset} ->
        bits = reset_value(member, field, label, ctx)
        {packed + Bitwise.bsl(bits, offset), offset + packed_width(field, ctx)}
      end)

    packed
  end

  defp constant({:-, _, [value]} = ast, ctx) do
    case constant(value, ctx) do
      n when is_integer(n) -> -n
      _ -> ast
    end
  end
  defp constant({:@, _, [{name, _, _}]}, ctx), do: Module.get_attribute(ctx.caller.module, name)
  defp constant(value, _ctx), do: value

  defp declare_domain(name, options, ctx) do
    if is_list(options) and Keyword.keyword?(options) do
      for {key, ports} <- options, key in [:clock, :reset], port <- List.flatten([ports]), is_atom(port),
          match?(%{ready: _}, ctx.ports[port]),
          do: error(ctx, "#{inspect(port)} is the ready: of a source, a level of its FIFO; not a #{key}")

      for {key, ports} <- options, key in [:clock, :reset], port <- List.flatten([ports]), is_atom(port),
          match?(%{inner: true}, ctx.ports[port]),
          do: error(ctx, "#{inspect(port)} is a wire of its package, a level in its circuits' cycle; not a #{key}")

      for {key, ports} <- options, key in [:clock, :reset], port <- List.flatten([ports]), is_atom(port),
          pad = ctx.ports[port][:pad], pad != nil, (key == :clock) != (pad == :clock) do
        if key == :clock,
          do: error(ctx, "#{inspect(port)} is no clock pin of its package: declare it {:clock, pin, period_ns}"),
          else: error(ctx, "#{inspect(port)} is a clock pin of its package; not a reset")
      end
    end

    with true <- is_atom(name) and name not in [nil, false, true] and Regex.match?(~r/^[a-z][a-z0-9_]*$/, Atom.to_string(name)),
         false <- name == :sys or Map.has_key?(ctx.domains, name),
         true <- is_list(options) and Keyword.keyword?(options),
         {:ok, opts} <- Keyword.validate(options, [:clock, :reset]),
         {:ok, clock} <- Keyword.fetch(opts, :clock),
         {[clock_port], 1, _} <- ports(clock, :in, ctx),
         {:ok, domain} <- domain_reset(%{clock: clock_port}, Keyword.fetch(opts, :reset), ctx) do
      # (a register's written: event is one cycle after a write, no level to hold a domain in reset)
      for reset <- List.flatten([opts[:reset]]), is_atom(reset), ctx.ports[reset][:event] == true,
          do: error(ctx, "#{inspect(reset)} is a register's written: event, a pulse: reset a clock_domain with a level (the register)")

      # (a package's pin with timing as the reset: on the clock of its timing; the endpoint named, not its port's name)
      with [reset] when is_atom(reset) and reset != nil <- List.flatten([opts[:reset]]),
           %{clock: timed} <- ctx.ports[reset][:timing] || %{},
           true <- timing_clock(reset, ctx) != Map.take(clock_port, [:provider, :name]),
           do: error(ctx, "#{inspect(reset)} has timing against #{inspect(timed)}: it resets a clock_domain of #{inspect(timed)} only")

      ctx = put_in(ctx.domains[name], domain)
      # (the endpoint's name, as the ports are keyed: clock: :c or clock: [:c])
      put_in(ctx.domain_clocks[name], List.first(List.flatten([clock])))
    else
      _ -> error(ctx, "declare a unique clock_domain with a single-bit clock: input and, if it has one, a single-bit reset: input")
    end
  end

  # no reset: (a domain without one): its registers hold their power-on values only, its steps' state as reset: false
  defp domain_reset(domain, :error, _ctx), do: {:ok, domain}

  # a reset synchronous to the domain (an input it reads as it comes), or a level of :sys (a register the CPU writes, a
  # sink, the application's port): that one the backend synchronizes, with the SoC's reset, asserted at once and
  # released on the domain's clock (reset_sys), so it reaches the domain while its clock is stopped
  defp domain_reset(%{clock: clock_port} = domain, {:ok, reset}, ctx) do
    case ports(reset, :in, ctx) do
      {[^clock_port], 1, _} -> :error
      {[reset_port], 1, true} -> {:ok, Map.merge(domain, %{reset: reset_port, reset_sys: true})}
      {[reset_port], 1, false} -> {:ok, Map.put(domain, :reset, reset_port)}
      _ -> :error
    end
  end

  defp require_domain(:sys, _ctx), do: :ok

  defp require_domain(clock, ctx) do
    unless Map.has_key?(ctx.domains, clock), do: error(ctx, "unknown clock domain #{inspect(clock)}")
  end

  defp domain(ref, ctx), do: Map.get(Enum.at(ctx.nodes, ref), :domain, :sys)

  # a constant never changes: it is in every domain, and needs no crossing
  defp constant?(ref, ctx), do: Enum.at(ctx.nodes, ref)[:constant] == true
  defp in_domain?(ref, clock, ctx), do: constant?(ref, ctx) or domain(ref, ctx) == clock

  # a queue's two sides are reset together when either domain is (reset: true, the backend's synchronizers), or never:
  # a domain without a reset has no reset to give the other side, nor to take from it
  defp same_resets!(origin, target, ctx) do
    if resets?(origin, ctx) != resets?(target, ctx),
      do: error(ctx, "cdc #{inspect(origin)} -> #{inspect(target)}: a crossing (mode: :snapshot or :fifo) needs both domains with a reset or both without")
  end

  # reset: true asks for a reset the domain does not have
  defp no_reset_to_follow!([opts], clock, what, ctx) when is_list(opts) do
    if Keyword.keyword?(opts) and true in Keyword.get_values(opts, :reset) and not resets?(clock, ctx),
      do: error(ctx, "#{what} reset: true, but clock domain #{inspect(clock)} has no reset")
  end

  defp no_reset_to_follow!(_options, _clock, _what, _ctx), do: :ok

  defp resets?(:sys, _ctx), do: true
  defp resets?(name, ctx), do: Map.has_key?(ctx.domains[name], :reset)

  defp crossing(source, target, options, ctx) do
    require_domain(target, ctx)
    {ref, type, ctx} = value(source, ctx)
    origin = domain(ref, ctx)
    node = Enum.at(ctx.nodes, ref)

    if constant?(ref, ctx), do: error(ctx, "cdc of a constant: it is in every domain, use it in #{inspect(target)} as it is")
    if origin == target, do: error(ctx, "cdc requires different source and destination domains")

    case {options, type} do
      {[mode: :bit], {1, false}} ->
        add(ctx, %{op: :cdc_bit, source: ref, domain: target, clock: target, synchronous: true}, type)

      {[mode: :related], {kind, _}} when kind != :event ->
        unless related?(origin, target, ctx),
          do: error(ctx, "cdc mode: :related needs two domains of related clocks (related: in the package's endpoints, {:clock, :module, period, related: c})")
        # (one register in the receiving domain: the clocks' edges coincide, the paths between them timed, through
        # any logic before it as within one domain)
        add(ctx, %{op: :cdc_related, source: ref, domain: target, from: origin, clock: target, synchronous: true}, type)

      {[mode: :snapshot], {kind, _}} when kind != :event ->
        unless node[:clock], do: error(ctx, "cdc snapshot requires a clocked source")
        same_resets!(origin, target, ctx)
        # (a handshake, the latest whole word: no queue)
        add(ctx, %{op: :cdc_snapshot, source: ref, domain: target, from: origin,
                   reset: resets?(target, ctx), clock: target, synchronous: true}, type)

      {opts, {:event, payload}} when is_list(opts) ->
        with true <- Keyword.keyword?(opts),
             {:ok, opts} <- Keyword.validate(opts, [:mode, :buffer, :overflow]),
             :fifo <- opts[:mode],
             :drop <- opts[:overflow],
             depth when is_integer(depth) and depth >= 2 <- constant(opts[:buffer], ctx),
             0 <- Bitwise.band(depth, depth - 1) do
          same_resets!(origin, target, ctx)
          {result, _, ctx} = add(ctx, %{op: :cdc_queue, source: ref, domain: target, from: origin, depth: depth,
                                       reset: resets?(target, ctx), event: true, synchronous: true}, payload)
          {result, type, ctx}
        else
          _ -> error(ctx, "cdc event FIFO requires mode: :fifo, a power-of-two buffer: >= 2, and overflow: :drop")
        end

      _ ->
        error(ctx, "cdc expects a u1 with mode: :bit, a clocked value with mode: :snapshot, a value with mode: :related, or an event FIFO")
    end
  end

  # two domains on related clocks, as the package declares them: one names the other (related: c), or both name the
  # same one (one PLL's outputs)
  defp related?(:sys, _target, _ctx), do: false
  defp related?(_origin, :sys, _ctx), do: false

  defp related?(origin, target, ctx) do
    {a, b} = {ctx.domain_clocks[origin], ctx.domain_clocks[target]}
    root = fn c -> ctx.ports[c][:related] || c end
    a != nil and b != nil and Map.has_key?(ctx.ports, a) and Map.has_key?(ctx.ports, b) and root.(a) == root.(b)
  end

  defp add(ctx, node, type) do
    node =
      node
      |> Map.put(:width, packed_width(type, ctx))
      |> Map.put_new_lazy(:synchronous, fn -> Enum.at(ctx.nodes, node.source).synchronous end)

    node =
      if node[:source] != nil and not Map.has_key?(node, :domain) do
        Map.merge(Map.take(Enum.at(ctx.nodes, node.source), [:domain]), node)
      else
        node
      end

    node =
      if node.op in [:comb, :reg],
        do: Map.merge(Map.take(Enum.at(ctx.nodes, node.source), [:clock]), node),
        else: node

    # (a function of a constant is a constant)
    node = if node.op == :comb and constant?(node.source, ctx), do: Map.put(node, :constant, true), else: node

    {length(ctx.nodes), type, %{ctx | nodes: ctx.nodes ++ [node]}}
  end

  # a package's pins with timing: are read and driven in the domain of that clock; a clock pin is no level
  defp pad_read!(names, domain, ctx) do
    for name <- List.flatten([names]), is_atom(name), pad = ctx.ports[name][:pad], pad != nil do
      if pad == :clock, do: error(ctx, "#{inspect(name)} is a clock pin of its package: clock_domain(..., clock: #{inspect(name)})")
      pad_domain!(name, domain, ctx)
    end
  end

  # the clock pin a pad's timing is against: the provider port, its package's (the same name in another provider is
  # another clock)
  defp timing_clock(name, ctx), do: ctx.ports[ctx.ports[name].timing.clock].ports |> hd() |> Map.take([:provider, :name])

  defp pad_domain!(name, domain, ctx) do
    with %{clock: clock} <- ctx.ports[name][:timing] || %{} do
      at = if domain == :sys, do: nil, else: Map.take(ctx.domains[domain][:clock], [:provider, :name])

      unless at == timing_clock(name, ctx),
        do: error(ctx, "#{inspect(name)} has timing against #{inspect(clock)}: use it in the clock_domain of #{inspect(clock)}")
    end
  end

  defp ports(name, direction, ctx) when is_atom(name) do
    case ctx.ports[name] do
      %{source: _} ->
        error(ctx, "#{inspect(name)} is a source of its package: output(#{inspect(name)}) alone, of an event or with when:")

      %{memory: _} ->
        error(ctx, "#{inspect(name)} is a memory of its package: a part of a clocked step's state, transform(..., memory: [part: #{inspect(name)}])")

      # the value a sink holds: its package's own circuits read it
      %{sink: _, ports: [%{provider: provider}] = ports, width: width} ->
        unless direction == :in and own?(provider, ctx),
          do: error(ctx, "#{inspect(name)} is a sink of its package: a pipeline ends in it (|> #{name}(initial)); its own circuits read its value with input(#{inspect(name)})")

        {ports, width, true}

      # a source's ready: (EHLS.Blocks endpoints/1): its own circuits read it, in the domain of the source's output
      %{ready: source, ports: [%{provider: provider}] = ports} ->
        unless direction == :in and own?(provider, ctx),
          do: error(ctx, "#{inspect(name)} is the ready: of the source #{inspect(source)}: its package's own circuits read it with input(#{inspect(name)})")

        {ports, 1, true}

      # a package's pins: its own circuits read and drive them (a bus: read its pins, drive its data; its enable)
      %{pad: pad, ports: [%{provider: provider}] = ports, width: width} ->
        unless own?(provider, ctx), do: error(ctx, "#{inspect(name)} are pins of its package, for its own circuits")

        cond do
          pad == :pads -> error(ctx, "#{inspect(name)} are pads of its package's Verilog modules (verilog/1), not of its circuits")
          pad == :bus and direction == :out -> {ports, width, true}
          pad == :bus -> {ports, width, false}
          pad == :enable and direction == :out -> {ports, 1, true}
          pad in [:in, :clock] and direction == :in -> {ports, width, false}
          pad == :out and direction == :out -> {ports, width, true}
          true -> error(ctx, "#{inspect(name)} are #{pad} pins of its package")
        end

      # a wire between a package's own circuits: one drives it, others read it, on the same clock (gen_manifest)
      %{inner: true, ports: [%{provider: provider}] = ports, width: width} ->
        unless own?(provider, ctx),
          do: error(ctx, "#{inspect(name)} is a wire of its package, between its own circuits")

        {ports, width, true}

      # a level between a package's own circuits and the others: the circuits see it the other way round
      %{wire: true, direction: mode, ports: [%{provider: provider}] = ports, width: width} ->
        seen = if own?(provider, ctx), do: %{in: :out, out: :in}[mode], else: mode

        unless direction == seen,
          do: error(ctx, "endpoint #{inspect(name)} is an #{seen} here (a port #{inspect(mode)} of its package, the other way round in its own circuits)")

        {ports, width, true}

      %{direction: ^direction, ports: ports, width: width} = port ->
        {ports, width, Map.get(port, :clock) == :sys}

      nil ->
        error(ctx, "unknown endpoint #{inspect(name)}")

      _ ->
        error(ctx, "endpoint #{inspect(name)} is not an #{direction}")
    end
  end

  defp ports(names, direction, ctx) when is_list(names) and names != [] do
    if direction == :out and length(names) != length(Enum.uniq(names)),
      do: error(ctx, "an output list may only drive an endpoint once")

    members = Enum.map(names, &ports(&1, direction, ctx))
    flat = Enum.flat_map(members, &elem(&1, 0))

    if direction == :out and length(flat) != length(Enum.uniq(flat)),
      do: error(ctx, "an output list may only drive an endpoint once")

    {flat, Enum.sum(Enum.map(members, &elem(&1, 1))), Enum.all?(members, &elem(&1, 2))}
  end

  defp ports(_, _, ctx), do: error(ctx, "expected a literal endpoint name or nonempty list")

  # the module being compiled is one of the circuits (circuits/0) of the package of this gateware
  defp own?(provider, ctx) do
    blocks = Module.get_attribute(ctx.caller.module, :hw_blocks) || []
    package = Enum.find(blocks, &(function_exported?(&1, :gateware, 0) and &1.gateware() == provider))
    package != nil and function_exported?(package, :circuits, 0) and ctx.caller.module in package.circuits()
  end
  defp show({:tuple, fields}), do: "{" <> Enum.map_join(fields, ", ", &show/1) <> "}"
  defp show({width, signed}) when is_integer(width), do: "#{if signed, do: "s", else: "u"}#{width}"
  defp show(type), do: inspect(type)
  defp error(ctx, message), do: raise(ArgumentError, "definstance #{ctx.name}: #{message}")
end
