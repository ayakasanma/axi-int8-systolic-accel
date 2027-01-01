#!/usr/bin/env bash
# =============================================================================
# flow/experiments/run_exp2_lowpower.sh
# Experiment 2 — Low-Power Comparison: Pure RVT No-ICG vs ICG + Multi-Vt.
#
# Controlled Variables (HELD CONSTANT across Baseline and Low-Power):
#   - Identical symmetric floorplan (`FP_MODE=symmetric`), clocks, utilization
#   - Identical real-inference GEMM/Tiny-CNN testbench workload producing post-route SAIF
# Independent Variables:
#   - Run A (`exp2_rvt_noicg`):   VT_MODE=rvt_only, ICG_EN=0
#   - Run B (`exp2_multivt_icg`): VT_MODE=mix (HVT/RVT/LVT), ICG_EN=1
# Measured Metrics (PrimeTime PX on Post-Route SPEF + Real-Inference SAIF):
#   - Leakage Power (mW) & reduction %
#   - Clock-Network + Register Dynamic Power (mW) & reduction %
#   - Total Power (mW), ICG Count / Gated Register %, HVT/RVT/LVT cell share %
#
# Usage:
#   bash flow/experiments/run_exp2_lowpower.sh [--dry-run]
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLOW_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

PNR_TOOL="${PNR_TOOL:-icc2}"
BUS_MHZ="${BUS_MHZ:-200.0}"
CORE_MHZ="${CORE_MHZ:-400.0}"
DRY_RUN=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --pnr)     PNR_TOOL="$2"; shift 2 ;;
        -h|--help)
            echo "Usage: $(basename "$0") [--pnr icc2|innovus] [--dry-run]"
            exit 0 ;;
        *) echo "[EXP2 ERROR] Unknown argument: $1" >&2; exit 2 ;;
    esac
done

TAG_BASE="exp2_rvt_noicg"
TAG_LP="exp2_multivt_icg"
OUT_CMP="${FLOW_DIR}/runs/exp2_comparison"

run_cmd() {
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        echo "[EXP2 DRY-RUN] $*"
    else
        echo "[EXP2] $*"
        "$@"
    fi
}

echo "============================================================================="
echo "  Experiment 2: Low-Power (RVT No-ICG vs ICG + Multi-Vt HVT/RVT/LVT)"
echo "  PNR_TOOL=${PNR_TOOL} | BUS=${BUS_MHZ}MHz | CORE=${CORE_MHZ}MHz | DRY_RUN=${DRY_RUN}"
echo "============================================================================="

# 1. Baseline: Pure RVT, no ICG -> DC -> FM -> PnR -> Post-Route GLS SAIF -> PT-PX
run_cmd make -C "${FLOW_DIR}" syn fm-syn pnr gls-pnr power \
    TAG="${TAG_BASE}" PNR_TOOL="${PNR_TOOL}" FP_MODE=symmetric \
    VT_MODE=rvt_only ICG_EN=0 SDF_CORNER=max \
    BUS_MHZ="${BUS_MHZ}" CORE_MHZ="${CORE_MHZ}"

# 2. Low-Power: Multi-Vt (HVT/RVT/LVT) + ICG -> DC -> FM -> PnR -> Post-Route GLS SAIF -> PT-PX
run_cmd make -C "${FLOW_DIR}" syn fm-syn pnr gls-pnr power \
    TAG="${TAG_LP}" PNR_TOOL="${PNR_TOOL}" FP_MODE=symmetric \
    VT_MODE=mix ICG_EN=1 SDF_CORNER=max \
    BUS_MHZ="${BUS_MHZ}" CORE_MHZ="${CORE_MHZ}"

# 3. Collect side-by-side SAIF power & Vt-share comparison table
run_cmd mkdir -p "${OUT_CMP}"
run_cmd python3 "${FLOW_DIR}/scripts/utils/collect_qor.py" \
    --mode exp2 \
    --compare "Exp2A_RVT_NoICG=${FLOW_DIR}/runs/${TAG_BASE}" \
              "Exp2B_MultiVt_ICG=${FLOW_DIR}/runs/${TAG_LP}" \
    --json-out "${OUT_CMP}/exp2_qor.json" \
    --md-out   "${OUT_CMP}/exp2_qor.md"

echo "[EXP2] Done -> ${OUT_CMP}/exp2_qor.md"
