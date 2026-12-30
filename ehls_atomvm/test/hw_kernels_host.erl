%% host test only: the register numbers of a build's hw_kernels (host_atomvm.sh writes the same into the build's
%% hw/packages.json), with the generated module's error for a name that is not one
-module(hw_kernels).
-export([reg/2, runtime/0]).
reg(lpkg, stat) -> 0;
reg(lpkg, arg) -> 1;
reg(lpkg, cmd) -> 2;
reg(Package, Name) -> erlang:error({no_register, Package, Name}).
runtime() -> hwstream.
