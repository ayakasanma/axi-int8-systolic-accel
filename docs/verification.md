# Verification Plan & Observed Results (`tpu_top`)

> **Honesty & Execution Status (Decision D15):**
> Every lint check, SymbiYosys formal proof, Verilator SVA simulation, Icarus 4-state simulation, Ping-Pong A/B benchmark, Tiny-CNN inference run, and Yosys synthesis sanity result reported in Sections 1–7 below was **executed directly in this environment** using the open-source EDA stack (`scripts/env.sh`). Commercial Synopsys/Cadence signoff verification (VCS with vendor `saed32sram.v`, min/max post-layout SDF Gate-Level Simulation, Formality RTL-vs-gate/post-route LEC, PrimeTime STA/PX) is **scripted for the UIUC SAED32 VM** and has **not** been executed locally (explicitly separated in Section 8).

---

## 1. Verification Architecture & Toolchain

| Layer | Tool / Framework | Scope |
|---|---|---|
| Static Lint | Verilator `5.055` (`--lint-only -Wall --assert`), `slang 12.1.0`, Icarus `14.0` (`-g2012 -Wall`) | Full `tpu_top` + all SVA binds across default, `-DICG_AS_ENABLE`, `-DCDC_JITTER`, and `-DSYNTHESIS` |
| Formal Verification | SymbiYosys (`sby`) + Yosys `0.72` (`read_slang -DFORMAL`) + `Yices 2.8.0` | Multi-clock unbounded k-induction (`multiclock on`) on all M2 CDC/RDC blocks; CSR k-induction & DMA 4KB splitter proofs |
| Concurrent SVA | 70 `assert property` + 14 `cover property` checks in `rtl/sva/` (`ifndef SYNTHESIS`, `ifndef __ICARUS__`) | Compiled & actively checked on every cycle in Verilator `--assert` |
| Unit Simulation | `cocotb 2.1.0` + `cocotbext-axi 0.1.28` + `NumPy 2.6.0` + `pytest 9.2.0` | Standalone `tpu_core` (M1), `sync_2ff`/`rst_sync`/`cdc_req_ack`/`async_fifo` (M2), `tpu_bus_side` (M3) |
| Full-System Simulation | `cocotb` (`tb/top/test_tpu_top.py`) + reusable drivers (`tb/common/`) + standalone SV TB (`tb/top/tb_tpu_gls.sv`) | Full `tpu_top` over AXI4-Lite + AXI4 DRAM across Verilator (default, `-DCDC_JITTER`, `-DICG_AS_ENABLE`) and Icarus 4-state |
| Golden Cross-Check | `tb/golden/golden_model.py` (NumPy), pure-Python arbitrary-precision integer reference (`tb/common/tiny_cnn.py`), optional PyTorch path | Bit-exact verification of single-rounding requantization, fused ReLU, tiling, zero-masking, and 3-layer Tiny-CNN |
| Synthesis Sanity (F65) | Yosys `0.72` (`read_slang -DSYNTHESIS`, `synth -top tpu_top -flatten`, `check -assert`, `stat`) | Full-chip structural sanity, zero unintended latches, exact FF/DFFE/SRAM/ICG counts |

---

## 2. Concurrent SVA Inventory (`rtl/filelist_sva.f`)

All concurrent SVA checkers follow Decision **D13** (`ifndef SYNTHESIS`, `ifndef __ICARUS__`). `core_sva.sv` and `cdc_sva.sv` bind at module type scope (automatically attaching to `u_core`, `u_in_fifo`, `u_out_fifo`, `u_cfg_cdc`, `u_done_cdc`, `u_rst_sync_bus`, and `u_rst_sync_core`), while `rtl/sva/top_sva_bind.sv` binds `axi_sva` and `tpu_top_sva` onto `tpu_top` with zero duplicate-bind warnings:

| File | Checker Module(s) | Bound Target(s) | Asserts | Covers | Key Invariants Checked |
|---|---|---|---|---|---|
| `rtl/sva/axi_sva.sv` | `axi_sva` | `tpu_top` (via `top_sva_bind.sv`) | **26** | **5** | AXI4-Lite & AXI4 AW/W/B/AR/R VALID + payload stability under backpressure; legal OKAY/SLVERR; AW/AR 4KB non-crossing & 8B alignment; fixed AxSIZE/AxBURST/AxID/AxLOCK/AxCACHE/AxPROT/AxQOS & `AxLEN < MAX_BURST`; non-zero `WSTRB`; exact `WLAST`/`RLAST` beat count; B strictly after AW+WLAST; R strictly after AR |
| `rtl/sva/cdc_sva.sv` | `async_fifo_sva`, `cdc_req_ack_sva`, `rst_sync_sva` | `async_fifo` (`u_in_fifo`, `u_out_fifo`), `cdc_req_ack` (`u_cfg_cdc`, `u_done_cdc`), `rst_sync` (`u_rst_sync_bus`, `u_rst_sync_core`) | **24** | **9** | Gray encoding integrity; single-bit Gray transition (`$countones <= 1`); synced pointer monotonicity; no overflow/underflow; `wfree`/`ravail` bounds & pessimistic DMA credit invariants; `cdc_req_ack` payload stability in flight, 1-cycle `dst_valid` pulse, exact capture; `rst_sync` async assert & 2-FF sync deassert |
| `rtl/sva/core_sva.sv` | `core_sva` | `tpu_core` (`u_core`) | **14** | **0** | `done_valid`/`done_data` & `out_valid`/`out_data` stability; `core_busy` lifecycle; `done_valid` only after final C word accepted; idle interface clean; single-port SRAM mutual exclusion on `u_act0`, `u_act1`, `u_wgt`, `u_out`; `u_out` ping-pong half ownership separation; `u_act1` untouched when `pingpong_en == 0` |
| `rtl/sva/top_sva_bind.sv` | `tpu_top_sva` | `tpu_top` | **6** | **0** | Top-level `aresetn` propagation to `bus_rst_n` & `core_rst_n`; `bus_cfg_valid`/`data` and `core_done_valid`/`data` source stability; end-to-end DMA credit safety (`in_fifo_wvalid \|-> in_fifo_wready` and `out_fifo_rready \|-> out_fifo_rvalid`) |
| **Total** | **6 checker modules** | **All `tpu_top` blocks** | **70** | **14** | **0 SVA failures across all Verilator runs (`default`, `-DCDC_JITTER`, `-DICG_AS_ENABLE`)** |

---

## 3. SymbiYosys Formal Proof Table (Executed Locally)

All formal suites live under `formal/cdc/` and `formal/axi/` using `ifdef FORMAL` procedural assertions and are reproducible via `make formal`:

| Suite (`.sby`) | Module | Mode / Engine | Depth / Method | Key Properties Proved / Covered | Status |
|---|---|---|---|---|---|
| `formal/cdc/rst_sync_formal.sby` | `rst_sync` | `prove` + `cover` (`smtbmc yices`, `multiclock on`) | Unbounded k-induction (`d=12`), cover (`d=24`) | Async assert (`!arst_n -> !rst_n` between clock edges), exact 2-FF sync deassert, glitch re-assert & recovery | **PASS** |
| `formal/cdc/cdc_req_ack_formal.sby` | `cdc_req_ack` | `prove` + `cover` (`smtbmc yices`, `multiclock on`) | Unbounded k-induction (`d=15`), cover (`d=40`) | 6-stage toggle-ring invariant across all clock ratios/phases, `data_q` stability in flight, 1-cycle `dst_valid` pulse, exact payload match, zero lost/dup (`tx == rx + inflight`), RDC startup skew | **PASS** |
| `formal/cdc/async_fifo_formal.sby` | `async_fifo` | `prove` + `cover` (`smtbmc yices`, `multiclock on`) | Unbounded k-induction (`d=15`), cover (`d=45`) | Gray 1-bit transition, full pointer-chain ordering (`r_sync <= r_meta <= r <= w_sync <= w_meta <= w`), no overflow/underflow, pessimistic DMA credit safety (`wfree <= DEPTH - true_used`, `ravail <= true_used`), ZipCPU 2-value shadow-memory ordering, RDC startup skew, full→empty wraparound cover | **PASS** |
| `formal/axi/axi4_lite_csr.sby` | `axi4_lite_csr` | `prove` + `cover` (`smtbmc yices`) | Unbounded k-induction (`d=12`), cover (`d=24`) | B/R valid & payload stability, `cfg_valid`/`cfg_data` stability, 1-to-1 AW/W/B & AR/R FSM, deadlock-free readies, OKAY/SLVERR & `RDATA=0` decode, `irq == \|(IRQ_STATUS & IRQ_EN)`, START validation & BUSY ignore safety; 8/8 covers | **PASS** |
| `formal/axi/axi4_dma.sby` | `axi4_dma` | `bmc` + `cover` (`smtbmc yices`) | Universal `anyconst` + BMC (`d=20`), cover (`d=24`) | Universal proof of `calc_burst_len` over all 512 4KB offsets × all 16-bit `rem_words >= 1` (`1 <= len <= MAX_BURST`, never crosses 4KB, maximal split); live AR/AW 4KB non-crossing, alignment, fixed AXI fields, non-zero WSTRB, backpressure stability; 7/7 covers | **PASS** |

---

## 4. Unit & Full-System Test Matrix (Executed Locally)

### 4.1 Full-System Suite (`make test-top`)

Executed against full `tpu_top` (`rtl/filelist_sim.f` + `rtl/filelist_sva.f` on Verilator; `rtl/filelist_sim.f` on 4-state Icarus):

| Runner / Build Configuration | Simulator | Build Flags / Defines | Live SVA | Tests Passed | Result |
|---|---|---|---|---|---|
| `test-top-gls` (`tb/top/tb_tpu_gls.sv`) | Icarus `14.0` | `-g2012` (4-state, uninit SRAMs) | N/A | 1/1 (`20×10×18` GEMM + ReLU + tail `WSTRB=0x03` + IRQ) | **PASS** |
| `test_tpu_top_verilator_full` | Verilator `5.055` | `--assert -Wall` (behavioral latch ICG) | **70 asserts** | **12/12** | **PASS** |
| `test_tpu_top_verilator_cdc_jitter` | Verilator `5.055` | `--assert -Wall -DCDC_JITTER=1` | **70 asserts** | **4/4** (edge shapes, 200/150 MHz, heavy backpressure, Tiny-CNN) | **PASS** |
| `test_tpu_top_verilator_icg_as_enable` | Verilator `5.055` | `--assert -Wall -DICG_AS_ENABLE=1` | **70 asserts** | **3/3** (edge shapes, CG equivalence, Tiny-CNN) | **PASS** |
| `test_tpu_top_icarus_4state` | Icarus `14.0` | `-g2012` (4-state X-safety) | N/A | **5/5** (CSR/validation, edge shapes, 200/150 MHz, CG equiv, Tiny-CNN) | **PASS** |
| `sim-vendor-sram` hook check (`F45`) | Icarus `14.0` | `SAED32_SRAM_V=tb/models/saed32_sram_stub.v` | N/A | 1/1 (`TEST PASSED`) | **PASS** |

### 4.2 Full-System Testcase-to-Requirement Traceability (`tb/top/test_tpu_top.py`)

| Testcase | Features / Edge Cases Verified | Verified Simulators | Status |
|---|---|---|---|
| `test_csr_smoke_and_validation` | F2, F3, F8, F63, F64; E3 (`K=256,N=128` Wgt overflow), E4 (`M=0`, unaligned `A_ADDR`, small stride → `ERR_CODE=1`, 0 AXI bursts), E19 (unmapped `SLVERR` / `RDATA=0`), E20 (partial `WSTRB`), E22 (`IRQ_EN` mask & RW1C) | Verilator, Icarus 4-state | **PASS** |
| `test_gemm_edge_shapes_and_wstrb_tails` | F4, F5, F10, F28–F30, F34, F37; E1 (`1×1×1`), `8×8×8`, E2 (`17×9×9` strided), E3 (`32×8×256` full Act SRAM, `32×128×8` full Out halves), poisoned padding, all `N%8` (`0..7`) tail `WSTRB` guard-byte checks, exact `DMA_RD_BEATS`/`DMA_WR_BEATS` | Verilator (default, `CDC_JITTER`, `ICG_AS_ENABLE`), Icarus 4-state | **PASS** |
| `test_requant_and_relu_corners` | F6, F31; E10 (`sh=0`), E11 (`sh=63, mult=2^31-1, acc=-2^31` overflow-free), E12 (`mult=0`), E13 (ReLU `zp=-128` vs `+10`), E14 (`+127/-128` saturation), E15 (round-half-up `-2.5 → -2`) | Verilator | **PASS** |
| `test_4kb_boundary_and_max_burst` | F9–F11; E5 (`A_ADDR=0x10FF8, KT=4` → exact `(0x10FF8,1)+(0x11000,3)` split, plus W/Bias/C `0x40FF8` splits), E6 (`K=256` 32-word row → two 16-beat bursts) | Verilator | **PASS** |
| `test_axi_error_handling` | F13, D7; E8 (`RRESP=SLVERR` + second error proving first-error latch), E9 (`BRESP=DECERR`), continue-and-flag completion, sticky clear on subsequent job | Verilator | **PASS** |
| `test_busy_snapshot_back_to_back_and_reset` | F15, F62, D10; `STATUS.CORE_BUSY` via `u_core_busy_sync`, E23 (`START` ignored while `BUSY`), D10 (CSR overwrite while `BUSY` isolated via snapshot), E24 (back-to-back jobs), E27 (mid-job `aresetn` reset & recovery) | Verilator | **PASS** |
| `test_dual_clock_bus_faster_than_core` | F1, F16–F18, F38, F44; E16 (`aclk=200 MHz / 5.000 ns` vs `core_clk=150 MHz / 6.667 ns`, phase `2.11 ns`), multi-shape bit-exact GEMM | Verilator (default, `CDC_JITTER`), Icarus 4-state | **PASS** |
| `test_heavy_random_backpressure_all_channels` | F12, F14, F39–F44; E7 (random stalls across all 5 AXI4 + 5 AXI4-Lite channels at `100/333 MHz` + phase `1.63 ns`, 4KB-straddling addresses, all 70 SVA live) | Verilator (default, `CDC_JITTER`) | **PASS** |
| `test_pingpong_mac_utilization_ab` | F7, F20, F68; E17 controlled Ping-Pong A/B at `100/333 MHz` (`read_latency=4`, `write_latency=2`) on `64×16×32` and `64×8×64` | Verilator | **PASS** |
| `test_pingpong_mac_utilization_balanced_200_400` | F7, F20, F68; E17 controlled Ping-Pong A/B at `200/400 MHz` synthesis target (`read_latency=4`, `write_latency=2`) on `96×32×16`, `64×32×32`, `64×16×64` | Verilator | **PASS** |
| `test_cg_disable_equivalence` | F32, D14; E18 (`CG_DISABLE=0` vs `CG_DISABLE=1` bit-exact C and exact 0-cycle difference across `perf_cycles`, `perf_active`, `perf_stall`, `perf_bus_cycles`) | Verilator (default latch ICG, `ICG_AS_ENABLE`), Icarus 4-state | **PASS** |
| `test_tiny_cnn_end_to_end` | F35, F36; 3-layer quantized INT8 Tiny-CNN end-to-end over AXI4-Lite + AXI4 DRAM cross-checked against NumPy golden + independent pure-Python integer reference | Verilator (default, `CDC_JITTER`, `ICG_AS_ENABLE`), Icarus 4-state | **PASS** |

### 4.3 Block-Level Unit Test Summary (Milestones M1–M3)
- **M1 (`make test-core`, `docs/core.md`):** 9/9 cocotb tests PASS on both Verilator (`--assert`) and Icarus 4-state, in both behavioral latch ICG and `-DICG_AS_ENABLE` modes.
- **M2 (`make test-cdc`, `docs/cdc.md`):** 23/23 cocotb tests PASS on both Verilator (`--assert`) and Icarus 4-state across normal and `-DCDC_JITTER` builds (100/333, 333/100, 200/150, 150/200 MHz + random phase + mid-flight reset).
- **M3 (`make test-axi`, `docs/axi.md`):** 12/12 cocotb + `cocotbext-axi` tests PASS on both Verilator (`--assert`) and Icarus 4-state.

---

## 5. End-to-End INT8 Tiny-CNN Demo Results (Features F35 & F36)

`tb/common/tiny_cnn.py` lowers a 3-layer quantized INT8 Tiny-CNN (`1 × 4 × 10 × 10` input image → 10-class logits) into a chained sequence of real AXI4-Lite CSR + AXI4 DRAM GEMM jobs on `tpu_top` (`aclk = 100 MHz`, `core_clk = 333 MHz`, phase offset `1.21 ns`):

| Layer | Operation | Lowered GEMM `(M, N, K)` | Core Cycles | Active Cycles | Stall Cycles | MAC Util | Bus Cycles (`aclk`) | DMA RD / WR Beats | Bit-Exact vs NumPy & Pure-Int |
|---|---|---|---|---|---|---|---|---|---|
| **Conv1** | `3×3` Conv2D (`4→8`, pad=1, s=1) + ReLU(`zp=-16`) | `(100, 8, 36)` (7 M-blocks) | `3,439` | `500` | `1,994` | `14.54%` | `1,070` | `540 / 100` | **100% EXACT** |
| **Pool1** | Host `2×2` MaxPool (`8×10×10 → 8×5×5`) | Host | — | — | — | — | — | — | **100% EXACT** |
| **Conv2** | `3×3` Conv2D (`8→12`, pad=1, s=1) + ReLU(`zp=-8`) | `(25, 12, 72)` (tail `WSTRB=0x0F`) | `3,279` | `450` | `1,872` | `13.72%` | `1,030` | `375 / 50` | **100% EXACT** |
| **Pool2** | Host `2×2` MaxPool (`12×5×5 → 12×2×2`) + Flatten | Host | — | — | — | — | — | — | **100% EXACT** |
| **FC** | Linear `48 → 10` (no ReLU, `zp=0`) | `(1, 10, 48)` (tail `WSTRB=0x03`) | `1,193` | `12` | `858` | `1.01%` | `369` | `107 / 2` | **100% EXACT** |
| **Total** | **Full 3-layer inference** | **3 chained AXI jobs** | **`7,911`** | **`962`** | **`4,724`** | — | **`2,469`** | **`1,022 / 152`** | **100% EXACT** |

- **Final output logits:** `[1, 2, -3, -1, 4, 1, 0, -2, 0, -2]` → predicted class **`4`**.
- **Cross-check status (F35):** 100% bit-identical across every intermediate tensor (`conv1`, `pool1`, `conv2`, `pool2`, `logits`) against BOTH `tiny_cnn_forward_numpy` (`im2col` + `gemm_requant`) and the completely independent 6-loop pure-Python integer reference `tiny_cnn_forward_pure_int` (no NumPy matmul, no `im2col`), and across Verilator (default, `-DCDC_JITTER`, `-DICG_AS_ENABLE`) and Icarus 4-state. An optional `tiny_cnn_forward_torch` integer cross-check path is also provided and executes automatically when `torch` is installed (`torch` is not installed in the sandbox `.venv`).

---

## 6. Measured Ping-Pong MAC Utilization A/B Results (Feature F68 / E17)

Controlled A/B experiments comparing `CFG.PINGPONG_EN=0` (single Act0 bank, serialized refill/compute baseline) vs `CFG.PINGPONG_EN=1` (Act0/Act1 double-buffering) on **full `tpu_top`** with realistic AXI4 DRAM latency (`read_latency = 4` `aclk` cycles, `write_latency = 2` `aclk` cycles). Output matrix `C` is **100% bit-identical** in every A/B pair:

| Workload `(M×N×K)` | Clocks (`aclk / core`) | Act Words / M-Block | `PP=0` Core Cyc | `PP=1` Core Cyc | `PP=0 → PP=1` Stall Cyc (Δ%) | `PP=0 → PP=1` MAC Util | Core Speedup | `PP=0 → PP=1` Bus Cyc (`aclk`) | Bus Speedup |
|---|---|---|---|---|---|---|---|---|---|
| `64×16×32` | `100 / 333 MHz` | `64` (`2× FIFO`) | `3,946` | `3,737` | `2,527 → 2,318` (`-8.3%`) | `12.98% → 13.70%` | **`1.056×`** | `1,293 → 1,230` | **`1.051×`** |
| `64×8×64` | `100 / 333 MHz` | `128` (`4× FIFO`) | `5,776` | `5,296` | `4,409 → 3,929` (`-10.9%`) | `8.86% → 9.67%` | **`1.091×`** | `1,831 → 1,687` | **`1.085×`** |
| `96×32×16` | `200 / 400 MHz` | `32` (`1× FIFO`) | `3,193` | `3,033` | `858 → 698` (`-18.6%`) | `24.05% → 25.32%` | **`1.053×`** | `1,674 → 1,594` | **`1.050×`** |
| `64×32×32` | `200 / 400 MHz` | `64` (`2× FIFO`) | `4,593` | `4,029` | `1,674 → 1,110` (`-33.7%`) | `22.29% → 25.42%` | **`1.140×`** | `2,374 → 2,092` | **`1.135×`** |
| `64×16×64` | `200 / 400 MHz` | `128` (`4× FIFO`) | `5,529` | `4,401` | `2,798 → 1,670` (`-40.3%`) | `18.52% → 23.27%` | **`1.256×`** | `2,867 → 2,303` | **`1.245×`** |

*Note on standalone `tpu_core` (`docs/core.md`, 1-beat/3-cycle throttled IN stream on `64×8×64` without FIFO prefetch):* `PINGPONG_EN=1` achieved **`1.485×`** core speedup (`16.45% → 24.43%` MAC utilization, stall `1,746 → 729`). On full `tpu_top`, `u_in_fifo` (`DEPTH=32`) already absorbs up to 32 words of the next M-block even when `PINGPONG_EN=0`; as M-block activation footprint exceeds `FIFO_DEPTH` (`64` and `128` words/M-block), Act0/Act1 double-buffering hides the remaining refill bursts, cutting stall cycles by up to **40.3%** and lifting full-system MAC utilization by **+25.6% relative** (`18.52% → 23.27%`).

---

## 7. Open-Source Synthesis Sanity (`make synth-top`, Feature F65)

Full-chip synthesis executed locally with Yosys `0.72+162` (`read_slang -DSYNTHESIS`, blackboxing `SRAM1RW512x32` and `icg_cell`, running `hierarchy -check -top tpu_top; synth -top tpu_top -flatten; check -assert; stat`, output saved to `build/yosys_tpu_top_stat.txt`):

| Metric | Observed Count (`tpu_top`) | Notes |
|---|---|---|
| `check -assert` problems | **`0`** | Clean structural hierarchy & connectivity |
| Unintended latches (`$_DLATCH_*`) | **`0`** | Verified strictly zero outside blackboxed `icg_cell` |
| Physical SRAM macros (`SRAM1RW512x32`) | **`8`** | 4 logical 64-bit × 512 buffers (`u_act0`, `u_act1`, `u_wgt`, `u_out`) |
| Explicit ICG cells (`icg_cell`) | **`19`** | 8 weight-row + 8 column + 1 skew + 1 acc + 1 PPU |
| Total async-reset flip-flops | **`16,744`** | `11,841` `$_DFFE_*` (`70.7%` clock-enable FFs) + `4,903` `$_DFF_*` |
| — `$_DFFE_PN0P_` / `$_DFFE_PN1P_` / `$_DFFE_PN0N_` | `11,828` / `12` / `1` | Prime candidates for additional DC `compile_ultra -gate_clock` |
| — `$_DFF_PN0_` / `$_DFF_PN1_` | `4,898` / `5` | Ungated control/pipeline/synchronizer flops |
| Total generic cells (flattened) | **`139,287`** | Combinational gates + FFs + 8 SRAMs + 19 ICGs |
| Top-level ports / port bits | **`60` / `398`** | Exact match to `PROJECT.md` and `tpu_top.sdc` |

---

## 8. Execution Boundary: Open-Source Verified Locally vs Scripted for UIUC VM (Decision D15)

| Verification Activity | Executed Locally (This Workspace) | Scripted for UIUC SAED32 VM |
|---|---|---|
| `make lint` (`lint-core`, `lint-cdc`, `lint-axi`, `lint-top`, `lint-flow`) | **YES — PASS** (0 errors, 0 warnings across Verilator `-Wall --assert`, `slang`, `iverilog`, and 79/79 M5 Tcl/Bash/QoR tests) | N/A |
| `make formal` (`formal-cdc`, `formal-axi`) | **YES — PASS** (5 SymbiYosys prove/BMC + cover suites) | Optional commercial JasperGold / VC Formal |
| `make test-unit` (`test-core`, `test-cdc`, `test-axi`, `test-top`) | **YES — PASS** (Verilator `--assert` with 70 live SVA + Icarus 4-state + `-DCDC_JITTER` + `-DICG_AS_ENABLE` + `tb_tpu_gls`) | N/A |
| `make synth-top` (Yosys `0.72` full-chip synthesis sanity) | **YES — PASS** (0 problems, 0 unintended latches, 8 SRAMs, 19 ICGs, 16,744 FFs) | N/A |
| Vendor SAED32 SRAM simulation (F45) | Hook validated locally against `saed32_sram_stub.v` (`make sim-vendor-sram`) | **YES** — `make sim-vendor-sram SAED32_SRAM_V=<path>/saed32sram.v VENDOR_SIM=vcs` or `flow/sim/run_vcs_rtl.sh` |
| Formality LEC: Golden RTL vs Post-Synth Gate (F50) & Post-Route (F55) | **NO** (`fm_shell` / SAED32 absent here) | **YES** — `flow/fm/fm_rtl2gate.tcl`, `flow/fm/fm_rtl2pnr.tcl` |
| VCS Post-Layout SDF Gate-Level Simulation (`min`/`max`) + SAIF dump (F56) | **NO** (`vcs` / SAED32 `.v` / `.sdf` absent here; `tb/top/tb_tpu_gls.sv` locally verified on RTL) | **YES** — `flow/sim/run_vcs_gls.sh` (`--corner max` & `--corner min`, scoped `flow/sim/cdc_notiming.opt`) |
| PrimeTime Post-Route SPEF MMMC STA + Gray-Pointer Skew Check (F54) | **NO** (`pt_shell` / SAED32 absent here) | **YES** — `flow/sta/pt_sta.tcl`, `flow/sta/pt_cdc_skew.tcl` |
| PrimeTime PX Real-Inference SAIF Power Analysis (F53) | **NO** (`pt_shell` / SAED32 absent here) | **YES** — `flow/power/pt_power.tcl` |
| ICV Signoff DRC & LVS (F57) | **NO** (`icv` / SAED32 runsets absent here) | **YES** — `flow/pv/icv_drc_lvs.sh` |

### Reproducing Locally
```bash
source scripts/env.sh
make lint-top synth-top test-top
# Validate vendor-SRAM hook (substitute real saed32sram.v on UIUC VM):
make sim-vendor-sram SAED32_SRAM_V=tb/models/saed32_sram_stub.v
```
