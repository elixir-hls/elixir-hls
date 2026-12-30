"""
elixir-hls' Gowin device backend (EHLS.Device.GowinGW5A) for a LiteX build with Gowin's
tools:

    import gowin_litex          # on import: modules may add SDC lines (platform.extra_sdc)
    gowin_litex.setup(soc)      # after the SoC is built up

  * platform.extra_sdc: raw SDC lines a module appends (e.g. a USB host's ULPI pad delays),
    written after LiteX's own constraints; an entry may be a function of the Verilog namespace
    giving lines, for the final names of the ports it constrains;
  * GW_PLACE / GW_ROUTE (environment): Gowin's place_option / route_option, set only when
    given (the tools' defaults otherwise);
  * GW_SDP36=1 (environment): 32/36-bit simple dual-port block RAMs kept whole. Gowin's place
    and route (IDE 1.9.10 on) makes each two of 16/18 bits by default, more blocks than
    synthesis counted; whole ones need a core voltage of at least 0.9 V (Tang Primer 25K:
    0.9 V);
  * the worst setup and hold paths of the whole design in the timing report, which
    check_timing.py reads;
  * pin_pull and pad_constraints: the pins' constraints a package's pads ask for (hls_litex.add_hls's
    device=gowin_litex).
"""
from litex.build.generic_platform import Misc
import os

from litex.build.gowin.gowin import GowinToolchain

_orig_build_timing_constraints = GowinToolchain.build_timing_constraints


def _build_timing_constraints(self, vns):
    name, kind = _orig_build_timing_constraints(self, vns)
    extra = [line for entry in getattr(self.platform, "extra_sdc", [])
             for line in (entry(vns) if callable(entry) else [entry])]
    if extra:
        with open(name, "a") as f:
            f.write("\n" + "\n".join(extra) + "\n")
    return name, kind


GowinToolchain.build_timing_constraints = _build_timing_constraints


def setup(soc):
    # the kernels are SystemVerilog
    soc.platform.toolchain.options["verilog_std"] = "sysv2017"
    for env, opt in (("GW_PLACE", "place_option"), ("GW_ROUTE", "route_option")):
        if env in os.environ:
            soc.platform.toolchain.options[opt] = int(os.environ[env])
    if os.environ.get("GW_SDP36") == "1":
        soc.platform.toolchain.options["convert_sdp32_36_to_sdp16_18"] = 0
    # check_timing.py reads every path table: the whole design's worst setup and hold paths
    # must be in the report (project_tr_content.html)
    soc.platform.extra_sdc = getattr(soc.platform, "extra_sdc", []) + [
        "report_timing -setup -max_paths 30", "report_timing -hold -max_paths 30"]


def pin_pull(pull):
    """The pin constraints for a pull (up, down, none): hls_litex.add_hls's pin_pull."""
    return [Misc(f"PULL_MODE={pull.upper()}")]


# the balls of the banks without the on-chip differential termination, per device package (Gowin refuses
# DIFF_RESISTOR there): GW5A-25 MG121 (the Tang Primer 25K's), banks 2, 6 and 10 (Gowin's MBGA121N table)
NO_DIFF_RESISTOR = {
    "GW5A-LV25MG121": set("""G1 G2 J1 J2 J4 K1 K2 K4 L1 L2 L3 L4 A10 A11 B10 B11 C10 C11 D10 D11 E10 E11
                             A2 A3 B1 C1""".split()),
}


def pad_constraints(platform, balls, endpoint):
    """The constraints of a package's pads (ehls_package.py, hls_litex.add_hls's device): drive (mA) as DRIVE, the
    bank's VCCIO as BANK_VCCIO, diff_termination "off" as DIFF_RESISTOR=OFF where the pins' bank has the termination
    (nothing where it has none)."""
    out = []
    if endpoint.get("drive") is not None:
        out.append(Misc(f"DRIVE={endpoint['drive']}"))
    if endpoint.get("vccio") is not None:
        out.append(Misc(f"BANK_VCCIO={endpoint['vccio']}"))
    if endpoint.get("diff_termination") == "off":
        device = getattr(platform, "device", "")
        table = next((t for prefix, t in NO_DIFF_RESISTOR.items() if device.startswith(prefix)), None)
        if table is None:
            raise SystemExit(f"{endpoint['name']}: diff_termination: no table of the banks with the differential "
                             f"termination for the device {device!r} (gowin_litex.NO_DIFF_RESISTOR)")
        if not any(ball in table for ball in balls):
            out.append(Misc("DIFF_RESISTOR=OFF"))
    return out
