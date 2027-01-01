# CDC & RDC Primitives (Milestone M2)

This document specifies the clock-domain crossing (CDC) and reset-domain crossing (RDC) primitives under `rtl/cdc/`, their concurrent SVA checkers (`rtl/sva/cdc_sva.sv`), SymbiYosys formal proofs (`formal/cdc/`), dual-clock + jitter simulation tests (`tb/unit/cdc/`), and SDC/physical-design hooks for M5.

All M2 primitives are self-contained SystemVerilog-2017 modules with **zero dependency on `tpu_pkg`**, active-low asynchronous-assert resets (`*_rst_n`), no `initial` blocks, and no inferred latches.

---

## 1. Architecture Overview

The accelerator crosses between two fully asynchronous clock domains: `aclk` (bus/CSR/DMA domain, 100–200 MHz) and `core_clk` (systolic compute domain, 300–500 MHz). Both domain resets derive from a single active-low top-level reset pin `aresetn`.

| Primitive | File | Role in `tpu_top` | Crossing Type |
|---|---|---|---|
| `sync_2ff` | `rtl/cdc/sync_2ff.sv` | Core 2-FF synchronizer (used inside `cdc_req_ack`, `async_fifo`, and `core_busy_sync`) | Single-bit or Gray-coded multi-bit |
| `rst_sync` | `rtl/cdc/rst_sync.sv` | `u_rst_sync_bus` (`aclk`), `u_rst_sync_core` (`core_clk`) | Async-assert, 2-FF sync-deassert reset |
| `cdc_req_ack` | `rtl/cdc/cdc_req_ack.sv` | `u_cfg_cdc` (96b bus→core config/start), `u_done_cdc` (96b core→bus done/perf) | 2-phase toggle handshake + quasi-static payload |
| `async_fifo` | `rtl/cdc/async_fifo.sv` | `u_in_fifo` (64b × 32 bus→core), `u_out_fifo` (64b × 32 core→bus) | Cummings Style #1 Gray-pointer FIFO, FWFT, pessimistic credits |

### 1.1 `sync_2ff`
- Two cascaded flops (`meta_q` → `sync_q`), reset asynchronously to `RST_VAL` (default `'0`).
- **Simulation metastability jitter (`-DCDC_JITTER`, excluded under `SYNTHESIS` and `FORMAL`)**:
  - A deterministic 16-bit maximal-length LFSR (`x^16 + x^14 + x^13 + x^11 + 1`, seeded from `WIDTH`) injects a pseudo-random 0-or-1 destination-cycle extra delay before `meta_q` by selecting between `d` and a 1-cycle-delayed `d_prev_q`.
  - When `<= 1` bit changes between consecutive destination clock edges (all 1-bit signals and all slow-source Gray transitions), selection is applied independently per bit; because adjacent Gray words differ in at most 1 bit, the result is always either the old or new valid Gray code.
  - When `> 1` bit changes in one destination period (a valid Gray pointer driven by a faster source clock, e.g., 333 MHz → 100 MHz advancing 2–3 steps per destination cycle), selection is applied coherently across the vector so sampled pointers remain monotonically on the Gray trajectory without unphysical multi-source-cycle bit tearing.

### 1.2 `rst_sync` and RDC Startup Safety
- Asserts `rst_n` low asynchronously on `!arst_n` (`rst_meta_q <= 0`, `rst_sync_q <= 0`) and deasserts synchronously on the 2nd rising `clk` edge after `arst_n` returns high.
- Because `u_rst_sync_bus` and `u_rst_sync_core` share `aresetn`:
  - **Reset assertion** occurs simultaneously in both domains (no cross-domain stale traffic after async assert).
  - **Reset deassertion** naturally skews by whichever clock sees 2 rising edges first. Both `cdc_req_ack` and `async_fifo` are designed and formally proven safe under **either** deassertion ordering:
    - In `cdc_req_ack`, if `src_rst_n` releases first and launches a transfer while `dst_rst_n == 0`, `ack_tgl_q` stays `0`, so `src_ready` stays `0` and `data_q` remains frozen until `dst_rst_n` releases and captures `data_q`. If `dst_rst_n` releases first, `req_tgl_q == 0 == ack_tgl_q`, so destination stays cleanly idle (`dst_valid == 0`).
    - In `async_fifo`, if `wrst_n` releases first, the writer can safely fill up to `DEPTH` slots (`rptr_gray_q` stays `0`, so `wfull_q` stalls at `DEPTH`) and the reader observes all written words once `rrst_n` releases. If `rrst_n` releases first, `wptr_gray_q == 0` keeps `rempty_q == 1` (`rvalid == 0`, `ravail == 0`) until writes occur.

### 1.3 `cdc_req_ack`
- 2-phase toggle protocol (half the round-trip latency of 4-phase):
  - Source accepts when `src_valid && src_ready` (`src_ready = (req_tgl_q == ack_tgl_sync)`), latching `data_q <= src_data` and toggling `req_tgl_q <= ~req_tgl_q`.
  - `data_q` is strictly frozen until `ack_tgl_sync == req_tgl_q`.
  - Destination compares `req_tgl_sync != ack_tgl_q` (`dst_fire`); when true, it registers `dst_data_q <= data_q`, asserts `dst_valid_q <= 1'b1` for exactly 1 `dst_clk` cycle, and updates `ack_tgl_q <= req_tgl_sync`.
  - Because `u_req_sync` runs on `dst_clk`, a new request cannot reach `req_tgl_sync` in less than 2 `dst_clk` cycles, guaranteeing `dst_valid` is strictly a 1-cycle pulse at all clock ratios.

### 1.4 `async_fifo`
- Cummings Style #1 architecture with `(ADDR_W+1)`-bit Gray pointers (`ADDR_W = $clog2(DEPTH)`, power-of-2 `DEPTH >= 4`) and flop-based storage `mem[0:DEPTH-1]` (reset to `'0` for GLS X-safety).
- **FWFT read**: `rdata = mem[rptr_bin_q[ADDR_W-1:0]]` is immediately valid whenever `rvalid == 1`, before `rready` is asserted.
- **Registered flags and pessimistic credit counters (`wfree`, `ravail`)**:
  - Write domain computes `wused_next = wptr_bin_next - gray2bin(rptr_gray_sync)` and registers `wfree_q <= DEPTH - wused_next` alongside `wfull_q <= wfull_next`.
  - Read domain computes `ravail_next = gray2bin(wptr_gray_sync) - rptr_bin_next` and registers `ravail_q <= ravail_next` alongside `rempty_q <= rempty_next`.
  - Modular `(ADDR_W+1)`-bit unsigned subtraction is exact across all pointer wraparounds because `0 <= true_used <= DEPTH = 2^ADDR_W`.
  - Registering `wfree_q` and `ravail_q` in lockstep with `wfull_q` and `rempty_q` removes `gray2bin` + subtractor delay from output ports (friendly to 400–500 MHz timing) and guarantees the exact invariants:
    - `wready == (wfree > 0)` and `wfree <= DEPTH - true_used` on every cycle (DMA read credit safety)
    - `rvalid == (ravail > 0)` and `ravail <= true_used` on every cycle (DMA write credit safety)

---

## 2. Normative SDC / Physical Design Hook Names

Per `PROJECT.md` Decision **D11**, commercial SDC scripts (`flow/`, M5) must **not** pair `set_clock_groups -asynchronous` with `set_max_delay` (clock groups override `set_max_delay`). Instead, M5 applies hold-only false paths between `aclk` and `core_clk` plus `set_max_delay -ignore_clock_latency` (Synopsys) / `-datapath_only` (Cadence) and a custom PrimeTime Gray-bit skew check against these exact RTL instance and register names:

| Module | Exact Instance / Register Names | SDC / Synthesis Constraint Role |
|---|---|---|
| `sync_2ff` | `meta_q`, `sync_q` | `set_dont_touch` / `set_size_only`, ASYNC_REG placement proximity, GLS `noTiming` on `meta_q*` |
| `rst_sync` | `rst_meta_q`, `rst_sync_q` | `set_false_path -from [get_ports aresetn]`, `set_dont_touch` on `rst_meta_q*`/`rst_sync_q*` |
| `cdc_req_ack` | `data_q`, `req_tgl_q`, `ack_tgl_q`, `dst_data_q`, `u_req_sync`, `u_ack_sync` | `cdc_max` from `req_tgl_q*` → `u_req_sync/meta_q*`, `ack_tgl_q*` → `u_ack_sync/meta_q*`, and `data_q*` → `dst_data_q*` |
| `async_fifo` | `wptr_gray_q`, `rptr_gray_q`, `u_sync_w2r`, `u_sync_r2w`, `mem` | `cdc_max` (≤ `min(Taclk, Tcore)`) from `wptr_gray_q*` → `u_sync_w2r/meta_q*` and `rptr_gray_q*` → `u_sync_r2w/meta_q*`; custom PT Gray-bit skew report; `cdc_max` on `mem*` → read-domain consumers |

---

## 3. Concurrent SVA Checkers (`rtl/sva/cdc_sva.sv`)

Guarded with `` `ifndef SYNTHESIS `` and `` `ifndef __ICARUS__ `` per `PROJECT.md` D13. Automatically bound to `async_fifo`, `cdc_req_ack`, and `rst_sync`, and actively compiled and executed under Verilator `--assert`:

- **`async_fifo_sva`** (16 assertions, 6 covers):
  - Gray encoding integrity (`wptr_gray_q`, `rptr_gray_q`)
  - Single-bit Gray transitions (`$countones(ptr ^ $past(ptr)) <= 1`) on `wptr_gray_q`, `rptr_gray_q`, and on synced copies (`rptr_gray_sync`, `wptr_gray_sync`) whenever binary step `<= 1`
  - Synced pointer monotonicity across arbitrary clock ratios (`delta <= DEPTH`, no backward jumps even when `f_src > f_dst`)
  - No overflow (`!wready |=> $stable(wptr_bin_q) && $stable(wptr_gray_q)`) and no underflow (`!rvalid |=> $stable(rptr_bin_q) && $stable(rptr_gray_q)`)
  - Bounds and flag equivalence (`wfree <= DEPTH`, `ravail <= DEPTH`, `wready == (wfree > 0)`, `rvalid == (ravail > 0)`)
  - Cross-domain true occupancy bound (`true_used <= DEPTH`) and credit pessimism (`wfree <= DEPTH - true_used`, `ravail <= true_used`)
- **`cdc_req_ack_sva`** (5 assertions, 2 covers):
  - `src_ready == (req_tgl_q == ack_tgl_sync)`
  - Payload and toggle stability while in flight (`(req_tgl_q != ack_tgl_sync) |=> $stable(data_q) && $stable(req_tgl_q)`)
  - Source accept latches `src_data` and toggles `req_tgl_q`
  - `dst_valid` strictly a 1-cycle pulse (`dst_valid |=> !dst_valid`)
  - Destination captures exact `$past(data_q)` and updates `ack_tgl_q`
- **`rst_sync_sva`** (3 assertions, 1 cover):
  - `rst_n == 0` while `!arst_n`
  - 2-FF stage delay (`!rst_meta_q |=> !rst_n`)
  - Synchronous rising edge (`$rose(rst_n) |-> arst_n && $past(arst_n) && $past(rst_meta_q)`)

---

## 4. Verification Results

### 4.1 Executed Locally (Open-Source Toolchain)

All checks below were executed locally with `source scripts/env.sh` (Verilator 5.055 devel, Icarus Verilog 14.0, Yosys 0.72+162 with built-in `read_slang`, SymbiYosys + Yices 2.8.0, slang 12.1.0, cocotb 2.1.0).

#### Lint & Synthesizability (`make lint-cdc`)
| Check | Scope | Result |
|---|---|---|
| `verilator --lint-only -Wall --assert` | Normal + `-DCDC_JITTER`, all 4 RTL modules + `cdc_sva.sv` | **PASS** (0 errors, 0 warnings) |
| `slang --lint-only` | Normal + `-DCDC_JITTER`, all 4 RTL modules + `cdc_sva.sv` | **PASS** (0 errors, 0 warnings) |
| `iverilog -g2012 -Wall` | Normal + `-DCDC_JITTER`, all 4 RTL modules + `cdc_sva.sv` | **PASS** (0 errors, 0 warnings) |
| `yosys read_slang -DSYNTHESIS; proc; check -assert` | All 4 RTL modules | **PASS** (0 problems) |

#### SymbiYosys Formal Proofs (`make formal-cdc`)
All formal harnesses run with `multiclock on` (`clk2fflogic`) and `read_slang -DFORMAL` using `smtbmc yices`, exploring **all possible clock frequency ratios and phase alignments**, with `rst_sync` instantiated per domain to prove RDC startup safety simultaneously.

| Proof Suite (`.sby`) | Task | Engine / Depth | Properties Proven / Covered | Result |
|---|---|---|---|---|
| `rst_sync_formal.sby` | `prove` | `smtbmc yices`, k-induction (d=12) | Async assert (`!arst_n -> !rst_n` even between `clk` edges), exact 2-FF sync deassert | **PASS** (unbounded k-induction) |
| `rst_sync_formal.sby` | `cover` | `smtbmc yices` (d=24) | Deassert (step 5), async mid-cycle assert with `clk==0` (step 8), re-recovery (step 11) | **PASS** |
| `cdc_req_ack_formal.sby` | `prove` | `smtbmc yices`, k-induction (d=15) | 6-stage toggle-ring invariant, `data_q` stability in flight, 1-cycle `dst_valid` pulse, exact data match, zero lost/duplicate transfers (`tx == rx + inflight`), RDC startup skew | **PASS** (unbounded k-induction) |
| `cdc_req_ack_formal.sby` | `cover` | `smtbmc yices` (d=40) | ≥2 back-to-back handshakes with distinct non-zero payloads (step 22) | **PASS** |
| `async_fifo_formal.sby` | `prove` | `smtbmc yices`, k-induction (d=15) | Gray 1-bit transition, full pointer-chain ordering (`r_sync <= r_meta <= r <= w_sync <= w_meta <= w`), no overflow/underflow, `wfree`/`ravail` bounds & DMA credit pessimism (`wfree <= DEPTH - true_used`, `ravail <= true_used`), full shadow memory & ZipCPU 2-value ordering contract, RDC startup skew | **PASS** (unbounded k-induction) |
| `async_fifo_formal.sby` | `cover` | `smtbmc yices` (d=45) | Full reached (step 13); full → drain empty after `>= DEPTH + 2` pops / pointer wraparound (step 30) | **PASS** |

#### Dual-Clock + Jitter Simulation (`make test-cdc` with `SIM=verilator` and `SIM=icarus`)
| Pytest Suite | Cocotb Tests | Scenarios Covered | `SIM=verilator` (+ live `--assert` SVA) | `SIM=icarus` (4-state) |
|---|---|---|---|---|
| `test_rst_sync` | 3 | Async assert mid-cycle, 7 deassert phases, glitch re-assert after 1 edge | **PASS** (3/3) | **PASS** (3/3) |
| `test_cdc_req_ack` | 4 | 100/333 MHz, 333/100 MHz, 200/150 MHz + random phase, mid-flight reset | **PASS** (4/4) | **PASS** (4/4) |
| `test_cdc_req_ack_jitter` (`-DCDC_JITTER`) | 4 | Same 4 scenarios with random 0/1-cycle sync metastability jitter (E44) | **PASS** (4/4) | **PASS** (4/4) |
| `test_async_fifo` | 6 | Reset/FWFT/full/empty boundaries, 100w/333r, 333w/100r (E25), 200w/150r, 150w/200r (400 words = 12.5× DEPTH each), mid-stream reset (E27) | **PASS** (6/6) | **PASS** (6/6) |
| `test_async_fifo_jitter` (`-DCDC_JITTER`) | 6 | Same 6 scenarios with random synchronizer jitter injection (E44) | **PASS** (6/6) | **PASS** (6/6) |

### 4.2 Scripted for UIUC SAED32 VM (Not Executed Locally)
Commercial EDA signoff checks for these primitives (DC synthesis with `set_dont_touch` on `meta_q*`/`sync_q*`, PrimeTime CDC `set_max_delay -ignore_clock_latency` + Gray-bit skew report, VCS SDF GLS with `noTiming` on synchronizer first-stage flops, and SpyGlass CDC lint if available) are scripted in Milestone M5 (`flow/`) and have **not** been executed in this sandbox because commercial tools and SAED32 libraries are absent here.
