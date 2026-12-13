defmodule EHLS.KernelCheckTest do
  # The build's check of each kernel (priv/hls_compile.sh): the circuit in Icarus against the Elixir function
  use ExUnit.Case
  import ExUnit.CaptureIO

  @moduletag :circt

  # #191: the ports carry the leaves; the function is called with them regrouped as declared
  @tag :tmp_dir
  test "a defhls taking a nested tuple is checked with its argument in that shape", %{tmp_dir: dir} do
    file = Path.join(dir, "nested.ex")

    File.write!(file, """
    defmodule KernelCheckNested do
      use EHLS

      defhls pick({occurs, {go, frame}} :: {u1, {u1, u11}}) :: {u1, u11} do
        {if(occurs == 1 and go == 1, do: 1, else: 0), frame}
      end
    end
    """)

    out = capture_io(fn -> Mix.Tasks.Ehls.Compile.run(["--out", Path.join(dir, "o"), "--vectors", "50", file]) end)
    assert out =~ ~r/RESULT \S+pick: vectors=\d+ errors=0/, out
  end

  # a nested tuple result is written as its leaves, as the ports carry it; one leaf in tuples too
  @tag :tmp_dir
  test "a nested tuple result is checked", %{tmp_dir: dir} do
    file = Path.join(dir, "shapes.ex")

    File.write!(file, """
    defmodule KernelCheckShapes do
      use EHLS

      defhls deep({a, {b, c}} :: {u8, {u8, u8}}) :: {u8, {u8, u8}}, do: {c, {a, b}}

      defhls single(x :: u8) :: {{u8}}, do: {{x + 1}}
    end
    """)

    out = capture_io(fn -> Mix.Tasks.Ehls.Compile.run(["--out", Path.join(dir, "o"), "--vectors", "50", file]) end)
    assert out =~ ~r/RESULT \S+deep: vectors=\d+ errors=0/, out
    assert out =~ ~r/RESULT \S+single: vectors=\d+ errors=0/, out
  end
end
