# =============================================================================
# mk/axi.mk — Milestone M3: AXI Bus Side (tpu_bus_side) targets
# =============================================================================

AXI_RTL_SRCS := \
	$(ROOT)/rtl/axi/axi4_lite_csr.sv \
	$(ROOT)/rtl/axi/axi4_dma.sv \
	$(ROOT)/rtl/axi/tpu_bus_side.sv

AXI_SVA_SRCS := \
	$(ROOT)/rtl/sva/axi_sva.sv

AXI_FORMAL_BUILD := $(ROOT)/build/formal_axi

LINT_TARGETS   += lint-axi
FORMAL_TARGETS += formal-axi
UNIT_TARGETS   += test-axi
CLEAN_TARGETS  += clean-axi

.PHONY: lint-axi formal-axi test-axi clean-axi

lint-axi: ## Lint M3 AXI RTL and SVA with Verilator -Wall and slang
	$(ENV) verilator --lint-only -Wall --timing --top-module tpu_bus_side $(AXI_RTL_SRCS)
	$(ENV) verilator --lint-only -Wall --assert --top-module axi_sva $(AXI_SVA_SRCS)
	$(ENV) slang --lint-only -Weverything --top tpu_bus_side $(AXI_RTL_SRCS)
	$(ENV) slang --lint-only --top axi_sva $(AXI_SVA_SRCS)
	@echo "lint-axi: PASS (Verilator -Wall + slang -Weverything: 0 errors, 0 warnings)"

formal-axi: ## Run SymbiYosys formal proofs for axi4_lite_csr and axi4_dma 4KB splitter
	@mkdir -p $(AXI_FORMAL_BUILD)
	$(ENV) cd $(ROOT)/formal/axi && sby -f --prefix $(AXI_FORMAL_BUILD)/csr axi4_lite_csr.sby
	$(ENV) cd $(ROOT)/formal/axi && sby -f --prefix $(AXI_FORMAL_BUILD)/dma axi4_dma.sby
	@echo "formal-axi: PASS (axi4_lite_csr prove+cover, axi4_dma bmc+cover)"

test-axi: ## Run M3 cocotb + cocotbext-axi unit tests (SIM=verilator|icarus)
	$(ENV) SIM=$(SIM) pytest -v $(ROOT)/tb/unit/axi/test_runner.py

clean-axi: ## Clean M3 formal and simulation build artifacts
	@rm -rf $(AXI_FORMAL_BUILD) $(ROOT)/tb/unit/axi/sim_build_*
