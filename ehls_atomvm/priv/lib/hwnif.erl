%% Stubs of the NIFs in src/ehls_nif.c (the kernels of `mix ehls.compile --target cpu`).
-module(hwnif).
-export([info/1, init/1, init/2, run/4, server/3, server_resume/2, server_raise/3]).

%% Kernel number Kernel (hw_nif:kernel/1): {InBytes, OutBytes, Levels, StateBytes, MaxIn}, MaxIn the most bytes one run takes.
-spec info(Kernel :: non_neg_integer()) -> {pos_integer(), pos_integer(), non_neg_integer(), pos_integer(), pos_integer()}.
info(_Kernel) -> erlang:nif_error(undefined).

%% The initial state of the kernel, a binary.
-spec init(Kernel :: non_neg_integer()) -> binary().
init(_Kernel) -> erlang:nif_error(undefined).

%% The initial state with its state words set (unsigned integers up to 64 bits, in the order of the kernel's state; extra
%% words are an error, missing ones stay as the kernel's own).
-spec init(Kernel :: non_neg_integer(), Words :: [non_neg_integer()]) -> binary().
init(_Kernel, _Words) -> erlang:nif_error(undefined).

%% Runs whole packed elements through the kernel from State (levels: Levels integers, as the circuit
%% has them wired): {the output's bytes, the next State}. One call is not interrupted by the VM:
%% In is limited to EHLS_NIF_MAX_IN bytes (badarg beyond); EHLS.NIFRun cuts a longer one.
-spec run(Kernel :: non_neg_integer(), State :: binary(), In :: binary(), Levels :: [integer()]) -> {binary(), binary()}.
run(_Kernel, _State, _In, _Levels) -> erlang:nif_error(undefined).

%% A function of a module placed with `use EHLS, on: :nif` (EHLS.NIF.Module) run as its C: Mod's Fun (a callback) on
%% Args. {done, Value}; {call, M, F, A, Cont}: apply(M, F, A) in the BEAM, then server_resume(Cont, its value);
%% {more, Cont}: the slice over, server_resume(Cont, more); {raise, Class, Reason}.
-spec server(Mod :: atom(), Fun :: atom(), Args :: list()) -> tuple().
server(_Mod, _Fun, _Args) -> erlang:nif_error(undefined).

-spec server_resume(Cont :: tuple(), Value :: term()) -> tuple().
server_resume(_Cont, _Value) -> erlang:nif_error(undefined).

%% a call-out's exception (Class:Reason) back into the C, which goes on with it from where it stopped; as server/3
-spec server_raise(Cont :: tuple(), Class :: atom(), Reason :: term()) -> tuple().
server_raise(_Cont, _Class, _Reason) -> erlang:nif_error(undefined).
