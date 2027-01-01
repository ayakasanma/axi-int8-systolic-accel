#!/usr/bin/env bash
# =============================================================================
# flow/pv/calibre_template.sh
# Optional Siemens/Mentor Calibre DRC/LVS Wrapper Template (Decision D8).
#
# NOTE (Survey 3 §2):
#   Stock Synopsys SAED32 EDK ships ICV runsets (`tech/icv_drc/*.rs`), NOT
#   Calibre rule decks. This script is provided as a clean template ONLY in case
#   the UIUC VM provides site-specific Calibre SAED32 DRC/LVS decks (detected by
#   day0_check.sh as SAED32_CALIBRE_DRC / SAED32_CALIBRE_LVS).
#
# Usage:
#   bash flow/pv/calibre_template.sh --tag exp3_signoff
#   bash flow/pv/calibre_template.sh --dry-run
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLOW_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

TOP="${TOP:-tpu_top}"
TAG="${TAG:-default}"
DRY_RUN=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tag)     TAG="$2"; shift 2 ;;
        --top)     TOP="$2"; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help)
            echo "Usage: $(basename "$0") [--tag <tag>] [--top <module>] [--dry-run]"
            exit 0 ;;
        *) echo "[CALIBRE ERROR] Unknown argument: $1" >&2; exit 2 ;;
    esac
done

MK_PATHS="${FLOW_DIR}/config/saed32_paths.mk"
read_mk_var() {
    local key="$1"
    if [[ -f "${MK_PATHS}" ]]; then
        grep -E "^${key}\b" "${MK_PATHS}" | awk -F'?=' '{print $2}' | xargs || true
    fi
}

SAED32_CALIBRE_DRC="${SAED32_CALIBRE_DRC:-$(read_mk_var SAED32_CALIBRE_DRC)}"
SAED32_CALIBRE_LVS="${SAED32_CALIBRE_LVS:-$(read_mk_var SAED32_CALIBRE_LVS)}"

RUN_DIR="${FLOW_DIR}/runs/${TAG}"
OUT_DIR="${RUN_DIR}/outputs"
CAL_DIR="${RUN_DIR}/work_calibre"
RPT_DIR="${RUN_DIR}/reports/pv"
LOG_DIR="${RUN_DIR}/logs"
GDS_FILE="${GDS_FILE:-${OUT_DIR}/${TOP}_pnr.gds}"
SPICE_NET="${SPICE_NET:-${OUT_DIR}/${TOP}_pnr.cdl}"

if [[ "${DRY_RUN}" -eq 1 ]]; then
    echo "[CALIBRE DRY-RUN] TAG=${TAG} TOP=${TOP} GDS=${GDS_FILE}"
    echo "[CALIBRE DRY-RUN] DRC Deck=${SAED32_CALIBRE_DRC:-NONE (use primary flow/pv/icv_drc_lvs.sh)}"
    echo "[CALIBRE DRY-RUN] LVS Deck=${SAED32_CALIBRE_LVS:-NONE}"
    echo "[CALIBRE DRY-RUN] Would generate run_drc.ctrl and invoke: calibre -drc -hier -turbo 4 run_drc.ctrl"
    exit 0
fi

if ! command -v calibre >/dev/null 2>&1; then
    echo "[CALIBRE ERROR] 'calibre' not found in PATH. Use flow/pv/icv_drc_lvs.sh instead." >&2
    exit 1
fi
if [[ -z "${SAED32_CALIBRE_DRC}" || ! -f "${SAED32_CALIBRE_DRC}" ]]; then
    echo "[CALIBRE ERROR] No Calibre SAED32 DRC deck configured (SAED32_CALIBRE_DRC is empty). Use primary flow/pv/icv_drc_lvs.sh." >&2
    exit 1
fi
if [[ ! -f "${GDS_FILE}" ]]; then
    echo "[CALIBRE ERROR] GDSII not found: ${GDS_FILE}" >&2
    exit 1
fi

mkdir -p "${CAL_DIR}" "${RPT_DIR}" "${LOG_DIR}"

cat > "${CAL_DIR}/run_drc.ctrl" <<EOF
LAYOUT PATH "${GDS_FILE}"
LAYOUT PRIMARY "${TOP}"
LAYOUT SYSTEM GDSII
DRC RESULTS DATABASE "${RPT_DIR}/calibre_drc.db" ASCII
DRC SUMMARY REPORT   "${RPT_DIR}/calibre_drc_summary.rpt"
DRC MAXIMUM RESULTS  1000
INCLUDE "${SAED32_CALIBRE_DRC}"
EOF

(
    cd "${CAL_DIR}"
    calibre -drc -hier -turbo 4 run_drc.ctrl 2>&1 | tee "${LOG_DIR}/calibre_drc.log"
)

if [[ -n "${SAED32_CALIBRE_LVS}" && -f "${SAED32_CALIBRE_LVS}" && -f "${SPICE_NET}" ]]; then
    cat > "${CAL_DIR}/run_lvs.ctrl" <<EOF
LAYOUT PATH "${GDS_FILE}"
LAYOUT PRIMARY "${TOP}"
LAYOUT SYSTEM GDSII
SOURCE PATH "${SPICE_NET}"
SOURCE PRIMARY "${TOP}"
SOURCE SYSTEM SPICE
LVS REPORT "${RPT_DIR}/calibre_lvs_summary.rpt"
INCLUDE "${SAED32_CALIBRE_LVS}"
EOF
    (
        cd "${CAL_DIR}"
        calibre -lvs -hier -turbo 4 run_lvs.ctrl 2>&1 | tee "${LOG_DIR}/calibre_lvs.log"
    )
else
    echo "[CALIBRE] Skipping Calibre LVS (SAED32_CALIBRE_LVS or SPICE/CDL netlist unavailable)."
fi
