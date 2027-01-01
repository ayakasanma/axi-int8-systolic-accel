#!/usr/bin/env python3
"""
Generate realistic synthetic SRAM1RW512x32 macro abstracts (LEF, Liberty, GDS,
and Yosys blackbox SV stub) for the Nangate45 Open-Source PDK Shadow Flow.

HONESTY NOTICE (Decision D15):
  This generator creates a synthetic 45nm open-PDK SRAM abstract matching
  FakeRAM45 geometry/conventions and our RTL pinout (rtl/mem/sram_sp.sv).
  It is strictly for the Open-Source PDK Shadow Flow (Nangate45) and is NOT a
  SAED32 commercial memory compiler deliverable.

Geometry (aligned to FreePDK45 site 0.19 x 1.40 um and M4/M5 pitch 0.28 um):
  - Macro size : 79.800 um (W) x 159.600 um (H) = 12,736.08 um^2 (16 Kb, 0.78 um^2/bit)
                 Both dimensions are exact integer multiples of lcm(0.19, 1.40, 0.28) = 26.60 um
                 so placement snaps cleanly in ALL orientations (R0, MY, MX, R180, R90, R270).
  - Signal pins: 77 pins on metal4 along the EAST edge (x = 79.520..79.800 um),
                 0.280 x 0.280 um pads on 1.680 um pitch (6x M4 pitch),
                 ensuring pin orientation toward the central systolic array
                 materially impacts routing & wirelength in Experiment 1!
  - Power pins : Alternating VDD / VSS vertical stripes on metal4 (width 0.560 um,
                 pitch 4.480 um, y = 2.800..156.800 um), compatible with Nangate45
                 PDN M4->M5->M6->M7 straps in both R0/MY and R90/R270 orientations.
  - Obstructions: Full metal1-metal3 blockages + interior metal4 blockages with
                  clean 0.560 um clearance around every VDD/VSS stripe and East pins.
"""

from __future__ import annotations

import argparse
import os
import struct
from pathlib import Path
from typing import List, Tuple

# Macro physical parameters (microns, FreePDK45 grid = 0.005 um)
MACRO_NAME = "SRAM1RW512x32"
MACRO_W = 79.800   # 420 * 0.19 = 57 * 1.40 = 285 * 0.28
MACRO_H = 159.600  # 840 * 0.19 = 114 * 1.40 = 570 * 0.28
MACRO_AREA = MACRO_W * MACRO_H  # 12736.08 um^2

# Pin geometry on East edge (metal4)
PIN_X0 = 79.520
PIN_X1 = MACRO_W  # 79.800 (width = 0.280 um)
PIN_HALF_H = 0.140  # pad height = 0.280 um
PIN_PITCH = 1.680   # 6 * 0.280 um
PIN_Y_START = 14.070  # aligned to metal4/metal5 y-track (0.07 + 50*0.28)

# PG vertical stripes on metal4 (VDD / VSS alternating)
PG_Y0 = 2.800
PG_Y1 = MACRO_H - 2.800  # 156.800
PG_WIDTH = 0.560
PG_PITCH = 4.480  # 16 * 0.280 um
PG_X_START = 4.480
PG_X_MAX = 74.480
OBS_M4_CLEAR = 0.560  # clearance between M4 OBS and PG stripes / East pins
OBS_M4_X_MAX = 78.960  # leaves 0.560 um gap before PIN_X0=79.520


def build_signal_pins() -> List[Tuple[str, str, str]]:
    """Return ordered list of (pin_name, direction, use) along the East edge.

    Layout from bottom to top:
      I[0..31] (32), A[0..8] (9), CSB, WEB, CE, OEB (4), O[0..31] (32) -> 77 pins.
    Control and clock pins sit near the center of the East edge.
    """
    pins: List[Tuple[str, str, str]] = []
    for i in range(32):
        pins.append((f"I[{i}]", "INPUT", "SIGNAL"))
    for i in range(9):
        pins.append((f"A[{i}]", "INPUT", "SIGNAL"))
    pins.append(("CSB", "INPUT", "SIGNAL"))
    pins.append(("WEB", "INPUT", "SIGNAL"))
    pins.append(("CE", "INPUT", "CLOCK"))
    pins.append(("OEB", "INPUT", "SIGNAL"))
    for i in range(32):
        pins.append((f"O[{i}]", "OUTPUT", "SIGNAL"))
    assert len(pins) == 77
    return pins


def build_pg_stripes() -> Tuple[List[Tuple[float, float]], List[Tuple[float, float]]]:
    """Return (vss_x_ranges, vdd_x_ranges) for vertical metal4 PG stripes."""
    vss: List[Tuple[float, float]] = []
    vdd: List[Tuple[float, float]] = []
    idx = 0
    x = PG_X_START
    while x + PG_WIDTH <= PG_X_MAX + 1e-6:
        rng = (round(x, 3), round(x + PG_WIDTH, 3))
        if idx % 2 == 0:
            vss.append(rng)
        else:
            vdd.append(rng)
        x += PG_PITCH
        idx += 1
    return vss, vdd


def write_lef(out_path: Path) -> None:
    pins = build_signal_pins()
    vss_stripes, vdd_stripes = build_pg_stripes()

    lines: List[str] = [
        "VERSION 5.7 ;",
        'BUSBITCHARS "[]" ;',
        'DIVIDERCHAR "/" ;',
        "",
        f"# Synthetic 45nm {MACRO_NAME} abstract for Nangate45 Open-Source Shadow Flow (D15)",
        f"# Size: {MACRO_W:.3f} x {MACRO_H:.3f} um ({MACRO_AREA:.2f} um^2), 77 East-edge M4 pins",
        f"MACRO {MACRO_NAME}",
        "  CLASS BLOCK ;",
        f"  FOREIGN {MACRO_NAME} 0.000 0.000 ;",
        "  ORIGIN 0.000 0.000 ;",
        f"  SIZE {MACRO_W:.3f} BY {MACRO_H:.3f} ;",
        "  SYMMETRY X Y R90 ;",
    ]

    for idx, (name, direction, use) in enumerate(pins):
        yc = PIN_Y_START + idx * PIN_PITCH
        y0 = yc - PIN_HALF_H
        y1 = yc + PIN_HALF_H
        assert y1 < MACRO_H - 10.0, f"Pin {name} exceeds macro height"
        lines.extend([
            f"  PIN {name}",
            f"    DIRECTION {direction} ;",
            f"    USE {use} ;",
            "    SHAPE ABUTMENT ;",
            "    PORT",
            "      LAYER metal4 ;",
            f"        RECT {PIN_X0:.3f} {y0:.3f} {PIN_X1:.3f} {y1:.3f} ;",
            "    END",
            f"  END {name}",
        ])

    # VSS pin
    lines.extend([
        "  PIN VSS",
        "    DIRECTION INOUT ;",
        "    USE GROUND ;",
        "    PORT",
        "      LAYER metal4 ;",
    ])
    for x0, x1 in vss_stripes:
        lines.append(f"        RECT {x0:.3f} {PG_Y0:.3f} {x1:.3f} {PG_Y1:.3f} ;")
    lines.extend(["    END", "  END VSS"])

    # VDD pin
    lines.extend([
        "  PIN VDD",
        "    DIRECTION INOUT ;",
        "    USE POWER ;",
        "    PORT",
        "      LAYER metal4 ;",
    ])
    for x0, x1 in vdd_stripes:
        lines.append(f"        RECT {x0:.3f} {PG_Y0:.3f} {x1:.3f} {PG_Y1:.3f} ;")
    lines.extend(["    END", "  END VDD"])

    # Obstructions: full M1..M3, carved M4 (keeping clearance around PG stripes & East pins)
    all_pg = sorted(vss_stripes + vdd_stripes)
    lines.extend([
        "  OBS",
        "    LAYER metal1 ;",
        f"      RECT 0.000 0.000 {MACRO_W:.3f} {MACRO_H:.3f} ;",
        "    LAYER metal2 ;",
        f"      RECT 0.000 0.000 {MACRO_W:.3f} {MACRO_H:.3f} ;",
        "    LAYER metal3 ;",
        f"      RECT 0.000 0.000 {MACRO_W:.3f} {MACRO_H:.3f} ;",
        "    LAYER metal4 ;",
        f"      RECT 0.000 0.000 {OBS_M4_X_MAX:.3f} {PG_Y0 - OBS_M4_CLEAR:.3f} ;",
        f"      RECT 0.000 {PG_Y1 + OBS_M4_CLEAR:.3f} {OBS_M4_X_MAX:.3f} {MACRO_H:.3f} ;",
    ])

    prev_x = 0.0
    for x0, x1 in all_pg:
        obs_r = round(x0 - OBS_M4_CLEAR, 3)
        if obs_r - prev_x >= 0.28:
            lines.append(
                f"      RECT {prev_x:.3f} {PG_Y0:.3f} {obs_r:.3f} {PG_Y1:.3f} ;"
            )
        prev_x = round(x1 + OBS_M4_CLEAR, 3)
    if OBS_M4_X_MAX - prev_x >= 0.28:
        lines.append(
            f"      RECT {prev_x:.3f} {PG_Y0:.3f} {OBS_M4_X_MAX:.3f} {PG_Y1:.3f} ;"
        )

    lines.extend([
        "  END",
        f"END {MACRO_NAME}",
        "",
        "END LIBRARY",
        "",
    ])

    out_path.write_text("\n".join(lines), encoding="utf-8")


def write_lib(out_path: Path) -> None:
    """Write Nangate45-unit-matched Liberty file for SRAM1RW512x32 (~0.8 ns clk-to-q)."""
    lib_text = f"""/*
 * Synthetic 45nm Liberty timing model for {MACRO_NAME} (512 x 32 = 16 Kb)
 * Open-Source PDK Shadow Flow (Nangate45 typical corner: 1.10V, 25C).
 * Units and slew thresholds match NangateOpenCellLibrary_typical.lib verbatim.
 *
 * HONESTY NOTICE (Decision D15):
 *   Synthetic open-PDK SRAM timing model (~0.80 ns clk-to-q, 0.25 ns setup,
 *   0.10 ns hold) — NOT a SAED32 commercial memory compiler .lib/.db.
 */
library ({MACRO_NAME}) {{
  technology (cmos);
  delay_model : table_lookup;
  revision : 1.0;
  comment : "Synthetic 16Kb 512x32 SP-SRAM for Nangate45 OpenROAD Shadow Flow";

  /* Units — identical to NangateOpenCellLibrary_typical.lib */
  time_unit               : "1ns";
  leakage_power_unit      : "1nW";
  voltage_unit            : "1V";
  current_unit            : "1mA";
  pulling_resistance_unit : "1kohm";
  capacitive_load_unit      (1,ff);

  nom_process     : 1.00;
  nom_temperature : 25.00;
  nom_voltage     : 1.10;

  voltage_map (VDD, 1.10);
  voltage_map (VSS, 0.00);

  operating_conditions (typical) {{
    process     : 1.00;
    voltage     : 1.10;
    temperature : 25.00;
    tree_type   : balanced_tree;
  }}
  default_operating_conditions : typical;

  /* Thresholds — identical to NangateOpenCellLibrary_typical.lib */
  slew_lower_threshold_pct_fall : 30.00;
  slew_lower_threshold_pct_rise : 30.00;
  slew_upper_threshold_pct_fall : 70.00;
  slew_upper_threshold_pct_rise : 70.00;
  slew_derate_from_library      : 1.00;
  input_threshold_pct_fall      : 50.00;
  input_threshold_pct_rise      : 50.00;
  output_threshold_pct_fall     : 50.00;
  output_threshold_pct_rise     : 50.00;

  default_cell_leakage_power    : 0.00;
  default_leakage_power_density : 0.00;
  default_fanout_load           : 1.00;
  default_inout_pin_cap         : 1.00;
  default_input_pin_cap         : 1.00;
  default_output_pin_cap        : 0.00;
  default_max_transition        : 0.25;

  library_features (report_delay_calculation, report_power_calculation);

  lu_table_template ({MACRO_NAME}_out_delay_tpl) {{
    variable_1 : input_net_transition;
    variable_2 : total_output_net_capacitance;
    index_1 ("0.020, 0.100, 0.250");
    index_2 ("5.000, 50.000, 200.000");
  }}

  lu_table_template ({MACRO_NAME}_constraint_tpl) {{
    variable_1 : related_pin_transition;
    variable_2 : constrained_pin_transition;
    index_1 ("0.020, 0.100, 0.250");
    index_2 ("0.020, 0.100, 0.250");
  }}

  type ({MACRO_NAME}_DATA) {{
    base_type : array;
    data_type : bit;
    bit_width : 32;
    bit_from  : 31;
    bit_to    : 0;
    downto    : true;
  }}

  type ({MACRO_NAME}_ADDR) {{
    base_type : array;
    data_type : bit;
    bit_width : 9;
    bit_from  : 8;
    bit_to    : 0;
    downto    : true;
  }}

  cell ({MACRO_NAME}) {{
    area : {MACRO_AREA:.3f};
    dont_touch : true;
    dont_use : true;
    interface_timing : true;
    cell_leakage_power : 420000.0;

    pg_pin (VDD) {{
      voltage_name : VDD;
      pg_type      : primary_power;
    }}
    pg_pin (VSS) {{
      voltage_name : VSS;
      pg_type      : primary_ground;
    }}

    memory () {{
      type          : ram;
      address_width : 9;
      word_width    : 32;
    }}

    pin (CE) {{
      direction        : input;
      capacitance      : 28.000;
      clock            : true;
      min_period       : 1.000;
      max_transition   : 0.250;
      related_power_pin  : VDD;
      related_ground_pin : VSS;
    }}

    pin (CSB) {{
      direction          : input;
      capacitance        : 5.000;
      related_power_pin  : VDD;
      related_ground_pin : VSS;
      timing () {{
        related_pin : "CE";
        timing_type : setup_rising;
        rise_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.240, 0.250, 0.270", "0.245, 0.255, 0.275", "0.255, 0.265, 0.285");
        }}
        fall_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.240, 0.250, 0.270", "0.245, 0.255, 0.275", "0.255, 0.265, 0.285");
        }}
      }}
      timing () {{
        related_pin : "CE";
        timing_type : hold_rising;
        rise_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.090, 0.095, 0.105", "0.095, 0.100, 0.110", "0.105, 0.110, 0.120");
        }}
        fall_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.090, 0.095, 0.105", "0.095, 0.100, 0.110", "0.105, 0.110, 0.120");
        }}
      }}
    }}

    pin (WEB) {{
      direction          : input;
      capacitance        : 5.000;
      related_power_pin  : VDD;
      related_ground_pin : VSS;
      timing () {{
        related_pin : "CE";
        timing_type : setup_rising;
        rise_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.240, 0.250, 0.270", "0.245, 0.255, 0.275", "0.255, 0.265, 0.285");
        }}
        fall_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.240, 0.250, 0.270", "0.245, 0.255, 0.275", "0.255, 0.265, 0.285");
        }}
      }}
      timing () {{
        related_pin : "CE";
        timing_type : hold_rising;
        rise_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.090, 0.095, 0.105", "0.095, 0.100, 0.110", "0.105, 0.110, 0.120");
        }}
        fall_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.090, 0.095, 0.105", "0.095, 0.100, 0.110", "0.105, 0.110, 0.120");
        }}
      }}
    }}

    pin (OEB) {{
      direction          : input;
      capacitance        : 4.000;
      related_power_pin  : VDD;
      related_ground_pin : VSS;
    }}

    bus (A) {{
      bus_type           : {MACRO_NAME}_ADDR;
      direction          : input;
      capacitance        : 5.000;
      related_power_pin  : VDD;
      related_ground_pin : VSS;
      timing () {{
        related_pin : "CE";
        timing_type : setup_rising;
        rise_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.250, 0.260, 0.280", "0.255, 0.265, 0.285", "0.265, 0.275, 0.295");
        }}
        fall_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.250, 0.260, 0.280", "0.255, 0.265, 0.285", "0.265, 0.275, 0.295");
        }}
      }}
      timing () {{
        related_pin : "CE";
        timing_type : hold_rising;
        rise_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.090, 0.095, 0.105", "0.095, 0.100, 0.110", "0.105, 0.110, 0.120");
        }}
        fall_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.090, 0.095, 0.105", "0.095, 0.100, 0.110", "0.105, 0.110, 0.120");
        }}
      }}
    }}

    bus (I) {{
      bus_type           : {MACRO_NAME}_DATA;
      direction          : input;
      capacitance        : 5.000;
      related_power_pin  : VDD;
      related_ground_pin : VSS;
      memory_write () {{
        address    : A;
        clocked_on : "CE";
      }}
      timing () {{
        related_pin : "CE";
        timing_type : setup_rising;
        rise_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.240, 0.250, 0.270", "0.245, 0.255, 0.275", "0.255, 0.265, 0.285");
        }}
        fall_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.240, 0.250, 0.270", "0.245, 0.255, 0.275", "0.255, 0.265, 0.285");
        }}
      }}
      timing () {{
        related_pin : "CE";
        timing_type : hold_rising;
        rise_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.090, 0.095, 0.105", "0.095, 0.100, 0.110", "0.105, 0.110, 0.120");
        }}
        fall_constraint ({MACRO_NAME}_constraint_tpl) {{
          values ("0.090, 0.095, 0.105", "0.095, 0.100, 0.110", "0.105, 0.110, 0.120");
        }}
      }}
    }}

    bus (O) {{
      bus_type           : {MACRO_NAME}_DATA;
      direction          : output;
      max_capacitance    : 350.000;
      related_power_pin  : VDD;
      related_ground_pin : VSS;
      memory_read () {{
        address : A;
      }}
      timing () {{
        related_pin  : "CE";
        timing_type  : rising_edge;
        timing_sense : non_unate;
        cell_rise ({MACRO_NAME}_out_delay_tpl) {{
          values ("0.740, 0.820, 0.980", "0.760, 0.840, 1.000", "0.790, 0.870, 1.040");
        }}
        cell_fall ({MACRO_NAME}_out_delay_tpl) {{
          values ("0.740, 0.820, 0.980", "0.760, 0.840, 1.000", "0.790, 0.870, 1.040");
        }}
        rise_transition ({MACRO_NAME}_out_delay_tpl) {{
          values ("0.025, 0.075, 0.190", "0.030, 0.080, 0.200", "0.035, 0.085, 0.215");
        }}
        fall_transition ({MACRO_NAME}_out_delay_tpl) {{
          values ("0.025, 0.075, 0.190", "0.030, 0.080, 0.200", "0.035, 0.085, 0.215");
        }}
      }}
    }}
  }}
}}
"""
    out_path.write_text(lib_text, encoding="utf-8")


# -----------------------------------------------------------------------------
# Pure-Python GDSII binary writer (no external dependency required; verified by KLayout)
# -----------------------------------------------------------------------------
def _gds_record(rec_type: int, data_type: int, payload: bytes = b"") -> bytes:
    length = 4 + len(payload)
    return struct.pack(">HBB", length, rec_type, data_type) + payload


def _gds_str(rec_type: int, s: str) -> bytes:
    b = s.encode("ascii")
    if len(b) % 2 == 1:
        b += b"\x00"
    return _gds_record(rec_type, 0x06, b)


def _gds_real8(val: float) -> bytes:
    """Encode IEEE float into 8-byte GDSII excess-64 base-16 floating point."""
    if val == 0.0:
        return b"\x00" * 8
    sign = 0x80 if val < 0 else 0x00
    v = abs(val)
    exp = 0
    while v >= 1.0:
        v /= 16.0
        exp += 1
    while v < 1.0 / 16.0:
        v *= 16.0
        exp -= 1
    mant = int(round(v * (1 << 56)))
    if mant >= (1 << 56):
        mant >>= 4
        exp += 1
    byte0 = sign | ((exp + 64) & 0x7F)
    return bytes([byte0]) + mant.to_bytes(7, "big")


def _gds_box(layer: int, datatype: int, x0: float, y0: float, x1: float, y1: float, dbu: int = 2000) -> bytes:
    ix0, iy0 = int(round(x0 * dbu)), int(round(y0 * dbu))
    ix1, iy1 = int(round(x1 * dbu)), int(round(y1 * dbu))
    pts = [ix0, iy0, ix1, iy0, ix1, iy1, ix0, iy1, ix0, iy0]
    return (
        _gds_record(0x08, 0x00)  # BOUNDARY
        + _gds_record(0x0D, 0x02, struct.pack(">H", layer))     # LAYER
        + _gds_record(0x0E, 0x02, struct.pack(">H", datatype))  # DATATYPE
        + _gds_record(0x10, 0x03, struct.pack(">10i", *pts))    # XY
        + _gds_record(0x11, 0x00)  # ENDEL
    )


def _gds_text(layer: int, texttype: int, x: float, y: float, label: str, dbu: int = 2000) -> bytes:
    ix, iy = int(round(x * dbu)), int(round(y * dbu))
    return (
        _gds_record(0x0C, 0x00)  # TEXT
        + _gds_record(0x0D, 0x02, struct.pack(">H", layer))     # LAYER
        + _gds_record(0x16, 0x02, struct.pack(">H", texttype))  # TEXTTYPE
        + _gds_record(0x10, 0x03, struct.pack(">2i", ix, iy))   # XY
        + _gds_str(0x19, label)                                  # STRING
        + _gds_record(0x11, 0x00)                                # ENDEL
    )


def write_gds(out_path: Path) -> None:
    """Write FreePDK45-layer-compatible GDSII for SRAM1RW512x32 (DBU = 0.0005 um = 2000/um)."""
    # FreePDK45.lyt GDS layers:
    #   metal1=11/0, metal2=13/0, metal3=15/0, metal4=17/0, OUTLINE=235/0
    dbu = 2000  # 1/2000 um = 0.5 nm (matches NangateOpenCellLibrary.tech.lef DATABASE MICRONS 2000)
    pins = build_signal_pins()
    vss_stripes, vdd_stripes = build_pg_stripes()

    ts = struct.pack(">12H", 2026, 1, 1, 0, 0, 0, 2026, 1, 1, 0, 0, 0)
    chunks: List[bytes] = [
        _gds_record(0x00, 0x02, struct.pack(">H", 600)),  # HEADER v6
        _gds_record(0x01, 0x02, ts),                      # BGNLIB
        _gds_str(0x02, MACRO_NAME),                       # LIBNAME
        _gds_record(0x03, 0x05, _gds_real8(1.0 / dbu) + _gds_real8(1e-6 / dbu)),  # UNITS
        _gds_record(0x05, 0x02, ts),                      # BGNSTR
        _gds_str(0x06, MACRO_NAME),                       # STRNAME
    ]

    # Macro outline (layer 235/0)
    chunks.append(_gds_box(235, 0, 0.0, 0.0, MACRO_W, MACRO_H, dbu))

    # Realistic internal SRAM visual structure: 4 sub-array banks (metal1/2/3) + row/col periphery
    bank_defs = [
        (3.0, 8.0, 36.0, 74.0),
        (41.0, 8.0, 74.0, 74.0),
        (3.0, 85.0, 36.0, 151.0),
        (41.0, 85.0, 74.0, 151.0),
    ]
    for bx0, by0, bx1, by1 in bank_defs:
        # Sub-array fill on metal1 (11/0)
        chunks.append(_gds_box(11, 0, bx0, by0, bx1, by1, dbu))
        # Bitline stripes on metal2 (13/0)
        x = bx0 + 1.0
        while x + 0.6 <= bx1 - 0.5:
            chunks.append(_gds_box(13, 0, x, by0 + 0.5, x + 0.5, by1 - 0.5, dbu))
            x += 2.2
        # Wordline stripes on metal3 (15/0)
        y = by0 + 1.0
        while y + 0.6 <= by1 - 0.5:
            chunks.append(_gds_box(15, 0, bx0 + 0.5, y, bx1 - 0.5, y + 0.5, dbu))
            y += 2.8

    # Central wordline decoder & sense-amp periphery strips on metal2/metal3
    chunks.append(_gds_box(13, 0, 36.8, 6.0, 40.2, 153.6, dbu))
    chunks.append(_gds_box(15, 0, 2.5, 76.0, 75.5, 83.0, dbu))

    # Macro metal4 perimeter guard ring + PG stripes (17/0)
    for x0, x1 in vss_stripes + vdd_stripes:
        chunks.append(_gds_box(17, 0, x0, PG_Y0, x1, PG_Y1, dbu))

    # Exact East-edge metal4 signal pins (17/0) matching LEF 1:1
    for idx, (name, _direction, _use) in enumerate(pins):
        yc = PIN_Y_START + idx * PIN_PITCH
        chunks.append(_gds_box(17, 0, PIN_X0, yc - PIN_HALF_H, PIN_X1, yc + PIN_HALF_H, dbu))

    # Labels
    chunks.append(_gds_text(235, 0, MACRO_W * 0.5, MACRO_H * 0.5, MACRO_NAME, dbu))
    chunks.append(_gds_text(17, 0, vdd_stripes[0][0], PG_Y0 + 1.0, "VDD", dbu))
    chunks.append(_gds_text(17, 0, vss_stripes[0][0], PG_Y0 + 1.0, "VSS", dbu))

    chunks.extend([
        _gds_record(0x07, 0x00),  # ENDSTR
        _gds_record(0x04, 0x00),  # ENDLIB
    ])

    out_path.write_bytes(b"".join(chunks))


def write_blackbox_sv(out_path: Path) -> None:
    sv_text = f"""`default_nettype none
// Yosys blackbox declaration for {MACRO_NAME} (Open-Source Nangate45 Shadow Flow)
(* blackbox *)
module {MACRO_NAME} (
  input  wire [8:0]  A,
  input  wire        CE,
  input  wire        WEB,
  input  wire        OEB,
  input  wire        CSB,
  input  wire [31:0] I,
  output wire [31:0] O
);
endmodule
`default_nettype wire
"""
    out_path.write_text(sv_text, encoding="utf-8")


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate Nangate45 synthetic SRAM1RW512x32 abstracts.")
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=Path(__file__).resolve().parent / "macros",
        help="Output directory for LEF/LIB/GDS/SV blackbox",
    )
    args = parser.parse_args()
    out_dir: Path = args.out_dir
    out_dir.mkdir(parents=True, exist_ok=True)

    lef_path = out_dir / f"{MACRO_NAME}.lef"
    lib_path = out_dir / f"{MACRO_NAME}.lib"
    gds_path = out_dir / f"{MACRO_NAME}.gds"
    bb_path = out_dir / f"{MACRO_NAME}_bb.sv"

    write_lef(lef_path)
    write_lib(lib_path)
    write_gds(gds_path)
    write_blackbox_sv(bb_path)

    print(f"[gen_sram_macro] Generated {MACRO_NAME} ({MACRO_W:.3f} x {MACRO_H:.3f} um, {MACRO_AREA:.2f} um^2):")
    for p in (lef_path, lib_path, gds_path, bb_path):
        print(f"  - {p} ({os.path.getsize(p):,} bytes)")


if __name__ == "__main__":
    main()
