-module(ehls_loop_test).
-export([start/0]).

%% a loop instance as C (hwnif:loop/5) against host_shim.c's register model
start() ->
    L = 'Elixir.NifKdLoop',
    %% arg odd: answered at once
    42 = L:transfer(41),
    %% arg even: answered after arg / 2 reads of stat: 60 rounds, past a slice (2 ms, 20 rounds of the model's cycles):
    %% the state given back and the call made again
    121 = L:transfer(120),
    %% cmd with bit 7: never answered; the step's deadline (100 ms of the polled time)
    16#FFFF = L:transfer(127),
    %% each call from the initial states
    2 = L:transfer(1),
    %% the loop's work buffers kept between calls (one set per loop number): the loop's number and registers as
    %% EHLS.CpuLoop keeps them
    [{Li, Nums}] = [V || {{ehls_loop, _}, V} <- get()],
    true = ehls_test:slot_kept(Li),
    %% a fresh call between a call and its resume: each with its own state (the resume answers from its phase)
    {1, S1} = hwnif:loop(Li, Nums, <<120>>, undefined, 2000),
    {0, A} = hwnif:loop(Li, Nums, <<41>>, undefined, 2000),
    {0, A} = hwnif:loop(Li, Nums, <<120>>, S1, 2000),
    %% the slot empty (a re-entry): a set of its own, kept; the one taken out, put back to a full slot, freed
    ok = ehls_test:take_slot(Li),
    false = ehls_test:slot_kept(Li),
    42 = L:transfer(41),
    true = ehls_test:slot_kept(Li),
    ok = ehls_test:put_slot(Li),
    true = ehls_test:slot_kept(Li),
    %% an allocation failing partway: out_of_memory, nothing kept; the next call allocates again
    ok = ehls_test:take_slot(Li),
    ok = ehls_test:fail_alloc(3),
    {error, out_of_memory} = try hwnif:loop(Li, Nums, <<41>>, undefined, 2000) catch error:E -> {error, E} end,
    false = ehls_test:slot_kept(Li),
    121 = L:transfer(120),
    true = ehls_test:slot_kept(Li),
    ok = ehls_test:put_slot(Li),
    io:format("ehls_loop_test: ok~n"),
    ok.
