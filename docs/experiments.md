# Controlled Physical-Design & Low-Power Experiments (Experiments 1–3)

> **Honesty & Execution Status (Decision D15):**
> All commercial SAED32 result tables below are **awaiting execution on the UIUC SAED32 VM** and are deliberately left as `TBD (run on UIUC VM)`. **Zero commercial numbers are fabricated.** The experiment drivers (`flow/experiments/run_exp{1,2,3}_*.sh`) and QoR parser (`flow/scripts/utils/collect_qor.py`) are fully implemented and locally unit-tested against clearly marked synthetic fixtures (`make lint-flow`). For an executed open-source physical-design analogue of Experiment 1 (Floorplan A vs B on an open PDK with SRAM macros + KLayout GDS images), see Milestone M6 (`docs/openroad_shadow.md`).

---

## 1. Engineering Motivation & Interview Narrative

This project forms a direct, evidence-driven architectural continuation from our prior **CXL Scheduler** physical-design analysis:

> *"In my CXL Scheduler pre-layout SAIF power analysis, flip-flops accounted for **96% of total power** (**62% leakage + 37% clock-pin dynamic power**), and timing was only checked at a single ideal-clock TT corner. In this dual-clock AXI4 INT8 Systolic Accelerator, I directly targeted every bottleneck revealed by that analysis:*
> 1. ***Replaced large FF storage banks with 4 logical SAED32 SRAM macros** (8× `SRAM1RW512x32` instances for Act0, Act1, Wgt, and Out ping-pong buffers), turning macro floorplanning into a controlled PD experiment (**Experiment 1**).*
> 2. ***Introduced explicit + synthesized latch-based ICG clock gating** (`CGLPPRX2_RVT`, per-weight-row, per-column, and array-idle gating) together with **Multi-Vt (HVT/RVT/LVT)** optimization measured with real-inference post-route SAIF in PrimeTime PX (**Experiment 2**).*
> 3. ***Closed full post-route SPEF MMMC timing** (SS/Cmax setup + FF/Cmin hold + D11 Gray-pointer CDC skew verification), followed by **Formality RTL-vs-Post-Route LEC**, **min/max SDF Gate-Level Simulation**, and **ICV DRC / LVS-clean GDSII** (**Experiment 3**)."*

---

## 2. Experiment 1 — SRAM Macro Floorplan & Placement Optimization

### Hypothesis
Clustering all 8 `SRAM1RW512x32` macros tightly in a single corner forces long detours between the Act/Wgt/Out buffers and the central 8×8 PE array, creating M2–M6 routing congestion hot-spots, elevated wirelength, DRC violations, and degraded post-route setup WNS. Distributing the 4 logical buffers symmetrically around the central PE array with inward-facing pins, hard keepout halos (`8 µm`), and explicit routing channels (`22 µm`) should shorten critical macro-to-PE flights, reduce congestion overflow %, and improve post-route WNS.

### Experimental Design
| Parameter | Controlled / Independent | Setting |
|---|---|---|
| Post-synthesis gate netlist | **Controlled (bit-identical)** | Single DC run (`exp1_shared_syn`, `VT_MODE=mix`, `ICG_EN=1`) copied into both PnR runs |
| Clock targets & utilization | **Controlled** | `aclk = 200 MHz (5.0 ns)`, `core_clk = 400 MHz (2.5 ns)`, `UTIL_TARGET = 0.60`, identical M8/M9 PG mesh & macro rings |
| Macro Floorplan (`FP_MODE`) | **Independent Variable** | **A (`clustered`):** all 8 macros packed NW, `R0`, `2 µm` halo, `4 µm` gap.<br>**B (`symmetric`):** Wgt North (`MX`), Act0/Act1 West (`R0`), Out East (`MY`), pins facing central PE array, `8 µm` halo, `22 µm` channels, soft bounds for `u_bus` & `u_core/u_array`. |

### Execution Command (UIUC VM)
```bash
make -C flow exp1 PNR_TOOL=icc2
# Produces: flow/runs/exp1_comparison/exp1_qor.{json,md}
```

### Results Template (Awaiting UIUC SAED32 VM Execution)
| Metric | Exp 1A: Clustered (`FP_MODE=clustered`) | Exp 1B: Symmetric (`FP_MODE=symmetric`) | Delta | % Change |
|---|---|---|---|---|
| Post-Route Setup WNS (`ss0p95v125c/Cmax`, ns) | `TBD (UIUC VM)` | `TBD (UIUC VM)` | `TBD` | `TBD` |
| Post-Route Setup TNS (ns) | `TBD (UIUC VM)` | `TBD (UIUC VM)` | `TBD` | `TBD` |
| Total Wirelength (µm) | `TBD (UIUC VM)` | `TBD (UIUC VM)` | `TBD` | `TBD` |
| Via Count | `TBD (UIUC VM)` | `TBD (UIUC VM)` | `TBD` | `TBD` |
| Routing Congestion Overflow (%) | `TBD (UIUC VM)` | `TBD (UIUC VM)` | `TBD` | `TBD` |
| Route DRC Violations | `TBD (UIUC VM)` | `TBD (UIUC VM)` | `TBD` | `TBD` |

---

## 3. Experiment 2 — Low-Power: ICG Clock Gating + Multi-Vt (`HVT/RVT/LVT`)

### Hypothesis
Directly addressing the CXL Scheduler finding (62% leakage + 37% clock-pin dynamic power), combining **latch-based ICG clock gating** (gating weight-load rows, padded/inactive PE columns, and idle pipeline stages via `CGLPPRX2_RVT` + `compile_ultra -gate_clock`) with **Multi-Vt leakage optimization** (pushing non-critical paths to HVT while capping LVT to `<= 15%` on critical paths) will sharply cut both leakage power and clock-network + register dynamic power during real INT8 GEMM / Tiny-CNN inference.

### Experimental Design
| Parameter | Controlled / Independent | Setting |
|---|---|---|
| Floorplan, clocks, PG | **Controlled** | `FP_MODE=symmetric`, `aclk=200 MHz`, `core_clk=400 MHz`, `UTIL_TARGET=0.60` |
| Workload stimulus (SAIF) | **Controlled (identical)** | Same real-inference GEMM/Tiny-CNN testbench run in VCS post-route SDF GLS (`run_vcs_gls.sh`) dumping `tpu_top_pnr_max.saif` |
| Power extraction engine | **Controlled** | PrimeTime PX on post-route SPEF + real-inference SAIF (`flow/power/pt_power.tcl`) |
| Vt mix & ICG (`VT_MODE`, `ICG_EN`) | **Independent Variable** | **A (`exp2_rvt_noicg`):** `VT_MODE=rvt_only`, `ICG_EN=0` (`ICG_AS_ENABLE`, no `-gate_clock`).<br>**B (`exp2_multivt_icg`):** `VT_MODE=mix` (HVT/RVT/LVT, LVT cap 15%), `ICG_EN=1` (`SAED32_CELLS` + `compile_ultra -gate_clock`). |

### Execution Command (UIUC VM)
```bash
make -C flow exp2 PNR_TOOL=icc2
# Produces: flow/runs/exp2_comparison/exp2_qor.{json,md}
```

### Results Template (Awaiting UIUC SAED32 VM Execution)
| Metric (PrimeTime PX, Post-Route SPEF + Real-Inference SAIF) | Exp 2A: Pure RVT, No-ICG | Exp 2B: Multi-Vt + ICG | Delta | % Reduction |
|---|---|---|---|---|
| Total Power (mW) | `TBD (UIUC VM)` | `TBD (UIUC VM)` | `TBD` | `TBD` |
| Leakage Power (mW) | `TBD (UIUC VM)` | `TBD (UIUC VM)` | `TBD` | `TBD` |
| Dynamic Power (mW) | `TBD (UIUC VM)` | `TBD (UIUC VM)` | `TBD` | `TBD` |
| Clock-Network + Register Dynamic Power (mW) | `TBD (UIUC VM)` | `TBD (UIUC VM)` | `TBD` | `TBD` |
| Clock-Network Dynamic Power (mW) | `TBD (UIUC VM)` | `TBD (UIUC VM)` | `TBD` | `TBD` |
| Register Dynamic Power (mW) | `TBD (UIUC VM)` | `TBD (UIUC VM)` | `TBD` | `TBD` |
| ICG Cell Count | `TBD (0 expected)` | `TBD (UIUC VM)` | `TBD` | — |
| Gated Registers (%) | `TBD (0% expected)` | `TBD (UIUC VM)` | `TBD` | — |
| HVT / RVT / LVT Cell Share (%) | `0 / 100 / 0 (expected)` | `TBD (UIUC VM)` | — | — |

---

## 4. Experiment 3 — Full MMMC Post-Route Timing Closure & Signoff Verification

### Objective
Close the complete ASIC signoff loop (eliminating the single-corner TT limitation of the prior CXL Scheduler flow) by jointly closing **Slow-corner (`ss0p95v125c + Cmax`) Setup** and **Fast-corner (`ff1p16vn40c + Cmin`) Hold** on post-route SPEF parasitics, verifying Decision D11 CDC bounds with zero ignored exceptions, and proving physical + functional equivalence through Formality LEC, min/max SDF GLS, and ICV DRC/LVS.

### Execution Command (UIUC VM)
```bash
# Baseline target: aclk = 200 MHz, core_clk = 400 MHz
make -C flow exp3 PNR_TOOL=icc2
# Optional 500 MHz stretch target:
bash flow/experiments/run_exp3_mmmc_signoff.sh --tag exp3_500mhz --core-mhz 500.0
# Produces: flow/runs/<TAG>/exp3_signoff_scorecard.{json,md}
```

### Signoff Scorecard Template (Awaiting UIUC SAED32 VM Execution)
| Signoff Gate | Target | Observed (`400 MHz`) | Observed (`500 MHz` stretch) |
|---|---|---|---|
| PrimeTime SS/Cmax Setup WNS / Violating Paths | `>= 0.000 ns` / `0` | `TBD (UIUC VM)` | `TBD (UIUC VM)` |
| PrimeTime FF/Cmin Hold WNS / Violating Paths | `>= 0.000 ns` / `0` | `TBD (UIUC VM)` | `TBD (UIUC VM)` |
| Max-Transition / Max-Capacitance Violations | `0` / `0` | `TBD (UIUC VM)` | `TBD (UIUC VM)` |
| `report_exceptions -ignored` (Decision D11 audit) | `0` | `TBD (UIUC VM)` | `TBD (UIUC VM)` |
| Custom Gray-Pointer CDC Skew (`pt_cdc_skew.tcl`) | `PASS` (`<= 0.5*MINP`) | `TBD (UIUC VM)` | `TBD (UIUC VM)` |
| Formality LEC: Golden RTL vs Post-Synth Gate | `PASS` | `TBD (UIUC VM)` | `TBD (UIUC VM)` |
| Formality LEC: Golden RTL vs Post-Route PnR | `PASS` | `TBD (UIUC VM)` | `TBD (UIUC VM)` |
| VCS Post-Layout SDF GLS — `max` (SS) corner | `TEST PASSED`, 0 timing viols* | `TBD (UIUC VM)` | `TBD (UIUC VM)` |
| VCS Post-Layout SDF GLS — `min` (FF) corner | `TEST PASSED`, 0 timing viols* | `TBD (UIUC VM)` | `TBD (UIUC VM)` |
| ICV Signoff DRC Errors | `0` | `TBD (UIUC VM)` | `TBD (UIUC VM)` |
| LVS / Connectivity Errors (ICV LVS or ICC2 `check_lvs`) | `0` | `TBD (UIUC VM)` | `TBD (UIUC VM)` |
| High-Res GDSII / Floorplan Render (`klayout_render.py` / IC618) | Saved PNG | `TBD (UIUC VM)` | `TBD (UIUC VM)` |

*\*Outside first-stage CDC metastability flops scoped in `flow/sim/cdc_notiming.opt`.*
