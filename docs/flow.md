# SAED32 Commercial RTL-to-GDS Flow Guide (`tpu_top`)

> **Honesty & Execution Status (Decision D15):**
> Commercial Synopsys/Cadence tools (`dc_shell`, `fm_shell`, `vcs`, `icc2_shell`, `innovus`, `pt_shell`, `icv`, `calibre`) and the licensed SAED32 EDK are **not installed** in this development sandbox. Every script in `flow/` is written to production standards and validated locally via offline Tcl static/runtime stub linting, Bash syntax checks, Day-0 dry-run/mock-EDK tests, QoR parser unit tests against clearly marked synthetic fixtures, and headless KLayout rendering. Actual SAED32 synthesis, PnR, MMMC STA, SDF GLS, SAIF power, and ICV DRC/LVS must be executed on the **UIUC SAED32 VM** starting from Day 0 below.

| Activity | Executed Locally (Sandbox) | Scripted for UIUC SAED32 VM |
|---|---|---|
| Tcl syntax, balanced braces, undefined-variable & branch checking (`tcl_lint.tcl`) | **YES** (23+ scripts, Synopsys + Cadence branches) | N/A |
| Shell script syntax (`bash -n`), executable bits, `--dry-run` plans | **YES** | N/A |
| Day-0 discovery logic (dry-run + synthetic Synopsys/Cadence mock EDKs) | **YES** | **YES** (real SAED32 auto-discovery) |
| QoR report parser (`collect_qor.py`) against synthetic fixtures | **YES** | **YES** (real DC/ICC2/PT/ICV reports) |
| Headless KLayout GDSII → PNG renderer (`klayout_render.py`) | **YES** (KLayout 0.28 on synthetic GDS + M6 OpenROAD GDS) | **YES** (SAED32 merged GDSII) |
| Design Compiler synthesis, Multi-Vt, ICG, SVF | NO (tool/EDK absent) | **YES** (`flow/syn/dc_synth.tcl`) |
| Formality LEC (RTL vs gate & RTL vs post-route) | NO (tool/EDK absent) | **YES** (`flow/fm/fm_rtl2{gate,pnr}.tcl`) |
| VCS RTL (vendor `saed32sram.v`) & min/max SDF GLS + SAIF dump | NO (tool/EDK absent) | **YES** (`flow/sim/run_vcs_{rtl,gls}.sh`) |
| ICC2 (primary) / Innovus (conditional) PnR + Floorplan A/B | NO (tool/EDK absent; see M6 OpenROAD shadow analogue) | **YES** (`flow/pnr/{icc2,innovus}/`) |
| PrimeTime Post-Route SPEF MMMC STA + Gray-pointer skew check | NO (tool/EDK absent) | **YES** (`flow/sta/pt_{sta,cdc_skew}.tcl`) |
| PrimeTime PX Post-Route SAIF Power Analysis | NO (tool/EDK absent) | **YES** (`flow/power/pt_power.tcl`) |
| ICV Signoff DRC (+ LVS / ICC2 `check_lvs`) & Calibre template | NO (tool/EDK absent) | **YES** (`flow/pv/icv_drc_lvs.sh`) |

---

## 1. Day-0 UIUC VM Bring-Up (15 Minutes)

Run Day-0 discovery first so every script automatically binds to the exact SAED32 paths installed on the UIUC VM without hard-coding or committing licensed paths:

```bash
cd /path/to/axi-int8-systolic-accel
bash flow/scripts/day0/day0_check.sh
# Or specify the root explicitly if already known:
bash flow/scripts/day0/day0_check.sh --saed32-root /cad/kits/synopsys/SAED32_EDK
```

`day0_check.sh` generates three **git-ignored** outputs:
1. `flow/config/saed32_paths.tcl` — Tcl path variables sourced by DC, FM, ICC2, Innovus, PT, and PT-PX (schema documented in [`saed32_paths.tcl.example`](../flow/config/saed32_paths.tcl.example)).
2. `flow/config/saed32_paths.mk` — Makefile variables (`PNR_TOOL`, Verilog sim models, ICV runsets, GDS files) auto-included by `flow/Makefile`.
3. `flow/reports/day0_inventory.md` — full `OK`/`MISSING` matrix covering tools, license env vars, PVT corners (`ss0p95v125c`, `ff1p16vn40c`, `tt1p05v25c`), available `SRAM1RW*` macros and pins, ICG cells (`CGLPPRX2_RVT`), `threshold_voltage_group`, LEF `SITE`/`LAYER`/`BUSBITCHARS`, NDM, `.tf`, `.tluplus`, ICV `.rs`, Calibre decks, Cadence collateral, and a `PNR_TOOL` recommendation.

### <1-Minute Day-0 Smoke Checks
Before launching full synthesis, verify tool licenses and library reads:
```bash
dc_shell  -64bit -f flow/scripts/day0/smoke_dc.tcl
pt_shell         -f flow/scripts/day0/smoke_pt.tcl
fm_shell  -64bit -f flow/scripts/day0/smoke_fm.tcl
bash                flow/scripts/day0/smoke_vcs.sh
# Only if Day-0 reports Cadence tech.lef + capTable/QRC are installed:
innovus -no_gui -batch -files flow/scripts/day0/smoke_innovus.tcl
```

### Primary vs Conditional PnR Tool Selection (Decision D8)
- **Synopsys ICC2 (`PNR_TOOL=icc2`, Primary):** Stock SAED32 EDK is natively Synopsys and ships `.db`, `.ndm`, `.tf`, `.tluplus`, antenna `.tcl`, `gdsout_mw.map`, and ICV DRC `.rs` out of the box.
- **Cadence Innovus (`PNR_TOOL=innovus`, Conditional Alternative):** Stock SAED32 EDK does **not** ship a Cadence `tech.lef`, `.cap` cap tables, or QRC tech file (and running `generateLef -techFile saed32nm_1p9m_mw.tf` is known to fail/segfault; SAED32 cell LEFs also contain `BUSBITCHARS "_<>"` which must be stripped for Innovus). `flow/pnr/innovus/run_innovus.tcl` checks these Day-0 preconditions up front and directs you to `PNR_TOOL=icc2` if Cadence collateral is absent on the UIUC VM.

---

## 2. Multi-Clock & CDC Constraint Architecture (Decision D11)

Constraints live in [`flow/constraints/tpu_top.sdc`](../flow/constraints/tpu_top.sdc) and [`flow/constraints/cdc.sdc`](../flow/constraints/cdc.sdc):

- **Primary clocks:**
  - `aclk` (`BUS_MHZ=200.0`, period `5.0 ns`): clocks `u_bus` (`u_csr`, `u_dma`), `s_axil_*`, `m_axi_*`, `irq`, bus side of FIFOs/CDC handshakes.
  - `core_clk` (`CORE_MHZ=400.0`, period `2.5 ns`; `500.0 MHz` / `2.0 ns` stretch): clocks `u_core` (`tpu_ctrl`, 8× `SRAM1RW512x32`, 8×8 WS systolic array, PPU), core side of FIFOs/CDC handshakes.
- **Reset:** `set_false_path -from [get_ports aresetn]` (asynchronous assertion, 2-FF synchronous de-assertion via `u_rst_sync_bus` and `u_rst_sync_core`).
- **Pre-CTS vs Post-CTS gating (`$STAGE`):**
  - `STAGE=syn`: applies ideal `set_clock_transition 0.10` and source latency estimate.
  - `STAGE=pnr`: switches to `set_propagated_clock [all_clocks]` immediately after CTS (`04_cts.tcl`).
  - `STAGE=sta`: forces `set_propagated_clock [all_clocks]` with CRPR (`timing_remove_clock_reconvergence_pessimism true`) and SI crosstalk (`si_enable_analysis true`).

### Deliberate Design Point: Why `set_clock_groups -asynchronous` Is Omitted
In both Synopsys (DC/ICC2/PrimeTime) and Cadence (Innovus/Tempus) timing engines, **`set_clock_groups -asynchronous` has higher exception precedence than `set_max_delay`**. Writing both `set_clock_groups -asynchronous` and `set_max_delay` on Gray-code FIFO pointers causes the tool to silently **ignore** `set_max_delay`, leaving the Gray-pointer bus unconstrained to accumulate >1 cycle of routing skew and corrupting the destination synchronizer!

Instead, `flow/constraints/cdc.sdc` implements Decision **D11**:
1. **Hold-only false paths** in both directions:
   ```tcl
   set_false_path -hold -from [get_clocks aclk]     -to [get_clocks core_clk]
   set_false_path -hold -from [get_clocks core_clk] -to [get_clocks aclk]
   ```
2. **Tool-aware datapath-only `set_max_delay`** (`cdc_max` proc):
   - Synopsys (`dc_shell`, `icc2_shell`, `pt_shell`): `set_max_delay <val> -ignore_clock_latency -from ... -to ...`
   - Cadence (`innovus`, `tempus`): `set_max_delay <val> -datapath_only -from ... -to ...`
   - Bounds all 4 Gray-pointer buses (`u_in_fifo` and `u_out_fifo` `wptr_gray_q*` / `rptr_gray_q*` → `meta_q*`), all req/ack control toggles (`u_cfg_cdc`, `u_done_cdc`), and `u_core_busy_sync/meta_q*` to **`<= min(T_bus, T_core)`**, with quasi-static data payloads (`data_q*`, FIFO `mem*`) bounded to `<= 2 * T_dst`.
3. **Custom PrimeTime Gray-pointer bit-to-bit skew verification ([`flow/sta/pt_cdc_skew.tcl`](../flow/sta/pt_cdc_skew.tcl)):**
   Because `set_bus_skew` is Xilinx/Vivado-only (not a Synopsys PrimeTime command), `pt_cdc_skew.tcl` queries `get_timing_paths` per bit of each Gray bus and checks `max(arrival) - min(arrival) <= 0.5 * min(T_bus, T_core)` and `max(arrival) <= min(T_bus, T_core)` as an explicit `PASS`/`FAIL` signoff gate.
4. **Signoff audit:** PrimeTime runs `report_exceptions -ignored` (must be empty) and `check_timing -verbose` (zero unconstrained endpoints).

---

## 3. RTL Hierarchy & Name-Preservation Hooks

All flow scripts rely on the exact M1/M2/M3/M4 instance contracts below. During synthesis and PnR (`STAGE != sta`), `cdc.sdc` and `dc_synth.tcl` apply `set_dont_touch` / `set_size_only` so `change_names -rules verilog -hierarchy` never renames or merges these hooks:

| Hierarchy Path inside `tpu_top` | Purpose | Preservation / Flow Hook |
|---|---|---|
| `u_rst_sync_bus/rst_{meta,sync}_q*`, `u_rst_sync_core/rst_{meta,sync}_q*` | Per-domain reset synchronizers | `set_dont_touch`; VCS `cdc_notiming.opt` on `rst_meta_q*` |
| `u_in_fifo/{wptr,rptr}_gray_q*` → `u_in_fifo/u_sync_{w2r,r2w}/meta_q*` | Bus→Core Gray async FIFO | `cdc_max <= min(T_bus, T_core)`; `pt_cdc_skew.tcl`; `set_size_only` / `set_dont_touch`; VCS `noTiming` on `meta_q*` |
| `u_out_fifo/{wptr,rptr}_gray_q*` → `u_out_fifo/u_sync_{w2r,r2w}/meta_q*` | Core→Bus Gray async FIFO | Same as `u_in_fifo` |
| `u_cfg_cdc/{req_tgl_q,ack_tgl_q,data_q}*` → `u_cfg_cdc/u_{req,ack}_sync/meta_q*` | 96-bit config CDC handshake | `cdc_max` (control `<= MINP`, data `<= 2*T_core`); VCS `noTiming` on `meta_q*` |
| `u_done_cdc/{req_tgl_q,ack_tgl_q,data_q}*` → `u_done_cdc/u_{req,ack}_sync/meta_q*` | 96-bit done/perf CDC handshake | `cdc_max` (control `<= MINP`, data `<= 2*T_bus`); VCS `noTiming` on `meta_q*` |
| `u_core_busy_sync/{meta_q,sync_q}*` | Single-bit `core_busy` status sync | `cdc_max <= MINP`; `set_dont_touch`; VCS `noTiming` on `meta_q*` |
| `u_core/u_{act0,act1,wgt,out}/u_sram_{lo,hi}` | 8× `SRAM1RW512x32` physical macros (4 logical 64b buffers) | `set_dont_touch`; Experiment 1 macro placement (`clustered` vs `symmetric`); per-macro PG rings |
| `u_bus` (`u_csr`, `u_dma`), `u_core/u_array` | Bus vs Core floorplan regions | Soft placement bounds in `02_floorplan.tcl` (`symmetric` mode) |

---

## 4. Stage-by-Stage Execution Commands

All outputs, reports, and logs for a run live strictly under `flow/runs/<TAG>/{outputs,reports,logs}/` (git-ignored):

```bash
# 1. Design Compiler Synthesis (Multi-Vt HVT/RVT/LVT + ICG)
make -C flow syn TAG=baseline VT_MODE=mix ICG_EN=1 BUS_MHZ=200.0 CORE_MHZ=400.0

# 2. Formality LEC: Golden RTL vs Post-Synthesis Gate (with SVF)
make -C flow fm-syn TAG=baseline VT_MODE=mix ICG_EN=1

# 3. Place & Route (ICC2 primary; or pass PNR_TOOL=innovus if Cadence collateral exists)
make -C flow pnr TAG=baseline PNR_TOOL=icc2 FP_MODE=symmetric VT_MODE=mix ICG_EN=1

# 4. PrimeTime Post-Route SPEF MMMC STA (SS/Cmax setup + FF/Cmin hold + D11 CDC skew)
make -C flow sta TAG=baseline VT_MODE=mix

# 5. VCS Post-Layout SDF Gate-Level Sim (min & max corners) + Real-Inference SAIF Dump
make -C flow gls-pnr TAG=baseline SDF_CORNER=max
make -C flow gls-pnr TAG=baseline SDF_CORNER=min

# 6. PrimeTime PX Post-Route SPEF + SAIF Power Analysis
make -C flow power TAG=baseline VT_MODE=mix

# 7. Formality Signoff LEC: Golden RTL vs Post-Route PnR Netlist
make -C flow fm-pnr TAG=baseline VT_MODE=mix ICG_EN=1

# 8. Physical Verification (ICV DRC + conditional ICV LVS / ICC2 check_lvs)
make -C flow drc TAG=baseline

# 9. High-Resolution GDSII Visualization (Headless KLayout; or open merged GDS in IC618/IC231)
make -C flow render-gds TAG=baseline

# 10. Collect Unified JSON + Markdown QoR Summary
make -C flow qor TAG=baseline
```

### Local Offline Verification (No Commercial Tools Needed)
```bash
source scripts/env.sh
make lint-flow
```
This runs `bash -n` on every shell script, `tclsh flow/scripts/utils/tcl_lint.tcl` across every `.tcl`/`.sdc`/`.tcl.tpl` script, and `pytest -v flow/tests/test_flow_tools.py`.
