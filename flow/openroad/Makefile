# =============================================================================
# flow/openroad/Makefile — Open-Source PDK Shadow Flow (Nangate45 + FakeRAM)
#
# Executes real RTL-to-GDS physical design on tpu_top (8x SRAM1RW512x32 + 19x
# CLKGATETST_X2) using Yosys (read_slang) + OpenROAD + OpenSTA + KLayout, and
# runs Controlled Experiment 1 (Floorplan A: clustered vs Floorplan B: symmetric).
#
# HONESTY NOTICE (Decision D15):
#   This is the Open-Source PDK Shadow Flow on Nangate45 with synthetic
#   SRAM1RW512x32 macro abstracts — NOT SAED32 commercial signoff.
# =============================================================================
SHELL := /bin/bash

OR_DIR       := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
REPO_ROOT    := $(abspath $(OR_DIR)/../..)
ENV          := source $(REPO_ROOT)/scripts/env.sh >/dev/null 2>&1 &&
NANGATE45_DIR ?= /opt/eda/pdk/nangate45
BUILD_DIR    := $(OR_DIR)/build
MACROS_DIR   := $(OR_DIR)/macros
IMG_DIR      := $(REPO_ROOT)/docs/img
THREADS      ?= 4
DR_END_ITER  ?= 10
ACLK_PERIOD  ?= 5.0
CORE_PERIOD  ?= 4.0

LEF_LIST := $(NANGATE45_DIR)/lef/NangateOpenCellLibrary.tech.lef,$(NANGATE45_DIR)/lef/NangateOpenCellLibrary.macro.mod.lef,$(MACROS_DIR)/SRAM1RW512x32.lef
GDS_LIST := $(NANGATE45_DIR)/gds/NangateOpenCellLibrary.gds,$(MACROS_DIR)/SRAM1RW512x32.gds

.DEFAULT_GOAL := help
.PHONY: help check-pdk macros synth pnr-clustered pnr-symmetric sta gds render metrics summary-card all clean

help: ## Show OpenROAD shadow flow targets
	@echo "OpenROAD Shadow Flow (Nangate45 | THREADS=$(THREADS) | ACLK=$(ACLK_PERIOD)ns | CORE=$(CORE_PERIOD)ns):"
	@grep -hE '^[a-zA-Z0-9_.-]+:.*?## ' $(MAKEFILE_LIST) | \
	  awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

check-pdk: ## Verify Nangate45 open PDK collateral exists at $(NANGATE45_DIR)
	@test -f "$(NANGATE45_DIR)/lef/NangateOpenCellLibrary.tech.lef" || \
	  { echo "ERROR: Nangate45 PDK not found at $(NANGATE45_DIR). See docs/openroad_shadow.md." >&2; exit 1; }
	@test -f "$(NANGATE45_DIR)/lib/NangateOpenCellLibrary_typical.lib"
	@test -f "$(NANGATE45_DIR)/gds/NangateOpenCellLibrary.gds"

macros: ## Generate synthetic SRAM1RW512x32 LEF/LIB/GDS/SV blackbox abstracts
	$(ENV) python3 $(OR_DIR)/gen_sram_macro.py --out-dir $(MACROS_DIR)

synth: check-pdk macros ## Synthesize tpu_top onto Nangate45 using Yosys (read_slang)
	@mkdir -p $(BUILD_DIR)
	$(ENV) NANGATE45_DIR="$(NANGATE45_DIR)" BUILD_DIR="$(BUILD_DIR)" \
	  yosys -l $(BUILD_DIR)/synth.log -c $(OR_DIR)/synth.tcl

pnr-clustered: check-pdk ## Run full OpenROAD PnR for Experiment 1 Variant A (clustered)
	@mkdir -p $(BUILD_DIR)/clustered
	$(ENV) NANGATE45_DIR="$(NANGATE45_DIR)" BUILD_DIR="$(BUILD_DIR)" \
	  FP_MODE=clustered DR_END_ITER=$(DR_END_ITER) \
	  ACLK_PERIOD=$(ACLK_PERIOD) CORE_PERIOD=$(CORE_PERIOD) \
	  openroad -threads $(THREADS) -exit $(OR_DIR)/run_pnr.tcl \
	  | tee $(BUILD_DIR)/clustered/pnr.log

pnr-symmetric: check-pdk ## Run full OpenROAD PnR for Experiment 1 Variant B (symmetric)
	@mkdir -p $(BUILD_DIR)/symmetric
	$(ENV) NANGATE45_DIR="$(NANGATE45_DIR)" BUILD_DIR="$(BUILD_DIR)" \
	  FP_MODE=symmetric DR_END_ITER=$(DR_END_ITER) \
	  ACLK_PERIOD=$(ACLK_PERIOD) CORE_PERIOD=$(CORE_PERIOD) \
	  openroad -threads $(THREADS) -exit $(OR_DIR)/run_pnr.tcl \
	  | tee $(BUILD_DIR)/symmetric/pnr.log

sta: ## Run standalone OpenSTA post-route SPEF timing on both floorplan variants
	$(ENV) set -euo pipefail; \
	for mode in clustered symmetric; do \
	  NANGATE45_DIR="$(NANGATE45_DIR)" BUILD_DIR="$(BUILD_DIR)" FP_MODE=$$mode \
	  ACLK_PERIOD=$(ACLK_PERIOD) CORE_PERIOD=$(CORE_PERIOD) \
	  sta -no_init -exit $(OR_DIR)/sta_postroute.tcl \
	  | tee $(BUILD_DIR)/$$mode/sta_postroute.log; \
	done

gds: check-pdk ## Merge routed DEF + Nangate45 stdcell GDS + SRAM1RW512x32 GDS via KLayout
	$(ENV) set -euo pipefail; \
	for mode in clustered symmetric; do \
	  klayout -zz -b -r $(OR_DIR)/gds_merge.py \
	    -rd design_name=tpu_top \
	    -rd in_def=$(BUILD_DIR)/$$mode/tpu_top_routed.def \
	    -rd out_gds=$(BUILD_DIR)/$$mode/tpu_top_$$mode.gds \
	    -rd tech_file=$(NANGATE45_DIR)/FreePDK45.lyt \
	    -rd lef_files="$(LEF_LIST)" \
	    -rd gds_files="$(GDS_LIST)"; \
	done

render: ## Render high-resolution layout PNGs into docs/img/ via headless KLayout
	@mkdir -p $(IMG_DIR)
	$(ENV) QT_QPA_PLATFORM=offscreen klayout -zz -b -r $(OR_DIR)/render_layout.py \
	  -rd input=$(BUILD_DIR)/clustered/tpu_top_clustered.gds \
	  -rd output=$(IMG_DIR)/floorplan_a_clustered_layout.png \
	  -rd width=2048 -rd height=2048
	$(ENV) QT_QPA_PLATFORM=offscreen klayout -zz -b -r $(OR_DIR)/render_layout.py \
	  -rd input=$(BUILD_DIR)/symmetric/tpu_top_symmetric.gds \
	  -rd output=$(IMG_DIR)/floorplan_b_symmetric_layout.png \
	  -rd width=2048 -rd height=2048

metrics: ## Parse real OpenROAD/OpenSTA logs into exp1_metrics.json and Markdown table
	$(ENV) python3 $(OR_DIR)/collect_metrics.py --build-dir $(BUILD_DIR)

summary-card: metrics render ## Compose side-by-side Experiment 1 summary PNG from real renders + metrics
	@PIL_PY=$$(for p in /opt/pyenv/shims/python3 /usr/bin/python3 python3; do \
	  $$p -c "import PIL" 2>/dev/null && { echo $$p; break; }; \
	done); \
	if [ -n "$$PIL_PY" ]; then \
	  $$PIL_PY $(OR_DIR)/make_comparison_card.py \
	    --img-a $(IMG_DIR)/floorplan_a_clustered_layout.png \
	    --img-b $(IMG_DIR)/floorplan_b_symmetric_layout.png \
	    --metrics $(BUILD_DIR)/exp1_metrics.json \
	    --out $(IMG_DIR)/exp1_comparison_summary.png; \
	else \
	  echo "[summary-card] SKIP: Pillow (PIL) not installed in available python3 binaries"; \
	fi

all: synth pnr-clustered pnr-symmetric sta gds render metrics summary-card ## Run complete RTL-to-GDS shadow flow for both Experiment 1 variants

clean: ## Remove generated OpenROAD build artifacts (preserves scripts and docs/img)
	@rm -rf $(BUILD_DIR)
	@echo "[openroad] clean done"
