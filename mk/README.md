# mk/ — per-area Makefile fragments

The root `Makefile` runs `-include mk/*.mk` (in sorted order). Each milestone or area owns
**one** fragment, so parallel work never touches the same file:

| Fragment (suggested) | Owner / area |
|---|---|
| `mk/core.mk`   | PE / systolic array / PPU / tpu_ctrl unit tests |
| `mk/cdc.mk`    | async FIFO, req/ack, reset sync (unit + formal) |
| `mk/axi.mk`    | AXI4-Lite CSR, AXI4 DMA |
| `mk/top.mk`    | top-level integration + e2e |
| `mk/lint.mk`   | Verilator / slang / Verible lint |
| `mk/synth.mk`  | Yosys synthesis, EQY |
| `mk/flow.mk`   | OpenROAD/OpenSTA, UIUC-VM script packaging |

## Contract

1. Define your concrete targets (e.g. `test-cdc`). Add `## description` after the colon
   if you want them listed by `make help`.
2. Register them with the aggregate lists so the generic targets pick them up:

   ```make
   LINT_TARGETS   += lint-rtl
   UNIT_TARGETS   += test-cdc
   E2E_TARGETS    += test-e2e-gemm
   FORMAL_TARGETS += formal-cdc
   SYNTH_TARGETS  += synth-top
   CLEAN_TARGETS  += clean-cdc
   .PHONY: test-cdc formal-cdc
   ```

3. Do not redefine the root targets (`help env-check lint test-unit test-e2e formal synth-yosys clean`).
4. Prefix tool commands with `$(ENV)`, which sources `scripts/env.sh`. Use `$(ROOT)` for
   absolute paths and honour `$(SIM)` (`verilator` | `icarus`).
