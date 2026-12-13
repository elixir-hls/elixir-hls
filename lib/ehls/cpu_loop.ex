defmodule EHLS.CpuLoop do
  @moduledoc """
  The call of an instance on the CPU that polls registers (a loop instance, `poll(...)` in its body), as Elixir.

      definstance transfer(req), on: :nif do
        actions =
          [req |> map(&request/1), poll({now_ms(), input(:stat)}) |> map(&sample/1)]
          |> merge()
          |> transform(@idle, &step/2)

        actions |> filter(&command?/1) |> map(&command/1) |> output([:arg, :cmd])
        actions |> filter(&answer?/1) |> map(&answer/1)
      end

      transfer(req)              # the packages' registers through the runtime (the board)
      transfer(req, hw: module)  # through module.read/1, write/2, now_ms/0 (a model in tests)

  A call runs in the caller's process, from the instance's initial states. The first round puts the argument's element
  and the poll's first sample through the stages; each later round one sample. After each round the sinks' elements
  are written into their registers (`output`: an integer into one register, a tuple's fields one register each, in the
  list's order), then the first element of the instance's value, if there is one, is the answer. A poll reads its
  registers and the time in the tuple's order; the time is the CPU's in ms, 32 bits (it wraps: compare differences).

  There is no timeout here: the stages answer (their own deadlines on the time they poll).
  """

  import Bitwise

  @compile {:no_warn_undefined, [:hw_kernels, :hw_nif, :hwnif]}

  @doc false
  # step: fn {argument's list, poll's list}, states -> {value's list, [each sink's list], states}; polls: [:now_ms |
  # {gateware, register, width}], or {:one, read} for a poll of one; sinks: [[{gateware, register, width}]]
  def call(step, init, x, polls, sinks, opts) do
    hw = hw(opts)
    polls = resolve(polls, hw)
    sinks = resolve_sinks(sinks, hw)
    round(step, init, {[x], [sample(polls, hw)]}, polls, sinks, hw)
  end

  defp round(step, states, input, polls, sinks, hw) do
    {value, written, states} = step.(input, states)
    write_sinks(sinks, written, hw)

    case value do
      [answer | _] -> answer
      [] -> round(step, states, {[], [sample(polls, hw)]}, polls, sinks, hw)
    end
  end

  @doc false
  # was hw: given (the call then runs as Elixir, through it)
  def hw?(opts), do: hw(opts) != nil

  @doc false
  # The call as the loop's C (`on: :nif` with a runtime that has the NIFs): one NIF call runs rounds for at most
  # slice_us and answers {0, value} or {1, state} (called again with the state: AtomVM runs its other processes
  # between). The loop's number and its registers' numbers are found once per process (the process dictionary).
  def nif(key, regs, in_layout, out_layout, slice_us, pack, x) do
    {l, nums} =
      case :erlang.get({:ehls_loop, key}) do
        :undefined ->
          v = {:hw_nif.loop(key), reg_numbers(regs)}
          :erlang.put({:ehls_loop, key}, v)
          v

        v ->
          v
      end

    nif_rounds(l, nums, pack.pack([x], in_layout), :undefined, slice_us, pack, out_layout)
  end

  # (no fn: this call is C in a module placed with use EHLS, on: :nif that calls the instance)
  defp reg_numbers([]), do: []
  defp reg_numbers([{gw, r} | rest]), do: [:hw_kernels.reg(gw, r) | reg_numbers(rest)]

  defp nif_rounds(l, nums, xbin, state, slice_us, pack, out_layout) do
    case :hwnif.loop(l, nums, xbin, state, slice_us) do
      {0, out} -> hd(pack.unpack(out, out_layout))
      {1, state} -> nif_rounds(l, nums, xbin, state, slice_us, pack, out_layout)
    end
  end

  defp hw([]), do: nil
  defp hw([{:hw, m} | _]), do: m
  defp hw([_ | rest]), do: hw(rest)

  # the registers by their numbers in the runtime, found once per call (a name's lookup costs more than the access)
  defp resolve({:one, r}, nil), do: {:one, resolve_one(r)}
  defp resolve(regs, nil), do: :lists.map(&resolve_one/1, regs)
  defp resolve(regs, _hw), do: regs

  defp resolve_sinks(sinks, nil), do: :lists.map(fn regs -> resolve(regs, nil) end, sinks)
  defp resolve_sinks(sinks, _hw), do: sinks

  defp resolve_one(:now_ms), do: :now_ms
  defp resolve_one({gw, r, w}), do: {:hw_kernels.reg(gw, r), r, w}

  # poll(input(:r)) / poll(now_ms()): the value; poll({...}): a tuple of the reads in order
  defp sample({:one, r}, hw), do: read(r, hw)
  defp sample(polls, hw), do: :erlang.list_to_tuple(read_all(polls, hw))

  defp read_all([], _hw), do: []
  defp read_all([p | rest], hw), do: [read(p, hw) | read_all(rest, hw)]

  defp read(:now_ms, nil), do: :erlang.monotonic_time(:millisecond) &&& 0xFFFFFFFF
  defp read(:now_ms, hw), do: hw.now_ms() &&& 0xFFFFFFFF
  defp read({i, _r, w}, nil), do: runtime().reg_read(i) &&& mask(w)
  defp read({_i, r, w}, hw), do: hw.read(r) &&& mask(w)

  defp write_sinks([], [], _hw), do: :ok

  defp write_sinks([regs | sinks], [elements | written], hw) do
    write_elements(regs, elements, hw)
    write_sinks(sinks, written, hw)
  end

  defp write_elements(_regs, [], _hw), do: :ok

  defp write_elements(regs, [e | rest], hw) do
    write_fields(regs, if(is_tuple(e), do: :erlang.tuple_to_list(e), else: [e]), hw)
    write_elements(regs, rest, hw)
  end

  defp write_fields([], [], _hw), do: :ok

  defp write_fields([reg | regs], [v | vs], hw) do
    write(reg, v, hw)
    write_fields(regs, vs, hw)
  end

  defp write({i, _r, w}, v, nil), do: runtime().reg_write(i, v &&& mask(w))
  defp write({_i, r, w}, v, hw), do: hw.write(r, v &&& mask(w))

  defp mask(w), do: (1 <<< w) - 1

  defp runtime, do: :hw_kernels.runtime()
end
