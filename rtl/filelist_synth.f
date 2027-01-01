// Synthesizable RTL filelist for tpu_top (paths relative to repo root).
// Excludes tb/models/saed32_sram_stub.v (DC/ICC2/PT use vendor .db/.ndm) and SVA files.
rtl/pkg/tpu_pkg.sv
rtl/mem/sram_sp.sv
rtl/cdc/sync_2ff.sv
rtl/cdc/rst_sync.sv
rtl/cdc/cdc_req_ack.sv
rtl/cdc/async_fifo.sv
rtl/core/icg_cell.sv
rtl/core/pe.sv
rtl/core/skew_buf.sv
rtl/core/deskew_buf.sv
rtl/core/systolic_array.sv
rtl/core/acc_buf.sv
rtl/core/ppu.sv
rtl/core/buf_fill.sv
rtl/core/out_drain.sv
rtl/core/tpu_ctrl.sv
rtl/core/tpu_core.sv
rtl/axi/axi4_lite_csr.sv
rtl/axi/axi4_dma.sv
rtl/axi/tpu_bus_side.sv
rtl/top/tpu_top.sv
