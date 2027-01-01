#!/usr/bin/env bash
# =============================================================================
# flow/sim/run_vcs_rtl.sh
# Synopsys VCS RTL simulation with vendor SAED32 SRAM Verilog model (Feature F45).
#
# Run on UIUC VM:
#   bash flow/sim/run_vcs_rtl.sh --tag baseline
#   bash flow/sim/run_vcs_rtl.sh --dry-run
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLOW_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${FLOW_DIR}/.." && pwd)"

TAG="${TAG:-baseline}"
TB_FILE="${TB_FILE:-${REPO_ROOT}/tb/top/tb_tpu_gls.sv}"
TB_TOP="${TB_TOP:-tb_tpu_gls}"
RTL_FILELIST="${RTL_FILELIST:-${REPO_ROOT}/rtl/filelist_synth.f}"
USE_VENDOR_SRAM="${USE_VENDOR_SRAM:-1}"
DRY_RUN=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tag)             TAG="$2"; shift 2 ;;
        --tb)              TB_FILE="$2"; shift 2 ;;
        --tb-top)          TB_TOP="$2"; shift 2 ;;
        --stub-sram)       USE_VENDOR_SRAM=0; shift ;;
        --dry-run)         DRY_RUN=1; shift ;;
        -h|--help)
            echo "Usage: $(basename "$0") [--tag <tag>] [--tb <tb.sv>] [--tb-top <mod>] [--stub-sram] [--dry-run]"
            exit 0 ;;
        *) echo "[VCS-RTL ERROR] Unknown arg: $1" >&2; exit 2 ;;
    esac
done

MK_PATHS="${FLOW_DIR}/config/saed32_paths.mk"
SAED32_SRAM_V="${SAED32_SRAM_V:-}"
if [[ -z "${SAED32_SRAM_V}" && -f "${MK_PATHS}" ]]; then
    SAED32_SRAM_V="$(grep -E '^SAED32_SRAM_V' "${MK_PATHS}" | awk -F'?=' '{print $2}' | xargs)"
fi

RUN_DIR="${FLOW_DIR}/runs/${TAG}"
SIM_DIR="${RUN_DIR}/sim_rtl"
LOG_FILE="${RUN_DIR}/logs/vcs_rtl.log"

SRAM_MODEL="${REPO_ROOT}/tb/models/saed32_sram_stub.v"
if [[ "${USE_VENDOR_SRAM}" -eq 1 && -n "${SAED32_SRAM_V}" ]]; then
    SRAM_MODEL="${SAED32_SRAM_V}"
fi

CMD=(
    vcs -full64 -sverilog -timescale=1ns/1ps
    -debug_access+all
    -kdb -lca
    +define+VCS_RTL
    -top "${TB_TOP}"
    -Mdir="${SIM_DIR}/csrc"
    -o "${SIM_DIR}/simv_rtl"
    -l "${RUN_DIR}/logs/vcs_rtl_compile.log"
    -f "${RTL_FILELIST}"
    "${SRAM_MODEL}"
    "${TB_FILE}"
)

if [[ "${DRY_RUN}" -eq 1 ]]; then
    echo "[VCS-RTL DRY-RUN] TAG=${TAG} SRAM_MODEL=${SRAM_MODEL}"
    echo "[VCS-RTL DRY-RUN] Compile: ${CMD[*]}"
    echo "[VCS-RTL DRY-RUN] Run:     ${SIM_DIR}/simv_rtl -l ${LOG_FILE}"
    exit 0
fi

mkdir -p "${SIM_DIR}" "${RUN_DIR}/logs"
if ! command -v vcs >/dev/null 2>&1; then
    echo "[VCS-RTL ERROR] 'vcs' not found in PATH." >&2
    exit 1
fi
if [[ ! -f "${SRAM_MODEL}" ]]; then
    echo "[VCS-RTL ERROR] SRAM model not found: ${SRAM_MODEL}" >&2
    exit 1
fi
if [[ ! -f "${TB_FILE}" ]]; then
    echo "[VCS-RTL ERROR] Testbench file not found: ${TB_FILE}" >&2
    exit 1
fi

"${CMD[@]}"
"${SIM_DIR}/simv_rtl" -l "${LOG_FILE}"
grep -q "TEST PASSED" "${LOG_FILE}"
echo "[VCS-RTL] PASSED -> ${LOG_FILE}"
