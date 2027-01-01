# Documentation Index (`docs/`)

All engineering specifications, verification reports, physical-design flow guides, and rendered layout figures for **`axi-int8-systolic-accel`**:

| Document | Scope |
|---|---|
| [`spec.md`](spec.md) | Complete microarchitecture specification: dual-clock architecture, AXI4-Lite CSR register map, AXI4 Master DMA & 4KB burst rules, DRAM tensor layouts, single-rounding INT64 requantization formula, 4-buffer SRAM mapping (`8 × SRAM1RW512x32`), ICG domains, and CDC contracts |
| [`core.md`](core.md) | M1 Compute Core (`tpu_core`, `systolic_array`, `pe`, `ppu`, `tpu_ctrl`, `sram_sp`, `icg_cell`) microarchitecture and unit verification |
| [`cdc.md`](cdc.md) | M2 CDC & RDC primitives (`sync_2ff`, `rst_sync`, `cdc_req_ack`, `async_fifo`), SDC hook names, SymbiYosys unbounded formal proofs, and `CDC_JITTER` simulation results |
| [`axi.md`](axi.md) | M3 AXI Bus Side (`axi4_lite_csr`, `axi4_dma`, `tpu_bus_side`), credit-based anti-deadlock architecture, AXI SVA, formal 4KB splitter proof, and unit tests |
| [`verification.md`](verification.md) | M4 Full-system verification report: 70 live SVA, SymbiYosys formal table, Ping-Pong MAC utilization A/B measurements, 3-layer INT8 Tiny-CNN demo, and Yosys full-chip synthesis sanity |
| [`e2e_audit.md`](e2e_audit.md) | M7 Independent opaque-box E2E audit report (Tiers 1–5, 48/48 tests PASS, full `F1–F68` and `E1–E27` coverage matrices) |
| [`flow.md`](flow.md) | M5 Commercial SAED32 RTL-to-GDS flow guide for the UIUC VM (Day-0 discovery, Decision D11 CDC SDC, DC, Formality, VCS SDF-GLS/SAIF, ICC2 primary + Innovus conditional, PrimeTime MMMC/PX, ICV DRC/LVS) |
| [`experiments.md`](experiments.md) | Controlled Experiments 1–3 methodology (Floorplan A/B, ICG + Multi-Vt SAIF Power, MMMC Setup/Hold Closure) and CXL → SAED32 interview narrative |
| [`openroad_shadow.md`](openroad_shadow.md) | M6 Executed Open-Source PD Shadow Flow report (Yosys + OpenROAD + OpenRCX + OpenSTA + KLayout on Nangate45 + synthetic `SRAM1RW512x32` abstracts) |
| [`img/`](img/) | High-resolution full-chip GDSII renders from the OpenROAD Nangate45 shadow flow (`floorplan_a_clustered_layout.png`, `floorplan_b_symmetric_layout.png`, `exp1_comparison_summary.png`) |
