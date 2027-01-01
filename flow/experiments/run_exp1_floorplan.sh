#!/usr/bin/env bash
# =============================================================================
# flow/experiments/run_exp1_floorplan.sh
# Experiment 1 — SRAM Macro Floorplan & Placement A/B Comparison.
#
# Controlled Variables (HELD CONSTANT across A and B):
#   - Identical post-synthesis netlist (synthesized once with VT_MODE=mix, ICG_EN=1)
#   - Identical clock targets (BUS_MHZ=200, CORE_MHZ=400), utilization (0.60), PG mesh
# Independent Variable:
#   - Run A (`exp1_fp_clustered`): FP_MODE=clustered (all 8 SRAMs packed NW, R0, 2um halo)
#   - Run B (`exp1_fp_symmetric`): FP_MODE=symmetric (4 logical buffers around perimeter,
#     pins facing central PE array, 8um halo + 22um routing channels)
# Measured Metrics:
#   - Post-route WNS / TNS (SS setup), Total Wirelength (um), Routing Congestion
#     Overflow (%), Route DRC count.
#
# Usage:
#   bash flow/experiments/run_exp1_floorplan.sh [--dry-run]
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
        *) echo "[EXP1 ERROR] Unknown argument: $1" >&2; exit 2 ;;
    esac
done

TAG_SYN="exp1_shared_syn"
TAG_A="exp1_fp_clustered"
TAG_B="exp1_fp_symmetric"
OUT_CMP="${FLOW_DIR}/runs/exp1_comparison"

run_cmd() {
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        echo "[EXP1 DRY-RUN] $*"
    else
        echo "[EXP1] $*"
        "$@"
    fi
}

echo "============================================================================="
echo "  Experiment 1: SRAM Macro Floorplan A (Clustered) vs B (Symmetric)"
echo "  PNR_TOOL=${PNR_TOOL} | BUS=${BUS_MHZ}MHz | CORE=${CORE_MHZ}MHz | DRY_RUN=${DRY_RUN}"
echo "============================================================================="

# 1. Single shared synthesis netlist so A & B start from bit-identical gate netlist
run_cmd make -C "${FLOW_DIR}" syn fm-syn \
    TAG="${TAG_SYN}" VT_MODE=mix ICG_EN=1 BUS_MHZ="${BUS_MHZ}" CORE_MHZ="${CORE_MHZ}"

SHARED_NET="${FLOW_DIR}/runs/${TAG_SYN}/outputs/tpu_top_syn.v"
SHARED_SVF="${FLOW_DIR}/runs/${TAG_SYN}/outputs/tpu_top_syn.svf"

# 2. Run A: Clustered baseline floorplan -> PnR + SS/FF STA
if [[ "${DRY_RUN}" -eq 0 ]]; then
    mkdir -p "${FLOW_DIR}/runs/${TAG_A}/outputs"
    cp -f "${SHARED_NET}" "${FLOW_DIR}/runs/${TAG_A}/outputs/tpu_top_syn.v"
    [[ -f "${SHARED_SVF}" ]] && cp -f "${SHARED_SVF}" "${FLOW_DIR}/runs/${TAG_A}/outputs/tpu_top_syn.svf"
fi
run_cmd make -C "${FLOW_DIR}" pnr sta \
    TAG="${TAG_A}" PNR_TOOL="${PNR_TOOL}" FP_MODE=clustered VT_MODE=mix ICG_EN=1 \
    BUS_MHZ="${BUS_MHZ}" CORE_MHZ="${CORE_MHZ}"

# 3. Run B: Perimeter-symmetric optimized floorplan -> PnR + SS/FF STA
if [[ "${DRY_RUN}" -eq 0 ]]; then
    mkdir -p "${FLOW_DIR}/runs/${TAG_B}/outputs"
    cp -f "${SHARED_NET}" "${FLOW_DIR}/runs/${TAG_B}/outputs/tpu_top_syn.v"
    [[ -f "${SHARED_SVF}" ]] && cp -f "${SHARED_SVF}" "${FLOW_DIR}/runs/${TAG_B}/outputs/tpu_top_syn.svf"
fi
run_cmd make -C "${FLOW_DIR}" pnr sta \
    TAG="${TAG_B}" PNR_TOOL="${PNR_TOOL}" FP_MODE=symmetric VT_MODE=mix ICG_EN=1 \
    BUS_MHZ="${BUS_MHZ}" CORE_MHZ="${CORE_MHZ}"

# 4. Collect side-by-side QoR comparison table
run_cmd mkdir -p "${OUT_CMP}"
run_cmd python3 "${FLOW_DIR}/scripts/utils/collect_qor.py" \
    --mode exp1 \
    --compare "Exp1A_Clustered=${FLOW_DIR}/runs/${TAG_A}" \
              "Exp1B_Symmetric=${FLOW_DIR}/runs/${TAG_B}" \
    --json-out "${OUT_CMP}/exp1_qor.json" \
    --md-out   "${OUT_CMP}/exp1_qor.md"

echo "[EXP1] Done -> ${OUT_CMP}/exp1_qor.md"
