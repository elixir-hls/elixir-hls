defmodule EHLS.Runtime.AtomVMTest do
  use ExUnit.Case, async: false

  test "it drives the LiteX SoC through :hwstream" do
    assert EHLS.Runtime.AtomVM.module() == :hwstream
    kept = for v <- ~w(EHLS_SOC EHLS_RUNTIME), do: {v, System.get_env(v)}

    try do
      System.put_env(%{"EHLS_RUNTIME" => "EHLS.Runtime.AtomVM", "EHLS_SOC" => "litex"})
      assert {_, EHLS.SoC.LiteX, EHLS.Runtime.AtomVM} = EHLS.Backend.check!()
      System.delete_env("EHLS_SOC")
      assert_raise ArgumentError, ~r/needs a SoC backend/, fn -> EHLS.Backend.check!() end
    after
      for {v, x} <- kept, do: if(x, do: System.put_env(v, x), else: System.delete_env(v))
    end
  end

  test "EHLS.Check packs values as a scalar's bytes" do
    Code.require_file(Path.join(EHLS.Runtime.AtomVM.priv(), "lib/hls_check.ex"))
    assert apply(EHLS.Check, :to_binary, [[1, 0x0102]]) == <<1, 0, 0, 0, 2, 1, 0, 0>>
    assert apply(EHLS.Check, :to_binary, [[1, -2], 2]) == <<1, 0, 0xFE, 0xFF>>
    assert apply(EHLS.Check, :to_binary, [[7], 1]) == <<7>>
  end

  @tag :tmp_dir
  test "the AtomVM runtime backend: a table of the kernels that runs through ehls_nif.h", %{tmp_dir: dir} do
    src = Path.join(dir, "kd.ex")

    File.write!(src, """
    defmodule NifKd do
      use EHLS

      @spec stream_kernel(u32) :: u32
      def stream_kernel(x) do
        a = signed(x &&& 0xFFFF, 16)
        b = signed(x >>> 16, 16)
        unsigned(if(a > b, do: a * 3 + b, else: a + b * 2), 32)
      end

      @spec halve(s16, u1) :: {[s16], u1}
      def halve(x, 1) do
        {[x >>> 1], 0}
      end

      def halve(_x, _n) do
        {[], 1}
      end
    end
    """)

    System.put_env("EHLS_RUNTIME", "EHLS.Runtime.AtomVM")

    try do
      ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Ehls.Compile.run(["--target", "cpu", "--out", dir, "--vectors", "50", src]) end)
    after
      System.delete_env("EHLS_RUNTIME")
    end

    assert File.exists?(Path.join(dir, "gen/hw_nif.erl"))
    erl = File.read!(Path.join(dir, "gen/hw_nif.erl"))
    assert erl =~ "kernel('NifKd.halve') -> 0;"
    assert erl =~ "kernel('NifKd.stream_kernel') -> 1;"
    assert erl =~ "layouts('NifKd.stream_kernel') -> {32, 32};"

    # the table runs on the host: stream_kernel(0x00020001) = 5; halve gives every second input, halved
    main = Path.join(dir, "main.c")

    File.write!(main, """
    #include <stdio.h>
    #include <stdlib.h>
    #include "ehls_nif.h"
    int main(void) {
      if (ehls_nif_count != 2) return 1;
      const struct ehls_nif_kernel *k = &ehls_nif_kernels[1];
      void *st = calloc(1, k->state_bytes);
      k->init(st);
      uint8_t in[4] = {1, 0, 2, 0}, out[4];
      if (k->run(st, in, 1, out, 0) != 4 || out[0] != 5 || out[1] || out[2] || out[3]) return 2;
      k = &ehls_nif_kernels[0];
      if (k->out_max != 1 || k->in_bytes != 2 || k->out_bytes != 2) return 3;
      st = calloc(1, k->state_bytes);
      k->init(st);
      uint8_t in2[8] = {4, 0, 8, 0, 12, 0, 16, 0}, out2[8];
      size_t n = k->run(st, in2, 2, out2, 0);          /* two calls: the state is kept */
      n += k->run(st, in2 + 4, 2, out2 + n, 0);
      printf("%zu %d %d\\n", n, out2[0], out2[2]);
      return n == 4 && out2[0] == 4 && out2[2] == 8 ? 0 : 4;
    }
    """)

    exe = Path.join(dir, "main")
    cc = System.find_executable("gcc") || System.find_executable("cc")
    inc = Path.join(EHLS.Runtime.AtomVM.priv(), "src")
    {log, 0} = System.cmd(cc, ["-Wall", "-I", inc, "-o", exe, main, Path.join(dir, "gen/ehls_nif_kernels.c")], stderr_to_stdout: true)
    refute log =~ "error"
    assert {_, 0} = System.cmd(exe, [])
  end
end
