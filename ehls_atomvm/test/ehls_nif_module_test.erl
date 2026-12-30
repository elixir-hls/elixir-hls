-module(ehls_nif_module_test).
-export([start/0]).

%% A module placed as C (use EHLS, on: :nif; host_atomvm.sh's NifKdServer): each request through the callback's C
%% (handle_call/3, hwnif:server/3) and through its Elixir (__ehls_beam_handle_call/3), from the same state: the
%% replies, the new states, the exceptions and the call-outs (NifKdModel's, in the process dictionary) equal.
-define(M, 'Elixir.NifKdServer').

start() ->
    {ok, S0} = ?M:init(5),
    {ok, S0} = ?M:'__ehls_beam_init'(5),
    Fixed = [{add, 3}, {route, 1, {64, 2}}, {get, 1}, {get, 9}, {pkt, 7, 16#1234}, {parse, <<1, 2, 3, 0, 9, 8, 7, 6>>},
             {parse, <<1, 2, 9, 0, 1>>}, {parse, <<>>}, {pad, <<1, 2, 3, 4, 5>>}, {pad, <<>>}, {sum, 300}, {fact, 20},
             {out, 21}, {var, 4}, {model, 6}, {sleep, 3}, {'div', 7}, {'div', 0}, {with, 1, 2}, {with, 1, -2},
             {with, -1, 2}, {fn, 4}, {dict, k1, v1}, {dict, k1, v2}, {big, 5}, {big, -3}, {'case', {3, 1}},
             {'case', {1, 3}}, {'case', [x, y]}, {'case', <<5, 1, 9, 9>>}, {'case', #{key => found}}, {'case', nope},
             {shift, 1000, 40}, {shift, -1000, 70}, {shift, 1 bsl 26, 31}, {shift, -5, 3}, {shift, 1 bsl 40, 30},
             {wide, 16#DEADBEEF}, {wide, 16#FFFFFFFFFFFFFFFF}, {wide, -1}, {wide, 1 bsl 70}, {wide, 7},
             {either, 3}, {either, a}, {either, "s"}, {hidden, 1}, {native, 16#1234},
             %% register numbers (elixir-hls-dev#250): literal, by names in terms, a name not of the build, not atoms
             regc, {regn, lpkg, arg}, {regn, lpkg, stat}, {regn, lpkg, nope}, {regn, other, arg}, {regn, 1, 2},
             %% typed C (NifKdTyped), values in their types: a 32-bit value boxed, signed results, an argument not read (nil)
             {typed, {1, -3}, {16#FFFFFFFF, 1}}, {typed, {255, 32767}, {7, 0}}, {typed, {0, -32768}, {0, 1}},
             {neg, -128}, {neg, 5}, {tbig, 16#FFFFFFFF}, {tbig, 16#80000000}, {tbig, 1}, {first, 7, nil}, {first, 255, 1},
             {add, notint}, nothing],
    S1 = run(Fixed, S0),
    %% values outside the types (300 in a u8, 200 in an s8, 2^33 in a u32): cut there, as on the FPGA; one that is none of the
    %% type's (a tuple of another size, no integer): function_clause
    [{reply, R, S0} = ?M:handle_call(Q, from, S0) || {Q, R} <-
        [{{typed, {300, -40000}, {1 bsl 33, 3}}, {{25535, 45}, 1}}, {{neg, 200}, 56}, {{first, 300, 1}, 44}]],
    [error = try ?M:handle_call(Q, from, S0) catch error:function_clause -> error end || Q <- [{typed, {1, 2, 3}, {4, 0}}, {neg, a}]],
    S1a = run(random(400, 12345, []), S1),
    %% the runtime's natives and its equality; binary_part/3 again with its collection forced (the heap moved under
    %% the binary, heap binaries made here)
    S1b = run(natives(), S1a),
    ok = ehls_test:mode(1),
    S2 = run([{part, heap_bin(N), N div 3, N - N div 3} || N <- lists:seq(1, 40)] ++
             [{part, heap_bin(N), N, -(N div 2)} || N <- lists:seq(1, 40)] ++ [{gpart, heap_bin(3)}], S1b),
    ok = ehls_test:mode(0),
    %% an entry without the room for its headroom: max_heap_size 1900 words, below EHLS_HEADROOM (2000), so every entry
    %% runs on its frames alone (the process needs more than 1000 for {sum, 50}, headroom or not)
    headroom(S2),
    %% a cast, and the callbacks through a real gen_server process
    {noreply, S3} = ?M:handle_cast({set, 9}, S2),
    {noreply, S3} = ?M:'__ehls_beam_handle_cast'({set, 9}, S2),
    {ok, P} = gen_server:start(?M, 2, []),
    12 = gen_server:call(P, {add, 10}),
    ok = gen_server:call(P, {route, 1, {64, 2}}),
    {64, 2} = gen_server:call(P, {get, 1}),
    io:format("ehls_nif_module_test: ok (~p requests)~n", [length(Fixed) + 400 + length(natives()) + 81]),
    ok.

natives() ->
    B = <<1, 2, 3, 4, 5, 6, 7, 8, 9, 10>>,
    R = binary:copy(<<"abcdefgh">>, 20),
    Deep = nest(12, leaf),
    Deep5 = nest(5, leaf),
    Mixed = #{1 => a, a => 1, {x} => 2, <<"b">> => 3, 2.0 => f},
    %% binary_part/3: slices, negative lengths, a refc binary; the BIF's badarg for the rest
    [{part, B, 2, 3}, {part, B, 0, 0}, {part, B, 10, 0}, {part, B, 0, 10}, {part, B, 5, -3}, {part, B, 3, -3},
     {part, B, 3, -4}, {part, B, 8, 5}, {part, B, 11, 0}, {part, B, -1, 1}, {part, nobin, 0, 1}, {part, B, a, 1},
     {part, B, 1 bsl 70, 1}, {part, B, 0, 2.0}, {part, R, 100, 40}, {part, R, 150, -60}, {part, R, 0, 161},
     %% in a guard: a failure fails the clause
     {gpart, <<1, 2, 3>>}, {gpart, <<1, 3>>}, {gpart, <<1>>}, {gpart, notbin},
     %% get/1 with keys equal but not the same term: atoms, integers, a float against an integer, binaries, tuples
     %% with atoms, and nested tuples on both sides of ehls_exact's depth (8)
     {dict2, a, a, 1}, {dict2, a, b, 1}, {dict2, 5, 5, x}, {dict2, 5, 6, x}, {dict2, 1, 1.0, v}, {dict2, 1.0, copy(1.0), v},
     {dict2, <<"k">>, copy(<<"k">>), v}, {dict2, {ehls_key, k}, copy({ehls_key, k}), 1}, {dict2, {ehls_key, k}, {ehls_key, j}, 1},
     {dict2, Deep, copy(Deep), d}, {dict2, Deep, nest(12, other), d}, {dict2, Deep5, copy(Deep5), d},
     {dict2, Deep5, nest(5, other), d}, {dict2, {a, 1}, {a, 1.0}, t},
     %% =:= in a match, ===, ==
     {eq, a, a}, {eq, a, b}, {eq, 1, 1.0}, {eq, 1.0, 1}, {eq, {a, 1}, copy({a, 1})}, {eq, {a, 1}, {a, 2}}, {eq, {a, 1}, {b, 1}},
     {eq, <<1, 2>>, copy(<<1, 2>>)}, {eq, Deep, copy(Deep)}, {eq, Deep, nest(12, other)}, {eq, [1, 2], [1, 2]}, {eq, 3, a},
     {eq, {1}, 1}, {eq, 1 bsl 70, (1 bsl 69) * 2}, {eq, {1, 2}, {1, 2, 3}}, {eq, a, {a}},
     %% map keys: immediate (by word), boxed (term_find_map_pos), and new keys put in order
     {mfind, #{a => 1, b => 2, c => 3}, b}, {mfind, #{a => 1, b => 2, c => 3}, z}, {mfind, #{1 => x, 2 => y}, 2},
     {mfind, #{1 => x, 2 => y}, 2.0}, {mfind, #{{a, 1} => t}, copy({a, 1})}, {mfind, #{{a, 1} => t}, {a, 2}},
     {mfind, Mixed, 1}, {mfind, Mixed, a}, {mfind, Mixed, {x}}, {mfind, Mixed, <<"b">>}, {mfind, Mixed, 2.0}, {mfind, Mixed, 2},
     {mfind, Mixed, b}, {mfind, #{}, a}].

nest(0, Leaf) -> Leaf;
nest(N, Leaf) -> {n, N, nest(N - 1, Leaf)}.

%% an equal term made again (not the same term)
copy(T) when is_tuple(T) -> list_to_tuple([copy(E) || E <- tuple_to_list(T)]);
copy(B) when is_binary(B) -> list_to_binary(binary_to_list(B));
copy(F) when is_float(F) -> F + 0.0;
copy(X) -> X.

%% a binary on the process heap (made here, not a literal)
heap_bin(N) -> list_to_binary(lists:seq(1, N)).

headroom(S) ->
    Self = self(),
    Reqs = [{add, 3}, {get, 1}, {pkt, 7, 300}, {sum, 50}, {dict2, {a, 1}, copy({a, 1}), v}],
    Want = [element(2, outcome(fun() -> ?M:'__ehls_beam_handle_call'(Req, from, S) end)) || Req <- Reqs],
    P = spawn_opt(fun() ->
                          Got = [try ?M:handle_call(Req, from, S) catch C:E -> {C, E} end || Req <- Reqs],
                          Self ! {headroom, self(), Got}
                  end, [{max_heap_size, 1900}]),
    receive
        {headroom, P, Want} -> ok;
        {headroom, P, Got} ->
            io:format("ehls_nif_module_test: headroom differs~n  C: ~p~n  Elixir: ~p~n", [Got, Want]),
            erlang:error(differs)
    after 5000 -> erlang:error(headroom_timeout)
    end.

run([], S) -> S;
run([Req | Rest], S) ->
    C = outcome(fun() -> ?M:handle_call(Req, from, S) end),
    E = outcome(fun() -> ?M:'__ehls_beam_handle_call'(Req, from, S) end),
    case C =:= E of
        true -> ok;
        false -> io:format("ehls_nif_module_test: ~p differs~n  C: ~p~n  Elixir: ~p~n", [Req, C, E]), erlang:error(differs)
    end,
    case C of
        {value, {reply, _, S1}, _} -> run(Rest, S1);
        _ -> run(Rest, S)
    end.

%% the value or the exception, and the call-outs it made (the model's log), the dictionary left as it was
outcome(F) ->
    Dict = erase(),
    R = try {value, F()} catch Class:Reason -> {Class, Reason} end,
    Calls = get(calls),
    erase(),
    [put(K, V) || {K, V} <- Dict],
    {element(1, R), element(2, R), Calls}.

%% random requests (a linear congruential sequence: no rand module needed)
random(0, _X, Acc) -> lists:reverse(Acc);
random(N, X, Acc) ->
    X1 = (X * 1103515245 + 12345) band 16#7FFFFFFF,
    A = (X1 bsr 8) rem 200 - 50,
    B = (X1 bsr 16) rem 70000,
    Req = case X1 rem 13 of
              0 -> {add, A};
              1 -> {route, A rem 5, {A, B}};
              2 -> {get, A rem 5};
              3 -> {pkt, A band 255, B};
              4 -> {parse, <<(A band 255), 0, (B rem 6), 0, 1, 2, 3>>};
              5 -> {pad, binary:copy(<<7>>, B rem 9)};
              6 -> {sum, B rem 500};
              7 -> {out, A};
              8 -> {var, A};
              9 -> {'div', A rem 3};
              10 -> {with, A, B - 35000};
              11 -> case B rem 2 of 0 -> {big, A}; _ -> {shift, A * B, B rem 80} end;
              _ -> {'case', case A rem 4 of 0 -> {A, B}; 1 -> [A]; 2 -> <<A:16/little, 1>>; _ -> #{key => A} end}
          end,
    random(N - 1, X1, [Req | Acc]).
