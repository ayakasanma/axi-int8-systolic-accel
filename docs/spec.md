# Microarchitecture Specification: Dual-Clock AXI4 INT8 8×8 Weight-Stationary Systolic Array Accelerator (`tpu_top`)

> **Normative Reference:** This specification documents the implemented RTL of `tpu_top` (`rtl/top/tpu_top.sv`) and all integrated subsystems (`rtl/core/`, `rtl/mem/`, `rtl/cdc/`, `rtl/axi/`, `rtl/pkg/`), aligned verbatim with `PROJECT.md` Decisions **D1–D15** and `flow/constraints/{tpu_top,cdc}.sdc`.

---

## 1. Architecture Overview

`tpu_top` is a decoupled dual-clock INT8 matrix-multiply / quantized neural-network accelerator with an **AXI4-Lite slave** CSR/IRQ control plane, an **AXI4 64-bit master** DMA data plane, a **fully asynchronous CDC boundary** (hand-written Cummings Gray-code FIFOs + 2-phase toggle req/ack handshakes + per-domain reset synchronizers), and a **high-frequency 8×8 Weight-Stationary (WS) systolic compute core** backed by **4 logical single-port SRAM buffers** (8× physical SAED32 `SRAM1RW512x32` macros) and **19 explicit Integrated Clock-Gating (ICG) cells**.

```text
 aclk domain (Bus: 100–200 MHz)            CDC Boundary               core_clk domain (Core: 300–500 MHz)
 ====================================  ==========================  ============================================
                                       u_rst_sync_bus (aclk)
 aresetn ─────────────────────────────►u_rst_sync_core (core_clk)
                                       u_core_busy_sync (2-FF) ◄───────────────────────────── core_busy
                                                                                                │
 s_axil_* ──► u_bus.u_csr              u_cfg_cdc (96b req/ack) ──► u_core.u_ctrl (FSM: mb/nt/kt)│
              (AXI4-Lite CSR,          ─────────────────────────►  u_core.u_buf_fill            │
               START validator,        u_in_fifo (64b × 32)    ──►   ├── u_act0, u_act1 (ping-pong)
               job snapshot, IRQ)      (aclk wr -> core_clk rd)      └── u_wgt (weights + bias)
                 │        ▲                                                │
                 ▼        │            u_done_cdc (96b req/ack)◄── u_core.u_array (8×8 WS PEs,
 m_axi_*  ◄── u_bus.u_dma              ◄─────────────────────────    skew/deskew, 17 ICGs)
              (rd_seq / wr_seq,        u_out_fifo (64b × 32)   ◄── u_core.u_acc (16×8×int32, 1 ICG)
               4KB split, credit gate, (core_clk wr -> aclk rd)    u_core.u_ppu (8-lane 4-stg, 1 ICG)
               tail WSTRB, err latch)                              u_core.u_out (2×256 halves) -> u_out_drain
 irq      ◄── u_bus.u_csr
```

### Canonical Module Hierarchy (`tpu_top`)

The exact instance names below are normative contracts shared across simulation SVA binds (`rtl/sva/top_sva_bind.sv`), SDC timing/CDC constraints (`flow/constraints/cdc.sdc`), GLS timing-check suppression (`flow/sim/cdc_notiming.opt`), and physical floorplanning (`flow/config/design.tcl`):

| Hierarchy Path | Module | Clock Domain | Function |
|---|---|---|---|
| `u_rst_sync_bus` | `rst_sync` | `aclk` | Async-assert, 2-FF sync-deassert bus reset (`bus_rst_n`) |
| `u_rst_sync_core` | `rst_sync` | `core_clk` | Async-assert, 2-FF sync-deassert core reset (`core_rst_n`) |
| `u_core_busy_sync` | `sync_2ff #(.WIDTH(1))` | `core_clk → aclk` | Synchronizes `core_busy` to `STATUS.CORE_BUSY` |
| `u_bus` | `tpu_bus_side` | `aclk` | Integrates `u_csr` (`axi4_lite_csr`) and `u_dma` (`axi4_dma`) |
| `u_cfg_cdc` | `cdc_req_ack #(.WIDTH(96))` | `aclk → core_clk` | 2-phase toggle handshake transferring snapshotted job config |
| `u_done_cdc` | `cdc_req_ack #(.WIDTH(96))` | `core_clk → aclk` | 2-phase toggle handshake returning job completion & core perf counters |
| `u_in_fifo` | `async_fifo #(.WIDTH(64))` | `aclk → core_clk` | Cummings Gray-code FWFT FIFO carrying W, bias, and A streams |
| `u_out_fifo` | `async_fifo #(.WIDTH(64))` | `core_clk → aclk` | Cummings Gray-code FWFT FIFO carrying quantized C stream |
| `u_core` | `tpu_core` | `core_clk` | Compute subsystem (`u_act0`, `u_act1`, `u_wgt`, `u_out`, `u_buf_fill`, `u_ctrl`, `u_array`, `u_acc`, `u_ppu`, `u_out_drain`) |

---

## 2. Top-Level Parameters & Port Interface (`tpu_top`)

### Parameters

| Parameter | Default | Legal Range / Notes |
|---|---|---|
| `AXI_ID_W` | `4` | AXI4 master ID width (`m_axi_{aw,ar}id` always driven to `'0`) |
| `AXI_ADDR_W` | `32` | AXI4 master byte address width |
| `AXI_DATA_W` | `64` | AXI4 master data width (1 beat = 8× INT8 elements = 1 SRAM word) |
| `ACC_ROWS` | `16` | Accumulator M-block height (default 16 rows × 8 cols × int32 = 4,096 bits) |
| `BUF_DEPTH` | `512` | Logical 64-bit word depth per buffer (`512` → 2× `SRAM1RW512x32`; `256` → 2× `SRAM1RW256x32`) |
| `FIFO_DEPTH` | `32` | Async FIFO depth (power of 2, `>= 4`) |
| `MAX_BURST` | `16` | Maximum AXI4 INCR burst beats (`1..min(FIFO_DEPTH, 256)`) |

### Port List

| Group | Ports | Width / Dir | Domain / Notes |
|---|---|---|---|
| System | `aclk`, `aresetn`, `core_clk` | 1b in | Async clocks; single active-low async reset `aresetn` |
| Interrupt | `irq` | 1b out | `aclk`, level-high `\|(IRQ_STATUS & IRQ_EN)` |
| AXI4-Lite Slave | `s_axil_awaddr[11:0]`, `s_axil_awprot[2:0]`, `s_axil_awvalid`, `s_axil_awready` | in/out | `aclk`, 4 KB CSR window |
| AXI4-Lite Slave | `s_axil_wdata[31:0]`, `s_axil_wstrb[3:0]`, `s_axil_wvalid`, `s_axil_wready` | in/out | `aclk`, byte-strobed writes |
| AXI4-Lite Slave | `s_axil_bresp[1:0]`, `s_axil_bvalid`, `s_axil_bready` | out/in | `aclk`, `OKAY` (`00`) or `SLVERR` (`10`) |
| AXI4-Lite Slave | `s_axil_araddr[11:0]`, `s_axil_arprot[2:0]`, `s_axil_arvalid`, `s_axil_arready` | in/out | `aclk`, word-aligned decode on `[11:2]` |
| AXI4-Lite Slave | `s_axil_rdata[31:0]`, `s_axil_rresp[1:0]`, `s_axil_rvalid`, `s_axil_rready` | out/in | `aclk`, unmapped returns `0` + `SLVERR` |
| AXI4 Master AW | `m_axi_awid[ID_W-1:0]`, `m_axi_awaddr[31:0]`, `m_axi_awlen[7:0]`, `m_axi_awsize[2:0]`, `m_axi_awburst[1:0]`, `m_axi_awlock`, `m_axi_awcache[3:0]`, `m_axi_awprot[2:0]`, `m_axi_awqos[3:0]`, `m_axi_awvalid`, `m_axi_awready` | out/in | `aclk`, fixed `ID=0`, `SIZE=3'b011`, `BURST=2'b01`, `LOCK=0`, `CACHE=4'b0011`, `PROT=0`, `QOS=0` |
| AXI4 Master W | `m_axi_wdata[63:0]`, `m_axi_wstrb[7:0]`, `m_axi_wlast`, `m_axi_wvalid`, `m_axi_wready` | out/in | `aclk`, driven independently of `AWREADY` |
| AXI4 Master B | `m_axi_bid[ID_W-1:0]`, `m_axi_bresp[1:0]`, `m_axi_bvalid`, `m_axi_bready` | in/out | `aclk`, 1 outstanding write burst |
| AXI4 Master AR | `m_axi_arid[ID_W-1:0]`, `m_axi_araddr[31:0]`, `m_axi_arlen[7:0]`, `m_axi_arsize[2:0]`, `m_axi_arburst[1:0]`, `m_axi_arlock`, `m_axi_arcache[3:0]`, `m_axi_arprot[2:0]`, `m_axi_arqos[3:0]`, `m_axi_arvalid`, `m_axi_arready` | out/in | `aclk`, same fixed attributes as AW |
| AXI4 Master R | `m_axi_rid[ID_W-1:0]`, `m_axi_rdata[63:0]`, `m_axi_rresp[1:0]`, `m_axi_rlast`, `m_axi_rvalid`, `m_axi_rready` | in/out | `aclk`, 1 outstanding read burst |

---

## 3. Clock, Reset & CDC Architecture

### 3.1 Clock Frequency Targets (Decision D3)

| Mode | `aclk` (Bus Domain) | `core_clk` (Compute Domain) | Purpose |
|---|---|---|---|
| Simulation Nominal | `100 MHz` (`10.000 ns`) | `333 MHz` (`3.003 ns`) + random phase | Non-integer CDC stress (`f_core > f_bus`) |
| Simulation Reverse | `200 MHz` (`5.000 ns`) | `150 MHz` (`6.667 ns`) + random phase | Non-integer CDC stress (`f_bus > f_core`) |
| Synthesis / Signoff Target | `200 MHz` (`5.000 ns`) | `400 MHz` (`2.500 ns`) | SAED32 MMMC signoff target (`flow/`) |
| Synthesis Stretch Target | `200 MHz` (`5.000 ns`) | `500 MHz` (`2.000 ns`) | Optional SAED32 stretch run (`CORE_MHZ=500.0`) |

### 3.2 Reset & RDC Safety
- External active-low `aresetn` feeds two independent 2-FF reset synchronizers (`u_rst_sync_bus` on `aclk` and `u_rst_sync_core` on `core_clk`).
- Assertion is asynchronous (both domains enter reset simultaneously on `!aresetn`); de-assertion is synchronous to each domain's second rising clock edge (`rst_meta_q` → `rst_sync_q`).
- All CDC primitives (`cdc_req_ack`, `async_fifo`) are formally proven RDC-safe under arbitrary de-assertion skew between `bus_rst_n` and `core_rst_n`. All sequential registers (control and FIFO storage) reset cleanly for 4-state and SDF-GLS X-safety.

### 3.3 Cross-Domain Payloads

**`u_cfg_cdc` (`cfg_data[95:0]`, `aclk → core_clk`):**

| Bits | Field | Type / Width | Description |
|---|---|---|---|
| `[15:0]` | `dim_m` | uint16 | Output rows `M` (`1..65535`) |
| `[31:16]` | `dim_n` | uint16 | Output columns `N` (`1..128` at default `BUF_DEPTH=512`) |
| `[47:32]` | `dim_k` | uint16 | Inner dimension `K` (`1..256` at default `BUF_DEPTH=512`) |
| `[78:48]` | `rq_mult` | uint31 | Unsigned fixed-point requantization multiplier (`0..2^31-1`) |
| `[84:79]` | `rq_shift` | uint6 | Right shift amount (`0..63`) |
| `[92:85]` | `rq_zp` | int8 | Signed output zero-point (`-128..127`) |
| `[93]` | `relu_en` | 1b | Fused quantized ReLU enable (clamp floor = `rq_zp`) |
| `[94]` | `pingpong_en` | 1b | Activation double-buffering enable (`1`=Act0/Act1, `0`=Act0 only) |
| `[95]` | `cg_disable` | 1b | Runtime clock-gating override (`1` forces all 19 ICG enables high) |

**`u_done_cdc` (`done_data[95:0]`, `core_clk → aclk`):**

| Bits | Field | Width | Description |
|---|---|---|---|
| `[31:0]` | `perf_cycles` | uint32 | Total `core_clk` cycles from `cfg_valid` accept to `done_valid` |
| `[63:32]` | `perf_active` | uint32 | `core_clk` cycles with a valid activation row entering `u_array` |
| `[95:64]` | `perf_stall` | uint32 | `core_clk` cycles stalled in `S_WAIT_WGT` or `S_WAIT_ACT` |

### 3.4 Asynchronous FIFOs & Pessimistic Credit Gating
- Both `u_in_fifo` and `u_out_fifo` implement Cummings Style #1 64-bit × `FIFO_DEPTH` (default 32) Gray-code asynchronous FIFOs with First-Word Fall-Through (FWFT) combinational reads (`rdata = mem[raddr]`) and registered pessimistic occupancy credits (`wfree`, `ravail`).
- Registered credit counters maintain `wready == (wfree > 0)`, `wfree <= DEPTH - true_used`, `rvalid == (ravail > 0)`, and `ravail <= true_used` on every cycle, enabling deadlock-free DMA burst gating (`in_wfree >= burst_len` before AR; `out_ravail >= burst_len` before AW+W).

### 3.5 CDC SDC Constraint Strategy (Decision D11)
Per Decision **D11**, `flow/constraints/cdc.sdc` **deliberately omits** `set_clock_groups -asynchronous` (which overrides `set_max_delay` in both Synopsys and Cadence timing engines). Instead, it applies:
1. Hold-only false paths (`set_false_path -hold`) between `aclk` and `core_clk`.
2. Datapath-only `set_max_delay` (`-ignore_clock_latency` in Synopsys / `-datapath_only` in Cadence) bounding every Gray-pointer bus (`u_{in,out}_fifo/{w,r}ptr_gray_q* → u_sync_{w2r,r2w}/meta_q*`), toggle signal (`u_{cfg,done}_cdc/{req,ack}_tgl_q* → meta_q*`), and `u_core_busy_sync/meta_q*` to `<= min(T_aclk, T_core_clk)`, and quasi-static payloads (`data_q*`, `mem*`) to `<= 2 * T_dst`.
3. `set_dont_touch` / `set_size_only` preservation on all synchronizer and Gray-pointer flops, plus explicit per-bit Gray skew verification in PrimeTime (`flow/sta/pt_cdc_skew.tcl`).

---

## 4. AXI4-Lite CSR Register Map (`u_bus.u_csr`)

4 KB address window (`s_axil_a{w,r}addr[11:0]`, word-decoded on `[11:2]`, 32-bit little-endian).
- **Unmapped offsets:** reads return `0x0000_0000` with `RRESP = SLVERR` (`2'b10`); writes are ignored with `BRESP = SLVERR` (`2'b10`).
- **Write ordering & strobes:** AW and W channels are accepted in any order (AW-before-W, W-before-AW, simultaneous) with registered readies and zero combinational channel coupling. Per-byte `s_axil_wstrb[3:0]` is honored on all writable registers and on `IRQ_STATUS` RW1C.
- **Snapshot isolation (Decision D10):** CSR configuration writes are always allowed even while `STATUS.BUSY == 1`; an accepted `START` captures an atomic snapshot of all shapes, addresses, strides, requant settings, and `CFG` bits for both `u_dma` and `u_cfg_cdc`. Writing `CTRL.START=1` while `BUSY == 1` is silently ignored.

| Offset | Register | Access | Reset | Fields |
|---|---|---|---|---|
| `0x000` | `ID` | RO | `0x5450_0100` | ASCII `'T','P'`, version 1.0 |
| `0x004` | `HWCFG` | RO | `0x5999_1008` | `[7:0]` `ARRAY_DIM=8`, `[15:8]` `ACC_ROWS=16`, `[19:16]` `log2(ACT_DEPTH)=9`, `[23:20]` `log2(WGT_DEPTH)=9`, `[27:24]` `log2(OUT_DEPTH)=9`, `[31:28]` `log2(FIFO_DEPTH)=5` |
| `0x008` | `CTRL` | WO/RAZ | `0x0000_0000` | `[0]` `START` (requires `wstrb[0]=1`; ignored if `BUSY=1`) |
| `0x00C` | `CFG` | RW | `0x0000_0002` | `[0]` `RELU_EN(0)`, `[1]` `PINGPONG_EN(1)`, `[2]` `CG_DISABLE(0)` |
| `0x010` | `STATUS` | RO | `0x0000_0000` | `[0]` `BUSY`, `[1]` `DONE`, `[2]` `ERR`, `[7:4]` `ERR_CODE` (`0`=NONE, `1`=CFG, `2`=RD_RESP, `3`=WR_RESP), `[9:8]` `ERR_RESP` (raw AXI RESP), `[16]` `CORE_BUSY` (synced) |
| `0x014` | `IRQ_EN` | RW | `0x0000_0000` | `[0]` `DONE_IE`, `[1]` `ERR_IE` |
| `0x018` | `IRQ_STATUS` | RW1C | `0x0000_0000` | `[0]` `DONE`, `[1]` `ERR` (hardware set wins over simultaneous W1C) |
| `0x020` | `DIM_M` | RW | `0x0000_0000` | `[15:0]` Matrix M dimension (`1..65535`) |
| `0x024` | `DIM_N` | RW | `0x0000_0000` | `[15:0]` Matrix N dimension |
| `0x028` | `DIM_K` | RW | `0x0000_0000` | `[15:0]` Matrix K dimension |
| `0x030` | `A_ADDR` | RW | `0x0000_0000` | `[31:0]` Activation matrix A base byte address (8-byte aligned) |
| `0x034` | `A_STRIDE` | RW | `0x0000_0000` | `[31:0]` Activation row stride in bytes (8-byte aligned, `>= ceil(K/8)*8`) |
| `0x038` | `W_ADDR` | RW | `0x0000_0000` | `[31:0]` Weight matrix W base byte address (8-byte aligned) |
| `0x03C` | `W_STRIDE` | RW | `0x0000_0000` | `[31:0]` Weight row stride in bytes (8-byte aligned, `>= ceil(N/8)*8`) |
| `0x040` | `BIAS_ADDR` | RW | `0x0000_0000` | `[31:0]` Bias vector base byte address (8-byte aligned) |
| `0x044` | `C_ADDR` | RW | `0x0000_0000` | `[31:0]` Output matrix C base byte address (8-byte aligned) |
| `0x048` | `C_STRIDE` | RW | `0x0000_0000` | `[31:0]` Output row stride in bytes (8-byte aligned, `>= ceil(N/8)*8`) |
| `0x050` | `RQ_MULT` | RW | `0x0000_0000` | `[30:0]` Unsigned requant multiplier (bit 31 RAZ/WI) |
| `0x054` | `RQ_SHIFT` | RW | `0x0000_0000` | `[5:0]` Arithmetic right shift (`0..63`) |
| `0x058` | `RQ_ZP` | RW | `0x0000_0000` | `[7:0]` Signed INT8 zero-point |
| `0x060` | `PERF_CYCLES` | RO | `0x0000_0000` | Core cycles for last completed job |
| `0x064` | `PERF_ACTIVE` | RO | `0x0000_0000` | Core array-active cycles for last completed job |
| `0x068` | `PERF_STALL` | RO | `0x0000_0000` | Core Act/Wgt-starved stall cycles for last completed job |
| `0x06C` | `PERF_BUS_CYCLES` | RO | `0x0000_0000` | `aclk` cycles from accepted `START` to `DONE` |
| `0x070` | `ERR_ADDR` | RO | `0x0000_0000` | Burst `ARADDR`/`AWADDR` of first non-`OKAY` AXI4 response |
| `0x074` | `DMA_RD_BEATS` | RO | `0x0000_0000` | Total AXI4 read data beats transferred in current/last job |
| `0x078` | `DMA_WR_BEATS` | RO | `0x0000_0000` | Total AXI4 write data beats transferred in current/last job |
| `0x07C` | `SCRATCH` | RW | `0x0000_0000` | 32-bit RW software scratch register |

### START Validation Rules (Feature F63)
When `CTRL.START=1` is written while `STATUS.BUSY == 0`, hardware validates all conditions using overflow-free 32-bit unsigned arithmetic (`KT = ceil(K/8)`, `NT = ceil(N/8)`, `BIAS_WORDS = ceil(N/2)`):
1. `M >= 1`, `N >= 1`, `K >= 1`
2. `ACC_ROWS * KT <= BUF_DEPTH` (at defaults: `K <= 256`)
3. `ACC_ROWS * NT <= BUF_DEPTH / 2` (at defaults: `N <= 128`)
4. `KT * 8 * NT + BIAS_WORDS <= BUF_DEPTH` (at defaults: `<= 512`)
5. All 7 address/stride registers have `[2:0] == 3'b000`
6. `A_STRIDE >= KT * 8`, `W_STRIDE >= NT * 8`, `C_STRIDE >= NT * 8`

If any check fails, hardware sets `STATUS.ERR = 1`, `STATUS.ERR_CODE = 4'd1` (`ERR_CFG`), `IRQ_STATUS.ERR = 1`, leaves `STATUS.BUSY = 0`, and emits **zero** AXI4 or CDC transactions.

---

## 5. DRAM Tensor Layouts & AXI4 DMA Engine (`u_bus.u_dma`)

### 5.1 Byte-Addressed Little-Endian Layouts
All tensors are byte-addressed little-endian in external memory; byte `b` (`0..7`) of a 64-bit AXI beat occupies bits `[8b+7 : 8b]`:

- **Activation `A[M][K]` (int8):** element `(m, k)` at `A_ADDR + m * A_STRIDE + k`. Each row transfers `KT = ceil(K/8)` 64-bit words. Padding bytes `k >= K` are don't-care in DRAM and are zero-masked by `u_core.u_buf_fill`.
- **Weight `W[K][N]` (int8, Decision D5: `W = W_torch.T`):** element `(k, n)` at `W_ADDR + k * W_STRIDE + n`. Each row transfers `NT = ceil(N/8)` 64-bit words. Padding columns `n >= N` are zero-masked during `S_WLOAD`.
- **Bias `bias[N]` (int32):** `N` little-endian signed 32-bit integers at `BIAS_ADDR`, transferred as `ceil(N/2)` 64-bit words (`word[j] = {bias[2j+1], bias[2j]}`).
- **Output `C[M][N]` (int8):** element `(m, n)` at `C_ADDR + m * C_STRIDE + n`. Each row transfers `NT = ceil(N/8)` 64-bit words. Padded lanes `n >= N` are driven `8'h00` by `u_core.u_ppu` AND masked off on the AXI write channel via tail `WSTRB = (N % 8 != 0) ? ((1 << (N % 8)) - 1) : 8'hFF`, leaving neighboring DRAM bytes untouched.

### 5.2 Deterministic Stream Order & 4KB-Safe Burst Splitting
Both bus-side DMA sequencers and core-side fill/drain FSMs walk the exact same deterministic word order:
- **IN FIFO (`u_in_fifo`):** `K * NT` weight words (`k` outer, `nt` inner) → `ceil(N/2)` bias words → `M * KT` activation words (`m` outer, `kt` inner).
- **OUT FIFO (`u_out_fifo`):** `M * NT` output words (`m` outer, `nt` inner).

For every row/run starting at 8-byte-aligned address `a` with `rem_words` remaining 64-bit beats, `axi4_dma` splits bursts via:
```text
words_to_4kb = 512 - a[11:3]                                // == (4096 - a[11:0]) >> 3
eff_max      = min(MAX_BURST, FIFO_DEPTH, 256)
burst_len    = min(rem_words, eff_max, words_to_4kb)
AxLEN        = burst_len - 1
```
- **Credit gating (F14):** `rd_seq` issues AR (max 1 outstanding) only when `in_wfree >= burst_len`; `wr_seq` issues AW+W simultaneously and independently (max 1 outstanding) only when `out_ravail >= burst_len`.
- **Continue-and-flag error policy (Decision D7, F13):** Any non-`OKAY` `RRESP` (`ERR_CODE=2`) or `BRESP` (`ERR_CODE=3`) sets sticky `STATUS.ERR=1` and `IRQ_STATUS.ERR=1`, latching the **first** failing burst's `ERR_CODE`, `ERR_RESP`, and `ERR_ADDR` while draining all remaining beats so the job always completes cleanly without deadlock.

---

## 6. Compute Core Microarchitecture (`u_core`)

### 6.1 Single-Rounding Fixed-Point Requantization & ReLU (Decision D4)
For every `(m, n)`:
```text
acc[m][n] = wrap_int32( sum_{k=0..K-1} (int32(A[m][k]) * int32(W[k][n])) + bias[n] )
prod      = int64(acc[m][n]) * int64(uint31(rq_mult))                   // exact, |prod| < 2^62
r         = (rq_shift == 0) ? prod : (prod + (int64(1) << (rq_shift-1))) >>> rq_shift
y         = r + int64(int8(rq_zp))
lo        = relu_en ? max(int64(int8(rq_zp)), -128) : -128
C[m][n]   = int8(clamp(y, lo, 127))
```
- Rounding is **single-rounding round-half-up toward `+∞`** (e.g., `-2.5 → -2`, `+2.5 → +3`).
- Overflow safety: even at the signed extreme `acc = -2^31`, `rq_mult = 2^31 - 1`, `rq_shift = 63`, `|prod| < 2^62` and `prod + 2^62` strictly fits in signed 64-bit without overflow.
- Quantized-domain ReLU sets the clamp floor to `rq_zp` (matching TFLite fused-activation semantics).

### 6.2 Four Logical Single-Port SRAM Buffers (`sram_sp`, Decisions D1 & D2)
Each logical 64-bit × 512 single-port buffer instantiates **2× SAED32 `SRAM1RW512x32`** side by side (`u_sram_lo` for `[31:0]`, `u_sram_hi` for `[63:32]`, `CE=clk`, `CSB=~cs`, `WEB=~we`, `OEB=1'b0`, 1-cycle synchronous read), totaling **8 physical SRAM macros**. Changing `BUF_DEPTH=256` automatically selects `SRAM1RW256x32` inside `rtl/mem/sram_sp.sv`.

| Buffer Instance | Logical Size | Physical Macros | Addressing & Content | Arbitration / Ping-Pong |
|---|---|---|---|---|
| `u_core/u_act0` | 512 × 64b | 2× `SRAM1RW512x32` | `addr = r * KT + kt` (one M-block, `r < rows`, `k >= K` zero-masked) | Mutually exclusive via `act_full_q[0]` |
| `u_core/u_act1` | 512 × 64b | 2× `SRAM1RW512x32` | Same as `u_act0` (second ping-pong bank; idle when `PINGPONG_EN=0`) | Mutually exclusive via `act_full_q[1]` |
| `u_core/u_wgt` | 512 × 64b | 2× `SRAM1RW512x32` | Weights `addr = k * NT + nt`; Bias `addr = KT*8*NT + j` | Mutually exclusive via `wgt_ready` |
| `u_core/u_out` | 512 × 64b | 2× `SRAM1RW512x32` | Two 256-word halves: `addr = h*256 + r*NT + nt` | Single-port arbiter: PPU writes have strict priority; `out_drain` reads on idle cycles into 4-entry skid FIFO |

### 6.3 8×8 Weight-Stationary Systolic Array & Pipeline Timing
For each M-block `mb` (`rows = min(ACC_ROWS, rem_m)`), `tpu_ctrl` iterates `nt = 0..NT-1` outer, `kt = 0..KT-1` inner:
1. **`S_WLOAD`**: At `kt == 0` (13 cycles), reads 4 bias words for tile `nt` from `u_wgt` into `bias_q[0..7]` followed by 8 weight rows into PE weight registers (`wl_en`, `wl_row`, `wl_data`, masking `k >= K` and `n >= N` to 0). At `kt > 0` (9 cycles), loads 8 weight rows only.
2. **`S_STREAM` & `S_ARR_DRAIN`**: Reads 1 activation word per cycle from `Act[pp]` (1-cycle SRAM latency). `skew_buf` delays row `r` by `r` cycles; 8×8 PE mesh (`PSUM_W = 20` signed bits) passes activations right and accumulates partial sums downward in 8 cycles; `deskew_buf` delays column `c` by `7 - c` cycles. Total array latency is `2*ARRAY_DIM - 1 = 15` cycles (`arr_out_valid` aligns at `s + m + 16`).
3. **`acc_buf` & 4-stage `ppu` (`S_PPU_FLUSH`)**: `acc_buf` folds `bias_q[c]` at `kt == 0` and accumulates in `ACC_ROWS × 8 × int32` flops across `kt`. On `kt == KT - 1`, all 8 lanes enter the stall-free 4-stage `ppu` (S1 split partial products → S2 64-bit product → S3 round-half-up + arithmetic shift → S4 `+rq_zp`, clamp/ReLU, mask `c >= n_valid` to `0`) and write `u_out[h*256 + r*NT + nt]`.
4. **`out_drain`**: Drains completed `u_out` half `1 - h` in row-major `(r outer, nt inner)` order through a 4-entry skid FIFO (zero combinational path from `out_ready` to SRAM) into `u_out_fifo`.

### 6.4 Integrated Clock Gating (ICG) Domains (Decision D14, Feature F32)
`u_core` instantiates **19 explicit `icg_cell` cells** (never gating PE row psums, which must traverse all 8 rows):

| ICG Group | Count | Gate Enable (`en`) | Purpose |
|---|---|---|---|
| `u_array/gen_wrow_icg[0..7].u_icg_wrow` | 8 | `(wl_en && wl_row == r) \|\| cg_disable` | Gates stationary PE weight registers outside row preload |
| `u_array/gen_col_icg[0..7].u_icg_col` | 8 | `(array_busy && c < n_valid) \|\| cg_disable` | Gates PE `a_q`/`p_q` and `deskew_buf` for idle array or padded columns `c >= n_valid` |
| `u_array/u_icg_skew` | 1 | `array_busy \|\| cg_disable` | Gates `skew_buf` registers when array is idle |
| `u_acc/u_icg_acc` | 1 | `(in_valid && !in_kt_last) \|\| cg_disable` | Gates 4,096-bit `acc_buf` registers when not writing partial sums |
| `u_ppu/u_icg_ppu` | 1 | `(in_valid \|\| s1..s3_valid) \|\| cg_disable` | Gates 8-lane PPU datapath registers when pipeline is empty |

Compile-time modes in `rtl/core/icg_cell.sv`:
- **Default**: latch-based behavioral ICG (`always_latch if (!clk) en_lat = en | te; assign gclk = clk & en_lat;`).
- **`-DICG_AS_ENABLE`**: bypasses clock gating (`gclk = clk`) while applying functional enables inside registers (race-free simulation fallback; bit-exact & cycle-exact).
- **`-DSAED32_CELLS`**: instantiates SAED32 `CGLPPRX2_RVT (.CLK, .EN, .SE, .GCLK)` for commercial DC synthesis and GLS on the UIUC VM.

---

## 7. Scope Boundaries & Future Extensions

- **Phase 3 Host CPU Integration (Decision D9, F61):** Attaching an Ibex/PicoRV32 RISC-V core with a bare-metal C CSR/IRQ driver is explicitly out of scope for this milestone and left as future work.
- **Per-Channel Quantization:** Currently per-tensor (`RQ_MULT`, `RQ_SHIFT`, `RQ_ZP`); extending to per-output-channel tables is a straightforward CSR/SRAM follow-up.
- **K-Split Partial Output Mode:** Single-job `K` is bounded by `u_act` and `u_wgt` depth (`K <= 256` at `BUF_DEPTH=512`); host software freely tiles arbitrary `M` and `N` using `C_STRIDE`. Supporting arbitrary `K` via an int32 partial-output mode is future work.
- **Multi-Outstanding DMA:** `axi4_dma` currently maintains 1 outstanding read and 1 outstanding write transaction (eliminating out-of-order ID reordering complexity).
