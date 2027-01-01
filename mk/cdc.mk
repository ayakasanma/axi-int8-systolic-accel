# =============================================================================
# mk/cdc.mk — Milestone M2: CDC & RDC Primitives (lint, formal, unit tests)
# =============================================================================

CDC_RTL_SRCS := \
	$(ROOT)/rtl/cdc/sync_2ff.sv \
	$(ROOT)/rtl/cdc/rst_sync.sv \
	$(ROOT)/rtl/cdc/cdc_req_ack.sv \
	$(ROOT)/rtl/cdc/async_fifo.sv

CDC_SVA_SRCS := $(ROOT)/rtl/sva/cdc_sva.sv

LINT_TARGETS   += lint-cdc
FORMAL_TARGETS += formal-cdc
UNIT_TARGETS   += test-cdc
CLEAN_TARGETS  += clean-cdc

.PHONY: lint-cdc formal-cdc test-cdc clean-cdc

lint-cdc: ## Lint CDC RTL + SVA with Verilator, slang, Icarus, and Yosys (normal & CDC_JITTER)
	@$(ENV) set -euo pipefail; \
	echo "[lint-cdc] Verilator --lint-only -Wall --assert (normal & CDC_JITTER)"; \
	verilator --lint-only -Wall --top-module sync_2ff $(CDC_RTL_SRCS); \
	verilator --lint-only -Wall -DCDC_JITTER --top-module sync_2ff $(CDC_RTL_SRCS); \
	for top in rst_sync cdc_req_ack async_fifo; do \
	  verilator --lint-only -Wall --assert --top-module $$top $(CDC_RTL_SRCS) $(CDC_SVA_SRCS); \
	  verilator --lint-only -Wall --assert -DCDC_JITTER --top-module $$top $(CDC_RTL_SRCS) $(CDC_SVA_SRCS); \
	done; \
	echo "[lint-cdc] slang --lint-only (normal & CDC_JITTER)"; \
	slang --lint-only --top sync_2ff --top rst_sync --top cdc_req_ack --top async_fifo $(CDC_RTL_SRCS) $(CDC_SVA_SRCS); \
	slang --lint-only -DCDC_JITTER --top sync_2ff --top rst_sync --top cdc_req_ack --top async_fifo $(CDC_RTL_SRCS) $(CDC_SVA_SRCS); \
	echo "[lint-cdc] iverilog -g2012 -Wall (normal & CDC_JITTER)"; \
	ivl_tmp=$$(mktemp); \
	trap 'rm -f "$$ivl_tmp"' EXIT; \
	iverilog -g2012 -Wall -o "$$ivl_tmp" $(CDC_RTL_SRCS) $(CDC_SVA_SRCS); \
	iverilog -g2012 -Wall -DCDC_JITTER -o "$$ivl_tmp" $(CDC_RTL_SRCS) $(CDC_SVA_SRCS); \
	echo "[lint-cdc] yosys read_slang synth check"; \
	for top in sync_2ff rst_sync cdc_req_ack async_fifo; do \
	  yosys -q -p "read_slang -DSYNTHESIS --top $$top $(CDC_RTL_SRCS); hierarchy -top $$top; proc; check -assert"; \
	done; \
	echo "[lint-cdc] PASS"

formal-cdc: ## Run SymbiYosys formal proofs (prove + cover) for rst_sync, cdc_req_ack, async_fifo
	@$(ENV) set -euo pipefail; \
	for sbyfile in rst_sync_formal.sby cdc_req_ack_formal.sby async_fifo_formal.sby; do \
	  echo "[formal-cdc] sby -f $$sbyfile"; \
	  (cd "$(ROOT)/formal/cdc" && sby -f "$$sbyfile"); \
	done; \
	echo "[formal-cdc] PASS"

test-cdc: ## Run cocotb dual-clock unit + CDC_JITTER tests for CDC primitives (SIM=$(SIM))
	@$(ENV) SIM=$(SIM) pytest -v $(ROOT)/tb/unit/cdc/test_cdc_runner.py

clean-cdc:
	@rm -rf $(ROOT)/formal/cdc/*_prove $(ROOT)/formal/cdc/*_cover \
	        $(ROOT)/formal/cdc/*_bmc $(ROOT)/formal/cdc/*_formal \
	        $(ROOT)/tb/unit/cdc/sim_build $(ROOT)/tb/unit/cdc/*.result.xml
