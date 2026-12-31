# Dual-Clock AXI4 INT8 8×8 Weight-Stationary Systolic Array Accelerator

RTL-to-GDS project for a small AI accelerator. The target library is **SAED32**. The design includes:

- **8×8 INT8 weight-stationary systolic array** (64 MACs). The array is ICG-gated, and a **PPU** (bias + requant + ReLU) follows it.
- **AXI4-Lite CSR slave** (shape, addresses, start, IRQ) and an **AXI4 master DMA** (INCR bursts, 4 KB-boundary safe, WSTRB).
- **Dual clock domains**: `bus_clk` (100–200 MHz) and `core_clk` (300–500 MHz). They are joined by a **CDC boundary** with Gray-code async FIFOs, a req/ack handshake, 2-FF synchronizers and reset synchronizers.
- **4 ping-pong SRAM macros** (Act0, Act1, Wgt, Out) that hide DMA latency through double-buffering.
- Verification uses **cocotb** (Verilator + Icarus) and is **bit-exact** against a NumPy golden model. Assertions are written in **SVA**, and **SymbiYosys** formal covers the CDC/FIFO/CSR blocks.
- Back end: synthesis → floorplan (4-macro placement) → CTS → route → MMMC STA → SDF GLS → LEC → DRC/LVS.

```text
  [bus_clk domain: 100–200 MHz]          │ CDC Boundary │         [core_clk domain: 300–500 MHz]
                                         │              │
  AXI4-Lite Slave ──► CSR RegFile ───────┼─► Req/Ack ───┼──► Tile/Compute FSM (tpu_ctrl)
                      (IRQ, shape, addr) │  2-FF Sync   │         │
                                         │  Reset Sync  │         ▼
  AXI4 Master DMA ──► Burst R/W Engine ──┼─► Gray-Code ─┼──► Ping-Pong SRAM Macros (×4)
  (INCR burst, 4KB                       │  Async FIFOs │    [Act0, Act1, Wgt, Out]
   safe, WSTRB)                          │  (In / Out)  │         │
                                         │              │         ▼
                                         │              │    8×8 INT8 Weight-Stationary
                                         │              │    Systolic Array (ICG-gated)
                                         │              │         │
                                         │              │         ▼
                                         │              │    PPU (Bias + Requant + ReLU)
```

## STATUS

> **Honesty policy:** every result in this repo says which environment produced it.
> Commercial tools (Synopsys DC/PT/Formality/VCS, Cadence Innovus or Synopsys ICC2,
> Calibre/ICV) and the SAED32 PDK are **not available** in the open-source dev
> environment. Those flows are **scripted** here, run on the UIUC VM, and get no
> claimed results until logs from that VM are committed.

| Area | Executed here (open-source) | Scripted for UIUC VM (not executed here) |
|---|---|---|
| Environment | ✅ OSS CAD Suite 20261231 toolchain, Python venv, `make env-check` (M0) | Day-0 SAED32 / tool inventory check |
| RTL (SystemVerilog) | ⏳ planned (M1) | — |
| Unit + E2E simulation | ⏳ Verilator 5.055 + Icarus 14, cocotb 2.1 + cocotbext-axi, NumPy golden | VCS RTL / SDF gate-level sim |
| SVA / formal | ⏳ Verilator SVA, SymbiYosys (yices/boolector/abc pdr) | VC Formal (optional) |
| Lint | ⏳ Verilator `-Wall`, slang, Verible | SpyGlass CDC/RDC (if available) |
| Synthesis | ⏳ Yosys 0.72 + `read_slang` (generic cells) | Design Compiler on SAED32 (multi-clock SDC, ICG on/off, Multi-Vt) |
| Equivalence | ⏳ EQY (RTL vs Yosys netlist) | Formality RTL-vs-gate / RTL-vs-post-route |
| PnR / STA | ⏳ OpenROAD + OpenSTA on an open PDK (stand-in) | Innovus or ICC2 + PrimeTime MMMC (SS setup / FF hold), SAIF power |
| Signoff | — | Calibre/ICV DRC & LVS, GDSII |

Legend: ✅ done and reproducible here · ⏳ planned / in progress · — not applicable.

## Repository layout

```text
rtl/{pkg,core,mem,cdc,axi,top,sva}   SystemVerilog sources (package, PE/array/PPU/ctrl, SRAM wrappers, CDC, AXI, top, SVA binds)
tb/{common,golden,unit}              cocotb helpers, NumPy golden model, per-block unit tests
tests/e2e/                           end-to-end AXI-driven GEMM tests
formal/                              SymbiYosys jobs
flow/                                synthesis / PnR / STA scripts (open-source + UIUC-VM Synopsys/Cadence)
sw/                                  host-side driver / test-vector generation
docs/                                spec, verification plan, results
scripts/                             bootstrap.sh, env.sh, env_check.sh
mk/                                  per-area Makefile fragments (included by the root Makefile; see mk/README.md)
```

## Quickstart

```bash
# one-time: install the toolchain into /opt/eda (needs sudo for apt) and create .venv
./scripts/bootstrap.sh            # idempotent; SKIP_PD=1 skips OpenROAD/KLayout

# every shell
source scripts/env.sh             # OSS CAD Suite first in PATH, then activates .venv
make env-check                    # prints tool versions; fails if Verilator < 5.036
make help                         # list targets (lint, test-unit, test-e2e, formal, synth-yosys, clean)
```

Pinned toolchain: OSS CAD Suite `20261231` (Verilator 5.055, Icarus 14.0, Yosys 0.72 + slang, SBY/EQY,
Yices/Boolector/Z3/Bitwuzla), Verible v0.0-4318, sv2v v0.0.13, svlint v0.9.5, OpenROAD 26Q2-1164 / OpenSTA,
KLayout 0.28.16. Python 3.12: cocotb 2.1.0, cocotb-bus 0.3.0, cocotbext-axi 0.1.28, numpy 2.6.0, pytest 9.2.0, pyuvm 5.0.0.

## License

MIT — see [LICENSE](LICENSE).
