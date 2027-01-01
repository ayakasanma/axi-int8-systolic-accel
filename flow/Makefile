# =============================================================================
# flow/Makefile — SAED32 Commercial RTL-to-GDS Flow & Experiments 1-3
#
# Designed for execution on the UIUC SAED32 VM (Synopsys DC/FM/VCS/ICC2/PT/ICV
# + conditional Cadence Innovus). Local offline validation runs via `lint-flow`.
#
# Quick start on UIUC VM:
#   make -C flow day0
#   make -C flow syn      TAG=baseline
#   make -C flow fm-syn   TAG=baseline
#   make -C flow pnr      TAG=baseline
#   make -C flow sta      TAG=baseline
#   make -C flow gls-pnr  TAG=baseline
#   make -C flow power    TAG=baseline
#   make -C flow fm-pnr   TAG=baseline
#   make -C flow drc      TAG=baseline
#   make -C flow qor      TAG=baseline
#
# Controlled Experiments:
#   make -C flow exp1     # Floorplan A (clustered) vs B (symmetric)
#   make -C flow exp2     # Low-Power (RVT no-ICG vs Multi-Vt + ICG)
#   make -C flow exp3     # MMMC Signoff Closure (SS+FF STA, LEC, SDF GLS, DRC)
# =============================================================================
SHELL := /bin/bash

FLOW_DIR  := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
REPO_ROOT := $(abspath $(FLOW_DIR)/..)

# Include Day-0 auto-discovered SAED32 paths if present (git-ignored)
-include $(FLOW_DIR)/config/saed32_paths.mk

# Central design & experiment knobs
TOP         ?= tpu_top
TAG         ?= baseline
PNR_TOOL    ?= icc2
BUS_MHZ     ?= 200.0
CORE_MHZ    ?= 400.0
VT_MODE     ?= mix
LVT_MAX_PCT ?= 15
ICG_EN      ?= 1
FP_MODE     ?= symmetric
UTIL_TARGET ?= 0.60
CORNER      ?= ss
SDF_CORNER  ?= max
DRY_RUN     ?= 0

RUN_DIR := $(FLOW_DIR)/runs/$(TAG)
LOG_DIR := $(RUN_DIR)/logs
RPT_DIR := $(RUN_DIR)/reports
OUT_DIR := $(RUN_DIR)/outputs

FLOW_ENV := \
	REPO_ROOT="$(REPO_ROOT)" \
	TOP="$(TOP)" \
	TAG="$(TAG)" \
	RUN_DIR="$(RUN_DIR)" \
	BUS_MHZ="$(BUS_MHZ)" \
	CORE_MHZ="$(CORE_MHZ)" \
	VT_MODE="$(VT_MODE)" \
	LVT_MAX_PCT="$(LVT_MAX_PCT)" \
	ICG_EN="$(ICG_EN)" \
	FP_MODE="$(FP_MODE)" \
	UTIL_TARGET="$(UTIL_TARGET)" \
	CORNER="$(CORNER)"

DRY_FLAG := $(if $(filter 1 true yes,$(DRY_RUN)),--dry-run,)

.DEFAULT_GOAL := help
.PHONY: help day0 lint-flow sim-rtl syn fm-syn pnr sta sta-ss sta-ff gls-pnr \
        power fm-pnr drc render-gds exp1 exp2 exp3 qor clean

help: ## Show available SAED32 commercial flow targets
	@echo "SAED32 Commercial Flow (TOP=$(TOP), TAG=$(TAG), PNR_TOOL=$(PNR_TOOL), VT=$(VT_MODE), ICG=$(ICG_EN), FP=$(FP_MODE)):"
	@grep -hE '^[a-zA-Z0-9_.-]+:.*?## ' $(MAKEFILE_LIST) | \
	  awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

day0: ## Run Day-0 SAED32 environment & collateral discovery (emits config/saed32_paths.{tcl,mk})
	bash $(FLOW_DIR)/scripts/day0/day0_check.sh $(DRY_FLAG)

lint-flow: ## Offline validation (local VM): Tcl stub lint, bash -n, pytest QoR & Day-0 suite
	@echo "[LINT-FLOW] Checking bash syntax across flow/**/*.sh..."
	@find $(FLOW_DIR) -path $(FLOW_DIR)/openroad -prune -o -name '*.sh' -type f -print0 | xargs -0 -n1 bash -n
	@echo "[LINT-FLOW] Running Tcl stub lint across all flow .tcl/.sdc scripts..."
	tclsh $(FLOW_DIR)/scripts/utils/tcl_lint.tcl
	@echo "[LINT-FLOW] Running pytest suite (flow/tests/test_flow_tools.py)..."
	pytest -v $(FLOW_DIR)/tests/test_flow_tools.py

sim-rtl: ## VCS RTL simulation with vendor SAED32 SRAM Verilog model
	$(FLOW_ENV) bash $(FLOW_DIR)/sim/run_vcs_rtl.sh --tag "$(TAG)" $(DRY_FLAG)

syn: ## Design Compiler synthesis (VT_MODE=rvt_only|mix, ICG_EN=0|1)
	@mkdir -p $(LOG_DIR) $(RPT_DIR) $(OUT_DIR)
	$(FLOW_ENV) STAGE=syn dc_shell -64bit -f $(FLOW_DIR)/syn/dc_synth.tcl | tee $(LOG_DIR)/dc_syn.log

fm-syn: ## Formality LEC: Golden RTL vs Post-Synthesis Gate Netlist (with SVF)
	@mkdir -p $(LOG_DIR) $(RPT_DIR)
	$(FLOW_ENV) fm_shell -64bit -f $(FLOW_DIR)/fm/fm_rtl2gate.tcl | tee $(LOG_DIR)/fm_syn.log

pnr: ## Place-and-Route using PNR_TOOL=icc2 (primary) or innovus (conditional)
	@mkdir -p $(LOG_DIR) $(RPT_DIR) $(OUT_DIR)
	@if [ "$(PNR_TOOL)" = "icc2" ]; then \
	  $(FLOW_ENV) STAGE=pnr icc2_shell -f $(FLOW_DIR)/pnr/icc2/run_icc2.tcl | tee $(LOG_DIR)/icc2_pnr.log; \
	elif [ "$(PNR_TOOL)" = "innovus" ]; then \
	  $(FLOW_ENV) STAGE=pnr innovus -no_gui -batch -files $(FLOW_DIR)/pnr/innovus/run_innovus.tcl | tee $(LOG_DIR)/innovus_pnr.log; \
	else \
	  echo "[ERROR] Unsupported PNR_TOOL='$(PNR_TOOL)' (expected icc2|innovus)" >&2; exit 2; \
	fi

sta-ss: ## PrimeTime post-route SPEF STA at SS/Cmax corner (Setup + D11 CDC skew)
	@mkdir -p $(LOG_DIR) $(RPT_DIR)
	$(FLOW_ENV) STAGE=sta CORNER=ss pt_shell -f $(FLOW_DIR)/sta/pt_sta.tcl | tee $(LOG_DIR)/pt_sta_ss.log

sta-ff: ## PrimeTime post-route SPEF STA at FF/Cmin corner (Hold + D11 CDC skew)
	@mkdir -p $(LOG_DIR) $(RPT_DIR)
	$(FLOW_ENV) STAGE=sta CORNER=ff pt_shell -f $(FLOW_DIR)/sta/pt_sta.tcl | tee $(LOG_DIR)/pt_sta_ff.log

sta: sta-ss sta-ff ## PrimeTime full MMMC post-route STA (both SS setup and FF hold corners)

gls-pnr: ## VCS post-layout SDF gate-level sim (SDF_CORNER=max|min) + real-inference SAIF dump
	$(FLOW_ENV) bash $(FLOW_DIR)/sim/run_vcs_gls.sh --tag "$(TAG)" --stage pnr --corner "$(SDF_CORNER)" $(DRY_FLAG)

power: ## PrimeTime PX post-route SPEF + real-inference SAIF power analysis
	@mkdir -p $(LOG_DIR) $(RPT_DIR)
	$(FLOW_ENV) STAGE=sta CORNER=tt pt_shell -f $(FLOW_DIR)/power/pt_power.tcl | tee $(LOG_DIR)/pt_power.log

fm-pnr: ## Formality signoff LEC: Golden RTL vs Post-Route PnR Netlist
	@mkdir -p $(LOG_DIR) $(RPT_DIR)
	$(FLOW_ENV) fm_shell -64bit -f $(FLOW_DIR)/fm/fm_rtl2pnr.tcl | tee $(LOG_DIR)/fm_pnr.log

drc: ## Physical verification: ICV standalone DRC (+ conditional LVS / ICC2 check_lvs)
	$(FLOW_ENV) bash $(FLOW_DIR)/pv/icv_drc_lvs.sh --tag "$(TAG)" --top "$(TOP)" $(DRY_FLAG)

render-gds: ## Headless KLayout render of post-route GDSII to high-res PNG
	QT_QPA_PLATFORM=offscreen klayout -zz -b -r $(FLOW_DIR)/pv/klayout_render.py \
	  -rd input="$(OUT_DIR)/$(TOP)_pnr.gds" \
	  -rd output="$(RPT_DIR)/$(TOP)_pnr.png" \
	  -rd width=2400 -rd height=2400

exp1: ## Run Experiment 1: Floorplan A (clustered) vs B (symmetric) controlled A/B comparison
	PNR_TOOL="$(PNR_TOOL)" bash $(FLOW_DIR)/experiments/run_exp1_floorplan.sh $(DRY_FLAG)

exp2: ## Run Experiment 2: Low-Power (RVT no-ICG vs Multi-Vt + ICG) SAIF power comparison
	PNR_TOOL="$(PNR_TOOL)" bash $(FLOW_DIR)/experiments/run_exp2_lowpower.sh $(DRY_FLAG)

exp3: ## Run Experiment 3: Full MMMC Post-Route Closure (STA SS+FF, LEC, SDF GLS, ICV DRC/LVS)
	PNR_TOOL="$(PNR_TOOL)" bash $(FLOW_DIR)/experiments/run_exp3_mmmc_signoff.sh $(DRY_FLAG)

qor: ## Parse reports for TAG into JSON + Markdown QoR summary
	python3 $(FLOW_DIR)/scripts/utils/collect_qor.py \
	  --run-dir "$(RUN_DIR)" \
	  --label "$(TAG)" \
	  --json-out "$(RUN_DIR)/qor_summary.json" \
	  --md-out "$(RUN_DIR)/qor_summary.md"

clean: ## Remove generated flow/runs/ and flow/reports/ artifacts
	rm -rf $(FLOW_DIR)/runs $(FLOW_DIR)/reports
	@echo "[FLOW] Cleaned flow/runs and flow/reports"
