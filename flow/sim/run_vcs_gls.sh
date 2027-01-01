#!/usr/bin/env bash
# =============================================================================
# flow/sim/run_vcs_gls.sh
# Synopsys VCS Post-Synthesis / Post-Layout SDF Gate-Level Simulation + SAIF Dump.
#
# Features:
#   - Supports both max (SS setup) and min (FF hold) corner SDF back-annotation
#   - Uses scoped `cdc_notiming.opt` (+optconfigfile) on first-stage CDC flops
#     so synchronous timing checks remain 100% active (`+neg_tchk`)
#   - Dumps real-inference SAIF (`outputs/tpu_top_<corner>.saif`) for PrimeTime PX
#     Experiment 2 power measurement!
#
# Run on UIUC VM:
#   bash flow/sim/run_vcs_gls.sh --tag exp3_signoff --corner max --stage pnr
#   bash flow/sim/run_vcs_gls.sh --tag exp3_signoff --corner min --stage pnr
#   bash flow/sim/run_vcs_gls.sh --dry-run
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLOW_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${FLOW_DIR}/.." && pwd)"

TOP="${TOP:-tpu_top}"
TAG="${TAG:-default}"
STAGE="${STAGE:-pnr}"          # syn | pnr
SDF_CORNER="${SDF_CORNER:-max}" # max (SS) | min (FF)
TB_FILE="${TB_FILE:-${REPO_ROOT}/tb/top/tb_tpu_gls.sv}"
TB_TOP="${TB_TOP:-tb_tpu_gls}"
DUT_INST="${DUT_INST:-${TB_TOP}.u_dut}"
DUMP_SAIF="${DUMP_SAIF:-1}"
DRY_RUN=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tag)        TAG="$2"; shift 2 ;;
        --stage)      STAGE="$2"; shift 2 ;;
        --corner)     SDF_CORNER="$2"; shift 2 ;;
        --tb)         TB_FILE="$2"; shift 2 ;;
        --tb-top)     TB_TOP="$2"; shift 2 ;;
        --dut-inst)   DUT_INST="$2"; shift 2 ;;
        --no-saif)    DUMP_SAIF=0; shift ;;
        --dry-run)    DRY_RUN=1; shift ;;
        -h|--help)
            echo "Usage: $(basename "$0") [--tag <tag>] [--stage syn|pnr] [--corner max|min] [--tb <tb.sv>] [--no-saif] [--dry-run]"
            exit 0 ;;
        *) echo "[VCS-GLS ERROR] Unknown arg: $1" >&2; exit 2 ;;
    esac
done

if [[ "${SDF_CORNER}" != "max" && "${SDF_CORNER}" != "min" ]]; then
    echo "[VCS-GLS ERROR] Invalid --corner '${SDF_CORNER}' (expected max|min)" >&2
    exit 2
fi

MK_PATHS="${FLOW_DIR}/config/saed32_paths.mk"
read_mk_var() {
    local key="$1"
    if [[ -f "${MK_PATHS}" ]]; then
        grep -E "^${key}\b" "${MK_PATHS}" | awk -F'?=' '{print $2}' | xargs || true
    fi
}

SAED32_RVT_V="${SAED32_RVT_V:-$(read_mk_var SAED32_RVT_V)}"
SAED32_HVT_V="${SAED32_HVT_V:-$(read_mk_var SAED32_HVT_V)}"
SAED32_LVT_V="${SAED32_LVT_V:-$(read_mk_var SAED32_LVT_V)}"
SAED32_SRAM_V="${SAED32_SRAM_V:-$(read_mk_var SAED32_SRAM_V)}"

RUN_DIR="${FLOW_DIR}/runs/${TAG}"
OUT_DIR="${RUN_DIR}/outputs"
LOG_DIR="${RUN_DIR}/logs"
SIM_DIR="${RUN_DIR}/sim_gls_${STAGE}_${SDF_CORNER}"

if [[ "${STAGE}" == "syn" ]]; then
    NETLIST="${NETLIST:-${OUT_DIR}/${TOP}_syn.v}"
    SDF_FILE="${SDF_FILE:-${OUT_DIR}/${TOP}_syn.sdf}"
else
    NETLIST="${NETLIST:-${OUT_DIR}/${TOP}_pnr.v}"
    if [[ "${SDF_CORNER}" == "max" ]]; then
        SDF_FILE="${SDF_FILE:-${OUT_DIR}/${TOP}_pnr_ss.sdf}"
    else
        SDF_FILE="${SDF_FILE:-${OUT_DIR}/${TOP}_pnr_ff.sdf}"
    fi
fi

SAIF_OUT="${OUT_DIR}/${TOP}_${STAGE}_${SDF_CORNER}.saif"
OPT_FILE="${SCRIPT_DIR}/cdc_notiming.opt"
COMPILE_LOG="${LOG_DIR}/vcs_gls_${STAGE}_${SDF_CORNER}_compile.log"
SIM_LOG="${LOG_DIR}/vcs_gls_${STAGE}_${SDF_CORNER}.log"

VCS_CMD=(
    vcs -full64 -sverilog -timescale=1ns/1ps
    -debug_access+all -lca
    +neg_tchk -negdelay
    -sdf "${SDF_CORNER}:${DUT_INST}:${SDF_FILE}"
    +optconfigfile+"${OPT_FILE}"
    +define+GLS
    +define+SDF_CORNER_${SDF_CORNER}
    -top "${TB_TOP}"
    -Mdir="${SIM_DIR}/csrc"
    -o "${SIM_DIR}/simv_gls"
    -l "${COMPILE_LOG}"
)

if [[ "${DUMP_SAIF}" -eq 1 ]]; then
    VCS_CMD+=(+define+DUMP_SAIF "+define+SAIF_FILE=\"${SAIF_OUT}\"")
fi

# Add SAED32 behavioral Verilog cell libraries (RVT + optional HVT/LVT + SRAM)
[[ -n "${SAED32_RVT_V}" ]]  && VCS_CMD+=("${SAED32_RVT_V}")
[[ -n "${SAED32_HVT_V}" ]]  && VCS_CMD+=("${SAED32_HVT_V}")
[[ -n "${SAED32_LVT_V}" ]]  && VCS_CMD+=("${SAED32_LVT_V}")
[[ -n "${SAED32_SRAM_V}" ]] && VCS_CMD+=("${SAED32_SRAM_V}")

VCS_CMD+=("${NETLIST}" "${TB_FILE}")

RUN_CMD=("${SIM_DIR}/simv_gls" "+SAIF_OUT=${SAIF_OUT}" -l "${SIM_LOG}")

if [[ "${DRY_RUN}" -eq 1 ]]; then
    echo "[VCS-GLS DRY-RUN] TAG=${TAG} STAGE=${STAGE} CORNER=${SDF_CORNER} DUMP_SAIF=${DUMP_SAIF}"
    echo "[VCS-GLS DRY-RUN] Compile: ${VCS_CMD[*]}"
    echo "[VCS-GLS DRY-RUN] Run:     ${RUN_CMD[*]}"
    echo "[VCS-GLS DRY-RUN] SAIF:    ${SAIF_OUT}"
    exit 0
fi

mkdir -p "${SIM_DIR}" "${LOG_DIR}" "${OUT_DIR}"

if ! command -v vcs >/dev/null 2>&1; then
    echo "[VCS-GLS ERROR] 'vcs' not found in PATH." >&2
    exit 1
fi
for req in "${NETLIST}" "${SDF_FILE}" "${TB_FILE}" "${OPT_FILE}"; do
    if [[ ! -f "${req}" ]]; then
        echo "[VCS-GLS ERROR] Required input missing: ${req}" >&2
        exit 1
    fi
done
if [[ -z "${SAED32_RVT_V}" || ! -f "${SAED32_RVT_V}" ]]; then
    echo "[VCS-GLS ERROR] SAED32_RVT_V missing ('${SAED32_RVT_V}'). Run day0_check.sh first." >&2
    exit 1
fi

"${VCS_CMD[@]}"
"${RUN_CMD[@]}"

# Fail if any timing violation occurred outside scoped CDC first-stage flops
if grep -qE 'Timing violation|SETUPHOLD|RECOVERY|REMOVAL' "${SIM_LOG}"; then
    echo "[VCS-GLS ERROR] Timing violations detected in ${SIM_LOG}!" >&2
    exit 1
fi
grep -q "TEST PASSED" "${SIM_LOG}"
echo "[VCS-GLS] PASSED (${STAGE}/${SDF_CORNER}) -> ${SIM_LOG}"
if [[ "${DUMP_SAIF}" -eq 1 && -f "${SAIF_OUT}" ]]; then
    echo "[VCS-GLS] Real-inference SAIF generated -> ${SAIF_OUT}"
fi
