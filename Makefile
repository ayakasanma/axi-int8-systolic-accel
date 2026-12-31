# =============================================================================
# axi-int8-systolic-accel — top-level Makefile
#
# Generic targets live here. Each milestone/area adds its own targets in
# mk/<area>.mk and registers them with the aggregate lists below, so parallel
# work never edits this file. For example, mk/core.mk:
#     UNIT_TARGETS += test-core
#     test-core: ; ...
# Every recipe that needs tools should prefix with $(ENV), which sources
# scripts/env.sh so a fresh shell works too.
# =============================================================================
SHELL     := /bin/bash
ROOT      := $(abspath $(dir $(firstword $(MAKEFILE_LIST))))
ENV       := source $(ROOT)/scripts/env.sh >/dev/null 2>&1 &&
SIM       ?= verilator
export SIM

# Aggregate target lists (appended to by mk/*.mk)
LINT_TARGETS   ?=
UNIT_TARGETS   ?=
E2E_TARGETS    ?=
FORMAL_TARGETS ?=
SYNTH_TARGETS  ?=
CLEAN_TARGETS  ?=

.DEFAULT_GOAL := help
.PHONY: help env-check lint test-unit test-e2e formal synth-yosys clean

-include $(sort $(wildcard $(ROOT)/mk/*.mk))

# run_agg <name> <target-list>: run registered sub-targets, or say none exist yet
define run_agg
	@if [ -n "$(strip $(2))" ]; then \
	  $(MAKE) --no-print-directory -C $(ROOT) $(2); \
	else \
	  echo "$(1): not yet implemented (no targets registered; add them via mk/<area>.mk)"; \
	fi
endef

help: ## Show this help
	@echo "axi-int8-systolic-accel — available targets:"
	@grep -hE '^[a-zA-Z0-9_.-]+:.*?## ' $(MAKEFILE_LIST) | \
	  awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'
	@echo "Variables: SIM=$(SIM) (verilator|icarus)"
	@echo "Registered: LINT=[$(strip $(LINT_TARGETS))] UNIT=[$(strip $(UNIT_TARGETS))] E2E=[$(strip $(E2E_TARGETS))] FORMAL=[$(strip $(FORMAL_TARGETS))] SYNTH=[$(strip $(SYNTH_TARGETS))]"

env-check: ## Print tool versions; fail if Verilator < 5.036 or cocotb-config isn't from .venv
	@bash $(ROOT)/scripts/env_check.sh

lint: ## Lint RTL (runs every target in LINT_TARGETS)
	$(call run_agg,lint,$(LINT_TARGETS))

test-unit: ## Per-block cocotb unit tests, SIM=verilator|icarus (runs UNIT_TARGETS)
	$(call run_agg,test-unit,$(UNIT_TARGETS))

test-e2e: ## End-to-end AXI GEMM tests vs NumPy golden (runs E2E_TARGETS)
	$(call run_agg,test-e2e,$(E2E_TARGETS))

formal: ## SymbiYosys formal proofs (runs FORMAL_TARGETS)
	$(call run_agg,formal,$(FORMAL_TARGETS))

synth-yosys: ## Open-source Yosys (read_slang) synthesis (runs SYNTH_TARGETS)
	$(call run_agg,synth-yosys,$(SYNTH_TARGETS))

clean: ## Remove simulation / build artefacts (+ CLEAN_TARGETS)
	@find $(ROOT) -path $(ROOT)/.venv -prune -o \
	  \( -name sim_build -o -name 'sim_build_*' -o -name __pycache__ -o -name .pytest_cache \) -type d -print0 | xargs -0r rm -rf
	@find $(ROOT) -path $(ROOT)/.venv -prune -o \
	  \( -name '*.vcd' -o -name '*.fst' -o -name results.xml \) -type f -print0 | xargs -0r rm -f
	@rm -rf $(ROOT)/build
	@if [ -n "$(strip $(CLEAN_TARGETS))" ]; then $(MAKE) --no-print-directory -C $(ROOT) $(CLEAN_TARGETS); fi
	@echo "clean: done"
