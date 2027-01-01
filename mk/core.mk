# =============================================================================
# mk/core.mk — Milestone M1 (tpu_core) lint & unit test targets
# =============================================================================

CORE_RTL_FILES := \
	$(ROOT)/rtl/pkg/tpu_pkg.sv \
	$(ROOT)/tb/models/saed32_sram_stub.v \
	$(ROOT)/rtl/mem/sram_sp.sv \
	$(ROOT)/rtl/core/icg_cell.sv \
	$(ROOT)/rtl/core/pe.sv \
	$(ROOT)/rtl/core/skew_buf.sv \
	$(ROOT)/rtl/core/deskew_buf.sv \
	$(ROOT)/rtl/core/systolic_array.sv \
	$(ROOT)/rtl/core/acc_buf.sv \
	$(ROOT)/rtl/core/ppu.sv \
	$(ROOT)/rtl/core/buf_fill.sv \
	$(ROOT)/rtl/core/out_drain.sv \
	$(ROOT)/rtl/core/tpu_ctrl.sv \
	$(ROOT)/rtl/core/tpu_core.sv \
	$(ROOT)/rtl/sva/core_sva.sv

LINT_TARGETS += lint-core
UNIT_TARGETS += test-core

.PHONY: lint-core test-core

lint-core: ## Lint M1 compute core RTL + SVA + SRAM stub (Verilator -Wall & slang)
	$(ENV) verilator --lint-only -Wall --assert --top-module tpu_core $(CORE_RTL_FILES)
	$(ENV) verilator --lint-only -Wall --assert -DICG_AS_ENABLE --top-module tpu_core $(CORE_RTL_FILES)
	$(ENV) slang --top tpu_core $(CORE_RTL_FILES)
	$(ENV) slang -DICG_AS_ENABLE --top tpu_core $(CORE_RTL_FILES)
	$(ENV) slang -DSYNTHESIS --top tpu_core $(CORE_RTL_FILES)
	@echo "lint-core: PASS (0 errors, 0 warnings)"

test-core: ## Run M1 tpu_core cocotb unit test suite (SIM=verilator|icarus)
	$(ENV) SIM=$(SIM) pytest -v $(ROOT)/tb/unit/core
