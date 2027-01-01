# =============================================================================
# mk/top.mk — Milestone M4: Top Integration (tpu_top), Full-System Verification,
#             Open-Source Yosys Synthesis Sanity (F65), and Vendor SRAM Hook (F45)
# =============================================================================

LINT_TARGETS  += lint-top
SYNTH_TARGETS += synth-top
UNIT_TARGETS  += test-top
CLEAN_TARGETS += clean-top

SAED32_SRAM_V ?=
VENDOR_SIM    ?= iverilog

.PHONY: lint-top synth-top test-top test-top-gls sim-vendor-sram clean-top

lint-top: ## Lint full tpu_top + all SVA binds (Verilator -Wall --assert, slang, iverilog)
	@$(ENV) set -euo pipefail; \
	cd "$(ROOT)"; \
	echo "[lint-top] Verilator --lint-only -Wall --assert (default, ICG_AS_ENABLE, CDC_JITTER)"; \
	verilator --lint-only -Wall --assert --top-module tpu_top -f rtl/filelist_sim.f -f rtl/filelist_sva.f; \
	verilator --lint-only -Wall --assert -DICG_AS_ENABLE --top-module tpu_top -f rtl/filelist_sim.f -f rtl/filelist_sva.f; \
	verilator --lint-only -Wall --assert -DCDC_JITTER --top-module tpu_top -f rtl/filelist_sim.f -f rtl/filelist_sva.f; \
	echo "[lint-top] slang --lint-only (default, ICG_AS_ENABLE, CDC_JITTER, SYNTHESIS)"; \
	slang --lint-only --top tpu_top -f rtl/filelist_sim.f -f rtl/filelist_sva.f; \
	slang --lint-only -DICG_AS_ENABLE --top tpu_top -f rtl/filelist_sim.f -f rtl/filelist_sva.f; \
	slang --lint-only -DCDC_JITTER --top tpu_top -f rtl/filelist_sim.f -f rtl/filelist_sva.f; \
	slang --lint-only -DSYNTHESIS --top tpu_top -f rtl/filelist_sim.f -f rtl/filelist_sva.f; \
	echo "[lint-top] iverilog -g2012 -Wall syntax & elaboration check"; \
	ivl_tmp=$$(mktemp); \
	trap 'rm -f "$$ivl_tmp"' EXIT; \
	SIM_SRCS=$$(grep -Ev '^[[:space:]]*(//|#|$$)' rtl/filelist_sim.f); \
	SVA_SRCS=$$(grep -Ev '^[[:space:]]*(//|#|$$)' rtl/filelist_sva.f); \
	iverilog -g2012 -Wall -s tpu_top -o "$$ivl_tmp" $$SIM_SRCS $$SVA_SRCS; \
	echo "[lint-top] PASS (0 errors, 0 warnings)"

synth-top: ## Open-source Yosys 0.72 read_slang synthesis sanity of full tpu_top (F65)
	@$(ENV) set -euo pipefail; \
	cd "$(ROOT)"; \
	mkdir -p build; \
	bb_sv=$$(mktemp --suffix=.sv); \
	trap 'rm -f "$$bb_sv"' EXIT; \
	printf '%s\n' \
	  '(* blackbox *) module SRAM1RW512x32 (input wire [8:0] A, input wire CE, input wire WEB, input wire OEB, input wire CSB, input wire [31:0] I, output wire [31:0] O); endmodule' \
	  '(* blackbox *) module SRAM1RW256x32 (input wire [7:0] A, input wire CE, input wire WEB, input wire OEB, input wire CSB, input wire [31:0] I, output wire [31:0] O); endmodule' \
	  '(* blackbox *) module icg_cell (input wire clk, input wire en, input wire te, output wire gclk); endmodule' \
	  > "$$bb_sv"; \
	SYNTH_SRCS=$$(grep -Ev '^[[:space:]]*(//|#|$$)' rtl/filelist_synth.f | grep -v 'rtl/core/icg_cell.sv' | tr '\n' ' '); \
	echo "[synth-top] Running Yosys read_slang -DSYNTHESIS + synth -top tpu_top -flatten + check -assert"; \
	yosys -l build/yosys_tpu_top.log -p "read_slang -DSYNTHESIS --top tpu_top $$bb_sv $$SYNTH_SRCS; hierarchy -check -top tpu_top; synth -top tpu_top -flatten; check -assert; tee -o build/yosys_tpu_top_stat.txt stat" >/dev/null; \
	cat build/yosys_tpu_top_stat.txt; \
	if grep -q '\$$_DLATCH_' build/yosys_tpu_top_stat.txt; then \
	  echo "[synth-top] FAIL: unintended latches inferred outside icg_cell!" >&2; \
	  exit 1; \
	fi; \
	grep -q 'SRAM1RW512x32' build/yosys_tpu_top_stat.txt; \
	grep -q 'icg_cell' build/yosys_tpu_top_stat.txt; \
	echo "[synth-top] PASS (0 problems, 0 unintended latches, stat -> build/yosys_tpu_top_stat.txt)"

test-top-gls: ## Run standalone SV self-checking GLS/RTL testbench tb_tpu_gls with SRAM stub
	@$(ENV) set -euo pipefail; \
	cd "$(ROOT)"; \
	mkdir -p build; \
	SIM_SRCS=$$(grep -Ev '^[[:space:]]*(//|#|$$)' rtl/filelist_sim.f); \
	iverilog -g2012 -s tb_tpu_gls -o build/tb_tpu_gls.vvp $$SIM_SRCS tb/top/tb_tpu_gls.sv; \
	vvp build/tb_tpu_gls.vvp | tee build/tb_tpu_gls.log; \
	grep -q "TEST PASSED" build/tb_tpu_gls.log; \
	echo "[test-top-gls] PASS"

test-top: test-top-gls ## Run full-system tpu_top cocotb suite (Verilator default/CDC_JITTER/ICG_AS_ENABLE + Icarus 4-state)
	$(ENV) pytest -v -s $(ROOT)/tb/top/test_top_runner.py

sim-vendor-sram: ## Compile & run tpu_top with vendor SAED32 SRAM model (F45): pass SAED32_SRAM_V=/path/to/saed32sram.v
	@$(ENV) set -euo pipefail; \
	cd "$(ROOT)"; \
	if [ -z "$(SAED32_SRAM_V)" ] || [ ! -f "$(SAED32_SRAM_V)" ]; then \
	  echo "Usage: make sim-vendor-sram SAED32_SRAM_V=/path/to/saed32sram.v [VENDOR_SIM=iverilog|vcs]" >&2; \
	  echo "ERROR: SAED32_SRAM_V is unset or file does not exist ('$(SAED32_SRAM_V)')" >&2; \
	  exit 1; \
	fi; \
	mkdir -p build; \
	SYNTH_SRCS=$$(grep -Ev '^[[:space:]]*(//|#|$$)' rtl/filelist_synth.f); \
	if [ "$(VENDOR_SIM)" = "vcs" ]; then \
	  vcs -full64 -sverilog -timescale=1ns/1ps -top tb_tpu_gls -Mdir=build/csrc_vendor_sram -o build/simv_vendor_sram -f rtl/filelist_synth.f "$(SAED32_SRAM_V)" tb/top/tb_tpu_gls.sv; \
	  ./build/simv_vendor_sram | tee build/sim_vendor_sram.log; \
	else \
	  iverilog -g2012 -s tb_tpu_gls -o build/sim_vendor_sram.vvp $$SYNTH_SRCS "$(SAED32_SRAM_V)" tb/top/tb_tpu_gls.sv; \
	  vvp build/sim_vendor_sram.vvp | tee build/sim_vendor_sram.log; \
	fi; \
	grep -q "TEST PASSED" build/sim_vendor_sram.log; \
	echo "[sim-vendor-sram] PASS (SRAM=$(SAED32_SRAM_V), SIM=$(VENDOR_SIM))"

clean-top: ## Clean M4 top-level simulation and Yosys synthesis artifacts
	@rm -rf $(ROOT)/tb/top/sim_build_* $(ROOT)/tb/top/*.result.xml \
	        $(ROOT)/build/yosys_tpu_top* $(ROOT)/build/tb_tpu_gls* \
	        $(ROOT)/build/sim_vendor_sram* $(ROOT)/build/csrc_vendor_sram
