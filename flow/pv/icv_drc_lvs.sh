#!/usr/bin/env bash
# =============================================================================
# flow/pv/icv_drc_lvs.sh
# Synopsys IC Validator (ICV) Standalone Signoff DRC (+ Conditional LVS) &
# GDS Merge Wrapper for tpu_top on SAED32 (Decision D8 — Primary PV Flow).
#
# Notes:
#   - Stock SAED32 EDK ships `tech/icv_drc/saed32nm_1p9m_drc_rules.rs` for DRC.
#   - Stock EDK rarely includes an ICV LVS runset (often restricted to SAED32 PDK).
#     When `SAED32_ICV_LVS_RS` is empty, this script reports ICC2 `check_lvs`
#     connectivity signoff (`reports/pnr/lvs.rpt`) and skips standalone ICV LVS
#     cleanly rather than failing blindly.
#
# Run on UIUC VM:
#   bash flow/pv/icv_drc_lvs.sh --tag exp3_signoff
#   bash flow/pv/icv_drc_lvs.sh --dry-run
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
        *) echo "[ICV ERROR] Unknown argument: $1" >&2; exit 2 ;;
    esac
done

MK_PATHS="${FLOW_DIR}/config/saed32_paths.mk"
read_mk_var() {
    local key="$1"
    if [[ -f "${MK_PATHS}" ]]; then
        grep -E "^${key}\b" "${MK_PATHS}" | awk -F'?=' '{print $2}' | xargs || true
    fi
}

SAED32_ICV_DRC_RS="${SAED32_ICV_DRC_RS:-$(read_mk_var SAED32_ICV_DRC_RS)}"
SAED32_ICV_LVS_RS="${SAED32_ICV_LVS_RS:-$(read_mk_var SAED32_ICV_LVS_RS)}"

RUN_DIR="${FLOW_DIR}/runs/${TAG}"
OUT_DIR="${RUN_DIR}/outputs"
PV_DIR="${RUN_DIR}/work_icv"
RPT_DIR="${RUN_DIR}/reports/pv"
LOG_DIR="${RUN_DIR}/logs"

GDS_FILE="${GDS_FILE:-${OUT_DIR}/${TOP}_pnr.gds}"
PG_NET="${PG_NET:-${OUT_DIR}/${TOP}_pnr_pg.v}"

DRC_CMD=(
    icv
    -i "${GDS_FILE}"
    -c "${TOP}"
    -f GDSII
    -vue
    -host_init 4
    -I "$(dirname "${SAED32_ICV_DRC_RS:-/nonexistent}")"
    "${SAED32_ICV_DRC_RS}"
)

if [[ "${DRY_RUN}" -eq 1 ]]; then
    echo "[ICV DRY-RUN] TAG=${TAG} TOP=${TOP}"
    echo "[ICV DRY-RUN] GDS=${GDS_FILE}"
    echo "[ICV DRY-RUN] DRC Runset=${SAED32_ICV_DRC_RS:-MISSING}"
    echo "[ICV DRY-RUN] LVS Runset=${SAED32_ICV_LVS_RS:-ABSENT (use ICC2 check_lvs)}"
    echo "[ICV DRY-RUN] Command: ${DRC_CMD[*]}"
    exit 0
fi

mkdir -p "${PV_DIR}/drc" "${RPT_DIR}" "${LOG_DIR}"

if ! command -v icv >/dev/null 2>&1; then
    echo "[ICV ERROR] 'icv' not found in PATH." >&2
    exit 1
fi
if [[ ! -f "${GDS_FILE}" ]]; then
    echo "[ICV ERROR] Merged GDSII not found: ${GDS_FILE}" >&2
    exit 1
fi
if [[ -z "${SAED32_ICV_DRC_RS}" || ! -f "${SAED32_ICV_DRC_RS}" ]]; then
    echo "[ICV ERROR] ICV DRC runset not found: '${SAED32_ICV_DRC_RS}'. Run day0_check.sh first." >&2
    exit 1
fi

echo "[ICV] Running standalone ICV DRC on ${GDS_FILE}..."
(
    cd "${PV_DIR}/drc"
    "${DRC_CMD[@]}" 2>&1 | tee "${LOG_DIR}/icv_drc.log"
)

if [[ -f "${PV_DIR}/drc/${TOP}.RESULTS" ]]; then
    cp "${PV_DIR}/drc/${TOP}.RESULTS" "${RPT_DIR}/drc_summary.rpt"
else
    grep -E 'TOTAL|ERROR|VIOLATION|Clean|PASS|FAIL' "${LOG_DIR}/icv_drc.log" > "${RPT_DIR}/drc_summary.rpt" || true
fi

# Conditional ICV LVS (only if UIUC SAED32 PDK provides an ICV LVS runset)
if [[ -n "${SAED32_ICV_LVS_RS}" && -f "${SAED32_ICV_LVS_RS}" ]]; then
    echo "[ICV] Running standalone ICV LVS using ${SAED32_ICV_LVS_RS}..."
    mkdir -p "${PV_DIR}/lvs"
    (
        cd "${PV_DIR}/lvs"
        icv -i "${GDS_FILE}" -c "${TOP}" -f GDSII -s "${PG_NET}" -sf VERILOG \
            "${SAED32_ICV_LVS_RS}" 2>&1 | tee "${LOG_DIR}/icv_lvs.log"
    )
    cp "${PV_DIR}/lvs/${TOP}.LVS_ERRORS" "${RPT_DIR}/lvs_summary.rpt" 2>/dev/null || true
else
    echo "[ICV] No standalone ICV LVS runset found; relying on ICC2 check_lvs connectivity report (${RUN_DIR}/reports/pnr/lvs.rpt)."
    if [[ -f "${RUN_DIR}/reports/pnr/lvs.rpt" ]]; then
        cp "${RUN_DIR}/reports/pnr/lvs.rpt" "${RPT_DIR}/lvs_summary.rpt"
    fi
fi

echo "[ICV] Physical verification complete -> ${RPT_DIR}"
