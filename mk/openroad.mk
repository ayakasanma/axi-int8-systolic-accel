# =============================================================================
# mk/openroad.mk — Milestone M6: Open-Source PDK Shadow Flow (Nangate45)
#
# Registers `openroad-shadow` (standalone full RTL-to-GDS target) and
# `clean-openroad` in CLEAN_TARGETS. Deliberately NOT added to LINT_TARGETS,
# UNIT_TARGETS, or SYNTH_TARGETS so `make lint`, `make test-unit`, and
# `make synth-yosys` remain fast!
# =============================================================================

CLEAN_TARGETS += clean-openroad

.PHONY: openroad-shadow openroad-help clean-openroad

openroad-shadow: ## Run Open-Source PDK Shadow Flow (Yosys+OpenROAD+OpenSTA+KLayout on Nangate45)
	$(ENV) $(MAKE) --no-print-directory -C $(ROOT)/flow/openroad all

openroad-help: ## Show all OpenROAD shadow flow sub-targets
	@$(MAKE) --no-print-directory -C $(ROOT)/flow/openroad help

clean-openroad: ## Clean generated OpenROAD shadow flow build outputs
	@$(MAKE) --no-print-directory -C $(ROOT)/flow/openroad clean
