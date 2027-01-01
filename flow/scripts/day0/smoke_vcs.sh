#!/usr/bin/env bash
# =============================================================================
# flow/scripts/day0/smoke_vcs.sh
# <1-minute Day-0 VCS sanity check:
#   - Compiles & simulates a 1-cell SAED32 RVT netlist + SAED32 Verilog models
# Run on UIUC VM: bash flow/scripts/day0/smoke_vcs.sh
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLOW_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
DRY_RUN=0

if [[ "${1:-}" == "--dry-run" ]]; then
    DRY_RUN=1
fi

MK_PATHS="${FLOW_DIR}/config/saed32_paths.mk"
if [[ -f "${MK_PATHS}" ]]; then
    # Extract shell-safe variable definitions from saed32_paths.mk
    SAED32_RVT_V="$(grep -E '^SAED32_RVT_V' "${MK_PATHS}" | awk -F'?=' '{print $2}' | xargs)"
    SAED32_SRAM_V="$(grep -E '^SAED32_SRAM_V' "${MK_PATHS}" | awk -F'?=' '{print $2}' | xargs)"
else
    SAED32_RVT_V="${SAED32_RVT_V:-}"
    SAED32_SRAM_V="${SAED32_SRAM_V:-}"
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/smoke_vcs.XXXXXX")"
trap 'rm -rf "${TMP_DIR}"' EXIT

cat > "${TMP_DIR}/tb_smoke.sv" <<'EOF'
`timescale 1ns/1ps
module tb_smoke;
  logic a;
  wire  y;
  NBUFFX4_RVT u_buf (.A(a), .Y(y));
  initial begin
    a = 1'b0; #5;
    if (y !== 1'b0) $fatal(1, "FAIL: expected y=0, got %b", y);
    a = 1'b1; #5;
    if (y !== 1'b1) $fatal(1, "FAIL: expected y=1, got %b", y);
    $display("SMOKE_VCS PASS");
    $finish;
  end
endmodule
EOF

CMD=(vcs -full64 -sverilog -timescale=1ns/1ps -o "${TMP_DIR}/simv" "${TMP_DIR}/tb_smoke.sv")
[[ -n "${SAED32_RVT_V}" ]]  && CMD+=("${SAED32_RVT_V}")
[[ -n "${SAED32_SRAM_V}" ]] && CMD+=("${SAED32_SRAM_V}")

if [[ "${DRY_RUN}" -eq 1 ]]; then
    echo "[SMOKE-VCS DRY-RUN] Would run: ${CMD[*]}"
    exit 0
fi

if ! command -v vcs >/dev/null 2>&1; then
    echo "[SMOKE-VCS ERROR] 'vcs' not found in PATH." >&2
    exit 1
fi
if [[ -z "${SAED32_RVT_V}" || ! -f "${SAED32_RVT_V}" ]]; then
    echo "[SMOKE-VCS ERROR] SAED32_RVT_V not found: '${SAED32_RVT_V}'. Run day0_check.sh first." >&2
    exit 1
fi

"${CMD[@]}"
"${TMP_DIR}/simv" | tee "${TMP_DIR}/sim.log"
grep -q "SMOKE_VCS PASS" "${TMP_DIR}/sim.log"
echo "[SMOKE-VCS] PASSED"
