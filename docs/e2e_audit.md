# Milestone M7: Independent Opaque-Box E2E Verification & Adversarial Audit Report (`tpu_top`)

> **Audit Verdict:** **PASS — ZERO RTL DEFECTS, ZERO SVA VIOLATIONS, ZERO 4-STATE X-LEAKS**
>
> **Execution & Honesty Boundary (Decision D15):** Every result in Sections 1–5 was **independently executed in this environment** against unmodified `tpu_top` RTL (`rtl/filelist_sim.f` + `rtl/filelist_sva.f`) using the repository open-source toolchain (`Verilator 5.055`, `Icarus Verilog 14.0`, `cocotb 2.1.0`, `pytest 9.2.0`, `NumPy 2.6.0`). Commercial Synopsys/Cadence signoff steps (`F45` real `saed32sram.v` on VCS, `F46–F58` DC/FM/ICC2/Innovus/PT/ICV/SDF-GLS) are **scripted for the UIUC SAED32 VM and were NOT executed locally**; they are explicitly labeled in the Section 5 feature matrix.

---

## 1. Independent Audit Methodology

To prevent shared-assumption blind spots with the RTL developer testbench (`tb/top/`, `tb/common/`, `tb/golden/`), Milestone M7 built a **100% independent, strictly opaque-box verification suite** under `tests/e2e/`:

1. **Strict External Pin Boundary:** Every test in `tests/e2e/` interacts **exclusively** with the 60 top-level ports of `tpu_top` (`aclk`, `core_clk`, `aresetn`, `irq`, `s_axil_*`, `m_axi_*`). Zero internal hierarchical signals (`u_bus`, `u_core`, `u_in_fifo`, etc.) are read or forced anywhere in `tests/e2e/`. Even the 5-phase mid-flight asynchronous reset triggers in Tier 5 detect W-read, A-read, compute, C-write-burst, and DONE phases purely from external AXI4 pin observations.
2. **Independent Pure-Integer Reference Oracle (`tests/e2e/oracle.py`):** Derived directly from the equations in `docs/spec.md` (§4, §5, §6) with **zero imports from `tb/golden/` or `tb/common/`**. Uses arbitrary-precision Python `int` arithmetic for exact 32-bit two's-complement wrap-around, 64-bit exact multiplication, round-half-up arithmetic right shift, quantized ReLU floor, 4KB-safe burst plan prediction, START validation rules, and a direct 6-loop integer Conv2D + MaxPool + FC reference (no `im2col` inside the reference).
3. **Independent Opaque-Box BFMs & Passive Protocol Monitor (`tests/e2e/axi_bfm.py`):**
   - `OpaqueAxiLiteMaster`: cycle-accurate AXI4-Lite driver supporting arbitrary AW/W ordering skew (`aw_first`, `w_first`, `simultaneous`), arbitrary byte `WSTRB` (`0x0..0xF`), and deterministic/randomized `BREADY`/`RREADY` stalls.
   - `OpaqueAxi4SlaveMem`: sparse 32-bit byte-addressable DRAM model with per-channel asymmetric backpressure, **forced W-before-AW completion** (`defer_aw_until_wlast=True`), targeted `RRESP`/`BRESP` (`SLVERR`/`DECERR`) error injection, and immediate async `aresetn` abort handling.
   - `OpaqueAxi4Monitor`: independent passive pin-level checker auditing every AR/R/AW/W/B beat for 4KB non-crossing, 8-byte alignment, fixed AXI4 fields, `AxLEN < MAX_BURST`, non-zero `WSTRB`, exact `WLAST`/`RLAST` beat counts, payload stability under backpressure, 4-state X-free strobed writes, and exact `DMA_RD_BEATS`/`DMA_WR_BEATS` match against CSR readback.
4. **Live Concurrent SVA Enforcement + Log Auditing:** All Verilator builds compile with `--assert -Wall` and `rtl/filelist_sva.f`, running all **70 concurrent SVA assertions** (`axi_sva`: 26, `cdc_sva`: 24, `core_sva`: 14, `tpu_top_sva`: 6) live on every clock edge. In addition to Verilator exit codes and JUnit XML checks, `tests/e2e/test_e2e_runner.py` scans every simulator `.sim.log` file to enforce **strictly zero** `%Error` or SVA error lines.

### File Inventory (`tests/e2e/` & `mk/e2e.mk`)

| File | Role |
|---|---|
| `tests/e2e/oracle.py` | Independent spec-derived pure-integer GEMM/requant oracle, 4KB burst planner, START validator, and 3-layer direct 6-loop CNN reference |
| `tests/e2e/axi_bfm.py` | Independent opaque-box `OpaqueAxiLiteMaster`, `OpaqueAxi4Monitor`, and `OpaqueAxi4SlaveMem` (asymmetric stalls, W-before-AW deferral, fault injection) |
| `tests/e2e/harness.py` | `TpuOpaqueEnv` (picosecond dual-clock generator with odd periods & phase offsets, async reset recovery), poison/sentinel DRAM loader, job telemetry verifier |
| `tests/e2e/tier1_csr_contract.py` | Tier 1: Reset audit, HWCFG bitfields, unmapped holes `SLVERR`, full `WSTRB` + W1C matrix, AW/W skews, 31-case negative START matrix |
| `tests/e2e/tier2_math_requant.py` | Tier 2: Exhaustive boundary shapes, all `N%8` & `K%8` with poison/sentinels, extreme int8×int8 & int32 wrap, exact rounding ties, shifts/mults/ReLU floors |
| `tests/e2e/tier3_protocol_4kb_err.py` | Tier 3: Simultaneous 4KB-straddling all 4 buffers (`0x0FF8..0x3FF8`, `N=128`, high bit-31 `0x8000_0FF8..0xFFFF_EFF8`) + R/B error storm & recovery |
| `tests/e2e/tier4_clocks_workload.py` | Tier 4: 4 extreme non-integer clock ratios, Ping-Pong A/B & `CG_DISABLE` equivalence, 30-job randomized sweep (D10 + E23), independent 3-layer CNN |
| `tests/e2e/tier5_adversarial.py` | Tier 5: Asymmetric extreme backpressure forcing 100% W-before-AW + AXI-Lite storm, reverse stalls @ `317/100 MHz`, 5-phase mid-flight async `aresetn` |
| `tests/e2e/test_e2e_runner.py` | Pytest orchestrator executing all 4 build/simulator configurations with build caching and log SVA auditing |
| `mk/e2e.mk` | Registers `test-e2e-suite` in `E2E_TARGETS` and `clean-e2e` in `CLEAN_TARGETS` |

---

## 2. Executed Verification Matrix & Timing Summary

Command executed verbatim:
```bash
source /home/antigravity/axi-int8-systolic-accel/scripts/env.sh
make -C /home/antigravity/axi-int8-systolic-accel test-e2e
```
Observed exit code: **`0`** — **`16 passed in 176.43s (0:02:56)`** (including fresh Verilator builds for `cdc_jitter` & `icg_enable` + Icarus compilation + 48 cocotb E2E executions + 1 oracle unit self-check).

| Pytest Target | Simulator & Build Defines | Live SVA | Cocotb Tests | Simulated Time (ns) | Sim Wall Time (s) | SVA Errors | Status |
|---|---|---|---|---:|---:|---:|---|
| `test_e2e_oracle_self_check` | Python 3.12 (no RTL) | N/A | 1 unit | — | < 0.1 | — | **PASS** |
| `test_e2e_verilator_default_tier1_csr_contract` | Verilator 5.055 (`--assert -Wall`, latch ICG) | 70 | 5 / 5 | 32,640.00 | 1.30 | 0 | **PASS** |
| `test_e2e_verilator_default_tier2_math_requant` | Verilator 5.055 (`--assert -Wall`, latch ICG) | 70 | 4 / 4 | 217,710.00 | 9.51 | 0 | **PASS** |
| `test_e2e_verilator_default_tier3_protocol_4kb_err` | Verilator 5.055 (`--assert -Wall`, latch ICG) | 70 | 2 / 2 | 42,510.00 | 1.69 | 0 | **PASS** |
| `test_e2e_verilator_default_tier4_clocks_workload` | Verilator 5.055 (`--assert -Wall`, latch ICG) | 70 | 7 / 7 | 416,648.59 | 19.25 | 0 | **PASS** |
| `test_e2e_verilator_default_tier5_adversarial` | Verilator 5.055 (`--assert -Wall`, latch ICG) | 70 | 3 / 3 | 94,801.68 | 4.79 | 0 | **PASS** |
| `test_e2e_verilator_cdc_jitter_tier3_4kb_err` | Verilator 5.055 (`--assert -Wall -DCDC_JITTER=1`) | 70 | 2 / 2 | 42,530.00 | 1.72 | 0 | **PASS** |
| `test_e2e_verilator_cdc_jitter_tier4_clocks_and_workload` | Verilator 5.055 (`--assert -Wall -DCDC_JITTER=1`) | 70 | 6 / 6 | 385,436.45 | 19.69 | 0 | **PASS** |
| `test_e2e_verilator_cdc_jitter_tier5_adversarial` | Verilator 5.055 (`--assert -Wall -DCDC_JITTER=1`) | 70 | 3 / 3 | 94,884.83 | 4.93 | 0 | **PASS** |
| `test_e2e_verilator_icg_enable_tier2_math_requant` | Verilator 5.055 (`--assert -Wall -DICG_AS_ENABLE=1`) | 70 | 4 / 4 | 217,710.00 | 8.76 | 0 | **PASS** |
| `test_e2e_verilator_icg_enable_tier4_cg_and_cnn` | Verilator 5.055 (`--assert -Wall -DICG_AS_ENABLE=1`) | 70 | 3 / 3 | 100,885.00 | 5.16 | 0 | **PASS** |
| `test_e2e_icarus_4state_tier1_csr` | Icarus Verilog 14 (`-g2012`, 4-state X-safety) | N/A | 2 / 2 | 21,750.00 | 1.29 | — | **PASS** |
| `test_e2e_icarus_4state_tier2_math` | Icarus Verilog 14 (`-g2012`, 4-state X-safety) | N/A | 2 / 2 | 108,250.00 | 9.93 | — | **PASS** |
| `test_e2e_icarus_4state_tier3_4kb_err` | Icarus Verilog 14 (`-g2012`, 4-state X-safety) | N/A | 2 / 2 | 42,510.00 | 3.84 | — | **PASS** |
| `test_e2e_icarus_4state_tier4_clocks_and_cnn` | Icarus Verilog 14 (`-g2012`, 4-state X-safety) | N/A | 2 / 2 | 65,848.58 | 6.70 | — | **PASS** |
| `test_e2e_icarus_4state_tier5_reset_recovery` | Icarus Verilog 14 (`-g2012`, 4-state X-safety) | N/A | 1 / 1 | 56,630.00 | 4.74 | — | **PASS** |
| **Total** | **4 simulator/define builds** | **70** | **48 E2E + 1 unit** | **1,940,745.13 ns** | **103.27 s sim / 176.43 s total** | **0** | **16/16 PASS** |

---

## 3. Tier-by-Tier Audit Findings & Observed Telemetry

### Tier 1 — Contract & CSR Opaque-Box Compliance (`tier1_csr_contract.py`)
- **Reset Audit (`0x000`..`0x07C`):** All 28 mapped CSRs match `docs/spec.md` §4 verbatim (`ID == 0x5450_0100`, `HWCFG == 0x5999_1008` with decoded fields `ARRAY_DIM=8, ACC_ROWS=16, log2(ACT)=9, log2(WGT)=9, log2(OUT)=9, log2(FIFO)=5`, `CFG == 0x0000_0002`, `irq == 0`). All 10 RO registers ignore `0xFFFF_FFFF` writes with `BRESP=OKAY`; all sub-word RW registers mask reserved upper bits to 0 (including `RQ_MULT[31]`).
- **Unmapped Holes & Out-of-Range:** All 4 internal holes (`0x01C, 0x02C, 0x04C, 0x05C`), non-word-aligned aliases (`0x01D, 0x02E, 0x04F, 0x05D, 0xFFF`), and upper addresses (`0x080..0xFFC`) returned `RRESP=SLVERR` + `RDATA=0` on read and `BRESP=SLVERR` on write with zero side effects on canary-seeded adjacent registers.
- **Byte-Granularity `WSTRB` & W1C:** All 10 strobe patterns (`0x1, 0x2, 0x4, 0x8, 0x3, 0xC, 0x5, 0xA, 0x0, 0xF`) verified on `SCRATCH`, `A_ADDR`, `W_ADDR`, `C_ADDR`, `DIM_M`, `RQ_MULT`. `CTRL.START` with `WSTRB=0xE` (byte 0 masked) correctly suppressed start; `IRQ_STATUS` W1C ignored all writes with `WSTRB[0]==0` and cleared only targeted bits when `WSTRB[0]==1`.
- **AXI4-Lite Ordering & Stalls:** Deterministic 1..5 cycle AW-before-W, 1..5 cycle W-before-AW, simultaneous AW+W, and 40 randomized skewed/strobed/SLVERR transactions with `BREADY`/`RREADY` stalls (0..6 cycles) passed with 0 SVA errors.
- **Negative START Matrix (31 illegal configurations):** Covered `M=0`, `N=0`, `K=0`, Act overflow (`K=257, 264`), Out overflow (`N=129, 136`), Wgt+Bias overflow (`K=256,N=16`, `K=256,N=128`, `K=64,N=64`, `K=57,N=64`, `K=128,N=32`, `K=32,N=128` where bias alone pushes over 512 words), unaligned addresses (`+1,+2,+4,+6,+7`), unaligned strides (`10,12,14`), undersized/zero strides, and 16-bit wraparound trap (`65535×65535×65535`). Every single case asserted `ERR_CODE=1`, `IRQ_STATUS.ERR=1`, `BUSY=0`, and **strictly zero** `m_axi_arvalid`/`m_axi_awvalid` pulses, followed by clean recovery on a valid job.

### Tier 2 — Mathematical & Requantization Exhaustive Boundary Audit (`tier2_math_requant.py`)
- **Boundary Shapes & Poison Sentinels:** `1×1×1` (tight & strided), `1×128×8`, `17×1×1`, `1×1×256`, `33×17×19`, `32×8×256` (exact 512-word Act SRAM capacity), and `16×128×24` (exact 256-word Out half + 448-word Wgt) all matched `oracle.gemm_oracle` 100% bit-for-bit with **zero corrupted sentinel bytes** in DRAM.
- **Complete `N%8` (`N=1..16`) and `K%8` (`K=8..15`) Sweeps:** Verified every single-tile and multi-tile tail `WSTRB` mask (`0x01, 0x03, 0x07, 0x0F, 0x1F, 0x3F, 0x7F, 0xFF`) directly at `m_axi_wstrb` pins and confirmed non-zero poison bytes in A/W padding were zero-masked while C unstrobed tail bytes and stride gaps remained 100% untouched.
- **Extreme INT8 MAC & INT32 Wrap-Around:** Verified `-128 × -128 = +16384`, `-128 × 127 = -16256`, `127 × 127 = +16129` across `K=256` (up to `+4,194,304`), and explicit 32-bit two's-complement wrap-around using `bias = +2^31-1` and `bias = -2^31` across `sh ∈ {0, 25, 56, 62, 63}`.
- **Requantization Ties & ReLU Floors:** Directly confirmed exact half-way round-half-up toward `+∞` (`-2.5 → -2`, `-1.5 → -1`, `-0.5 → 0`, `+0.5 → +1`, `+1.5 → +2`, `+2.5 → +3`) at both `sh=1, mult=1` and `sh=31, mult=2^30` (plus `±1` ULP neighbors `2^30±1`), overflow-free `acc=-2^31, mult=2^31-1, sh=62/63`, `mult=0` clamp to `zp`, and ReLU floor enforcement across `zp ∈ {-128, -50, 0, +10, +126, +127}`.

### Tier 3 — Protocol, 4KB Boundary & Error-Injection Stress (`tier3_protocol_4kb_err.py`)
- **Simultaneous 4KB Straddling Across All 4 Buffers:** Verified exact burst-by-burst `(addr, beats)` match against `oracle.expected_burst_plan` for:
  1. `A=0x0FF8 (stride 264), W=0x1FF0 (stride 16), BIAS=0x2FF8, C=0x3FF8 (stride 16)` on `4×8×256` (multi-burst `MAX_BURST=16` + 4KB splits).
  2. `A=0x0FF8, W=0x1FF0, BIAS=0x2FF8, C=0x3FF8` on `3×15×33` (tail `WSTRB=0x7F` straddling `0x4000`).
  3. All-four 4KB-straddling multi-burst `4×128×24` (`64` bias words across 5 bursts: `1 + 16 + 16 + 16 + 15`).
  4. High bit-31-set unsigned addresses `A=0x8000_0FF8, W=0xC000_1FF0, BIAS=0xE000_2FF8, C=0xFFFF_EFF8` on `5×17×25` (confirming strictly unsigned 32-bit address arithmetic across 4KB boundaries).
- **AXI Error Storm & Clean Recovery:**
  - `RRESP=SLVERR` on W row 3 + second `DECERR` on A row 1 → job completed cleanly with full beat counts, `ERR_CODE=2`, `ERR_RESP=2`, `ERR_ADDR = W_row_3`, `IRQ_STATUS = ERR | DONE`.
  - `BRESP=DECERR` on C row 2 + second `SLVERR` on C row 4 → job completed cleanly, `ERR_CODE=3`, `ERR_RESP=3`, `ERR_ADDR = C_row_2`.
  - Combined early `RRESP=DECERR` + late `BRESP=SLVERR` → earlier R error stayed latched.
  - **Simultaneous Final-Burst Edge Case:** `BRESP=SLVERR` injected on the **exact final C row burst** → latched `ERR_CODE=3, ERR_RESP=2, ERR_ADDR=final_C_row` on the exact same completion cycle as `STATUS.DONE=1` and `IRQ_STATUS.DONE=1`.
  - **Clean Recovery (No Reset):** Subsequent `10×19×13` job cleared `STATUS.ERR`, `ERR_CODE`, `ERR_RESP`, AND `ERR_ADDR` to `0` on accepted `START` and produced bit-exact output `C`.

### Tier 4 — Multi-Clock, Jitter, Ping-Pong & Multi-Layer Workload (`tier4_clocks_workload.py`)
- **4 Extreme Non-Integer Clock Ratios** (all passed under Verilator default AND `-DCDC_JITTER=1`, with `317/100 MHz` also verified on 4-state Icarus and `50/389 MHz` on `-DICG_AS_ENABLE=1`):
  - `100 MHz / 333 MHz` (`10,000 ps / 3,003 ps`, phase `771 ps`) — 3.33× faster core
  - `50 MHz / 389 MHz` (`20,000 ps / 2,571 ps`, phase `1,133 ps`) — 7.78× faster core (prime-ish ratio)
  - `317 MHz / 100 MHz` (`3,155 ps / 10,000 ps`, phase `2,417 ps`) — 3.17× faster bus than core
  - `200 MHz / 150 MHz` (`5,000 ps / 6,667 ps`, phase `1,891 ps`) — 4:3 ratio with phase offset
- **Controlled Ping-Pong A/B (`64×16×64 @ 200/400 MHz`, `r_lat=4, b_lat=2`) & `CG_DISABLE` Equivalence:**
  - `PINGPONG_EN=0`: `5,067` core cycles, `2,336` stall cycles, `20.21%` MAC utilization.
  - `PINGPONG_EN=1`: `4,077` core cycles, `1,346` stall cycles (**-42.4%** stalls), `25.12%` MAC utilization (**`1.243×`** speedup), 100% bit-identical `C`.
  - `CG_DISABLE=0` vs `CG_DISABLE=1` on `19×13×25`: 100% bit-identical `C` and exact `0`-cycle difference across `PERF_CYCLES`, `PERF_ACTIVE`, `PERF_STALL`; identical cycle counts between latch ICG and `-DICG_AS_ENABLE=1`.
- **30-Job Back-to-Back Randomized Sweep (Zero Reset):** 30/30 bit-exact jobs with random shapes, strides, 4KB-straddling bases, `RELU_EN`, `PINGPONG_EN`, `CG_DISABLE`, `RQ_*`, and AXI4 backpressure; **27/30 jobs** actively hammered mid-flight while `STATUS.BUSY==1` with illegal live CSR overwrites (`DIM_M=0`, unaligned addresses, flipped `CFG`) + double spurious `CTRL.START=1` — proving both **snapshot isolation (D10)** and **spurious START ignore (E23)** under both default and `-DCDC_JITTER=1`!
- **Independent 3-Layer Quantized CNN/MLP (`Conv1 3→10` → `Pool1` → `Conv2 10→13` → `Pool2` → `FC 117→9`):**
  - Lowered to `(144, 10, 27)`, `(36, 13, 90)`, `(1, 9, 117)` with awkward partial tails (`N%8 ∈ {1,2,5}`, `K%8 ∈ {2,3,5}`) and 4KB-straddling addresses.
  - 100% bit-exact match across every intermediate feature map (`conv1`, `pool1`, `conv2`, `pool2`, `logits = [32, -128, 65, 127, -128, -128, 127, 127, -105]`) vs the direct 6-loop integer convolution oracle across **all 4 builds**:
    - `verilator_default`, `verilator_icg_enable`, `icarus_4state`: exact cycle-for-cycle match `Conv1=4,895`, `Conv2=5,434`, `FC=3,112` core cycles.
    - `verilator_cdc_jitter`: `Conv1=4,902 (+7)`, `Conv2=5,440 (+6)`, `FC=3,122 (+10)` core cycles — directly demonstrating active CDC synchronizer delay jitter with bit-exact functional invariance.

### Tier 5 — Adversarial Hardening (`tier5_adversarial.py`)
- **Asymmetric Extreme Backpressure + Forced W-Before-AW:** With `ARREADY` stalled 15 cycles/request, `RVALID` throttled to 1 beat/8 cycles, `AWREADY` held low until 3 cycles **after** `WLAST` handshaked, `BVALID` delayed 20 cycles, and 210 concurrent skewed/stalled AXI4-Lite polls (`STATUS`, `DMA_RD_BEATS`, `DMA_WR_BEATS`, `SCRATCH`), `tpu_top` completed `20×19×25` bit-exact with **`21/21` (100%) W-before-AW burst completions**, `3` exact AR 4KB splits, `1` exact AW 4KB split, strictly monotonic beat counters, and **0 SVA errors** (both default and `-DCDC_JITTER=1`).
- **Reverse Asymmetric Stalls (`317 MHz aclk / 100 MHz core_clk`):** 12-cycle AR stalls + zero-gap R bursts + immediate AW + 9-cycle WREADY beat stalls + 18-cycle B latency completed `18×17×25` bit-exact with 0 SVA errors.
- **5-Phase Mid-Flight Asynchronous `aresetn` Assertion & Recovery:** Asserted `aresetn=0` off-edge during (1) W read (`+1.37 ns`), (2) A read (`+0.83 ns`), (3) systolic compute (`+1.91 ns`), (4) mid-burst C write with `m_axi_wvalid==1 && m_axi_wlast==0` (`+0.61 ns`), and (5) DONE handshake immediately after final B (`+1.43 ns`). Every single phase cleanly cleared all CSRs/IRQ/FIFOs and passed an immediate fresh `19×13×21` 4KB-straddling GEMM recovery across Verilator default, `-DCDC_JITTER=1`, AND 4-state Icarus 14 (0 X-leaks, 0 SVA errors).

---

## 4. Complete Edge-Case Coverage Matrix (`E1`–`E27`)

Every specification edge case from `explorer_survey_2` §4.14 is explicitly verified end-to-end through `tpu_top` external pins in `tests/e2e/`:

| ID | Edge Case | Independent Opaque-Box Testcase(s) (`tests/e2e/`) | Verified Builds | Verdict |
|---|---|---|---|---|
| **E1** | Minimal `M=N=K=1`, `WSTRB=0x01` | `tier2::test_t2_exhaustive_edge_shapes_and_sentinels`, `test_t2_all_n_mod_8_and_k_mod_8_remainders` | Verilator (def, `ICG_AS_ENABLE`), Icarus 4-state | **PASS** |
| **E2** | Multi-tile partial `M/N/K` (`17×1×1`, `33×17×19`, `N=9..16`, `K=9..15`) | `tier2::test_t2_exhaustive_edge_shapes_and_sentinels`, `test_t2_all_n_mod_8_and_k_mod_8_remainders` | Verilator (def, `ICG_AS_ENABLE`), Icarus 4-state | **PASS** |
| **E3** | SRAM limits: `K=256,N=128` fail; `K=256,N=8` & `K=24,N=128` pass | `tier1::test_t1_start_config_validation_negative_matrix`; `tier2::test_t2_exhaustive_edge_shapes_and_sentinels` | Verilator (def, `ICG_AS_ENABLE`), Icarus 4-state | **PASS** |
| **E4** | Config validation failures (`M=0`, unaligned addrs/strides, small strides) → `ERR_CODE=1`, 0 AXI | `tier1::test_t1_start_config_validation_negative_matrix` (31 illegal configs) | Verilator default, Icarus 4-state | **PASS** |
| **E5** | 4KB split (`0x0FF8`, `0x1FF0`, `0x2FF8`, `0x3FF8`, `0xFFFF_EFF8`) | `tier3::test_t3_pathological_4kb_all_four_buffers` (exact burst-plan match) | Verilator (def, `CDC_JITTER`), Icarus 4-state | **PASS** |
| **E6** | `MAX_BURST=16` multi-burst rows (`K=256` 32w, `N=128` 64w bias) | `tier3::test_t3_pathological_4kb_all_four_buffers` | Verilator (def, `CDC_JITTER`), Icarus 4-state | **PASS** |
| **E7** | Random & extreme asymmetric READY/VALID stalls on all channels | `tier4::test_t4_*`; `tier5::test_t5_asymmetric_extreme_backpressure_w_before_aw`, `test_t5_reverse_asymmetric_backpressure_fast_bus` | Verilator (def, `CDC_JITTER`) | **PASS** |
| **E8** | `RRESP=SLVERR` on W read → complete, `ERR_CODE=2`, `ERR_ADDR`, IRQ | `tier3::test_t3_axi_error_storm_and_clean_recovery` (Subtests A & C) | Verilator (def, `CDC_JITTER`), Icarus 4-state | **PASS** |
| **E9** | `BRESP=DECERR` (& final-burst `SLVERR`) → complete, `ERR_CODE=3`, `ERR_RESP=3` | `tier3::test_t3_axi_error_storm_and_clean_recovery` (Subtests B, C2, D) | Verilator (def, `CDC_JITTER`), Icarus 4-state | **PASS** |
| **E10** | Requant `sh=0` (no rounding, direct saturation) | `tier2::test_t2_requant_rounding_ties_shifts_mults_relu`, `test_t2_extreme_int8_mac_and_int32_wraparound` | Verilator (def, `ICG_AS_ENABLE`), Icarus 4-state | **PASS** |
| **E11** | Requant `sh=63, mult=2^31-1, acc=-2^31` (overflow-free 64-bit) | `tier2::test_t2_requant_rounding_ties_shifts_mults_relu`, `test_t2_extreme_int8_mac_and_int32_wraparound` | Verilator (def, `ICG_AS_ENABLE`), Icarus 4-state | **PASS** |
| **E12** | Requant `mult=0` → clamp to `zp` | `tier2::test_t2_requant_rounding_ties_shifts_mults_relu` (`zp ∈ {-128,-42,0,42,127}`) | Verilator (def, `ICG_AS_ENABLE`), Icarus 4-state | **PASS** |
| **E13** | Quantized ReLU floor `zp=-128` vs `+10` vs `+127` | `tier2::test_t2_requant_rounding_ties_shifts_mults_relu` | Verilator (def, `ICG_AS_ENABLE`), Icarus 4-state | **PASS** |
| **E14** | INT8 saturation `+127 / -128` on large/wrapped `acc` | `tier2::test_t2_extreme_int8_mac_and_int32_wraparound`, `test_t2_requant_rounding_ties_shifts_mults_relu` | Verilator (def, `ICG_AS_ENABLE`), Icarus 4-state | **PASS** |
| **E15** | Round-half-up ties (`-2.5→-2`, `-1.5→-1`, `-0.5→0`, `+0.5→+1`, `+2.5→+3`) | `tier2::test_t2_requant_rounding_ties_shifts_mults_relu` (`sh=1` & `sh=31`) | Verilator (def, `ICG_AS_ENABLE`), Icarus 4-state | **PASS** |
| **E16** | Non-integer dual clocks (core faster & bus faster) | `tier4::test_t4_clock_ratio_{100_333,50_389,317_100,200_150}_mhz` | Verilator (def, `CDC_JITTER`, `ICG_AS_ENABLE`), Icarus | **PASS** |
| **E17** | `PINGPONG_EN=0` vs `1` bit-exact + higher MAC util | `tier4::test_t4_pingpong_ab_and_cg_equivalence` (`20.21% → 25.12%`, `1.243×`) | Verilator (def, `ICG_AS_ENABLE`) | **PASS** |
| **E18** | `CG_DISABLE=0` vs `1` bit-exact & cycle-exact | `tier4::test_t4_pingpong_ab_and_cg_equivalence` (`0` cycle delta) | Verilator (def, `ICG_AS_ENABLE`) | **PASS** |
| **E19** | Unmapped CSR read/write → `SLVERR`, `RDATA=0`, no side-effect | `tier1::test_t1_reset_state_and_ro_mask_audit`, `test_t1_unmapped_holes_slverr` | Verilator default, Icarus 4-state | **PASS** |
| **E20** | Partial `WSTRB` (`0x1..0xF`) on CSR & RW1C `IRQ_STATUS` | `tier1::test_t1_wstrb_byte_granularity_and_irq_w1c` | Verilator default | **PASS** |
| **E21** | AXI4-Lite AW-before-W (1..5 cyc), W-before-AW (1..5 cyc), simultaneous | `tier1::test_t1_axil_aw_w_ordering_and_stalls` | Verilator default | **PASS** |
| **E22** | `IRQ_EN` masking (`irq=0` when masked, rises on unmask, drops on W1C) | `tier1::test_t1_wstrb_byte_granularity_and_irq_w1c` | Verilator default | **PASS** |
| **E23** | Spurious `START` while `BUSY==1` silently ignored | `tier4::test_t4_30_randomized_jobs_snapshot_and_spurious_start` (27/30 jobs) | Verilator (def, `CDC_JITTER`) | **PASS** |
| **E24** | Back-to-back jobs with different shapes, zero reset | `tier4::test_t4_30_randomized_jobs_snapshot_and_spurious_start` (30 jobs), `test_t4_independent_multilayer_cnn_pipeline` | Verilator (def, `CDC_JITTER`, `ICG_AS_ENABLE`), Icarus | **PASS** |
| **E25** | Async FIFO producer/consumer rate mismatch (7.78× core & 3.17× bus) | `tier4::test_t4_clock_ratio_{50_389,317_100}_mhz`, `tier5::*` + `async_fifo_sva` | Verilator (def, `CDC_JITTER`), Icarus | **PASS** |
| **E26** | Gray pointer single-bit transition (`$countones <= 1`) | Live `async_fifo_sva` across all 39 Verilator E2E runs (`0` failures) | Verilator (def, `CDC_JITTER`, `ICG_AS_ENABLE`) | **PASS** |
| **E27** | Mid-flight async `aresetn` recovery (all 5 execution phases) | `tier5::test_t5_midflight_async_reset_five_phases` | Verilator (def, `CDC_JITTER`), Icarus 4-state | **PASS** |

---

## 5. Complete Feature Inventory Coverage Matrix (`F1`–`F68`)

| Feature(s) | Description | M7 Opaque-Box E2E Coverage | Other Local Verification (M1–M6) | UIUC VM Status |
|---|---|---|---|---|
| **F1, F15–F18, F38, F44** | Dual async clocks, `rst_sync`, `cdc_req_ack`, Gray `async_fifo` IN/OUT, non-integer ratios, `CDC_JITTER` | **PASS** — Tier 4 (4 ratios incl. `50/389`, `317/100`), Tier 5 (5-phase async reset), all under `-DCDC_JITTER=1` | M2 SBY formal proofs + 23 unit tests | Executed locally |
| **F2–F8, F62–F64** | AXI4-Lite CSR map, IRQ, shapes, addrs/strides, requant CSRs, perf counters, ID/HWCFG, back-to-back, validation, `SCRATCH` | **PASS** — Tier 1 (all 5 tests), Tier 3, Tier 4 (30-job sweep D10+E23) | M3 SBY CSR formal proof + 12 unit tests | Executed locally |
| **F9–F14, F39** | AXI4 master DMA read/write INCR bursts, 4KB split, tail `WSTRB`, backpressure, `SLVERR`/`DECERR` continue-and-flag, credit gating | **PASS** — Tier 2 (all `N%8` tail masks), Tier 3 (all-4 4KB + error storm + final-burst B err), Tier 5 (100% W-before-AW + extreme stalls) | M3 SBY DMA 4KB proof + 12 unit tests | Executed locally |
| **F19–F33, F68** | `tpu_ctrl`, Act ping-pong + A/B util, Wgt/Out SRAMs (`sram_sp` + stub), 8×8 WS array/PE/skew/deskew, K/N/M tiling, zero-mask, PPU, 19 ICGs + `CG_DISABLE`, params | **PASS** — Tier 2 (all shapes, extremes, wraps, ties, ReLU), Tier 4 (Ping-Pong `1.243×` A/B, `CG_DISABLE`, `-DICG_AS_ENABLE=1`), Icarus 4-state | M1 9 unit tests, M4 12 top tests + `tb_tpu_gls` | Executed locally |
| **F34–F37** | Golden model, integer cross-check, Tiny-CNN E2E, Verilator+cocotb TB | **PASS** — Independent pure-integer oracle (`oracle.py`) + independent 3-layer direct-6-loop CNN (Conv1+Conv2+FC) bit-exact on all 4 builds | M4 NumPy golden + M4 Tiny-CNN demo | Executed locally |
| **F40–F43** | Concurrent SVA: AXI4/AXI-Lite (26), FIFO (16), Gray 1-bit, CDC req/ack (5), `rst_sync` (3), Core (14), Top (6) = **70 asserts** | **PASS** — All 70 SVA active (`--assert -Wall`) across 39 Verilator E2E runs (`0` violations) | M1–M4 unit/top SVA + SBY formal | Executed locally |
| **F45** | Vendor SAED32 SRAM behavioral model (`saed32sram.v`) hook | Stub verified in 4-state Icarus across Tiers 1–5 | M4 `make sim-vendor-sram` hook validated locally | **Scripted for UIUC VM** |
| **F46–F58** | Commercial SAED32 SDC (D11), DC synth/ICG/multi-Vt, Formality LEC, ICC2/Innovus PnR, Exp 1–3, VCS SDF GLS, ICV/Calibre DRC/LVS, KLayout | N/A (physical/commercial flow) | M5 79/79 Tcl/Bash/QoR offline lint tests PASS | **Scripted for UIUC VM (not executed here)** |
| **F59, F60, F65–F67** | Day-0 check script, repo layout, lint clean & Yosys synth sanity, OpenROAD shadow PD flow, documentation | `make test-e2e` registered via `mk/e2e.mk`; `docs/e2e_audit.md` delivered | M4 lint/Yosys (`0` latches, `16,744` FFs, `8` SRAMs, `19` ICGs), M5 Day-0 dry-run, M6 OpenROAD shadow flow | Executed locally (Day-0 real run on UIUC VM) |
| **F61** | Phase 3 Host CPU (Ibex/PicoRV32 + C driver) | **OUT OF SCOPE (Decision D9)** | Documented as future work in `docs/spec.md` §7 | Out of scope |

---

## 6. Conclusions & Audit Sign-Off

1. **RTL Quality:** Across **1.94 ms** of adversarial dual-clock opaque-box simulation (**48 cocotb E2E executions** spanning Verilator behavioral latch ICG, `-DCDC_JITTER=1`, `-DICG_AS_ENABLE=1`, and 4-state Icarus 14 with uninitialized SRAMs) with all **70 concurrent SVA assertions active**, `tpu_top` exhibited **zero functional defects**, **zero protocol violations**, **zero CDC/RDC failures**, **zero 4-state X-propagation bugs**, and **zero DRAM sentinel corruptions**.
2. **Independent Oracle Agreement:** Every GEMM corner case, int32 wrap-around case, half-way rounding tie, ReLU floor, 4KB burst split, and 3-layer quantized CNN inference matched the completely independent pure-Python integer oracle (`tests/e2e/oracle.py`) bit-for-bit.
3. **Reproducibility:** Run the entire Milestone M7 independent audit suite via:
   ```bash
   source scripts/env.sh
   make test-e2e
   ```
