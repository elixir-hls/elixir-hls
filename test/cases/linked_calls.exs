# calls for mix ehls.sim --calls (test/linked_test.exs)
bytes = fn n, k -> for i <- 1..n, into: <<>>, do: <<rem(i * i * 31 + i * k, 256)>> end
xs = fn n, k -> for i <- 1..n, do: rem(i * i * 7919 + k * 104_729, 65_521) - 32_768 end
fours = fn n, k -> xs.(4 * n, k) |> Enum.map(&div(&1, 256)) |> Enum.chunk_every(4) |> Enum.map(&List.to_tuple/1) end

weights = EHLS.Memory.load(bytes.(4 * 700, 3), {:s8, :s8, :s8, :s8})
# over a page of 2 MiB
model = EHLS.Memory.load(:binary.copy(bytes.(4099, 5), 513), :s8)
numbers = EHLS.Memory.load(bytes.(2 * 900, 7), :s16)
places_of = EHLS.Memory.load(for(i <- 1..100, into: <<>>, do: <<i * i - 500::16-little>>), :s16)
{sums, kept} = {EHLS.Memory.new(:s32, 1000), EHLS.Memory.new(:s32, 400)}

fill = fn mem, k -> :ok = EHLS.Memory.write(mem, [{0, 1000}], [xs.(1000, k)]); mem end
{vectors, others} = {fill.(EHLS.Memory.new(:s16, 1200), 3), fill.(EHLS.Memory.new(:s16, 1100), 4)}

marked = fn n, k -> for i <- 1..n, do: {rem(i * i * 7919 + k, 251), rem(div(i * 7919, 13), k)} end
places = for i <- 1..60, do: rem(i * 77, 256)

[
  {LinkedCases, :total_in, [vectors, [{0, 10}, {700, 300}]]},
  {LinkedCases, :lists_doubled, [[xs.(20, 1), [], [5], [], [], xs.(3, 2)]]},
  {LinkedCases, :lists_doubled, [[[]]]},
  {LinkedCases, :lists_heights, [[[5, 3, 9], [20, 10], [], xs.(64, 1), [-7]]]},
  {LinkedCases, :lists_sums, [[xs.(30, 1), [], [3]], [xs.(20, 2), [4], [30, 31]]]},
  {LinkedCases, :lists_read, [vectors, [{0, 40}, {9, 0}, {700, 3}]]},
  {LinkedCases, :lists_parts, [xs.(33, 1)]},
  {LinkedCases, :lists_whole, [[xs.(9, 1), [], [5], xs.(3, 4), xs.(4, 2), xs.(2, 5), xs.(31, 3)]]},
  {LinkedCases, :lists_whole_in, [[xs.(9, 1), [], [5], xs.(4, 2), xs.(32, 3)]]},
  # (what is over at the end of a call goes on with the next)
  {LinkedCases, :streams_tops, [xs.(6, 1)]},
  {LinkedCases, :streams_tops, [xs.(1, 2)]},
  {LinkedCases, :streams_tops, [xs.(1, 3)]},
  {LinkedCases, :streams_tops, [xs.(41, 3)]},
  {LinkedCases, :streams_under, [xs.(16, 1), xs.(32, 2)]},
  {LinkedCases, :lists_made, [[3, 0, 15, 0]]},
  {LinkedCases, :lists_tuples, [[[{1, -5_000_000_000}, {-2, 7}], [], [{3, 4}]]]},
  {LinkedCases, :lists_products, [[fours.(3, 2), fours.(8, 3)], [fours.(30, 4), fours.(17, 5)]]},
  {LinkedCases, :one_top, [xs.(50, 1)]},
  {LinkedCases, :one_top, [[]]},
  {LinkedCases, :one_heights, [xs.(64, 1)]},
  {LinkedCases, :one_heights, [[]]},
  {LinkedCases, :one_heights, [[5, 3, 9]]},
  {LinkedCases, :one_made, [7]},
  {LinkedCases, :one_made, [0]},
  {LinkedCases, :one_lifted, [xs.(20, 2), -300]},
  {LinkedCases, :one_lifted_top, [[1, 2, 3], 10]},
  {LinkedCases, :one_lifted_top, [[], 10]},
  {LinkedCases, :forked, [xs.(100, 1)]},
  {LinkedCases, :forked, [xs.(1, 2)]},
  {LinkedCases, :forked, [xs.(37, 3)]},
  {LinkedCases, :matrix, [weights, [fours.(8, 1)], [{3, 160}], [out: 20]]},
  {LinkedCases, :matrix, [weights, [fours.(3, 2), fours.(8, 3)], [{0, 300}, {500, 200}], [out: 125]]},
  {LinkedCases, :add, [numbers, sums, [{0, 300}, {17, 0}], [{301, 300}, {5, 0}], [{7, 300}, {0, 0}]]},
  {LinkedCases, :add_in, [vectors, [{0, 300}, {17, 0}], [{301, 300}, {5, 0}], [{700, 300}, {0, 0}]]},
  {LinkedCases, :add_in, [vectors, [{700, 5}], [{850, 5}], [{2, 5}]]},
  {LinkedCases, :as_two, [vectors, [{0, 50}], [{100, 50}]]},
  {LinkedCases, :copied, [vectors, others, [{0, 90}, {700, 5}], [{1000, 90}, {5, 5}], [{50, 1}, {0, 1}]]},
  {LinkedCases, :adds_in, [others, [{0, 100, 200, 60}, {200, 250, 100, 40}, {1000, 100, 0, 90}]]},
  {LinkedCases, :summed_in, [vectors, [{0, 80}, {700, 3}], [{1000, 80}, {90, 3}]]},
  {LinkedCases, :mixed_in, [vectors, others, [{0, 0, 1100, 50}, {1, 1100, 0, 50}, {2, 0, 0, 70}, {0, 0, 200, 9}, {1, 200, 300, 9}]]},
  {LinkedCases, :sums, [sums, [{7, 300}, {0, 4}]]},
  {LinkedCases, :add, [numbers, sums, [{3, 5}], [{850, 50}], [{2, 5}]]},
  {LinkedCases, :kept, [kept, [xs.(200, 4), xs.(1, 5)], [{100, 200}, {3, 1}]]},
  {LinkedCases, :kept, [kept, [xs.(4, 6)], [{101, 4}]]},
  {LinkedCases, :nested, [kept, [xs.(100, 7), xs.(3, 5)], [{200, 100}, {7, 3}]]},
  {LinkedCases, :twice_through, [[xs.(60, 7), xs.(1, 5), xs.(64, 9)]]},
  {LinkedCases, :sums, [sums, [{0, 400}]]},
  {LinkedCases, :gained, [xs.(50, 1)]},
  {LinkedCases, :gained, [xs.(5, 2)]},
  {LinkedCases, :odd, [[2, 4]]},
  {LinkedCases, :odd, [[2, 4, 6]]},
  {LinkedCases, :odd, [[1 | List.duplicate(2, 40)]]},
  {LinkedCases, :odd, [[1, 4, 7]]},
  {LinkedCases, :odd, [[0, 8]]},
  {LinkedCases, :large, [[100, 101, -5, 32_767]]},
  {LinkedCases, :marked, [[100, 101, -5]]},
  {LinkedCases, :steps, [model, [{0, {5, -9}, {0, 0}}, {1, {0, 0}, {77, 200}}, {1, {0, 0}, {3, 1}}, {0, {-32_768, -1}, {0, 0}}]]},
  {LinkedOther, :stored, [model, [{52_430, 100}, {52_425, 255}, {1, 7}]]},
  {LinkedIfs, :ia, [marked.(300, 2)]},
  {LinkedIfs, :ib, [marked.(300, 2)]},
  {LinkedIfs, :ic, [marked.(300, 4)]},
  {LinkedIfs, :id, [marked.(300, 2)]},
  {LinkedIfs, :ie, [marked.(300, 4)]},
  {LinkedIfs, :outside, [marked.(300, 32)]},
  {LinkedIfs, :outside2, [marked.(300, 32)]},
  {LinkedIfs, :alone, [for({x, i} <- marked.(300, 16), do: {i, x})]},
  {LinkedTwice, :i, [places]},
  {LinkedTwice, :same, [places]},
  {LinkedTwice, :three, [places]},
  {LinkedTwice, :lists, [[places, [5], [], places]]},
  {LinkedTwice, :at, [places_of, [{1, 2}, {50, 96}]]}
  | for(f <- ~w(besides all_products nameds wholes dots dotteds all_rows scaleds)a, do: {LinkedZips, f, [[[1, -2, 300, 4, 5, 6, 7, 8], [9, 10]], [[3, 5, -7, 100], [1, 2]]]})
]
