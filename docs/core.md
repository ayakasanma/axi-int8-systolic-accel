# Milestone M1: Compute Core (`tpu_core`)

This document describes the microarchitecture, timing model, SRAM organization, clock-gating (ICG) strategy, and verification results for the `core_clk`-domain compute engine (`tpu_core`).

---

## 1. Module Hierarchy & Interface Contract

### Top-Level Port Summary (`rtl/core/tpu_core.sv`)

`tpu_core #(parameter int ACC_ROWS = 16, parameter int BUF_DEPTH = 512)` resides exclusively in the `core_clk` domain with active-low async-assert reset `core_rst_n`:

| Interface | Signals | Semantics |
|---|---|---|
| Config snapshot | `cfg_valid`, `cfg_data[95:0]` | Accepted in `S_IDLE` (ignored while `core_busy=1`). Bit map: `[15:0]` `dim_m`, `[31:16]` `dim_n`, `[47:32]` `dim_k`, `[78:48]` `rq_mult` (31b unsigned), `[84:79]` `rq_shift` (0..63), `[92:85]` `rq_zp` (signed int8), `[93]` `relu_en`, `[94]` `pingpong_en`, `[95]` `cg_disable`. |
| Done / perf | `done_valid`, `done_ready`, `done_data[95:0]` | Asserted **only after** the final C word is accepted (`out_valid && out_ready`); held stable with `done_data` until `done_ready=1`. Bit map: `[31:0]` `perf_cycles`, `[63:32]` `perf_active`, `[95:64]` `perf_stall`. |
| IN FIFO (FWFT) | `in_data[63:0]`, `in_valid`, `in_ready` | Deterministic order: `K*NT` weight words → `ceil(N/2)` bias words → per M-block `rows*KT` activation words. Popped when `in_valid && in_ready`. |
| OUT FIFO | `out_data[63:0]`, `out_valid`, `out_ready` | Deterministic order: per M-block, `r = 0..rows-1`, `nt = 0..NT-1`. Tail bytes `nt*8 + c >= N` are driven strictly `8'h00`. |
| Status | `core_busy` | High from accepting `cfg_valid` until `done_valid && done_ready` completes. |

### Module Hierarchy

```
tpu_core
├── u_act0, u_act1, u_wgt, u_out   (sram_sp #(.DEPTH(512), .WIDTH(64)))
│   └── gen_512x64.{u_sram_lo, u_sram_hi}  (2x SRAM1RW512x32 per buffer = 8 macros)
├── u_buf_fill                     (buf_fill: IN stream -> Wgt/Act0/Act1, k>=K zero-mask)
├── u_ctrl                         (tpu_ctrl: tile loop nest FSM, bias/wgt loader, perf)
├── u_array                        (systolic_array: 8x8 WS PEs + skew_buf + deskew_buf + 17 ICGs)
│   ├── u_skew_buf                 (skew_buf: 28 int8 regs)
│   ├── gen_pe_row[0..7].gen_pe_col[0..7].u_pe  (64x pe)
│   └── u_deskew_buf               (deskew_buf: 28 x 20b regs, per-column ICG)
├── u_acc                          (acc_buf: 16x8xint32 accumulator + bias folding + 1 ICG)
├── u_ppu                          (ppu: 8-lane 4-stage requant/ReLU/clamp/mask + 1 ICG)
└── u_out_drain                    (out_drain: arbitrated u_out read + 4-entry skid FIFO)
```

---

## 2. On-Chip SRAM Layout & Double Buffering

Each logical 64-bit buffer (`sram_sp`) maps to 2× SAED32 `SRAM1RW512x32` side-by-side (`u_sram_lo` for `[31:0]`, `u_sram_hi` for `[63:32]`, `CE=clk`, `CSB=~cs`, `WEB=~we`, `OEB=1'b0`, 1-cycle synchronous read). Switching to `BUF_DEPTH=256` automatically selects `SRAM1RW256x32` via `generate if`.

| Instance | Depth × Width | Addressing | Capacity Constraint (`ACC_ROWS=16, BUF_DEPTH=512`) | Arbitration |
|---|---|---|---|---|
| `u_wgt` | 512 × 64b | Weights `addr = k*NT + nt` (`k < K`); Bias `addr = KT*8*NT + j` (`j < ceil(N/2)`) | `KT*8*NT + ceil(N/2) <= 512` | Mutually exclusive via `wgt_ready` (`buf_fill` writes, then `tpu_ctrl` reads) |
| `u_act0` | 512 × 64b | `addr = r*KT + kt` (`r < rows`, `kt < KT`); bytes `k >= K` zero-masked on fill | `ACC_ROWS * KT <= 512` (`K <= 256`) | Mutually exclusive via `act_full[0]` |
| `u_act1` | 512 × 64b | Same as `u_act0` (second ping-pong bank; untouched when `pingpong_en=0`) | `ACC_ROWS * KT <= 512` (`K <= 256`) | Mutually exclusive via `act_full[1]` |
| `u_out` | 512 × 64b | Two 256-word halves: `addr = h*256 + r*NT + nt` | `ACC_ROWS * NT <= 256` (`N <= 128`) | Single-port arbiter: PPU write priority; `out_drain` reads on non-PPU cycles into 4-entry skid FIFO |

- **Act ping-pong (`PINGPONG_EN`)**: When `pingpong_en=1`, `buf_fill` fills `Act[1-pp]` concurrently while `tpu_ctrl` computes on `Act[pp]`. When `pingpong_en=0`, `pf` and `pp` stay pinned to `0` (`u_act0` only, serialized baseline), providing a controlled A/B knob to measure DMA-hiding MAC utilization improvement.
- **Out ping-pong halves**: PPU scatters column-tile results into half `h` (`addr = h*256 + r*NT + nt`) while `out_drain` sequentially reads half `1-h` (`offset = 0 .. rows*NT-1`), naturally transposing `(nt outer, r inner)` compute order into row-major `(r outer, nt inner)` OUT FIFO order. The 4-entry skid FIFO reserves slots using `skid_cnt + rd_inflight < 4`, achieving 1 word/cycle peak throughput with **zero combinational path** from `out_ready` to SRAM control pins.

---

## 3. Systolic Dataflow & Cycle-Accurate Timing

For each M-block `mb` (`rows = min(ACC_ROWS, rem_m)`), `tpu_ctrl` walks `nt = 0..NT-1` outer and `kt = 0..KT-1` inner:

```
Cycle:   s   s+1  s+2  ...  s+8  ...  s+15  s+16  s+17  s+18  s+19  s+20  s+21  s+22
Act Rd: [m0] [m1] ...
a_vec:       [m0] [m1] ...                              (1-cycle SRAM read latency)
Skew/PE:     |-- 15-cycle wavefront (skew r, 8 PEs, deskew 7-c) --|
p_out:                                      [m0]  [m1] ...        (arr_out_valid @ s+m+16)
acc_buf:                                          [m0]  [m1] ...  (1-cycle reg on last kt)
PPU S1..4:                                        [S1]  [S2]  [S3]  [S4]
u_out WR:                                                                 [m0]  (ppu_out_valid @ s+m+21)
```

1. **`S_WLOAD`**:
   - At `kt == 0` (13 cycles): 4 bias reads from `u_wgt[KT*8*NT + nt*4 + 0..3]` (bounds-checked against `BIAS_WORDS` and `n_valid`) followed seamlessly by 8 weight-row reads from `u_wgt[(kt*8+r)*NT + nt]` (rows `k >= K` and lanes `c >= n_valid` masked to `0`).
   - At `kt > 0` (9 cycles): 8 weight-row reads only (`bias_q` only needed on `kt == 0`).
2. **`S_STREAM` + `S_ARR_DRAIN`**:
   - Issues 1 Act SRAM read per cycle for `m = 0..rows-1` (`act_rd_addr` starts at `kt`, steps by `+KT` with no multiplier).
   - `systolic_array` latency from `in_valid` to de-skewed `out_valid` is exactly `2*ARRAY_DIM - 1 = 15` cycles (`skew_buf` delays row `r` by `r` cycles, PE mesh accumulates vertically in 8 cycles, `deskew_buf` delays column `c` by `7 - c` cycles).
   - `PSUM_W = 20` signed bits handles worst-case `8 * (-128) * (-128) = +131,072` with 2 bits of signed headroom.
3. **`acc_buf` + `ppu` + `S_PPU_FLUSH`**:
   - `acc_buf` folds `bias_q[c]` at `kt == 0` and accumulates across `kt` in 32-bit two's-complement wrap-around arithmetic.
   - On `kt == KT - 1`, 8 lanes enter the stall-free 4-stage `ppu`:
     - **S1**: split signed `32b × 16b` (`49b`) and `32b × 15b` (`48b`) partial products.
     - **S2**: combine into exact signed 64-bit `prod` (`|prod| < 2^62`).
     - **S3**: round-half-up toward `+∞` and arithmetic right shift: `(sh == 0) ? prod : (prod + (64'sd1 <<< (sh-1))) >>> sh`. Even at the worst-case `acc = -2^31`, `mult = 2^31 - 1`, `sh = 63`, `prod + 2^62 = +2^31` never overflows signed 64-bit.
     - **S4**: add `sext64(rq_zp)`, clamp to `[relu_en ? rq_zp : -128, 127]`, and force lanes `c >= n_valid` to `8'h00`.

---

## 4. Integrated Clock Gating (ICG) Strategy

`rtl/core/icg_cell.sv` implements 19 explicit clock-gating cells across `tpu_core`:

| Instance Group | Count | Clock-Gate Enable (`en`) | Functional Guard under `CG_DISABLE=1` |
|---|---|---|---|
| `u_array/gen_wrow_icg[0..7].u_icg_wrow` | 8 | `(wl_en && wl_row == r) \|\| cg_disable` | PE `w_q` always checks functional `w_en` so stationary weights are never corrupted |
| `u_array/gen_col_icg[0..7].u_icg_col` | 8 | `(array_busy && c < n_valid) \|\| cg_disable` | Inactive columns `c >= n_valid` masked to `0` at array output and PPU output |
| `u_array/u_icg_skew` | 1 | `array_busy \|\| cg_disable` | Feedforward pipeline; fresh pass overwrites state before `out_valid` |
| `u_acc/u_icg_acc` | 1 | `(in_valid && !in_kt_last) \|\| cg_disable` | `acc_q` always checks functional `acc_we` |
| `u_ppu/u_icg_ppu` | 1 | `(in_valid \|\| s1..s3_valid) \|\| cg_disable` | Valid bits live on ungated `core_clk`; datapath is feedforward |

Compile-time modes in `icg_cell.sv`:
- **Default**: latch-based behavioral ICG (`always_latch if (!clk) en_lat = en | te; assign gclk = clk & en_lat;`).
- **`-DICG_AS_ENABLE`**: `assign gclk = clk;` with explicit register enables inside gated flops (race-free simulation fallback; bit-identical to default mode).
- **`-DSAED32_CELLS`**: instantiates SAED32 `CGLPPRX2_RVT (.CLK, .EN, .SE, .GCLK)` for commercial synthesis / GLS on the UIUC VM.

---

## 5. Verification & Synthesis Results

### Executed Here (Open-Source Toolchain)

All checks below were executed directly in this workspace using `scripts/env.sh` (Verilator 5.055, Icarus 14, slang 12.1, Yosys 0.72+slang, cocotb 2.1.0, NumPy 2.6.0):

1. **Lint (`make lint-core`) — PASS (0 errors, 0 warnings)**:
   - `verilator --lint-only -Wall --assert --top-module tpu_core` (default latch ICG, `-DICG_AS_ENABLE`, and `-GBUF_DEPTH=256`).
   - `slang --top tpu_core` (default, `-DICG_AS_ENABLE`, `-DSYNTHESIS`, and `-GBUF_DEPTH=256`).
2. **Unit Verification (`make test-core`) — 100% PASS**:
   - **Verilator 5.055** (`SIM=verilator`, with `--assert` activating all 14 concurrent SVA properties in `rtl/sva/core_sva.sv`):
     - `test_tpu_core_behavioral_icg`: **9/9 cocotb tests PASS** (0 SVA failures).
     - `test_tpu_core_icg_as_enable`: **9/9 cocotb tests PASS** (0 SVA failures).
   - **Icarus Verilog 14** (`SIM=icarus`, 4-state simulation with uninitialized `X` SRAM arrays proving X-safety):
     - `test_tpu_core_behavioral_icg`: **9/9 cocotb tests PASS** (exact same cycle counts as Verilator).
     - `test_tpu_core_icg_as_enable`: **9/9 cocotb tests PASS**.
   - **Test coverage**:
     - `E1` (`1×1×1` + poisoned pad bytes), `E2` (`17×9×9` partial M/N/K + random IN/OUT backpressure), `E3` (`32×8×256` full 512-word Act SRAM & `32×128×8` full 256-word Out halves).
     - `E10–E15` (all requant corner cases: `sh=0`, `sh=63` with `acc=-2^31, mult=2^31-1`, int32 bias+MAC wrap, `mult=0`, ReLU floor across `zp ∈ {-128,-10,0,+10,+127}`, saturation `+127/-128`, exact round-half-up `-2.5 → -2`, `-2.75 → -3`).
     - `E17` Ping-Pong A/B (`64×8×64`, 1-beat/3-cycle DMA-throttled IN stream):
       - `PINGPONG_EN=0`: `perf_cycles=3113`, `perf_active=512`, `perf_stall=1746`, MAC utilization = **16.45%**
       - `PINGPONG_EN=1`: `perf_cycles=2096`, `perf_active=512`, `perf_stall=729`, MAC utilization = **24.43%** (**1.485× speedup**, 100% bit-identical C)
     - `E18` (`CG_DISABLE=0` vs `1`): 100% bit-identical outputs and identical `(perf_cycles, perf_active, perf_stall)` across partial and full tiles.
     - 24 randomized valid shapes with random requant configs, poisoned padding, and random IN/OUT/done stalls; 4 back-to-back zero-idle-cycle jobs with spurious busy `cfg_valid` ignored; mid-job async reset recovery (`E27`).
3. **Open-Source Synthesis Sanity (Yosys 0.72 `read_slang` + `synth -top tpu_core -flatten`, blackboxing `SRAM1RW512x32` and `icg_cell`)**:
   - `check`: **0 problems**, **0 inferred latches** outside `icg_cell`.
   - Physical macro instances: **8 × `SRAM1RW512x32`**, **19 × `icg_cell`**.
   - Sequential elements: **10,586 async-reset flip-flops** (`5,823` `$_DFFE_PN*` + `4,763` `$_DFF_PN0_`).

### Scripted for UIUC VM (Not Executed Here)

The following steps require licensed SAED32 libraries and commercial EDA tools absent in this sandbox (handled in M5 `flow/`):
- Synthesis with Synopsys DC using `SAED32_CELLS` (`CGLPPRX2_RVT`) and `SRAM1RW512x32` `.db` models, ICG on/off power comparison, and multi-Vt optimization.
- Vendor `saed32sram.v` simulation and SDF back-annotated post-route GLS in VCS.
- PrimeTime STA/power and ICC2/Innovus 4-buffer macro floorplanning using `u_core/u_act0`, `u_core/u_act1`, `u_core/u_wgt`, `u_core/u_out`.
