defmodule EHLS.Standstill do
  @moduledoc false
  # Whether an instance's circuit can wait for itself: a list of any length goes through links that hold a few elements, so a stage that
  # is given one stream only after the whole of another needs the two not to come from one. The whole instance is looked at, once it is known.
  #
  # Of each link two things happen to each list: its elements are there (:o) and are taken (:t), the first ones (:first), those in the middle
  # (:mid) and the last (:last); of a value for each list, :one. An edge from one to another: it needs that before. Where it needs itself, in the same list
  # and not only one element in the middle an earlier one, nothing comes any more once a list is longer than what the links hold.

  @parts [:first, :mid, :last]

  # stages: the instance's; links: %{from, from_port, to, port}; inputs: %{to, port, list?}; gives_list?.(stage number) of one that is no block,
  # one?.(stage number) of one whose lists are of one element;
  # each?.(stage) whether one that is no list's gives a value for each. :runs, :unknown (it depends on the values, or on what is not known here), or
  # {:stands, the stage whose stream is forked, the stage that does not take it}
  def check(stages, links, inputs, gives_list?, one?, each?) do
    n = length(stages)
    from = Map.new(links, &{{&1.to, port(&1[:port])}, &1.from})
    lists = kinds(stages, links, inputs, gives_list?)
    # what comes in is a list's elements: from the stage before, or the CPU
    in_list? = fn at, p ->
      case from[{at, p}] do
        nil -> Enum.any?(inputs, &(&1.to == at and port(&1[:port]) == p and &1.list?))
        f -> lists[f]
      end
    end

    into = fn at -> Enum.map(Enum.filter(links, &(&1.to == at)) ++ Enum.filter(inputs, &(&1.to == at)), &{at, port(&1[:port])}) |> Enum.uniq() |> Enum.sort() end
    out_of = fn at -> for(l <- links, l.from == at, do: {l.to, port(l[:port])}) |> then(&if(&1 == [], do: [{:out, at}], else: &1)) end
    twice? = fn at -> twice?(stages, from, at) end

    streams =
      Enum.flat_map(0..(n - 1), fn at ->
        for(s <- into.(at), from[s] == nil, do: {s, in_list?.(at, elem(s, 1))}) ++ for(s <- out_of.(at), do: {s, lists[at]})
      end)

    edges =
      Enum.flat_map(streams, fn {s, list?} -> link(s, list?, few?(stages, from, s, one?)) end) ++
        Enum.flat_map(Enum.with_index(stages), fn {st, at} ->
          ins = for {_, p} = s <- into.(at), do: {s, in_list?.(at, p)}
          for {a, b} <- stage(st, ins, Enum.map(out_of.(at), &{&1, lists[at]}), twice?.(at)), do: {a, b}
        end)

    maybe = for {st, at} <- Enum.with_index(stages), e <- short(st, into.(at), in_list?, out_of.(at), lists[at]), do: e

    cond do
      c = cycle(edges) -> stands(c, stages, links)
      cycle(edges ++ maybe) || Enum.any?(joined(n, links), &open?(Enum.at(stages, &1), &1, lists, each?)) -> :unknown
      true -> :runs
    end
  end

  defp port(nil), do: 0
  defp port(p), do: p

  # stage => whether it gives a list's elements
  defp kinds(stages, links, inputs, gives_list?) do
    kind = fn kind, at ->
      case Enum.at(stages, at) do
        %{block: "hw__fork"} -> Enum.any?(links, &(&1.to == at and kind.(kind, &1.from))) or Enum.any?(inputs, &(&1.to == at and &1.list?))
        %{block: b} when b != nil -> b in ~w(hw__turns hw__pairs hw__whole hw__again hw__beside hw__rows hw__times hw__read)
        %{call: _} -> false
        _ -> gives_list?.(at)
      end
    end

    Map.new(0..(length(stages) - 1), &{&1, kind.(kind, &1)})
  end

  # its elements begin with a list that is kept: what a function makes of them comes after it
  defp twice?(stages, from, at) do
    case from[{at, if(match?(%{block: "hw__beside"}, Enum.at(stages, at)), do: 1, else: 0)}] do
      nil -> false
      f -> case Enum.at(stages, f), do: (%{block: b} when b in ["hw__turns", "hw__again"] -> true; %{block: b} when b in ["hw__beside", "hw__whole"] -> twice?(stages, from, f); _ -> false)
    end
  end

  # its lists have an element or two, which the links hold: from [x], through functions of lists
  defp few?(stages, from, s, one?) do
    f = with({:out, at} <- s, do: at, else: (_ -> from[s]))

    case f && Enum.at(stages, f) do
      nil -> false
      %{block: b} when b in ["hw__fork", "hw__whole"] -> few?(stages, from, {f, 0}, one?)
      %{block: "hw__beside"} -> few?(stages, from, {f, 1}, one?)
      %{block: "hw__pairs"} -> few?(stages, from, {f, 0}, one?) or few?(stages, from, {f, 1}, one?)
      %{block: b} when b != nil -> false
      %{call: _} -> false
      _ -> one?.(f) or few?(stages, from, {f, 0}, one?)
    end
  end

  # one link, a register or two
  defp link(s, true, few?) do
    for(p <- @parts, do: {{s, :t, p}, {s, :o, p}}) ++ [{{s, :t, :mid}, {s, :t, :first}}, {{s, :t, :last}, {s, :t, :mid}}] ++
      if(few?, do: [], else: [{{s, :o, :mid}, {s, :t, :first}}, {{s, :o, :last}, {s, :t, :mid}}, {{s, :o, :mid}, {s, :t, :mid}}])
  end

  defp link(s, false, _), do: [{{s, :t, :one}, {s, :o, :one}}]

  # what a stage needs: of its inputs and outputs, {stream, a list's?} each
  defp stage(%{block: "hw__fork"}, [in_], outs, _), do: Enum.flat_map(outs, fn o -> gives(o, in_, :o) ++ same(in_, :t, o, :o) end)
  defp stage(%{block: b}, [x, y], [o], _) when b in ["hw__zip", "hw__pairs"], do: gives(o, x, :o) ++ gives(o, y, :o) ++ same(x, :t, y, :o) ++ same(y, :t, x, :o) ++ same(x, :t, o, :o) ++ same(y, :t, o, :o)

  # one list, whole, then the other
  defp stage(%{block: "hw__turns"}, [{a, _}, {b, _}], [{o, _}], _) do
    [{{o, :o, :first}, {a, :o, :first}}, {{a, :t, :mid}, {o, :o, :first}}, {{a, :t, :last}, {o, :t, :first}}, {{b, :t, :first}, {a, :t, :last}},
     {{o, :o, :mid}, {b, :o, :first}}, {{o, :o, :last}, {b, :o, :last}}, {{b, :t, :mid}, {o, :t, :mid}}, {{b, :t, :last}, {o, :o, :last}}]
  end

  # a list as it comes, then once more
  defp stage(%{block: "hw__again"}, [{a, _}], [{o, _}], _),
    do: [{{o, :o, :first}, {a, :t, :first}}, {{a, :t, :last}, {o, :t, :first}}, {{o, :o, :mid}, {a, :t, :last}}]

  defp stage(%{block: "hw__beside"}, [{v, _}, e], [o], _), do: needs(o, {v, :o, :one}) ++ gives(o, e, :o) ++ needs_taken(e, {v, :o, :one}) ++ same(e, :t, o, :o) ++ [{{v, :t, :one}, last(e, :o)}]

  # a whole part of the first with each element of the second; the size, where it is a value, until both have ended
  defp stage(%{block: "hw__rows"}, [{a, _}, {b, _} | size], [{o, _}], _) do
    [{{o, :o, :first}, {a, :o, :first}}, {{o, :o, :first}, {b, :o, :first}}, {{a, :t, :first}, {b, :o, :first}}, {{a, :t, :last}, {b, :o, :last}}, {{b, :t, :last}, {a, :o, :last}},
     {{a, :t, :last}, {o, :t, :first}}, {{o, :o, :last}, {a, :o, :last}}] ++
      Enum.flat_map(size, fn {n, _} -> [{{o, :o, :first}, {n, :o, :one}}, {{n, :t, :one}, {a, :o, :last}}, {{n, :t, :one}, {b, :o, :last}}] end)
  end

  defp stage(%{block: "hw__times"}, [{v, _}], [o], _), do: needs(o, {v, :o, :one}) ++ [{{v, :t, :one}, last(o, :o)}]
  defp stage(%{block: "hw__read"}, [{r, _}], [o], _), do: needs(o, {r, :t, :one})

  defp stage(%{block: "hw__write"}, [{a, _} = list, r], [{o, _}], _),
    do: needs_taken(list, first(r, :o)) ++ [{{a, :t, :last}, last(r, :o)}, {{o, :o, :one}, last(list, :t)}, {{o, :o, :one}, last(r, :t)}]

  defp stage(%{block: "hw__whole"}, [in_], [o], _), do: gives(o, in_, :t) ++ held(in_, o)
  defp stage(%{block: "hw__choose"}, [{s, _}], [{o, _}], _), do: [{{o, :o, :one}, {s, :o, :one}}, {{s, :t, :one}, {o, :o, :one}}]
  # (not known here, and what gives without an input)
  defp stage(%{block: b}, _, _, _) when b != nil, do: []
  defp stage(%{call: _}, _, _, _), do: []

  # a function of a list: a value once it has ended (its elements one by one, concat(): once there are some), or a list
  defp stage(st, [{i, true}], [{o, false}], _), do: [{{o, :o, :one}, {i, :t, if(values?(st), do: :first, else: :last)}}]

  defp stage(st, [{i, true} = in_], [{o, true} = out], twice?) do
    [{{o, :o, :first}, {i, :t, if(twice?, do: :mid, else: :first)}}, {{o, :o, :last}, {i, :t, :last}}] ++ if(each?(st), do: gives(out, in_, :t) ++ held(in_, out), else: [])
  end

  defp stage(_, ins, outs, _), do: for({i, false} <- ins, o <- outs, e <- needs(o, {i, :t, :one}), do: e)

  # (one without a state gives an element for each)
  defp each?(st), do: not Map.has_key?(st, :init)

  defp values?(st), do: String.contains?("#{st[:name]}", "__list_concat")

  # where a function makes another number of elements of a list: how many come out while it goes in is not known
  defp short(%{block: b}, _, _, _, _) when b != nil, do: []
  defp short(_, [{at, p} = i], in_list?, [o], true), do: if(in_list?.(at, p), do: [{{i, :t, :last}, {o, :t, :first}}, {{o, :o, :mid}, {i, :t, :mid}}], else: [])
  defp short(_, _, _, _, _), do: []

  defp gives({o, true}, {i, true}, of), do: for(p <- @parts, do: {{o, :o, p}, {i, of, p}})
  defp gives({o, false}, {i, false}, of), do: [{{o, :o, :one}, {i, of, :one}}]
  defp gives({o, l}, i, of), do: needs({o, l}, last(i, of))
  defp same({a, true}, x, {b, true}, y), do: for(p <- @parts, do: {{a, x, p}, {b, y, p}})
  defp same({a, false}, x, {b, false}, y), do: [{{a, x, :one}, {b, y, :one}}]
  defp same(_, _, _, _), do: []
  defp needs({o, true}, e), do: [{{o, :o, :first}, e}]
  defp needs({o, false}, e), do: [{{o, :o, :one}, e}]
  defp needs_taken({a, true}, e), do: [{{a, :t, :first}, e}]
  defp needs_taken({a, false}, e), do: [{{a, :t, :one}, e}]
  defp held({i, true}, {o, true}), do: [{{i, :t, :mid}, {o, :o, :mid}}, {{i, :t, :last}, {o, :t, :mid}}]
  defp held(_, _), do: []
  defp first({s, l}, x), do: {s, x, if(l, do: :first, else: :one)}
  defp last({s, l}, x), do: {s, x, if(l, do: :last, else: :one)}

  # a stage of which nobody knows here how many it gives for each it takes
  defp open?(%{block: b}, _, _, _) when b in ~w(hw__fork hw__zip hw__turns hw__pairs hw__whole hw__again hw__beside hw__rows hw__times hw__read hw__write), do: false
  defp open?(st, at, lists, each?), do: not lists[at] and not each?.(st)

  # the stages between a fork and where its streams meet again: those with a link without which its ends are still connected
  defp joined(n, links) do
    for {l, i} <- Enum.with_index(links), l.to in reached(List.delete_at(links, i), [l.from], MapSet.new()), at <- [l.from, l.to], at in 0..(n - 1), uniq: true, do: at
  end

  defp reached(_, [], seen), do: seen
  defp reached(links, [at | rest], seen) do
    next = if at in seen, do: [], else: for(l <- links, at in [l.from, l.to], do: if(l.from == at, do: l.to, else: l.from))
    reached(links, next ++ rest, MapSet.put(seen, at))
  end

  # what needs itself, as the way there and back; nil if nothing does
  defp cycle(edges) do
    needs = Enum.group_by(edges, &elem(&1, 0), &elem(&1, 1))
    needs |> Map.keys() |> Enum.reject(&(elem(&1, 2) == :mid)) |> Enum.sort() |> Enum.find_value(&way(needs, [[&1]], &1, MapSet.new()))
  end

  defp way(_, [], _, _), do: nil

  defp way(needs, [[at | _] = path | rest], to, seen) do
    next = Map.get(needs, at, [])

    cond do
      to in next -> Enum.reverse([to | path])
      at in seen -> way(needs, rest, to, seen)
      true -> way(needs, rest ++ for(x <- next, x not in seen, do: [x | path]), to, MapSet.put(seen, at))
    end
  end

  # the fork which cannot go on, and for whom
  defp stands(path, stages, links) do
    waits = fn {{f, _}, _, _}, {{to, _}, _, _} -> match?(%{block: "hw__fork"}, is_integer(f) && Enum.at(stages, f)) and Enum.any?(links, &(&1.from == f and &1.to == to)); _, _ -> false end

    case Enum.find(Enum.zip(path, tl(path)), fn {a, b} -> waits.(a, b) end) do
      {{{f, _}, _, _}, {{to, _}, _, _}} -> {:stands, f, to}
      nil -> {:stands, nil, nil}
    end
  end
end
