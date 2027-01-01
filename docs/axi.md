# Milestone M3: AXI Bus Side (`tpu_bus_side`)

## 1. Overview & Hierarchy

`tpu_bus_side` implements the entire bus-clock (`aclk`) domain of the dual-clock INT8 8×8 weight-stationary systolic array accelerator. It has zero dependency on `tpu_pkg` and exposes the normative `tpu_top` bus, CDC, and async-FIFO contracts.

```text
s_axil_* ──► u_csr (axi4_lite_csr) ──► irq
                  │         ▲          cfg_valid / cfg_ready / cfg_data[95:0]  ──► u_cfg_cdc
             snapshot   status/err     done_valid / done_data[95:0]            ◄── u_done_cdc
                  ▼         │          core_busy_sync                          ◄── sync_2ff
m_axi_*  ◄── u_dma (axi4_dma)      ──► in_wdata[63:0], in_wvalid/wready/wfree  ──► u_in_fifo
                                   ◄── out_rdata[63:0], out_rvalid/rready/ravail ◄─ u_out_fifo
```

### RTL Modules
| File | Module | Instance Name | Responsibility |
|---|---|---|---|
| `rtl/axi/tpu_bus_side.sv` | `tpu_bus_side` | `u_bus` (in `tpu_top`) | Bus-domain wrapper integrating `u_csr` and `u_dma` |
| `rtl/axi/axi4_lite_csr.sv` | `axi4_lite_csr` | `u_csr` | AXI4-Lite slave CSR register file, START config validation, job snapshot/lifecycle controller, perf/beat counters, level-high IRQ |
| `rtl/axi/axi4_dma.sv` | `axi4_dma` | `u_dma` | AXI4 master DMA with decoupled read/write sequencers, 4KB-safe burst splitter, credit-gated AR/AW issue, tail `WSTRB`, continue-and-flag error reporting |
| `rtl/sva/axi_sva.sv` | `axi_sva` | `u_sva` (in TB/top) | Concurrent SVA checkers for AXI4-Lite slave and AXI4 master (`ifndef SYNTHESIS`, `ifndef __ICARUS__`) |

---

## 2. AXI4-Lite CSR Register Map (`axi4_lite_csr`)

4 KB window (`s_axil_a{w,r}addr[11:0]`, word-decoded on `[11:2]`, 32-bit data). Unmapped word offsets return `SLVERR` (`2'b10`) with `RDATA = 0` and writes ignored. Mapped RO writes return `OKAY` and are ignored; `CTRL` is WO/RAZ. Full per-byte `WSTRB` masking is honored on all writable registers and on `IRQ_STATUS` RW1C.

| Offset | Name | Access | Reset | Fields |
|---|---|---|---|---|
| `0x000` | `ID` | RO | `0x5450_0100` | ASCII `'T','P'`, v1.0 |
| `0x004` | `HWCFG` | RO | `0x5999_1008`* | `[7:0]` `ARRAY_DIM=8`, `[15:8]` `ACC_ROWS`, `[19:16]` `log2(BUF_DEPTH)`, `[23:20]` `log2(BUF_DEPTH)`, `[27:24]` `log2(BUF_DEPTH)`, `[31:28]` `log2(FIFO_DEPTH)` |
| `0x008` | `CTRL` | WO/RAZ | `0x0` | `[0]` `START` pulse (`wstrb[0]==1`; ignored while `BUSY=1`) |
| `0x00C` | `CFG` | RW | `0x2` | `[0]` `RELU_EN(0)`, `[1]` `PINGPONG_EN(1)`, `[2]` `CG_DISABLE(0)` |
| `0x010` | `STATUS` | RO | `0x0` | `[0]` `BUSY`, `[1]` `DONE`, `[2]` `ERR`, `[7:4]` `ERR_CODE` (`0`=none, `1`=CFG, `2`=RD_RESP, `3`=WR_RESP), `[9:8]` `ERR_RESP`, `[16]` `CORE_BUSY` (`core_busy_sync`) |
| `0x014` | `IRQ_EN` | RW | `0x0` | `[0]` `DONE_IE`, `[1]` `ERR_IE` |
| `0x018` | `IRQ_STATUS` | RW1C | `0x0` | `[0]` `DONE`, `[1]` `ERR` (hardware set wins over simultaneous software W1C) |
| `0x020` | `DIM_M` | RW | `0x0` | `[15:0]` M dimension |
| `0x024` | `DIM_N` | RW | `0x0` | `[15:0]` N dimension |
| `0x028` | `DIM_K` | RW | `0x0` | `[15:0]` K dimension |
| `0x030` | `A_ADDR` | RW | `0x0` | `[31:0]` Activation base address (8-byte aligned) |
| `0x034` | `A_STRIDE` | RW | `0x0` | `[31:0]` Activation row stride in bytes (8-byte aligned, `>= KT*8`) |
| `0x038` | `W_ADDR` | RW | `0x0` | `[31:0]` Weight base address (8-byte aligned) |
| `0x03C` | `W_STRIDE` | RW | `0x0` | `[31:0]` Weight row stride in bytes (8-byte aligned, `>= NT*8`) |
| `0x040` | `BIAS_ADDR` | RW | `0x0` | `[31:0]` Bias base address (8-byte aligned) |
| `0x044` | `C_ADDR` | RW | `0x0` | `[31:0]` Output base address (8-byte aligned) |
| `0x048` | `C_STRIDE` | RW | `0x0` | `[31:0]` Output row stride in bytes (8-byte aligned, `>= NT*8`) |
| `0x050` | `RQ_MULT` | RW | `0x0` | `[30:0]` Requant multiplier (bit 31 RAZ/WI) |
| `0x054` | `RQ_SHIFT` | RW | `0x0` | `[5:0]` Requant shift (`0..63`) |
| `0x058` | `RQ_ZP` | RW | `0x0` | `[7:0]` Requant int8 zero-point |
| `0x060` | `PERF_CYCLES` | RO | `0x0` | Core cycle count from `done_data[31:0]` |
| `0x064` | `PERF_ACTIVE` | RO | `0x0` | Core array-active cycles from `done_data[63:32]` |
| `0x068` | `PERF_STALL` | RO | `0x0` | Core stall cycles from `done_data[95:64]` |
| `0x06C` | `PERF_BUS_CYCLES` | RO | `0x0` | `aclk` cycles from accepted `START` to `DONE` |
| `0x070` | `ERR_ADDR` | RO | `0x0` | Burst `ARADDR`/`AWADDR` of first bad AXI4 response |
| `0x074` | `DMA_RD_BEATS` | RO | `0x0` | Total AXI4 R beats transferred in current/last job |
| `0x078` | `DMA_WR_BEATS` | RO | `0x0` | Total AXI4 W beats transferred in current/last job |
| `0x07C` | `SCRATCH` | RW | `0x0` | General-purpose 32-bit RW test register |

\* Default `HWCFG` shown for `ACC_ROWS=16`, `BUF_DEPTH=512`, `FIFO_DEPTH=32`.

### Handshake, Validation, Snapshot & IRQ Rules
- **Deadlock-free AXI4-Lite write capture**: `s_axil_awready = !aw_captured_q && !bvalid_q` and `s_axil_wready = !w_captured_q && !bvalid_q` (purely registered; zero combinational dependency between AW and W). Supports AW-before-W, W-before-AW, and simultaneous AW+W with 1 outstanding write and 1 independent outstanding read.
- **START validation** (evaluated on 32-bit unsigned arithmetic, overflow-free for all 16-bit dims):
  - `M >= 1`, `N >= 1`, `K >= 1`
  - `KT = (K + 7) >> 3`, `NT = (N + 7) >> 3`, `BIAS_WORDS = (N + 1) >> 1`
  - `ACC_ROWS * KT <= BUF_DEPTH` (Act capacity)
  - `ACC_ROWS * NT <= BUF_DEPTH / 2` (Out ping-pong half capacity)
  - `(KT * 8 * NT) + BIAS_WORDS <= BUF_DEPTH` (Wgt + bias capacity)
  - All 7 address/stride registers 8-byte aligned (`[2:0] == 3'b000`)
  - `A_STRIDE >= KT * 8`, `W_STRIDE >= NT * 8`, `C_STRIDE >= NT * 8`
  - Failure sets `STATUS.ERR=1`, `ERR_CODE=1`, `ERR_RESP=0`, `IRQ_STATUS.ERR=1`, leaves `BUSY=0`, and suppresses all AXI4 and `cfg_valid` activity.
- **Snapshot isolation (D10)**: Accepted `START` snapshots all shape, address, stride, requant, and `CFG` fields for `u_dma` and `cfg_data[95:0]`; subsequent CSR writes while `BUSY=1` never disturb the in-flight job.
- **Completion & IRQ**: `STATUS.DONE=1`, `STATUS.BUSY=0`, and `IRQ_STATUS.DONE=1` assert when `cfg_valid` has handshaked, `done_valid` has arrived from `u_done_cdc`, and both DMA read and write (all C burst B responses) have finished. `irq = |(IRQ_STATUS & IRQ_EN)`.

---

## 3. AXI4 Master DMA Architecture (`axi4_dma`)

### Fixed AXI4 Attributes
- `AxID = 0`, `AxSIZE = 3'b011` (8 bytes / 64-bit), `AxBURST = 2'b01` (INCR), `AxLOCK = 1'b0`, `AxCACHE = 4'b0011`, `AxPROT = 3'b000`, `AxQOS = 4'b0000`.

### 4KB-Safe Burst Splitting
For every contiguous run starting at 8-byte-aligned address `a` with `rem_words >= 1` remaining 64-bit words:
```text
words_to_4kb = 512 - a[11:3]                  // == (4096 - a[11:0]) >> 3, in [1..512]
eff_max      = min(MAX_BURST, FIFO_DEPTH, 256)
burst_len    = min(rem_words, eff_max, words_to_4kb)   // in [1..eff_max]
AxLEN        = burst_len - 1
```

### Decoupled Sequencers, Credit Gating & Error Handling
- **Read sequencer (`rd_seq`)**: Walks W rows (`k = 0..K-1`, `NT` words each at `W_ADDR + k*W_STRIDE`) → Bias (`ceil(N/2)` words at `BIAS_ADDR`) → A rows (`m = 0..M-1`, `KT` words each at `A_ADDR + m*A_STRIDE`).
  - Launches AR only when `in_wfree >= burst_len` (1 outstanding AR). Because `in_wfree` is pessimistic from the write-domain pointer view, `in_wready` remains asserted for every beat of the burst without channel stalling.
- **Write sequencer (`wr_seq`)**: Walks C rows (`m = 0..M-1`, `NT` words each at `C_ADDR + m*C_STRIDE`).
  - Launches AW+W only when `out_ravail >= burst_len` (1 outstanding AW/W/B).
  - **Independent AW/W driving**: `m_axi_awvalid` and `m_axi_wvalid` assert simultaneously and progress independently regardless of whether `AWREADY` or `WREADY` arrives first.
  - **Tail `WSTRB`**: `8'hFF` on all non-tail beats; on the final beat of each row (`nt == NT - 1`), `(8'd1 << N[2:0]) - 8'd1` when `N[2:0] != 0`, else `8'hFF`.
- **Continue-and-flag error policy (D7, F13)**: Non-`OKAY` `RRESP` (`ERR_CODE=2`) or `BRESP` (`ERR_CODE=3`) sets sticky `STATUS.ERR=1` and `IRQ_STATUS.ERR=1`, latching the first failing burst's `ERR_CODE`, `ERR_RESP`, and `ERR_ADDR` (`araddr_q` or `awaddr_q`) while allowing all remaining beats to complete without deadlock.

---

## 4. Verification Summary (Executed Locally — Open-Source Stack)

All checks below were executed locally using the repository OSS CAD Suite (`Verilator 5.055`, `slang 12.1.0`, `Icarus 14.0`, `Yosys 0.72`, `SBY v0.72` + `Yices 2.8.0`) and `.venv` (`cocotb 2.1.0`, `cocotbext-axi 0.1.28`, `pytest 9.2.0`). No commercial EDA tools were executed here.

### 4.1 Lint & Synthesis Sanity (`make lint-axi`)
- `verilator --lint-only -Wall --timing --top-module tpu_bus_side` (RTL): **PASS (0 errors, 0 warnings)**
- `verilator --lint-only -Wall --assert --top-module axi_sva` (SVA): **PASS (0 errors, 0 warnings)**
- `slang --lint-only -Weverything --top tpu_bus_side` (RTL): **PASS (0 errors, 0 warnings)**
- `slang --lint-only --top axi_sva` (SVA): **PASS (0 errors, 0 warnings)**
- `yosys read_slang` + `proc; opt; check -assert; stat`: **PASS (0 latches; all flops async-reset `$adff`/`$adffe`)**

### 4.2 Formal Verification (`make formal-axi`)
| Suite | Engine | Tasks | Key Properties Proved / Covered | Status |
|---|---|---|---|---|
| `formal/axi/axi4_lite_csr.sby` | `smtbmc yices` | `prove` (k-induction depth 12) + `cover` (depth 24) | Unbounded k-induction proof of B/R valid & payload stability, CDC `cfg_valid`/`cfg_data` stability, exact 1-to-1 AW/W/B and AR/R state machine, deadlock-free readies, exact OKAY/SLVERR & `RDATA=0` decode, `irq == \|(IRQ_STATUS & IRQ_EN)`, and START validation safety; 8/8 cover traces reached (W-before-AW, AW-before-W, simultaneous, SLVERR R/W, valid START, CFG err IRQ, DONE IRQ). | **PASS** |
| `formal/axi/axi4_dma.sby` | `smtbmc yices` | `bmc` (depth 20) + `cover` (depth 24) | Universal `anyconst` proof of `calc_burst_len` over all 512 4KB page offsets × all 16-bit `rem_words >= 1` (`1 <= len <= MAX_BURST`, `len <= rem`, never crosses 4KB, maximal split); live AR/AW 4KB non-crossing, alignment, fixed AxSIZE/AxBURST/AxID/AxCACHE/AxLEN, non-zero WSTRB, and backpressure stability; 7/7 cover traces reached (incl. `0xFF8` 4KB split, W-before-AW, AW-before-W, tail `WSTRB=0x01`, full rd/wr done). | **PASS** |

### 4.3 Unit Simulation (`make test-axi`)
12 cocotb + `cocotbext-axi` tests executed under **both** `SIM=verilator` (with `--assert -Wall` and `axi_sva` active on every cycle) and `SIM=icarus` (4-state):
1. `test_csr_reset_id_hwcfg_scratch` — reset values, ID, HWCFG, SCRATCH, RO/WO & field masking, `CORE_BUSY`
2. `test_csr_wstrb_partial_writes` — partial byte/halfword `WSTRB` writes (E20)
3. `test_csr_unmapped_slverr` — unmapped CSR gaps & out-of-range reads/writes → `SLVERR`, `RDATA=0` (E19)
4. `test_csr_aw_w_ordering` — W-before-AW, AW-before-W, simultaneous AW+W, B/R backpressure (E21)
5. `test_csr_irq_and_w1c` — `IRQ_EN` masking, `IRQ_STATUS` RW1C & `wstrb[0]` gating (E22)
6. `test_cfg_validation_errors` — all 16 invalid shape/alignment/stride/capacity cases → `ERR_CODE=1`, zero bus/cfg traffic (E3, E4)
7. `test_dma_minimal_and_wstrb_tails` — 1×1, 17×9×9, and every `N % 8` (`0..7`) with strided layouts & untouched sentinel guard bytes (E1, E2)
8. `test_dma_4kb_and_max_burst` — exact 4KB splits (`0x0FF8` → len 1 + `0x1000` len 3, bias/C 4KB splits) and `MAX_BURST=16` splits on `K=256, N=8` (E3, E5, E6)
9. `test_dma_heavy_backpressure` — random stalls across all 5 AXI4 channels, AXI4-Lite channels, `cfg_ready`, and pessimistic FIFO credit sync delays (E7)
10. `test_dma_axi_errors` — injected `RRESP=SLVERR` (with 2nd error verifying first-error latch) and `BRESP=DECERR` continue-and-flag completion (E8, E9)
11. `test_back_to_back_busy_snapshot_and_reset` — `START` ignored while `BUSY` (E23), config writes while `BUSY` isolated via snapshot (D10), back-to-back jobs (E24), and mid-job `bus_rst_n` reset recovery (E27)
12. `test_irq_hw_set_priority_over_w1c` — simultaneous hardware `DONE` set beats software W1C clear on the exact same clock edge

### 4.4 Reproducing Locally
```bash
source scripts/env.sh
make lint-axi formal-axi test-axi
make SIM=icarus test-axi
```
