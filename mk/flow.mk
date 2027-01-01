# =============================================================================
# mk/flow.mk — Commercial SAED32 Flow Lint & Convenience Targets (Milestone M5)
#
# Registers `lint-flow` in root `LINT_TARGETS` so `make lint` validates all
# commercial flow Tcl/SDC scripts, shell scripts, Day-0 discovery, QoR parsers,
# and headless KLayout rendering offline in the local environment.
# =============================================================================

LINT_TARGETS  += lint-flow
CLEAN_TARGETS += clean-flow

.PHONY: lint-flow clean-flow flow-day0 flow-help

lint-flow: ## Validate commercial flow scripts offline (bash -n, tcl_lint.tcl, pytest)
	$(ENV) $(MAKE) --no-print-directory -C $(ROOT)/flow lint-flow

flow-day0: ## Run Day-0 SAED32 environment & collateral discovery (UIUC VM or DRY_RUN=1)
	$(ENV) $(MAKE) --no-print-directory -C $(ROOT)/flow day0

flow-help: ## Show all SAED32 commercial flow targets under flow/Makefile
	@$(MAKE) --no-print-directory -C $(ROOT)/flow help

clean-flow: ## Remove generated flow/runs and flow/reports artifacts
	@$(MAKE) --no-print-directory -C $(ROOT)/flow clean
