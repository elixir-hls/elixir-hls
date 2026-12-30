defmodule EHLS.Examples.ClockedSPI do
  @moduledoc """
  FPGA-only SPI mode 0 transmitter. Send 0xA6 MSB first while CS is low.
  Raise start to send one byte and lower it to re-arm after the transfer.
  """

  use EHLS,
    blocks: [
      {EHLS.GPIO,
       in: [start: "j5:0"],
       out: [cs_n: "j5:1", sck: "j5:2", mosi: "j5:3"],
       groups: [spi: [:cs_n, :sck, :mosi]]}
    ]

  import Bitwise

  # Pin word: bit 0 is CS (active low), bit 1 is SCK, and bit 2 is MOSI.
  @idle 0b001
  @byte 0xA6

  # Phases 16 and 17 are idle and wait-for-release, respectively.
  # The transfer counts down from 15 to 0, using two edges per bit.

  @spec step(u1, u5) :: {[u3], u5}
  def step(start, phase) do
    cond do
      phase == 16 ->
        {[@idle], if(start == 1, do: 15, else: 16)}

      phase < 16 ->
        bit_index = phase >>> 1
        mosi = (@byte >>> bit_index) &&& 1
        sck = (phase + 1) &&& 1
        {[(mosi <<< 2) ||| (sck <<< 1)], if(phase == 0, do: 17, else: phase - 1)}

      start == 0 ->
        {[@idle], 16}

      true ->
        {[@idle], 17}
    end
  end

  definstance transmit, on: :fpga do
    input(:start)
    |> sync(:sys)
    |> transform(16, &step/2, initial: @idle)
    |> output(:spi)
  end
end
