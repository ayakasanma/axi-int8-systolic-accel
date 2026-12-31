#!/usr/bin/env bash
# scripts/env_check.sh — print versions of every tool in the flow and fail
# loudly if a hard requirement is not met. Called by `make env-check`.
#
# Hard requirements (exit 1 if violated):
#   - verilator >= 5.036 (cocotb 2.x minimum) and it must be the OSS CAD Suite one
#   - iverilog, yosys (with read_slang), sby present
#   - cocotb-config resolved from the repo .venv, python packages importable
# Soft (reported as MISSING, no failure): verible, sv2v, svlint, openroad, sta, klayout
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
source "$ROOT/scripts/env.sh"

MIN_VERILATOR="5.036"
fail=0
err() { printf '  \033[1;31mERROR:\033[0m %s\n' "$*"; fail=1; }
hdr() { printf '\n== %s\n' "$*"; }

# ver <label> <cmd...> : print first line of output, or MISSING
ver() {
  local label="$1"; shift
  if command -v "$1" >/dev/null 2>&1; then
    printf '  %-22s %-60s [%s]\n' "$label" "$("$@" 2>&1 | grep -v '^\s*$' | head -1)" "$(command -v "$1")"
  else
    printf '  %-22s MISSING\n' "$label"
    return 1
  fi
}

hdr "Simulation"
if ver verilator verilator --version; then
  vl_ver="$(verilator --version | awk '{print $2}')"
  if [ "$(printf '%s\n%s\n' "$MIN_VERILATOR" "$vl_ver" | sort -V | head -1)" != "$MIN_VERILATOR" ]; then
    err "verilator $vl_ver < $MIN_VERILATOR (cocotb 2.x needs >= $MIN_VERILATOR). Is /opt/eda/oss-cad-suite/bin first in PATH?"
  fi
else
  err "verilator not found"
fi
ver iverilog iverilog -V || err "iverilog not found"

hdr "Synthesis / formal"
if ver yosys yosys -V; then
  yosys -q -p 'help read_slang' >/dev/null 2>&1 \
    && printf '  %-22s %s\n' "yosys read_slang" "available" \
    || err "yosys has no read_slang frontend"
else
  err "yosys not found"
fi
ver slang slang --version || true
ver sby sby --help || err "sby not found"
ver eqy eqy --help || true
ver yices yices --version || true
ver boolector boolector --version || true
ver z3 z3 --version || true
ver bitwuzla bitwuzla --version || true

hdr "Lint / conversion"
ver verible-verilog-lint verible-verilog-lint --version || true
ver sv2v sv2v --version || true
ver svlint svlint --version || true

hdr "Physical design (open-source stand-ins)"
ver openroad openroad -version || true
ver sta sta -version || true
ver klayout klayout -v || true

hdr "Python / cocotb"
ver python python --version || err "python not found"
cc="$(command -v cocotb-config || true)"
if [ "$cc" = "$ROOT/.venv/bin/cocotb-config" ]; then
  printf '  %-22s %s\n' "cocotb-config" "$cc (venv OK)"
else
  err "cocotb-config resolves to '${cc:-<none>}', expected $ROOT/.venv/bin/cocotb-config"
fi
python - <<'EOF' || fail=1
import importlib.metadata as md, sys
pkgs = ["cocotb", "cocotb-bus", "cocotbext-axi", "numpy", "pytest", "pyuvm"]
bad = False
for p in pkgs:
    try:
        print(f"  {p:<22} {md.version(p)}")
    except md.PackageNotFoundError:
        print(f"  {p:<22} MISSING"); bad = True
sys.exit(1 if bad else 0)
EOF

echo
if [ "$fail" -ne 0 ]; then
  printf '\033[1;31menv-check FAILED\033[0m\n'
  exit 1
fi
printf '\033[1;32menv-check OK\033[0m\n'
