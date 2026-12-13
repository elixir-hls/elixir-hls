"""Gowin's lowering of Migen's specials (as the board's build makes them) for the Icarus benches, with a model of the
primitive it uses for reset synchronizers."""
from litex.build.gowin.common import gowin_special_overrides
from migen.fhdl import verilog

# Gowin's DFFP: a flip-flop set at once by PRESET, 1 at power-on
DFFP = """
module DFFP(input D, input CLK, input PRESET, output reg Q);
    initial Q = 1'b1;
    always @(posedge CLK or posedge PRESET) if (PRESET) Q <= 1'b1; else Q <= D;
endmodule
"""


def convert(top, ios, name="top"):
    """The converted design (its namespace in .ns) and its Verilog text with the models."""
    converted = verilog.convert(top, ios=ios, name=name, special_overrides=gowin_special_overrides)
    return converted, str(converted) + DFFP
