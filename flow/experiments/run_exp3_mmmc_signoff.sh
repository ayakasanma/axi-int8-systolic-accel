#!/usr/bin/env bash
# =============================================================================
# flow/experiments/run_exp3_mmmc_signoff.sh
# Experiment 3 — Full MMMC Post-Route Timing Closure & Signoff Verification.
#
# Full tapeout-grade signoff chain:
#   1. DC Synthesis (Multi-Vt + ICG) + Formality RTL-vs-Gate LEC
#   2. PnR (Symmetric 4-buffer SRAM floorplan + MCMM SS/Cmax + FF/Cmin closure)
#   3. PrimeTime Post-Route SPEF MMMC STA:
#        - SS/Cmax setup closure (0 setup, 0 max-tran, 0 max-cap)
#        - FF/Cmin hold closure  (0 hold)
#        - 0 ignored SDC exceptions + PASS on D11 Gray-pointer skew check
#   4. Formality Signoff LEC: Golden RTL vs Post-Route PnR Netlist
#   5. VCS Post-Layout SDF Gate-Level Sim at BOTH max (SS) and min (FF) corners
#   6. PrimeTime PX Post-Route SAIF Power Analysis
#   7. ICV Standalone DRC (+ LVS / ICC2 check_lvs) + KLayout GDS PNG Render
#   8. Unified Signoff Scorecard (`collect_qor.py`)
#
# Usage:
#   bash flow/experiments/run_exp3_mmmc_signoff.sh [--dry-run] [--core-mhz 400.0|500.0]
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLOW_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

PNR_TOOL="${PNR_TOOL:-icc2}"
BUS_MHZ="${BUS_MHZ:-200.0}"
CORE_MHZ="${CORE_MHZ:-400.0}"
TAG="${TAG:-exp3_mmmc_signoff}"
DRY_RUN=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)  DRY_RUN=1; shift ;;
        --pnr)      PNR_TOOL="$2"; shift 2 ;;
        --tag)      TAG="$2"; shift 2 ;;
        --core-mhz) CORE_MHZ="$2"; shift 2 ;;
        -h|--help)
            echo "Usage: $(basename "$0") [--pnr icc2|innovus] [--tag <tag>] [--core-mhz 400.0|500.0] [--dry-run]"
            exit 0 ;;
        *) echo "[EXP3 ERROR] Unknown argument: $1" >&2; exit 2 ;;
    esac
done

RUN_DIR="${FLOW_DIR}/runs/${TAG}"

run_cmd() {
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        echo "[EXP3 DRY-RUN] $*"
    else
        echo "[EXP3] $*"
        "$@"
    fi
}

echo "============================================================================="
echo "  Experiment 3: Full MMMC Post-Route Signoff Closure"
echo "  TAG=${TAG} | PNR_TOOL=${PNR_TOOL} | BUS=${BUS_MHZ}MHz | CORE=${CORE_MHZ}MHz"
echo "============================================================================="

COMMON_ARGS=(
    TAG="${TAG}" PNR_TOOL="${PNR_TOOL}" FP_MODE=symmetric
    VT_MODE=mix ICG_EN=1 BUS_MHZ="${BUS_MHZ}" CORE_MHZ="${CORE_MHZ}"
)

# 1. Synthesis + RTL-vs-Gate Formality LEC
run_cmd make -C "${FLOW_DIR}" syn fm-syn "${COMMON_ARGS[@]}"

# 2. MCMM PnR (SS setup + FF hold)
run_cmd make -C "${FLOW_DIR}" pnr "${COMMON_ARGS[@]}"

# 3. PrimeTime Post-Route SPEF MMMC STA (both SS and FF corners + CDC skew)
run_cmd make -C "${FLOW_DIR}" sta-ss sta-ff "${COMMON_ARGS[@]}"

# 4. Formality Signoff LEC: Golden RTL vs Post-Route Netlist
run_cmd make -C "${FLOW_DIR}" fm-pnr "${COMMON_ARGS[@]}"

# 5. VCS Post-Layout SDF GLS at BOTH max (SS) and min (FF) corners (+ SAIF)
run_cmd make -C "${FLOW_DIR}" gls-pnr "${COMMON_ARGS[@]}" SDF_CORNER=max
run_cmd make -C "${FLOW_DIR}" gls-pnr "${COMMON_ARGS[@]}" SDF_CORNER=min

# 6. PrimeTime PX Post-Route SAIF Power
run_cmd make -C "${FLOW_DIR}" power "${COMMON_ARGS[@]}"

# 7. Physical Verification (ICV DRC + LVS) & High-Res GDS Render
run_cmd make -C "${FLOW_DIR}" drc "${COMMON_ARGS[@]}"
run_cmd make -C "${FLOW_DIR}" render-gds "${COMMON_ARGS[@]}"

# 8. Signoff Scorecard
run_cmd python3 "${FLOW_DIR}/scripts/utils/collect_qor.py" \
    --mode exp3 \
    --run-dir "${RUN_DIR}" \
    --label "${TAG}" \
    --json-out "${RUN_DIR}/exp3_signoff_scorecard.json" \
    --md-out   "${RUN_DIR}/exp3_signoff_scorecard.md"

echo "[EXP3] Signoff pipeline complete -> ${RUN_DIR}/exp3_signoff_scorecard.md"
