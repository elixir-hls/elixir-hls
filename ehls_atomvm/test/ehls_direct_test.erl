-module(ehls_direct_test).
-export([start/0]).

%% A placed caller's GenServer.call on a placed server (direct_call.ex: NifKdUser -> NifKdDev). host_atomvm.sh runs this
%% on the file built with a runtime (the C: direct calls on the state the runtime holds) and without one (Elixir:
%% gen_server's messages) and compares the traces printed: every reply, exception and count equal. The time of the
%% tunes is printed apart (not compared).
-define(U, 'Elixir.NifKdUser').
-define(D, 'Elixir.NifKdDev').

start() ->
    register(nifkd_obs, self()),
    Steps =
        [{tune, fun() -> [?U:tune(F) || F <- [5, 6, 255, 1000, 77, 4, 16#12345]] end},
         {count, fun() -> ?U:count() end},
         %% a BEAM caller by message (the server's process, on the state the runtime holds)
         {by_message, fun() ->
             {gen_server:call(?D, count, infinity), gen_server:call(?D, {wr, 9, 300}), ?U:req({rd, 9})}
          end},
         %% a cast, then a call from the same process: the cast first
         {cast_then_call, fun() -> gen_server:cast(?D, {set, 1000}), ?U:count() end},
         %% a long call (past several slices) in another process while this one calls
         {contend, fun contend/0},
         %% the server's ends: an exception, a throw, a stop with a reply, a bad value; each restarts it (init: 7)
         %% (terminated: whether its terminate/2 ran, on which state: not after an exception, as AtomVM's gen_server)
         {'div', fun() -> {outcome(fun() -> ?U:req({'div', 0}) end), terminated()} end},
         {after_div, fun() -> ?U:count() end},
         {throw, fun() -> {outcome(fun() -> ?U:req({throw, 1}) end), terminated()} end},
         {after_throw, fun() -> ?U:count() end},
         %% (gen_server replies before it stops: the next call waits for it to be down, or it may find it stopping)
         {stop, fun() ->
             Ref = monitor(process, whereis(?D)),
             R = ?U:req({stop, bye}),
             receive {'DOWN', Ref, process, _, Why} -> {R, Why, terminated()} end
          end},
         {after_stop, fun() -> ?U:count() end},
         {bad, fun() -> {outcome(fun() -> ?U:req(bad) end), terminated()} end},
         {after_bad, fun() -> ?U:count() end},
         {badarg, fun() -> ?U:req(nothing) end},
         %% an exception in a call-out of handle_call: the server ends (and is free for the next call)
         {boom, fun() -> {outcome(fun() -> ?U:req({boom, 1}) end), terminated()} end},
         {after_boom, fun() -> ?U:count() end},
         {r4, fun() -> {?U:req(r4), ?U:count()} end},
         %% a cast whose callback continues (handle_continue on the held state), then a call
         {continue, fun() -> gen_server:cast(?D, cont), ?U:count() end},
         %% another instance, not registered: its own state; the registered one's untouched
         {other_instance, fun() ->
             {ok, P} = gen_server:start(?D, 50, []),
             A = gen_server:call(P, {wr, 1, 3}, infinity),
             B = gen_server:call(P, count, infinity),
             gen_server:stop(P),
             {A, B, ?U:count()}
          end},
         {tune_again, fun() -> ?U:tune(42) end},
         {final, fun() -> gen_server:call(?D, count, infinity) end}],
    Trace = [{Name, outcome(F)} || {Name, F} <- Steps],
    io:format("ehls_direct_test: trace ~p~n", [Trace]),
    T0 = erlang:monotonic_time(millisecond),
    _ = [?U:tune(F) || F <- lists:seq(1, 200)],
    io:format("ehls_direct_test: 200 tunes in ~p ms~n", [erlang:monotonic_time(millisecond) - T0]),
    %% a caller killed in its direct call (not compared: by message the server goes on; a direct call's server ends)
    io:format("ehls_direct_test: caller killed ~p~n", [caller_killed()]),
    ok.

caller_killed() ->
    Old = whereis(?D),
    P = spawn(fun() -> ?U:req({spin, 4000000}) end),
    timer:sleep(20),
    exit(P, kill),
    timer:sleep(20),
    {is_process_alive(Old), outcome(fun() -> ?U:count() end)}.

terminated() ->
    receive {terminated, Reason, N} -> {Reason, N} after 100 -> none end.

contend() ->
    Self = self(),
    P = spawn(fun() ->
                      Self ! {go, self()},
                      Self ! {spun, self(), outcome(fun() -> ?U:req({spin, 400000}) end)}
              end),
    receive {go, P} -> ok end,
    timer:sleep(2),
    A = ?U:tune(9),
    B = gen_server:call(?D, count, infinity),
    receive {spun, P, S} -> {A, B, S} end.

%% the value or the exception; a stack in an exit's reason left out (the C has none)
outcome(F) ->
    try {value, F()} catch Class:Reason -> {Class, nostack(Reason)} end.

nostack({{E, Stack}, Call}) when is_list(Stack) -> {{E, stack}, Call};
nostack(R) -> R.
