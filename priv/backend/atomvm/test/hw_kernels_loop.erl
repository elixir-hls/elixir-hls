%% host test only: the register numbers of host_shim.c's model, as a build's hw_kernels gives them
-module(hw_kernels).
-export([reg/2, runtime/0]).
reg(lpkg, stat) -> 0;
reg(lpkg, arg) -> 1;
reg(lpkg, cmd) -> 2.
runtime() -> hwstream.
