# Dual-Clock AXI4 INT8 8×8 Weight-Stationary Systolic Array Accelerator

Full-stack **RTL-to-GDS** AI accelerator designed to bridge **RTL / SoC Integration** (AMBA AXI4 Master DMA, AXI4-Lite CSR/IRQ, Dual-Clock CDC/RDC, 70 live concurrent SVA, SymbiYosys formal proofs, end-to-end INT8 Tiny-CNN) and **Physical Design / STA / Low-Power** (4-buffer / 8-macro SRAM floorplan, 19 ICG clock-gating cells, Multi-Vt HVT/RVT/LVT, Multi-Clock CDC SDC, Post-Route MMMC Setup/Hold closure, SDF GLS, SAIF power, DRC/LVS).

> **Engineering Motivation (Causal Storyline):**
> Building directly on findings from an earlier CXL Scheduler pre-layout SAIF analysis—where flip-flops dominated ~96% of total power (62% leakage + 37% clock-pin dynamic)—this accelerator replaces large register arrays with **4 logical ping-pong SRAM buffers** (`8 × SRAM1RW512x32`), inserts **explicit ICG clock gating** (`19 × icg_cell`), and pairs **Multi-Vt (`HVT/RVT/LVT`) + Post-Route MMMC Setup/Hold closure** on **SAED32** with controlled A/B physical-design experiments.

---

## Architecture (`tpu_top`)

```text
  [aclk domain: 100–200 MHz]             │ CDC Boundary │         [core_clk domain: 300–500 MHz]
                                         │              │
  AXI4-Lite Slave ──► CSR RegFile ───────┼─► Req/Ack ───┼──► Tile/Compute FSM (tpu_ctrl)
                      (IRQ, shape, addr) │  2-FF Sync   │         │
                                         │  Reset Sync  │         ▼
  AXI4 Master DMA ──► Burst R/W Engine ──┼─► Gray-Code ─┼──► Ping-Pong SRAM Buffers (×4)
  (INCR burst, 4KB                       │  Async FIFOs │    [Act0, Act1, Wgt, Out]
   safe, WSTRB,                          │  (In / Out)  │    (8 × SRAM1RW512x32 macros)
   credit-gated)                         │  64b × 32    │         │
                                         │              │         ▼
  IRQ ◄── W1C Status & Mask ◄────────────┴─ Done + Perf ◄── 8×8 INT8 Weight-Stationary
                                                            Systolic Array (19 ICGs)
                                                                  │
                                                                  ▼
                                                            PPU (Bias + Requant + ReLU)
```

### Highlights Across Both Tracks

| Block / Technique | RTL / SoC Integration Track | PD / STA / Low-Power Track |
|---|---|---|
| **`8×8` INT8 WS Systolic Array + PPU** | Parameterized SV-2017 `generate` array, skew/de-skew triangles, K/N/M tiling, single-rounding INT64 requant + ReLU, bit-exact 3-layer INT8 Tiny-CNN | Regular high-fanout dataflow, 4-stage pipelined PPU, **19 ICG cells** (`8` weight-row + `8` col datapath/de-skew + skew/acc/PPU) with `CG_DISABLE` A/B knob |
| **4 Ping-Pong SRAM Buffers (`8 × SRAM1RW512x32`)** | Double-buffered Act0/Act1 & Out halves hiding DMA latency (**1.256× speedup**, **−40.3% stall** measured on `tpu_top`) | 8-macro perimeter floorplan (`u_act0`, `u_act1`, `u_wgt`, `u_out`), inward pin orientation, halos/channels, core + macro PG rings & M8/M9 mesh |
| **AXI4 Master DMA + AXI4-Lite CSR** | Full AMBA AXI4/AXI-Lite, INCR burst splitting, formally proven 4KB boundary safety, row-tail `WSTRB`, credit-gated AR/AW, `SLVERR`/`DECERR` continue-and-flag | Clean `aclk` vs `core_clk` timing groups, dedicated I/O pin placement |
| **Dual-Clock CDC / RDC Boundary** | Hand-written Cummings Gray-code FWFT Async FIFOs, 2-phase toggle `cdc_req_ack`, async-assert/sync-deassert `rst_sync`, `-DCDC_JITTER` metastability injection | Deliberate **Decision D11 Multi-Clock SDC**: hold-only cross-clock false paths + `set_max_delay -ignore_clock_latency`/`-datapath_only` (no `set_clock_groups -asynchronous` override!) + custom PrimeTime Gray bit-skew script |
| **Verification & Formal** | **70 live concurrent SVA**, **SymbiYosys unbounded k-induction formal**, Verilator + Icarus 4-state, **48/48 independent opaque-box E2E tests** | Ready-to-run UIUC VM scripts for DC, Formality LEC, VCS min/max SDF-GLS + SAIF, ICC2/Innovus, PrimeTime MMMC + PX, ICV DRC/LVS |

---

## Project Status & Honesty Matrix (Decision D15)

> **Honesty Policy:** Commercial EDA tools (Synopsys DC/PT/Formality/VCS/ICC2/ICV, Cadence Innovus/Calibre) and the licensed **SAED32** PDK are **not present** in this open-source dev environment. Every metric below explicitly separates what was **executed and verified here (open-source)** from what is **scripted and lint-verified for execution on the UIUC SAED32 VM (not yet executed)**. Zero commercial reports or numbers are fabricated.

| Area | Executed & Verified Here (Open-Source Toolchain) | Scripted for UIUC SAED32 VM (Not Executed Here) |
|---|---|---|
| **Environment** | ✅ OSS CAD Suite `20261231`, OpenROAD `26Q2-1164`, OpenSTA `3.1.0`, KLayout `0.28.16`, Python 3.12 `.venv` (`make env-check` PASS) | 📦 `flow/scripts/day0/day0_check.sh` + 5 tool smoke tests (dry-run & mock-EDK tested here) |
| **RTL & Lint** | ✅ Complete SV-2017 RTL (`rtl/`): `verilator --lint-only -Wall --assert`, `slang`, `iverilog -g2012 -Wall` — **0 errors, 0 warnings** (`make lint`) | 📦 SpyGlass CDC/RDC (optional on VM) |
| **Formal Verification** | ✅ **SymbiYosys (`smtbmc yices`)** — **5/5 suites PASS** (`make formal`): unbounded k-induction on `rst_sync`, `cdc_req_ack`, `async_fifo` (`multiclock on`, Gray 1-bit + credit pessimism + 2-value ordering), `axi4_lite_csr`, plus universal `anyconst` 4KB splitter proof on `axi4_dma` | 📦 VC Formal (optional on VM) |
| **Unit & Full-System Sim** | ✅ **Verilator 5.055 (`--assert`, 70 live SVA)** + **Icarus 14 (4-state X-safety)**: all M1 Core, M2 CDC (+`CDC_JITTER`), M3 AXI/DMA, M4 `tpu_top` (+Tiny-CNN, Ping-Pong A/B, `tb_tpu_gls`) **100% PASS** (`make test-unit`) | 📦 VCS RTL sim with vendor `saed32sram.v` (`make sim-vendor-sram`) & post-layout min/max SDF GLS + SAIF dump (`flow/sim/`) |
| **Opaque-Box E2E Audit** | ✅ **Independent Tier 1–5 suite (`tests/e2e/`)**: **48/48 cocotb E2E + pure-Python oracle PASS** across 4 builds (default, `CDC_JITTER`, `ICG_AS_ENABLE`, Icarus 4-state), **1.94 ms** sim time, **0 RTL bugs, 0 SVA errors, 0 X-leaks** (`make test-e2e`) | — |
| **Synthesis** | ✅ **Yosys 0.72 `read_slang`** full-chip `tpu_top` (`make synth-yosys`): `0` problems, `0` unintended latches, exact `8 × SRAM1RW512x32` + `19 × icg_cell`, `16,744` async-reset FFs (`70.7%` `$_DFFE_*`); plus Nangate45 mapped netlist (`96,524` cells, `19 × CLKGATETST_X2`) | 📦 Design Compiler (`flow/syn/dc_synth.tcl`): multi-clock SDC, ICG on/off, Multi-Vt (`HVT/RVT/LVT`), SVF |
| **Equivalence (LEC)** | — (EQY available in OSS CAD Suite) | 📦 Formality RTL-vs-gate & RTL-vs-post-route (`flow/fm/`) |
| **PnR / STA / GDSII** | ✅ **Open-Source PD Shadow Flow (`flow/openroad/`, Nangate45 + synthetic `SRAM1RW512x32` abstracts)**: full Yosys → OpenROAD PnR → OpenRCX 3D SPEF → OpenSTA → KLayout GDSII (**0 DRC**, **0 setup violations** on both Floorplan A & B; **−10.81% wirelength**, **−50.70% M5 over-macro WL**) | 📦 ICC2 (primary, `flow/pnr/icc2/`) + Innovus (conditional, `flow/pnr/innovus/`), PrimeTime MMMC STA + CDC Gray skew (`flow/sta/`), PrimeTime PX SAIF power (`flow/power/`), ICV DRC/LVS + Calibre template (`flow/pv/`). All 26 `.tcl`/`.sdc` + 9 `.sh` scripts lint-verified (`79/79` pytest PASS via `make lint-flow`) |
| **Experiments 1–3** | ✅ **Exp 1 open-source shadow analogue executed** (see figure & table below); QoR parser tested on synthetic fixtures | 📦 `flow/experiments/run_exp{1,2,3}_*.sh` ready to run on UIUC SAED32 VM |

---

## Executed Open-Source Highlights

### 1. Open-Source PD Shadow Flow — Controlled Floorplan A vs B (`Nangate45` + `8 × SRAM1RW512x32`)

> **Disclaimer (Decision D15):** Executed on open-source **Nangate45 (45 nm)** with synthetic `SRAM1RW512x32` macro abstracts (`79.8 × 159.6 µm`, East-edge M4 pins) using OpenROAD `26Q2-1164`, OpenRCX, OpenSTA `3.1.0`, and KLayout `0.28.16`. **Not SAED32 commercial signoff.** See [`docs/openroad_shadow.md`](docs/openroad_shadow.md) for full details and reproduction steps.

![Experiment 1 Open-Source Shadow Floorplan Comparison](docs/img/exp1_comparison_summary.png)

| Measured Post-Route Metric (OpenROAD + OpenRCX 3D SPEF + OpenSTA) | Variant A: Clustered (NW 4×2) | Variant B: Symmetric (W/N/E Perimeter) | Delta (`B` vs `A`) |
|---|---:|---:|---:|
| Die / Core Area | `904.4 × 904.4` / `851.2 × 851.2 µm` | `904.4 × 904.4` / `851.2 × 851.2 µm` | Identical |
| Post-Route Logic StdCells / Macros / ICGs | `106,811` / `8` / `19` | `106,785` / `8` / `19` | −0.02% stdcells |
| Post-CTS Legalized Placement HPWL | `2,072,143 µm` | **`1,816,736 µm`** | **−12.33%** |
| Global-Route Track Demand / Overflow | `857,852` (`20.77%`) / `0` | **`765,153`** (`18.47%`) / `0` | **−10.81%** |
| **Detailed-Route Total Wirelength** | `2,446,753 µm` (`2.447 m`) | **`2,182,288 µm`** (`2.182 m`) | **−10.81% (−264.5 mm)** |
| — Over-macro `metal5` / `metal6` WL | `305,543` / `93,935 µm` | **`150,647`** / **`60,096 µm`** | **−50.70% / −36.02%** |
| — Upper-layer `metal7–10` spillover WL | `5,052 µm` (`metal10 = 152`) | **`1,629 µm`** (`metal10 = 0`) | **−67.76%** |
| Detailed-Route Via Count / DRC Violations | `820,118` / **0 DRC** (iter 6) | **`811,199`** / **0 DRC** (iter 4) | **−1.09% vias**, 2 iter faster |
| **Post-Route Setup WNS / TNS** (`200/250 MHz`) | `0.0000 / 0.0000 ns` (`+0.1002 ns`) | **`0.0000 / 0.0000 ns`** (`+0.1038 ns`) | **0 setup viol (both)** |
| **Post-Route Hold WNS / TNS** | `-0.0413 / -0.2593 ns` | **`-0.0238 / -0.2060 ns`** | **−42.4% WNS mag** |
| Setup Clock Skew (`core_clk` / `aclk`) | `0.4701 / 0.1769 ns` | **`0.4366 / 0.1437 ns`** | **−7.13% / −18.77%** |
| CDC D11 Slack (`aclk→core` / `core→aclk`) | `+3.8492 / +3.6876 ns` | `+3.8490 / +3.7012 ns` | MET (`>3.68 ns`) |

### 2. Measured Ping-Pong Double-Buffering Speedup (`tpu_top` Full-System Sim)

| Workload & Clocks (`read_lat=4, write_lat=2`) | `PINGPONG_EN=0` (Core Cyc / Stall / MAC Util) | `PINGPONG_EN=1` (Core Cyc / Stall / MAC Util) | Measured Gain |
|---|---|---|---|
| `64×16×64` @ `200 / 400 MHz` | `5529` / `2798` / `18.52%` | **`4401`** / **`1670`** / **`23.27%`** | **1.256× speedup**, **−40.3% stall** |
| `64×32×32` @ `200 / 400 MHz` | `4593` / `1674` / `22.29%` | **`4029`** / **`1110`** / **`25.42%`** | **1.140× speedup**, **−33.7% stall** |
| `64×8×64` @ `100 / 333 MHz` | `5776` / `4595` / `8.86%` | **`5296`** / **`4115`** / **`9.67%`** | **1.091× speedup** |
| Core-level `64×8×64` (1-beat/3-cyc IN throttle) | `3113` / `1746` / `16.45%` | **`2096`** / **`729`** / **`24.43%`** | **1.485× speedup**, **−58.2% stall** |

### 3. End-to-End 3-Layer INT8 Tiny-CNN Verification

- Verified both in `tb/top/` (`Conv1 100×8×36 → MaxPool → Conv2 25×12×72 → MaxPool → FC 1×10×48` @ `100/333 MHz`) and in the independent opaque-box audit `tests/e2e/` (`Conv1 144×10×27 → Conv2 36×13×90 → FC 1×9×117` against a direct 6-loop integer reference): **100% bit-exact** across all intermediate activations and output logits under default Verilator, `-DCDC_JITTER`, `-DICG_AS_ENABLE`, and Icarus 4-state.

---

## Repository Layout

```text
rtl/
  pkg/tpu_pkg.sv               Shared core parameters & types
  mem/sram_sp.sv               Single-port SRAM wrapper (2× SRAM1RW512x32 or 256x32)
  core/                        icg_cell, pe, skew_buf, deskew_buf, systolic_array, acc_buf, ppu, buf_fill, out_drain, tpu_ctrl, tpu_core
  cdc/                         sync_2ff (+CDC_JITTER), rst_sync, cdc_req_ack, async_fifo (Cummings FWFT)
  axi/                         axi4_lite_csr, axi4_dma, tpu_bus_side
  top/tpu_top.sv               Dual-clock top-level integration
  sva/                         core_sva, cdc_sva, axi_sva, top_sva_bind (70 concurrent assertions)
  filelist_{synth,sim,sva}.f   Clean synthesis, simulation, and SVA filelists
tb/
  golden/golden_model.py       Bit-exact NumPy golden model & im2col helpers
  models/saed32_sram_stub.v    SAED32-pin behavioral SRAM1RW512x32 / 256x32 sim stub
  common/                      Reusable cocotb CSR/AXI drivers & Tiny-CNN runner
  unit/{core,cdc,axi}/         Per-subsystem cocotb + Verilator/Icarus unit suites
  top/                         Full-system cocotb suite + standalone SV GLS TB (tb_tpu_gls.sv)
tests/e2e/                     Independent opaque-box E2E suite (Tiers 1–5 + independent oracle)
formal/{cdc,axi}/              SymbiYosys formal harnesses & .sby jobs
flow/
  scripts/day0/                UIUC VM Day-0 SAED32 auto-discovery & 5 tool smoke tests
  config/ & constraints/       design.tcl, dont_use.tcl, Decision D11 tpu_top.sdc & cdc.sdc, MMMC template
  syn/ & fm/ & sim/            DC (ICG + Multi-Vt), Formality LEC, VCS RTL & SDF-GLS + SAIF
  pnr/{icc2,innovus}/          ICC2 (primary) & Innovus (conditional) PnR with Clustered vs Symmetric floorplans
  sta/ & power/ & pv/          PrimeTime MMMC STA + CDC Gray skew, PT-PX SAIF power, ICV DRC/LVS, KLayout renderer
  experiments/                 Controlled Experiment 1, 2, 3 drivers + QoR collector
  openroad/                    Executed open-source Nangate45 shadow PnR flow + synthetic SRAM macro generator
docs/                          Full engineering documentation & rendered layout figures (docs/img/)
mk/ & scripts/                 Modular Makefile fragments & reproducible toolchain bootstrap
```

---

## Quickstart (Open-Source Dev Environment)

```bash
# 1. One-time bootstrap (installs OSS CAD Suite, OpenROAD, KLayout, and Python .venv)
./scripts/bootstrap.sh

# 2. Activate toolchain in every shell
source scripts/env.sh
make env-check

# 3. Run full open-source verification & synthesis regression
make lint          # Verilator -Wall, slang, Icarus, + 79 flow Tcl/bash/QoR/KLayout tests
make formal        # SymbiYosys formal proofs (CDC k-induction + AXI CSR/4KB splitter)
make test-unit     # M1 Core, M2 CDC (+CDC_JITTER), M3 AXI, M4 tpu_top (+Tiny-CNN, 4-state Icarus)
make test-e2e      # M7 Independent opaque-box E2E Tiers 1-5 (48/48 tests)
make synth-yosys   # Full-chip Yosys read_slang synthesis sanity (0 latches, 8 SRAMs, 19 ICGs)

# 4. Reproduce OpenROAD Nangate45 shadow PnR & Experiment 1 images (optional, ~15 min)
make openroad-shadow
```

## Quickstart (UIUC SAED32 Commercial VM)

```bash
# Step 0: Discover SAED32_EDK paths, available SRAM1RW macros, Vt corners, and EDA tools
./flow/scripts/day0/day0_check.sh
cat flow/reports/day0_inventory.md

# Step 1: Verify real vendor SAED32 SRAM behavioral model
make sim-vendor-sram SAED32_SRAM_V=$SAED32_ROOT/lib/sram/verilog/saed32sram.v

# Step 2: Run Controlled Experiments 1–3 on SAED32
./flow/experiments/run_exp1_floorplan.sh      # Floorplan A (Clustered) vs B (Symmetric)
./flow/experiments/run_exp2_lowpower.sh       # Pure RVT no-ICG vs ICG + Multi-Vt (HVT/RVT/LVT) + SAIF PT-PX
./flow/experiments/run_exp3_mmmc_signoff.sh   # SS Setup + FF Hold + CDC Skew + FM LEC + SDF GLS + ICV DRC/LVS
```

---

## Documentation Index

- **[`docs/spec.md`](docs/spec.md)** — Complete microarchitecture specification (CSR map, AXI4 DMA, DRAM layout, single-rounding requant, tiling, CDC contracts)
- **[`docs/core.md`](docs/core.md)**, **[`docs/cdc.md`](docs/cdc.md)**, **[`docs/axi.md`](docs/axi.md)** — Per-subsystem design & unit/formal verification reports
- **[`docs/verification.md`](docs/verification.md)** — Full-system verification report (70 SVA, SymbiYosys formal, Tiny-CNN, Ping-Pong A/B, Yosys synthesis)
- **[`docs/e2e_audit.md`](docs/e2e_audit.md)** — Independent opaque-box E2E audit report (`F1–F68` & `E1–E27` coverage matrices)
- **[`docs/flow.md`](docs/flow.md)** — UIUC SAED32 commercial RTL-to-GDS flow guide & Decision D11 CDC SDC rationale
- **[`docs/experiments.md`](docs/experiments.md)** — Controlled Experiments 1–3 methodology & interview narrative (CXL → SAED32)
- **[`docs/openroad_shadow.md`](docs/openroad_shadow.md)** — Executed OpenROAD Nangate45 shadow flow report & full-chip GDS renders

## Future Work (Out of Scope for v1.0)

- **Optional Phase 3 (Mini AI-SoC):** Instantiate open-source **lowRISC Ibex** (or **PicoRV32**) driving `s_axil_*` with a bare-metal C driver handling `irq` and DRAM descriptors.

## License

MIT — see [LICENSE](LICENSE).
