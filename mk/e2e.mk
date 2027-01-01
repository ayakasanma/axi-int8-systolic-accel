# =============================================================================
# mk/e2e.mk — Milestone M7: Independent Opaque-Box E2E Verification &
#             Adversarial Hardening Suite (tests/e2e/)
# =============================================================================

E2E_TARGETS   += test-e2e-suite
CLEAN_TARGETS += clean-e2e

.PHONY: test-e2e-suite clean-e2e

test-e2e-suite: ## Run full independent opaque-box E2E suite (Tiers 1-5: Verilator default/CDC_JITTER/ICG_AS_ENABLE + Icarus 4-state)
	$(ENV) pytest -v -s $(ROOT)/tests/e2e/test_e2e_runner.py

clean-e2e: ## Clean M7 E2E simulation build artifacts and XML results
	@rm -rf $(ROOT)/tests/e2e/sim_build_* $(ROOT)/tests/e2e/*.result.xml $(ROOT)/tests/e2e/__pycache__
