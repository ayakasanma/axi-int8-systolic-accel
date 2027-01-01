"""
flow/tests/test_flow_tools.py
Local offline verification suite for Milestone M5 (SAED32 Commercial Flow Scripts).

HONESTY NOTICE (Decision D15):
  Commercial Synopsys/Cadence EDA tools and SAED32 libraries are NOT installed
  in this local sandbox. All report parsing tests below use clearly labeled
  SYNTHETIC UNIT-TEST FIXTURES generated in `tmp_path` solely to verify regex
  parsing, unit normalization, delta math, and Markdown/JSON rendering.
  No commercial tool results are claimed or fabricated.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest

FLOW_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = FLOW_DIR.parent
TCL_LINT = FLOW_DIR / "scripts" / "utils" / "tcl_lint.tcl"
COLLECT_QOR = FLOW_DIR / "scripts" / "utils" / "collect_qor.py"
DAY0_SCRIPT = FLOW_DIR / "scripts" / "day0" / "day0_check.sh"
KLAYOUT_RENDER = FLOW_DIR / "pv" / "klayout_render.py"


def _discover_flow_files(suffixes: tuple[str, ...]) -> list[Path]:
    found: list[Path] = []
    for p in sorted(FLOW_DIR.rglob("*")):
        if not p.is_file():
            continue
        rel = p.relative_to(FLOW_DIR)
        if rel.parts[0] in {"openroad", "runs", "reports", "logs", "tests"}:
            continue
        if p.name == "tcl_lint.tcl":
            continue
        if any(p.name.endswith(sfx) for sfx in suffixes):
            found.append(p)
    return found


def _run(cmd: list[str], cwd: Path = REPO_ROOT, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    return subprocess.run(
        cmd,
        cwd=str(cwd),
        env=merged_env,
        capture_output=True,
        text=True,
        timeout=60,
    )


# =============================================================================
# 1. Tcl Static + Runtime Stub Lint across ALL flow .tcl / .sdc / .tcl.tpl files
# =============================================================================
ALL_TCL_FILES = _discover_flow_files((".tcl", ".sdc", ".tcl.tpl"))


def test_tcl_files_discovered():
    assert len(ALL_TCL_FILES) >= 20, f"Expected >=20 Tcl/SDC flow files, found {len(ALL_TCL_FILES)}"


@pytest.mark.parametrize(
    "tcl_file",
    ALL_TCL_FILES,
    ids=[str(p.relative_to(FLOW_DIR)) for p in ALL_TCL_FILES],
)
def test_tcl_stub_lint_all_scripts(tcl_file: Path):
    res = _run(["tclsh", str(TCL_LINT), str(tcl_file)])
    assert res.returncode == 0, f"tcl_lint failed for {tcl_file}:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
    assert "[LINT_OK]" in res.stdout


@pytest.mark.parametrize(
    "rel_path,tool,env_pairs",
    [
        ("constraints/cdc.sdc", "synopsys", []),
        ("constraints/cdc.sdc", "cadence", []),
        ("constraints/tpu_top.sdc", "synopsys", ["STAGE=syn"]),
        ("constraints/tpu_top.sdc", "synopsys", ["STAGE=sta"]),
        ("constraints/tpu_top.sdc", "cadence", ["STAGE=pnr"]),
        ("config/dont_use.tcl", "synopsys", []),
        ("config/dont_use.tcl", "cadence", []),
        ("syn/dc_synth.tcl", "synopsys", ["VT_MODE=rvt_only", "ICG_EN=0"]),
        ("syn/dc_synth.tcl", "synopsys", ["VT_MODE=rvt_hvt", "ICG_EN=1"]),
        ("syn/dc_synth.tcl", "synopsys", ["VT_MODE=mix", "ICG_EN=1", "CORE_MHZ=500.0"]),
        ("pnr/icc2/02_floorplan.tcl", "synopsys", ["FP_MODE=clustered"]),
        ("pnr/icc2/02_floorplan.tcl", "synopsys", ["FP_MODE=symmetric"]),
        ("pnr/icc2/run_icc2.tcl", "synopsys", ["FP_MODE=clustered", "VT_MODE=rvt_only", "ICG_EN=0"]),
        ("pnr/icc2/run_icc2.tcl", "synopsys", ["FP_MODE=symmetric", "VT_MODE=mix", "ICG_EN=1"]),
        ("pnr/innovus/run_innovus.tcl", "cadence", ["FP_MODE=clustered"]),
        ("pnr/innovus/run_innovus.tcl", "cadence", ["FP_MODE=symmetric"]),
        ("sta/pt_sta.tcl", "synopsys", ["CORNER=ss"]),
        ("sta/pt_sta.tcl", "synopsys", ["CORNER=ff"]),
        ("sta/pt_sta.tcl", "synopsys", ["CORNER=tt"]),
        ("power/pt_power.tcl", "synopsys", ["CORNER=tt", "VT_MODE=rvt_only", "ICG_EN=0"]),
        ("power/pt_power.tcl", "synopsys", ["CORNER=ss", "VT_MODE=mix", "ICG_EN=1"]),
        ("fm/fm_rtl2gate.tcl", "synopsys", ["VT_MODE=rvt_only", "ICG_EN=0"]),
        ("fm/fm_rtl2pnr.tcl", "synopsys", ["VT_MODE=mix", "ICG_EN=1"]),
    ],
)
def test_tcl_lint_mode_matrix(rel_path: str, tool: str, env_pairs: list[str]):
    cmd = ["tclsh", str(TCL_LINT), "--tool", tool]
    for kv in env_pairs:
        cmd.extend(["--env", kv])
    cmd.append(str(FLOW_DIR / rel_path))
    res = _run(cmd)
    assert res.returncode == 0, f"Mode matrix failed ({rel_path}, {tool}, {env_pairs}):\n{res.stdout}\n{res.stderr}"


def test_tcl_lint_catches_undefined_var_and_bad_braces(tmp_path: Path):
    """Negative tests proving tcl_lint.tcl genuinely fails on broken Tcl."""
    bad_var = tmp_path / "undef_var.tcl"
    bad_var.write_text("create_clock -period $UNDEF_PERIOD_XYZ [get_ports aclk]\n", encoding="utf-8")
    r1 = _run(["tclsh", str(TCL_LINT), str(bad_var)])
    assert r1.returncode != 0, "Expected tcl_lint to fail on undefined variable"
    assert "UNDEF_PERIOD_XYZ" in r1.stderr

    bad_brace = tmp_path / "bad_brace.tcl"
    bad_brace.write_text("if {1} {\n  puts \"unclosed\n", encoding="utf-8")
    r2 = _run(["tclsh", str(TCL_LINT), str(bad_brace)])
    assert r2.returncode != 0, "Expected tcl_lint to fail on unbalanced braces"
    assert "Static syntax error" in r2.stderr


# =============================================================================
# 2. Bash Syntax & Executable Checks across ALL flow/**/*.sh scripts
# =============================================================================
ALL_SH_FILES = _discover_flow_files((".sh",))


def test_sh_files_discovered():
    assert len(ALL_SH_FILES) >= 8, f"Expected >=8 shell scripts under flow/, found {len(ALL_SH_FILES)}"


@pytest.mark.parametrize(
    "sh_file",
    ALL_SH_FILES,
    ids=[str(p.relative_to(FLOW_DIR)) for p in ALL_SH_FILES],
)
def test_bash_syntax_and_executable(sh_file: Path):
    res = _run(["bash", "-n", str(sh_file)])
    assert res.returncode == 0, f"bash -n failed for {sh_file}:\n{res.stderr}"
    assert os.access(sh_file, os.X_OK), f"Shell script {sh_file} must be executable (+x)"


# =============================================================================
# 3. Day-0 Inventory Script (Dry-Run + Mock Synopsys EDK + Mock Cadence EDK)
# =============================================================================
def test_day0_dry_run_sandbox(tmp_path: Path):
    res = _run(["bash", str(DAY0_SCRIPT), "--dry-run", "--no-find", "--out-dir", str(tmp_path)])
    assert res.returncode == 0, f"day0_check.sh --dry-run failed:\n{res.stdout}\n{res.stderr}"

    tcl_out = tmp_path / "config" / "saed32_paths.tcl"
    mk_out = tmp_path / "config" / "saed32_paths.mk"
    md_out = tmp_path / "reports" / "day0_inventory.md"
    assert tcl_out.is_file()
    assert mk_out.is_file()
    assert md_out.is_file()

    # Generated Tcl file must pass tcl_lint cleanly
    lint_res = _run(["tclsh", str(TCL_LINT), str(tcl_out)])
    assert lint_res.returncode == 0, f"Generated saed32_paths.tcl failed tcl_lint:\n{lint_res.stderr}"

    md_text = md_out.read_text(encoding="utf-8")
    assert "MISSING" in md_text
    assert "PNR_TOOL" in md_text


def test_day0_mock_synopsys_edk_discovery(tmp_path: Path):
    """Verify Day-0 discovery on a synthetic Synopsys-native SAED32 directory tree."""
    edk = tmp_path / "SAED32_EDK"
    out = tmp_path / "out"

    # Build minimal synthetic SAED32 EDK directory structure
    for vt in ("rvt", "hvt", "lvt"):
        (edk / f"lib/stdcell_{vt}/db_nldm").mkdir(parents=True)
        (edk / f"lib/stdcell_{vt}/ndm").mkdir(parents=True)
        (edk / f"lib/stdcell_{vt}/lef").mkdir(parents=True)
        (edk / f"lib/stdcell_{vt}/gds").mkdir(parents=True)
        (edk / f"lib/stdcell_{vt}/verilog").mkdir(parents=True)
        for pvt in ("ss0p95v125c", "ff1p16vn40c", "tt1p05v25c"):
            (edk / f"lib/stdcell_{vt}/db_nldm/saed32{vt}_{pvt}.db").write_text("MOCK_DB\n")
        (edk / f"lib/stdcell_{vt}/ndm/saed32{vt}_c.ndm").write_text("MOCK_NDM\n")
        (edk / f"lib/stdcell_{vt}/gds/saed32nm_{vt}_oa.gds").write_text("MOCK_GDS\n")
        (edk / f"lib/stdcell_{vt}/verilog/saed32nm_{vt}.v").write_text("module NBUFFX4_RVT; endmodule\n")

    # Realistic RVT .lib & .lef snippets (synthetic)
    (edk / "lib/stdcell_rvt/db_nldm/saed32rvt_ss0p95v125c.lib").write_text(
        'default_threshold_voltage_group : "RVT";\n'
        'cell (CGLPPRX2_RVT) {\n'
        '  clock_gating_integrated_cell : latch_posedge_precontrol;\n'
        '}\n'
    )
    (edk / "lib/stdcell_rvt/lef/saed32nm_rvt_1p9m.lef").write_text(
        'VERSION 5.5 ;\nBUSBITCHARS "_<>" ;\nSITE unit\nEND unit\n'
    )

    # SRAM collateral
    for sub in ("db_nldm", "ndm", "lef", "gds", "verilog"):
        (edk / f"lib/sram/{sub}").mkdir(parents=True)
    (edk / "lib/sram/db_nldm/saed32sram_ss0p95v125c.db").write_text("MOCK_SRAM_DB\n")
    (edk / "lib/sram/db_nldm/saed32sram_ss0p95v125c.lib").write_text(
        'cell (SRAM1RW512x32) {\n'
        '  pin (CE) {}\n  pin (CSB) {}\n  pin (WEB) {}\n  pin (OEB) {}\n'
        '  bus (A) {}\n  bus (I) {}\n  bus (O) {}\n'
        '}\n'
        'cell (SRAM1RW256x32) {}\n'
    )
    (edk / "lib/sram/ndm/saed32sram_c.ndm").write_text("MOCK_SRAM_NDM\n")
    (edk / "lib/sram/lef/saed32sram.lef").write_text("MACRO SRAM1RW512x32\nEND SRAM1RW512x32\n")
    (edk / "lib/sram/gds/saed32sram.gds").write_text("MOCK_SRAM_GDS\n")
    (edk / "lib/sram/verilog/saed32sram.v").write_text("module SRAM1RW512x32(A,CE,WEB,OEB,CSB,I,O); endmodule\n")

    # Tech collateral
    for sub in ("milkyway", "star_rcxt", "icv_drc"):
        (edk / f"tech/{sub}").mkdir(parents=True)
    (edk / "tech/milkyway/saed32nm_1p9m_mw.tf").write_text("MOCK_TF\n")
    (edk / "tech/milkyway/saed32nm_1p9m_gdsout_mw.map").write_text("MOCK_GDSMAP\n")
    (edk / "tech/milkyway/saed32nm_ant_1p9m.tcl").write_text("# MOCK ANT\n")
    (edk / "tech/star_rcxt/saed32nm_1p9m_Cmax.tluplus").write_text("MOCK_CMAX\n")
    (edk / "tech/star_rcxt/saed32nm_1p9m_Cmin.tluplus").write_text("MOCK_CMIN\n")
    (edk / "tech/star_rcxt/saed32nm_tf_itf_tluplus.map").write_text("MOCK_MAP\n")
    (edk / "tech/icv_drc/saed32nm_1p9m_drc_rules.rs").write_text("// MOCK ICV\n")

    res = _run(["bash", str(DAY0_SCRIPT), "--dry-run", "--saed32-root", str(edk), "--out-dir", str(out)])
    assert res.returncode == 0, res.stderr

    tcl_text = (out / "config" / "saed32_paths.tcl").read_text(encoding="utf-8")
    md_text = (out / "reports" / "day0_inventory.md").read_text(encoding="utf-8")

    assert 'set PNR_TOOL_RECOMMENDED "icc2"' in tcl_text
    assert 'set SAED32_SRAM_MACRO "SRAM1RW512x32"' in tcl_text
    assert 'set SAED32_SITE_NAME "unit"' in tcl_text
    assert "CGLPPRX2_RVT" in md_text
    assert "SRAM1RW512x32" in md_text
    assert "saed32nm_1p9m_drc_rules.rs" in md_text


def test_saed32_paths_example_lint():
    """Reference saed32_paths.tcl.example must also pass tcl_lint cleanly."""
    example = FLOW_DIR / "config" / "saed32_paths.tcl.example"
    res = _run(["tclsh", str(TCL_LINT), str(example)])
    assert res.returncode == 0, res.stderr
    assert "[LINT_OK]" in res.stdout


def test_day0_env_var_override(tmp_path: Path):
    """Verify SAED32_ROOT environment variable is respected by day0_check.sh."""
    edk = tmp_path / "CUSTOM_SAED32"
    out = tmp_path / "out_env"
    (edk / "lib/stdcell_rvt/db_nldm").mkdir(parents=True)
    (edk / "lib/stdcell_rvt/db_nldm/saed32rvt_ss0p95v125c.db").write_text("MOCK\n")

    res = _run(
        ["bash", str(DAY0_SCRIPT), "--dry-run", "--out-dir", str(out)],
        env={"SAED32_ROOT": str(edk)},
    )
    assert res.returncode == 0, res.stderr
    tcl_text = (out / "config" / "saed32_paths.tcl").read_text(encoding="utf-8")
    assert f'set SAED32_ROOT "{edk}"' in tcl_text


def test_day0_mock_cadence_only_recommends_innovus(tmp_path: Path):
    """When only Cadence collateral (tech.lef + capTables) is present, Day-0 recommends innovus."""
    edk = tmp_path / "SAED32_CADENCE"
    out = tmp_path / "out"
    (edk / "lib/stdcell_rvt/lef").mkdir(parents=True)
    (edk / "cadence_cap_tech").mkdir(parents=True)
    (edk / "cadence_cap_tech/tech.lef").write_text("LAYER M1\nEND M1\n")
    (edk / "cadence_cap_tech/saed32nm_1p9m_Cmax.cap").write_text("MOCK_CAP\n")
    (edk / "cadence_cap_tech/saed32nm_1p9m_Cmin.cap").write_text("MOCK_CAP\n")

    res = _run(["bash", str(DAY0_SCRIPT), "--dry-run", "--saed32-root", str(edk), "--out-dir", str(out)])
    assert res.returncode == 0, res.stderr
    tcl_text = (out / "config" / "saed32_paths.tcl").read_text(encoding="utf-8")
    assert 'set PNR_TOOL_RECOMMENDED "innovus"' in tcl_text


# =============================================================================
# 4. Dry-Run Smoke Tests for Experiment Drivers, VCS, ICV, and Calibre Wrappers
# =============================================================================
@pytest.mark.parametrize(
    "cmd",
    [
        ["bash", str(FLOW_DIR / "experiments" / "run_exp1_floorplan.sh"), "--dry-run"],
        ["bash", str(FLOW_DIR / "experiments" / "run_exp2_lowpower.sh"), "--dry-run"],
        ["bash", str(FLOW_DIR / "experiments" / "run_exp3_mmmc_signoff.sh"), "--dry-run"],
        ["bash", str(FLOW_DIR / "sim" / "run_vcs_rtl.sh"), "--dry-run"],
        ["bash", str(FLOW_DIR / "sim" / "run_vcs_gls.sh"), "--corner", "max", "--dry-run"],
        ["bash", str(FLOW_DIR / "sim" / "run_vcs_gls.sh"), "--corner", "min", "--dry-run"],
        ["bash", str(FLOW_DIR / "pv" / "icv_drc_lvs.sh"), "--dry-run"],
        ["bash", str(FLOW_DIR / "pv" / "calibre_template.sh"), "--dry-run"],
        ["bash", str(FLOW_DIR / "scripts" / "day0" / "smoke_vcs.sh"), "--dry-run"],
    ],
)
def test_shell_drivers_dry_run(cmd: list[str]):
    res = _run(cmd)
    assert res.returncode == 0, f"Dry-run failed for {cmd}:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
    assert "DRY-RUN" in res.stdout


# =============================================================================
# 5. QoR Parser Unit Tests on SYNTHETIC Fixture Reports (NOT real EDA output!)
# =============================================================================
def _write_synthetic_run(
    run_dir: Path,
    *,
    pnr_wns: float,
    pnr_tns: float,
    sta_ss_wns: float,
    sta_ff_hold_wns: float,
    wirelength_um: float,
    via_count: int,
    overflow_pct: float,
    drc_errors: int,
    lvs_errors: int,
    leak_mw: float,
    dyn_mw: float,
    clk_dyn_mw: float,
    reg_dyn_mw: float,
    icg_count: int,
    gated_pct: float,
    hvt_pct: float,
    rvt_pct: float,
    lvt_pct: float,
    cdc_skew_ns: float = 0.215,
    ignored_exc: int = 0,
) -> None:
    """Create clearly marked SYNTHETIC UNIT-TEST FIXTURE report files."""
    rpt = run_dir / "reports"
    for sub in ("syn", "pnr", "sta_ss", "sta_ff", "power", "fm_syn", "fm_pnr", "pv"):
        (rpt / sub).mkdir(parents=True, exist_ok=True)

    header = "# SYNTHETIC UNIT-TEST FIXTURE — NOT REAL COMMERCIAL TOOL OUTPUT\n"
    setup_viols = 0 if sta_ss_wns >= 0 else 12
    hold_viols = 0 if sta_ff_hold_wns >= 0 else 4

    (rpt / "pnr" / "qor.rpt").write_text(
        header
        + f"Design WNS: {pnr_wns:.3f} TNS: {pnr_tns:.3f} Number of Violating Paths: {0 if pnr_wns >= 0 else 14}\n"
        + f"Design (Hold) WNS: {sta_ff_hold_wns:.3f} TNS: 0.000 Number of Violating Paths: {hold_viols}\n"
        + "Total Cell Area: 215400.5\nLeaf Cell Count: 18420\nSequential Cell Count: 4210\n"
    )
    (rpt / "pnr" / "routing.rpt").write_text(
        header + f"Total Wire Length : {wirelength_um:.1f} um\nTotal Via Count : {via_count}\n"
    )
    (rpt / "pnr" / "congestion.rpt").write_text(
        header + f"Both Dirs: Overflow = 48 Max = 2 ({overflow_pct:.2f}%)\n"
    )
    (rpt / "pnr" / "drc.rpt").write_text(header + f"Total number of DRCs = {drc_errors}\n")
    (rpt / "pnr" / "lvs.rpt").write_text(header + f"Total LVS errors = {lvs_errors}\n")

    (rpt / "sta_ss" / "qor.rpt").write_text(
        header
        + f"Design WNS: {sta_ss_wns:.3f} TNS: {0.0 if sta_ss_wns >= 0 else -1.85:.3f} Number of Violating Paths: {setup_viols}\n"
        + "Max Trans Violations: 0\nMax Cap Violations: 0\n"
    )
    (rpt / "sta_ff" / "qor.rpt").write_text(
        header
        + f"Design (Hold) WNS: {sta_ff_hold_wns:.3f} TNS: 0.000 Number of Violating Paths: {hold_viols}\n"
    )
    (rpt / "sta_ss" / "exceptions_ignored.rpt").write_text(
        header + ("No ignored exceptions.\n" if ignored_exc == 0 else "set_max_delay 2.5 -from a -to b\n" * ignored_exc)
    )
    (rpt / "sta_ss" / "cdc_skew.rpt").write_text(
        header
        + f"u_in_fifo_w2r          6     0.3100     {0.31 + cdc_skew_ns:.4f}     {cdc_skew_ns:.4f}     1.2500     PASS\n"
        + "CDC_SKEW_STATUS: PASS\n"
    )

    total_mw = leak_mw + dyn_mw
    (rpt / "power" / "power_summary.rpt").write_text(
        header
        + f"Cell Internal Power  = {dyn_mw * 0.62:.4f} mW\n"
        + f"Net Switching Power  = {dyn_mw * 0.38:.4f} mW\n"
        + f"Total Dynamic Power  = {dyn_mw:.4f} mW\n"
        + f"Cell Leakage Power   = {leak_mw * 1000.0:.2f} uW\n"
        + f"Total Power          = {total_mw:.4f} mW\n"
    )
    # PrimeTime PX groups table in Watts (1W) to test unit normalization -> mW
    (rpt / "power" / "power_groups.rpt").write_text(
        header
        + "Dynamic Power Units = 1W\n"
        + f"clock_network   {clk_dyn_mw * 0.5e-3:.6e}  {clk_dyn_mw * 0.5e-3:.6e}  1.0e-6  {clk_dyn_mw * 1e-3:.6e}  20.0\n"
        + f"register        {reg_dyn_mw * 0.6e-3:.6e}  {reg_dyn_mw * 0.4e-3:.6e}  2.0e-6  {reg_dyn_mw * 1e-3:.6e}  35.0\n"
        + "combinational   1.200000e-03  0.800000e-03  1.5e-6  2.001500e-03  25.0\n"
        + "memory          1.500000e-03  0.500000e-03  3.0e-6  2.003000e-03  20.0\n"
    )
    (rpt / "power" / "clock_gating.rpt").write_text(
        header
        + f"Number of Clock Gating Elements : {icg_count}\n"
        + f"Number of Gated Registers       : 3200 ({gated_pct:.1f}%)\n"
    )
    (rpt / "power" / "vth.rpt").write_text(
        header
        + f"HVT   12500 ({hvt_pct:.1f}%)\n"
        + f"RVT    4200 ({rvt_pct:.1f}%)\n"
        + f"LVT    1720 ({lvt_pct:.1f}%)\n"
    )
    (rpt / "fm_syn" / "verify.rpt").write_text(header + "Verification SUCCEEDED\n")
    (rpt / "fm_pnr" / "verify.rpt").write_text(header + "Verification SUCCEEDED\n")
    (rpt / "pv" / "drc_summary.rpt").write_text(header + f"TOTAL DRC ERRORS: {drc_errors}\n")
    (rpt / "pv" / "lvs_summary.rpt").write_text(header + f"Total LVS errors = {lvs_errors}\n")


def test_collect_qor_exp1_exp2_exp3_synthetic_fixtures(tmp_path: Path):
    # Experiment 1 synthetic fixtures: Clustered vs Symmetric
    r1a = tmp_path / "exp1_a"
    r1b = tmp_path / "exp1_b"
    _write_synthetic_run(
        r1a, pnr_wns=-0.245, pnr_tns=-12.4, sta_ss_wns=-0.260, sta_ff_hold_wns=0.040,
        wirelength_um=645000.0, via_count=195000, overflow_pct=3.85, drc_errors=18, lvs_errors=0,
        leak_mw=1.20, dyn_mw=22.0, clk_dyn_mw=4.5, reg_dyn_mw=8.5,
        icg_count=42, gated_pct=81.5, hvt_pct=68.0, rvt_pct=22.0, lvt_pct=10.0,
    )
    _write_synthetic_run(
        r1b, pnr_wns=0.048, pnr_tns=0.0, sta_ss_wns=0.035, sta_ff_hold_wns=0.052,
        wirelength_um=492000.0, via_count=152000, overflow_pct=0.25, drc_errors=0, lvs_errors=0,
        leak_mw=1.18, dyn_mw=20.4, clk_dyn_mw=4.1, reg_dyn_mw=8.0,
        icg_count=42, gated_pct=81.5, hvt_pct=70.0, rvt_pct=21.0, lvt_pct=9.0,
    )

    exp1_json = tmp_path / "exp1.json"
    exp1_md = tmp_path / "exp1.md"
    res1 = _run([
        "python3", str(COLLECT_QOR),
        "--mode", "exp1",
        "--compare", f"Clustered={r1a}", f"Symmetric={r1b}",
        "--json-out", str(exp1_json),
        "--md-out", str(exp1_md),
    ])
    assert res1.returncode == 0, res1.stderr
    d1 = json.loads(exp1_json.read_text(encoding="utf-8"))
    assert d1["runs"][0]["pnr"]["wirelength_um"] == pytest.approx(645000.0)
    assert d1["runs"][1]["pnr"]["drc_errors"] == 0
    assert d1["runs"][1]["pnr"]["congestion_overflow_pct"] == pytest.approx(0.25)
    assert "| Total Wirelength (um) |" in exp1_md.read_text(encoding="utf-8")

    # Experiment 2 synthetic fixtures: Pure RVT No-ICG vs Multi-Vt + ICG
    r2a = tmp_path / "exp2_base"
    r2b = tmp_path / "exp2_lp"
    _write_synthetic_run(
        r2a, pnr_wns=0.010, pnr_tns=0.0, sta_ss_wns=0.008, sta_ff_hold_wns=0.030,
        wirelength_um=505000.0, via_count=156000, overflow_pct=0.30, drc_errors=0, lvs_errors=0,
        leak_mw=3.60, dyn_mw=31.0, clk_dyn_mw=8.0, reg_dyn_mw=13.0,
        icg_count=0, gated_pct=0.0, hvt_pct=0.0, rvt_pct=100.0, lvt_pct=0.0,
    )
    _write_synthetic_run(
        r2b, pnr_wns=0.042, pnr_tns=0.0, sta_ss_wns=0.038, sta_ff_hold_wns=0.044,
        wirelength_um=490000.0, via_count=150000, overflow_pct=0.22, drc_errors=0, lvs_errors=0,
        leak_mw=1.15, dyn_mw=18.2, clk_dyn_mw=3.2, reg_dyn_mw=6.3,
        icg_count=48, gated_pct=84.2, hvt_pct=71.5, rvt_pct=19.5, lvt_pct=9.0,
    )

    exp2_json = tmp_path / "exp2.json"
    exp2_md = tmp_path / "exp2.md"
    res2 = _run([
        "python3", str(COLLECT_QOR),
        "--mode", "exp2",
        "--compare", f"RVT_NoICG={r2a}", f"MultiVt_ICG={r2b}",
        "--json-out", str(exp2_json),
        "--md-out", str(exp2_md),
    ])
    assert res2.returncode == 0, res2.stderr
    d2 = json.loads(exp2_json.read_text(encoding="utf-8"))
    # Leakage parsed from uW -> mW accurately
    assert d2["runs"][0]["power"]["leakage_power_mw"] == pytest.approx(3.60)
    assert d2["runs"][1]["power"]["leakage_power_mw"] == pytest.approx(1.15)
    # Clock + Register dynamic power normalized from 1W table -> mW
    assert d2["runs"][0]["power"]["clk_plus_reg_dyn_mw"] == pytest.approx(21.0)
    assert d2["runs"][1]["power"]["clk_plus_reg_dyn_mw"] == pytest.approx(9.5)
    assert d2["runs"][1]["power"]["vt_hvt_pct"] == pytest.approx(71.5)

    # Experiment 3 signoff scorecard
    exp3_json = tmp_path / "exp3.json"
    exp3_md = tmp_path / "exp3.md"
    res3 = _run([
        "python3", str(COLLECT_QOR),
        "--mode", "exp3",
        "--run-dir", str(r2b),
        "--label", "exp3_synthetic",
        "--json-out", str(exp3_json),
        "--md-out", str(exp3_md),
    ])
    assert res3.returncode == 0, res3.stderr
    d3 = json.loads(exp3_json.read_text(encoding="utf-8"))["runs"][0]
    assert d3["sta_ss"]["ignored_exceptions"] == 0
    assert d3["sta_ss"]["cdc_skew_status"] == "PASS"
    assert d3["signoff"]["fm_rtl2gate"] == "PASS"
    assert d3["signoff"]["fm_rtl2pnr"] == "PASS"
    assert d3["signoff"]["icv_drc_errors"] == 0
    assert d3["signoff"]["lvs_errors"] == 0


# =============================================================================
# 6. Headless KLayout GDS -> PNG Render Verification (Executed Locally!)
# =============================================================================
@pytest.mark.skipif(shutil.which("klayout") is None, reason="klayout not installed")
def test_klayout_render_headless_png(tmp_path: Path):
    """Generate a tiny synthetic GDSII and render it to PNG via flow/pv/klayout_render.py."""
    gds_file = tmp_path / "synthetic_test.gds"
    png_file = tmp_path / "synthetic_test.png"
    gen_script = tmp_path / "make_gds.py"
    gen_script.write_text(
        "import pya\n"
        "ly = pya.Layout()\n"
        "top = ly.create_cell('tpu_top')\n"
        "m1 = ly.layer(11, 0)\n"
        "m8 = ly.layer(18, 0)\n"
        "top.shapes(m1).insert(pya.Box(0, 0, 100000, 100000))\n"
        "top.shapes(m8).insert(pya.Box(10000, 10000, 90000, 90000))\n"
        f"ly.write({str(gds_file)!r})\n",
        encoding="utf-8",
    )

    r_gen = _run(
        ["klayout", "-zz", "-b", "-r", str(gen_script)],
        env={"QT_QPA_PLATFORM": "offscreen"},
    )
    assert r_gen.returncode == 0, r_gen.stderr
    assert gds_file.is_file()

    r_ren = _run(
        [
            "klayout", "-zz", "-b", "-r", str(KLAYOUT_RENDER),
            "-rd", f"input={gds_file}",
            "-rd", f"output={png_file}",
            "-rd", "width=320",
            "-rd", "height=320",
        ],
        env={"QT_QPA_PLATFORM": "offscreen"},
    )
    assert r_ren.returncode == 0, f"klayout_render.py failed:\n{r_ren.stdout}\n{r_ren.stderr}"
    assert png_file.is_file()
    raw = png_file.read_bytes()
    assert raw[:8] == b"\x89PNG\r\n\x1a\n", "Rendered output is not a valid PNG file"
    assert len(raw) > 500


# =============================================================================
# 7. Normative M1/M2/M3/M4 Hierarchy & Decision D11 Contract Verification
# =============================================================================
def test_d11_no_active_set_clock_groups_asynchronous():
    """Decision D11: SDC files MUST NOT execute `set_clock_groups -asynchronous`."""
    for sdc_name in ("tpu_top.sdc", "cdc.sdc"):
        lines = (FLOW_DIR / "constraints" / sdc_name).read_text(encoding="utf-8").splitlines()
        for lineno, line in enumerate(lines, start=1):
            code = line.split("#", 1)[0].strip()
            assert not re.search(r"\bset_clock_groups\b", code), (
                f"{sdc_name}:{lineno} must NOT contain active set_clock_groups (violates D11!)"
            )


def test_rtl_hierarchy_contracts_exact_match():
    """Verify exact M1/M2/M3/M4 instance & register hook names across constraints & floorplans."""
    cdc_text = (FLOW_DIR / "constraints" / "cdc.sdc").read_text(encoding="utf-8")
    top_sdc = (FLOW_DIR / "constraints" / "tpu_top.sdc").read_text(encoding="utf-8")
    design_tcl = (FLOW_DIR / "config" / "design.tcl").read_text(encoding="utf-8")
    opt_text = (FLOW_DIR / "sim" / "cdc_notiming.opt").read_text(encoding="utf-8")

    # Clocks & reset
    for tok in ("aclk", "core_clk", "aresetn", "irq", "s_axil_", "m_axi_"):
        assert tok in top_sdc, f"Missing top port token '{tok}' in tpu_top.sdc"

    # CDC crossing hooks
    for hook in (
        "u_rst_sync_bus/rst_meta_q*",
        "u_rst_sync_core/rst_meta_q*",
        "u_cfg_cdc/req_tgl_q*",
        "u_cfg_cdc/ack_tgl_q*",
        "u_cfg_cdc/data_q*",
        "u_cfg_cdc/u_req_sync/meta_q*",
        "u_cfg_cdc/u_ack_sync/meta_q*",
        "u_done_cdc/req_tgl_q*",
        "u_done_cdc/ack_tgl_q*",
        "u_done_cdc/data_q*",
        "u_done_cdc/u_req_sync/meta_q*",
        "u_done_cdc/u_ack_sync/meta_q*",
        "u_in_fifo/wptr_gray_q*",
        "u_in_fifo/rptr_gray_q*",
        "u_in_fifo/u_sync_w2r/meta_q*",
        "u_in_fifo/u_sync_r2w/meta_q*",
        "u_out_fifo/wptr_gray_q*",
        "u_out_fifo/rptr_gray_q*",
        "u_out_fifo/u_sync_w2r/meta_q*",
        "u_out_fifo/u_sync_r2w/meta_q*",
        "u_core_busy_sync/meta_q*",
    ):
        assert hook in cdc_text, f"Missing CDC hook '{hook}' in cdc.sdc"

    # 8 physical SRAM1RW512x32 instances
    for buf in ("u_act0", "u_act1", "u_wgt", "u_out"):
        for half in ("u_sram_lo", "u_sram_hi"):
            inst = f"u_core/{buf}/{half}"
            assert inst in design_tcl, f"Missing SRAM instance '{inst}' in design.tcl"

    # VCS scoped noTiming covers every CDC first-stage flop
    for opt_hook in (
        "u_rst_sync_bus.rst_meta_q*",
        "u_rst_sync_core.rst_meta_q*",
        "u_cfg_cdc.u_req_sync.meta_q*",
        "u_cfg_cdc.u_ack_sync.meta_q*",
        "u_done_cdc.u_req_sync.meta_q*",
        "u_done_cdc.u_ack_sync.meta_q*",
        "u_in_fifo.u_sync_w2r.meta_q*",
        "u_in_fifo.u_sync_r2w.meta_q*",
        "u_out_fifo.u_sync_w2r.meta_q*",
        "u_out_fifo.u_sync_r2w.meta_q*",
        "u_core_busy_sync.meta_q*",
    ):
        assert opt_hook in opt_text, f"Missing scoped noTiming hook '{opt_hook}' in cdc_notiming.opt"
