# shellcheck shell=bash
# scripts/env.sh — source this from the repo root (or anywhere):
#     source scripts/env.sh
# 1) puts the open-source EDA tools (OSS CAD Suite, Verible, sv2v, svlint) at the
#    FRONT of PATH via /opt/eda/env.sh (so they beat any older apt-installed
#    verilator/yosys/iverilog in /usr/bin), then
# 2) activates the repo-local Python venv (.venv) LAST so that the venv's
#    cocotb-config / python win over the copies bundled in OSS CAD Suite.

_AXI_ACCEL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
export AXI_ACCEL_ROOT="$_AXI_ACCEL_ROOT"

_EDA_ENV="${EDA_ROOT:-/opt/eda}/env.sh"
if [ -f "$_EDA_ENV" ]; then
  # shellcheck disable=SC1090
  . "$_EDA_ENV"
else
  echo "[env.sh] WARNING: $_EDA_ENV not found — run scripts/bootstrap.sh first" >&2
fi

if [ -f "$_AXI_ACCEL_ROOT/.venv/bin/activate" ]; then
  # shellcheck disable=SC1091
  . "$_AXI_ACCEL_ROOT/.venv/bin/activate"
else
  echo "[env.sh] WARNING: $_AXI_ACCEL_ROOT/.venv missing — run scripts/bootstrap.sh" >&2
fi

unset _EDA_ENV _AXI_ACCEL_ROOT
