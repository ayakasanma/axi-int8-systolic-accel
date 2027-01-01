#!/usr/bin/env bash
# =============================================================================
# flow/scripts/day0/day0_check.sh
# Day-0 Environment & SAED32 EDK Inventory Script for UIUC VM.
#
# Checks:
#   1. Commercial EDA tool availability, versions, and license variables
#   2. Auto-discovery of $SAED32_ROOT (env override or filesystem search)
#   3. Inventory of stdcell_{rvt,hvt,lvt}, sram macros & pins, PVT corners,
#      ICG cells, threshold_voltage_group, NDM, LEF (SITE/LAYER/BUSBITCHARS),
#      TF/TLUPlus/maps/antenna, GDS, ICV .rs runsets, Calibre decks,
#      Cadence tech.lef/.cap/.qrc collateral, and Verilog sim models.
#   4. Emits (git-ignored):
#        <out_dir>/config/saed32_paths.tcl
#        <out_dir>/config/saed32_paths.mk
#        <out_dir>/reports/day0_inventory.md  (with PNR_TOOL recommendation)
#
# Usage:
#   bash flow/scripts/day0/day0_check.sh
#   bash flow/scripts/day0/day0_check.sh --saed32-root /path/to/SAED32_EDK
#   bash flow/scripts/day0/day0_check.sh --dry-run --no-find --out-dir /tmp/d0
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLOW_DEFAULT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

DRY_RUN=0
NO_FIND=0
SAED32_ROOT_ARG=""
OUT_DIR="${FLOW_DEFAULT}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]
  --dry-run               Sandbox/dry-run mode (skip lmstat and root filesystem find)
  --sandbox               Alias for --dry-run
  --no-find               Skip slow 'find /' crawl when SAED32_ROOT is unset
  --saed32-root <path>    Explicitly specify SAED32_EDK installation directory
  --out-dir <path>        Output base directory (default: ${FLOW_DEFAULT})
  -h, --help              Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run|--sandbox) DRY_RUN=1; NO_FIND=1; shift ;;
        --no-find)           NO_FIND=1; shift ;;
        --saed32-root)       SAED32_ROOT_ARG="${2:-}"; shift 2 ;;
        --out-dir)           OUT_DIR="${2:-}"; shift 2 ;;
        -h|--help)           usage; exit 0 ;;
        *)                   echo "[DAY0-ERROR] Unknown argument: $1" >&2; usage; exit 2 ;;
    esac
done

mkdir -p "${OUT_DIR}/config" "${OUT_DIR}/reports"

TCL_OUT="${OUT_DIR}/config/saed32_paths.tcl"
MK_OUT="${OUT_DIR}/config/saed32_paths.mk"
MD_OUT="${OUT_DIR}/reports/day0_inventory.md"

echo "============================================================================="
echo "  SAED32 Day-0 Environment & EDK Inventory"
echo "  Host: $(hostname) | Date: $(date -u '+%Y-%m-%dT%H:%M:%SZ') | Dry-Run: ${DRY_RUN}"
echo "============================================================================="

# -----------------------------------------------------------------------------
# Helper: find first existing file matching glob patterns
# -----------------------------------------------------------------------------
first_match() {
    local base="$1"
    shift
    if [[ -z "${base}" || ! -d "${base}" ]]; then
        echo ""
        return 0
    fi
    local pat f
    for pat in "$@"; do
        # shellcheck disable=SC2086
        for f in ${base}/${pat}; do
            if [[ -e "$f" ]]; then
                echo "$f"
                return 0
            fi
        done
    done
    echo ""
}

find_first() {
    local base="$1"
    shift
    if [[ -z "${base}" || ! -d "${base}" ]]; then
        echo ""
        return 0
    fi
    find "${base}" "$@" -print -quit 2>/dev/null || true
}

status_tag() {
    if [[ -n "${1:-}" && -e "${1:-}" ]]; then
        echo "OK"
    else
        echo "MISSING"
    fi
}

# -----------------------------------------------------------------------------
# 1. Commercial Tool Availability & Versions
# -----------------------------------------------------------------------------
TOOLS=(dc_shell pt_shell fm_shell vcs verdi icc2_shell innovus icv calibre klayout)
declare -A TOOL_PATH
declare -A TOOL_VER

echo "[DAY0] Checking EDA tools..."
for t in "${TOOLS[@]}"; do
    p="$(command -v "$t" 2>/dev/null || true)"
    if [[ -n "$p" ]]; then
        TOOL_PATH["$t"]="$p"
        if [[ "$DRY_RUN" -eq 1 && "$t" != "klayout" ]]; then
            TOOL_VER["$t"]="found (${p})"
        else
            case "$t" in
                klayout) v="$(timeout 5 klayout -v 2>&1 | head -n 1 || true)" ;;
                vcs)     v="$(timeout 5 vcs -ID 2>&1 | head -n 1 || true)" ;;
                *)       v="$(timeout 5 "$t" -version 2>&1 | head -n 1 || true)" ;;
            esac
            TOOL_VER["$t"]="${v:-available}"
        fi
        printf "  [OK]      %-12s -> %s (%s)\n" "$t" "$p" "${TOOL_VER[$t]}"
    else
        TOOL_PATH["$t"]=""
        TOOL_VER["$t"]="MISSING"
        printf "  [MISSING] %-12s\n" "$t"
    fi
done

# License environment variables
LIC_SNPS="${SNPSLMD_LICENSE_FILE:-}"
LIC_LM="${LM_LICENSE_FILE:-}"
LIC_CDS="${CDS_LIC_FILE:-}"
LMSTAT_SUMMARY="SKIPPED (dry-run or lmstat unavailable)"
if [[ "$DRY_RUN" -eq 0 ]] && command -v lmstat >/dev/null 2>&1; then
    LMSTAT_SUMMARY="$(timeout 5 lmstat -a 2>&1 | grep -E 'License server status|UP|Users of' | head -n 8 || echo 'lmstat returned no output')"
fi

# -----------------------------------------------------------------------------
# 2. Discover SAED32_ROOT
# -----------------------------------------------------------------------------
SAED32_ROOT_ENV="${SAED32_ROOT:-}"
SAED32_ROOT=""
if [[ -n "$SAED32_ROOT_ARG" ]]; then
    SAED32_ROOT="$SAED32_ROOT_ARG"
elif [[ -n "$SAED32_ROOT_ENV" && -d "$SAED32_ROOT_ENV" ]]; then
    SAED32_ROOT="$SAED32_ROOT_ENV"
elif [[ -n "${SAED32_HOME:-}" && -d "${SAED32_HOME:-}" ]]; then
    SAED32_ROOT="${SAED32_HOME}"
elif [[ -n "${SAED32_EDK_PATH:-}" && -d "${SAED32_EDK_PATH:-}" ]]; then
    SAED32_ROOT="${SAED32_EDK_PATH}"
else
    for cand in \
        /cad/kits/synopsys/SAED32_EDK \
        /pkgs/synopsys/2020/32_28nm/SAED32_EDK \
        /opt/synopsys/SAED32_EDK \
        /usr/local/synopsys/SAED32_EDK; do
        if [[ -d "$cand" ]]; then
            SAED32_ROOT="$cand"
            break
        fi
    done
    if [[ -z "$SAED32_ROOT" && "$NO_FIND" -eq 0 ]]; then
        echo "[DAY0] Searching filesystem for SAED32_EDK (timeout 15s)..."
        SAED32_ROOT="$(timeout 15 find / -maxdepth 5 -type d \( -iname 'SAED32*EDK*' -o -iname 'SAED32_FusionCompiler' \) 2>/dev/null | head -n 1 || true)"
    fi
fi

if [[ -n "$SAED32_ROOT" && -d "$SAED32_ROOT" ]]; then
    SAED32_ROOT="$(cd "$SAED32_ROOT" && pwd)"
    echo "[DAY0] SAED32_ROOT discovered: ${SAED32_ROOT}"
else
    echo "[DAY0] SAED32_ROOT: MISSING (not installed in this environment)"
    SAED32_ROOT=""
fi

# -----------------------------------------------------------------------------
# 3. Inventory Corners, Libraries, Macros, Tech Files, PV Decks, Sim Models
# -----------------------------------------------------------------------------
pick_corner() {
    local dir="$1"
    local prefix="$2"
    shift 2
    local c
    for c in "$@"; do
        if [[ -f "${dir}/${prefix}_${c}.db" || -f "${dir}/${prefix}_${c}.lib" ]]; then
            echo "$c"
            return 0
        fi
    done
    # Fallback: pick first matching corner if any exist
    if [[ -d "$dir" ]]; then
        local f
        for f in "${dir}/${prefix}_"*.db "${dir}/${prefix}_"*.lib; do
            if [[ -f "$f" ]]; then
                basename "$f" | sed -E "s/^${prefix}_//; s/\.(db|lib)$//"
                return 0
            fi
        done
    fi
    echo "$1"
}

RVT_DB_DIR="${SAED32_ROOT}/lib/stdcell_rvt/db_nldm"
CORNER_SS="$(pick_corner "$RVT_DB_DIR" saed32rvt ss0p95v125c ss0p75v125c ss0p7v125c ss0p95vn40c)"
CORNER_FF="$(pick_corner "$RVT_DB_DIR" saed32rvt ff1p16vn40c ff1p16v125c ff0p95vn40c ff0p95v125c)"
CORNER_TT="$(pick_corner "$RVT_DB_DIR" saed32rvt tt1p05v25c tt1p05v125c tt0p85v25c tt0p78v125c)"

# Available PVT list (RVT + SRAM)
list_pvts() {
    local d="$1"
    if [[ -d "$d" ]]; then
        find "$d" -maxdepth 1 \( -name '*.db' -o -name '*.lib' \) -printf '%f\n' 2>/dev/null \
            | grep -vE '(_ulvl_|_dlvl_|_pg_)' \
            | sed -E 's/^saed32[a-z]+_//; s/\.(db|lib)$//' \
            | sort -u | tr '\n' ' ' || true
    else
        echo "NONE"
    fi
}

RVT_PVTS="$(list_pvts "${SAED32_ROOT}/lib/stdcell_rvt/db_nldm")"
HVT_PVTS="$(list_pvts "${SAED32_ROOT}/lib/stdcell_hvt/db_nldm")"
LVT_PVTS="$(list_pvts "${SAED32_ROOT}/lib/stdcell_lvt/db_nldm")"
SRAM_PVTS="$(list_pvts "${SAED32_ROOT}/lib/sram/db_nldm")"

# Resolve .db and .lib paths
RVT_DB_SS="$(first_match "$SAED32_ROOT" "lib/stdcell_rvt/db_nldm/saed32rvt_${CORNER_SS}.db" "lib/stdcell_rvt/db_ccs/saed32rvt_${CORNER_SS}.db")"
RVT_DB_FF="$(first_match "$SAED32_ROOT" "lib/stdcell_rvt/db_nldm/saed32rvt_${CORNER_FF}.db" "lib/stdcell_rvt/db_ccs/saed32rvt_${CORNER_FF}.db")"
RVT_DB_TT="$(first_match "$SAED32_ROOT" "lib/stdcell_rvt/db_nldm/saed32rvt_${CORNER_TT}.db" "lib/stdcell_rvt/db_ccs/saed32rvt_${CORNER_TT}.db")"

HVT_DB_SS="$(first_match "$SAED32_ROOT" "lib/stdcell_hvt/db_nldm/saed32hvt_${CORNER_SS}.db" "lib/stdcell_hvt/db_ccs/saed32hvt_${CORNER_SS}.db")"
HVT_DB_FF="$(first_match "$SAED32_ROOT" "lib/stdcell_hvt/db_nldm/saed32hvt_${CORNER_FF}.db" "lib/stdcell_hvt/db_ccs/saed32hvt_${CORNER_FF}.db")"
HVT_DB_TT="$(first_match "$SAED32_ROOT" "lib/stdcell_hvt/db_nldm/saed32hvt_${CORNER_TT}.db" "lib/stdcell_hvt/db_ccs/saed32hvt_${CORNER_TT}.db")"

LVT_DB_SS="$(first_match "$SAED32_ROOT" "lib/stdcell_lvt/db_nldm/saed32lvt_${CORNER_SS}.db" "lib/stdcell_lvt/db_ccs/saed32lvt_${CORNER_SS}.db")"
LVT_DB_FF="$(first_match "$SAED32_ROOT" "lib/stdcell_lvt/db_nldm/saed32lvt_${CORNER_FF}.db" "lib/stdcell_lvt/db_ccs/saed32lvt_${CORNER_FF}.db")"
LVT_DB_TT="$(first_match "$SAED32_ROOT" "lib/stdcell_lvt/db_nldm/saed32lvt_${CORNER_TT}.db" "lib/stdcell_lvt/db_ccs/saed32lvt_${CORNER_TT}.db")"

SRAM_DB_SS="$(first_match "$SAED32_ROOT" "lib/sram/db_nldm/saed32sram_${CORNER_SS}.db" "lib/sram/db_ccs/saed32sram_${CORNER_SS}.db" "lib/sram/db_nldm/saed32sram_*.db")"
SRAM_DB_FF="$(first_match "$SAED32_ROOT" "lib/sram/db_nldm/saed32sram_${CORNER_FF}.db" "lib/sram/db_ccs/saed32sram_${CORNER_FF}.db" "lib/sram/db_nldm/saed32sram_*.db")"
SRAM_DB_TT="$(first_match "$SAED32_ROOT" "lib/sram/db_nldm/saed32sram_${CORNER_TT}.db" "lib/sram/db_ccs/saed32sram_${CORNER_TT}.db" "lib/sram/db_nldm/saed32sram_*.db")"

RVT_LIB_SS="$(first_match "$SAED32_ROOT" "lib/stdcell_rvt/db_nldm/saed32rvt_${CORNER_SS}.lib")"
RVT_LIB_FF="$(first_match "$SAED32_ROOT" "lib/stdcell_rvt/db_nldm/saed32rvt_${CORNER_FF}.lib")"
RVT_LIB_TT="$(first_match "$SAED32_ROOT" "lib/stdcell_rvt/db_nldm/saed32rvt_${CORNER_TT}.lib")"
HVT_LIB_SS="$(first_match "$SAED32_ROOT" "lib/stdcell_hvt/db_nldm/saed32hvt_${CORNER_SS}.lib")"
HVT_LIB_FF="$(first_match "$SAED32_ROOT" "lib/stdcell_hvt/db_nldm/saed32hvt_${CORNER_FF}.lib")"
HVT_LIB_TT="$(first_match "$SAED32_ROOT" "lib/stdcell_hvt/db_nldm/saed32hvt_${CORNER_TT}.lib")"
LVT_LIB_SS="$(first_match "$SAED32_ROOT" "lib/stdcell_lvt/db_nldm/saed32lvt_${CORNER_SS}.lib")"
LVT_LIB_FF="$(first_match "$SAED32_ROOT" "lib/stdcell_lvt/db_nldm/saed32lvt_${CORNER_FF}.lib")"
LVT_LIB_TT="$(first_match "$SAED32_ROOT" "lib/stdcell_lvt/db_nldm/saed32lvt_${CORNER_TT}.lib")"
SRAM_LIB_SS="$(first_match "$SAED32_ROOT" "lib/sram/db_nldm/saed32sram_${CORNER_SS}.lib" "lib/sram/db_nldm/saed32sram_*.lib")"
SRAM_LIB_FF="$(first_match "$SAED32_ROOT" "lib/sram/db_nldm/saed32sram_${CORNER_FF}.lib" "lib/sram/db_nldm/saed32sram_*.lib")"
SRAM_LIB_TT="$(first_match "$SAED32_ROOT" "lib/sram/db_nldm/saed32sram_${CORNER_TT}.lib" "lib/sram/db_nldm/saed32sram_*.lib")"

# NDM reference libraries (supports both standard EDK and Fusion Compiler layout)
RVT_NDM="$(first_match "$SAED32_ROOT" "lib/stdcell_rvt/ndm/saed32rvt_c.ndm" "lib/stdcell_rvt/ndm/saed32_rvt.ndm" "lib/stdcell_rvt/ndm/*.ndm" "ref_data/CLIBs/saed32_rvt.ndm")"
HVT_NDM="$(first_match "$SAED32_ROOT" "lib/stdcell_hvt/ndm/saed32hvt_c.ndm" "lib/stdcell_hvt/ndm/saed32_hvt.ndm" "lib/stdcell_hvt/ndm/*.ndm" "ref_data/CLIBs/saed32_hvt.ndm")"
LVT_NDM="$(first_match "$SAED32_ROOT" "lib/stdcell_lvt/ndm/saed32lvt_c.ndm" "lib/stdcell_lvt/ndm/saed32_lvt.ndm" "lib/stdcell_lvt/ndm/*.ndm" "ref_data/CLIBs/saed32_lvt.ndm")"
SRAM_NDM="$(first_match "$SAED32_ROOT" "lib/sram/ndm/saed32sram_c.ndm" "lib/sram/ndm/saed32_sram.ndm" "lib/sram/ndm/*.ndm" "ref_data/CLIBs/saed32_sram.ndm")"

# LEF files + checks
RVT_LEF="$(first_match "$SAED32_ROOT" "lib/stdcell_rvt/lef/saed32nm_rvt_1p9m.lef" "lib/stdcell_rvt/lef/*.lef")"
HVT_LEF="$(first_match "$SAED32_ROOT" "lib/stdcell_hvt/lef/saed32nm_hvt_1p9m.lef" "lib/stdcell_hvt/lef/*.lef")"
LVT_LEF="$(first_match "$SAED32_ROOT" "lib/stdcell_lvt/lef/saed32nm_lvt_1p9m.lef" "lib/stdcell_lvt/lef/*.lef")"
SRAM_LEF="$(first_match "$SAED32_ROOT" "lib/sram/lef/saed32sram.lef" "lib/sram/lef/*.lef")"
TECH_LEF="$(find_first "$SAED32_ROOT" -type f -iname '*tech*.lef')"

LEF_SITE_NAME="unit"
LEF_HAS_TECH_LAYERS="NO"
LEF_BUSBITCHARS="NONE"
if [[ -n "$RVT_LEF" && -f "$RVT_LEF" ]]; then
    detected_site="$(grep -m1 -E '^\s*SITE\s+[A-Za-z0-9_]+' "$RVT_LEF" | awk '{print $2}' | tr -d ';' || true)"
    [[ -n "$detected_site" ]] && LEF_SITE_NAME="$detected_site"
    grep -q -E '^LAYER\s+M1' "$RVT_LEF" && LEF_HAS_TECH_LAYERS="YES" || true
    detected_bus="$(grep -m1 -E '^\s*BUSBITCHARS' "$RVT_LEF" || true)"
    [[ -n "$detected_bus" ]] && LEF_BUSBITCHARS="$detected_bus"
fi

# Tech TF / TLUPlus / Map / Antenna / GDS Map
TECH_TF="$(first_match "$SAED32_ROOT" "tech/milkyway/saed32nm_1p9m_mw.tf" "tech/milkyway/saed32nm_1p9m_mw.v10.tf" "tech/milkyway/saed32nm_1p9m_mw*.tf" "ref_data/tech/saed32nm_1p9m.tf")"
TLUP_CMAX="$(first_match "$SAED32_ROOT" "tech/star_rcxt/saed32nm_1p9m_Cmax.tluplus" "tech/star_rcxt/*Cmax*.tluplus" "ref_data/tech/*Cmax*.tluplus")"
TLUP_CMIN="$(first_match "$SAED32_ROOT" "tech/star_rcxt/saed32nm_1p9m_Cmin.tluplus" "tech/star_rcxt/*Cmin*.tluplus" "ref_data/tech/*Cmin*.tluplus")"
TLUP_NOM="$(first_match "$SAED32_ROOT" "tech/star_rcxt/saed32nm_1p9m_nominal.tluplus" "tech/star_rcxt/*nom*.tluplus" "ref_data/tech/*nom*.tluplus")"
TLUP_MAP="$(first_match "$SAED32_ROOT" "tech/star_rcxt/saed32nm_tf_itf_tluplus.map" "tech/milkyway/saed32nm_tf_itf_tluplus.map" "tech/*/*tluplus*.map" "ref_data/tech/*tluplus*.map")"
ANTENNA_TCL="$(first_match "$SAED32_ROOT" "tech/milkyway/saed32nm_ant_1p9m.tcl" "tech/milkyway/*ant*.tcl" "ref_data/tech/*ant*.tcl")"
GDSOUT_MAP="$(first_match "$SAED32_ROOT" "tech/milkyway/saed32nm_1p9m_gdsout_mw.map" "tech/milkyway/*gdsout*.map" "ref_data/tech/*gdsout*.map")"

# Cadence extraction collateral (often absent in stock EDK)
CAP_CMAX="$(find_first "$SAED32_ROOT" -type f -iname '*Cmax*.cap*')"
CAP_CMIN="$(find_first "$SAED32_ROOT" -type f -iname '*Cmin*.cap*')"
QRC_TECH="$(find_first "$SAED32_ROOT" -type f \( -iname '*qrcTechFile*' -o -iname '*.qrc' \))"
CADENCE_GDS_MAP="$(find_first "$SAED32_ROOT" -type f -iname '*streamOut*.map')"

# GDSII reference libraries
RVT_GDS="$(first_match "$SAED32_ROOT" "lib/stdcell_rvt/gds/saed32nm_rvt_oa.gds" "lib/stdcell_rvt/gds/*.gds")"
HVT_GDS="$(first_match "$SAED32_ROOT" "lib/stdcell_hvt/gds/saed32nm_hvt_oa.gds" "lib/stdcell_hvt/gds/*.gds")"
LVT_GDS="$(first_match "$SAED32_ROOT" "lib/stdcell_lvt/gds/saed32nm_lvt_oa.gds" "lib/stdcell_lvt/gds/*.gds")"
SRAM_GDS="$(first_match "$SAED32_ROOT" "lib/sram/gds/saed32sram.gds" "lib/sram/gds/*.gds")"

# PV runsets (ICV + Calibre)
ICV_DRC_RS="$(first_match "$SAED32_ROOT" "tech/icv_drc/saed32nm_1p9m_drc_rules.rs" "tech/icv_drc/*.rs")"
ICV_LVS_RS="$(find_first "$SAED32_ROOT" -type f -iname '*lvs*.rs')"
CALIBRE_DRC="$(find_first "$SAED32_ROOT" -type f \( -iname '*calibre*drc*' -o -iname '*.drc.cal' \))"
CALIBRE_LVS="$(find_first "$SAED32_ROOT" -type f \( -iname '*calibre*lvs*' -o -iname '*.lvs.cal' \))"

# Verilog simulation models
RVT_V="$(first_match "$SAED32_ROOT" "lib/stdcell_rvt/verilog/saed32nm.v" "lib/stdcell_rvt/verilog/*.v")"
HVT_V="$(first_match "$SAED32_ROOT" "lib/stdcell_hvt/verilog/saed32nm_hvt.v" "lib/stdcell_hvt/verilog/*.v")"
LVT_V="$(first_match "$SAED32_ROOT" "lib/stdcell_lvt/verilog/saed32nm_lvt.v" "lib/stdcell_lvt/verilog/*.v")"
SRAM_V="$(first_match "$SAED32_ROOT" "lib/sram/verilog/saed32sram.v" "lib/sram/verilog/*.v")"

# Inspect SRAM macros & pins
SRAM_CELL_LIST="NONE"
SRAM_CHOSEN="SRAM1RW512x32"
SRAM_PINS_FOUND="UNVERIFIED (no .lib/.v found)"
if [[ -n "$SRAM_LIB_SS" && -f "$SRAM_LIB_SS" ]]; then
    SRAM_CELL_LIST="$(grep -oE 'cell\s*\(\s*"?SRAM1RW[0-9x]+"?\s*\)' "$SRAM_LIB_SS" | sed -E 's/.*(SRAM1RW[0-9x]+).*/\1/' | sort -u | tr '\n' ' ' || true)"
    if echo "$SRAM_CELL_LIST" | grep -qw "SRAM1RW512x32"; then
        SRAM_CHOSEN="SRAM1RW512x32"
    elif echo "$SRAM_CELL_LIST" | grep -qw "SRAM1RW256x32"; then
        SRAM_CHOSEN="SRAM1RW256x32"
    fi
    SRAM_PINS_FOUND="$(awk "/cell[[:space:]]*\([[:space:]]*\"?${SRAM_CHOSEN}\"?[[:space:]]*\)/,/^\s*\}/" "$SRAM_LIB_SS" \
        | grep -oE '(pin|bus)[[:space:]]*\([[:space:]]*"?[A-Za-z0-9_]+"?[[:space:]]*\)' \
        | sed -E 's/.*\([[:space:]]*"?([A-Za-z0-9_]+)"?[[:space:]]*\)/\1/' | sort -u | tr '\n' ' ' || true)"
elif [[ -n "$SRAM_V" && -f "$SRAM_V" ]]; then
    SRAM_CELL_LIST="$(grep -oE 'module\s+SRAM1RW[0-9x]+' "$SRAM_V" | awk '{print $2}' | sort -u | tr '\n' ' ' || true)"
    if echo "$SRAM_CELL_LIST" | grep -qw "SRAM1RW512x32"; then
        SRAM_CHOSEN="SRAM1RW512x32"
    elif echo "$SRAM_CELL_LIST" | grep -qw "SRAM1RW256x32"; then
        SRAM_CHOSEN="SRAM1RW256x32"
    fi
    SRAM_PINS_FOUND="$(grep -m1 -E "module[[:space:]]+${SRAM_CHOSEN}\b" "$SRAM_V" || echo 'found module header')"
fi

# Inspect ICG cells & threshold_voltage_group in RVT .lib
ICG_CELLS_FOUND="UNVERIFIED (no RVT .lib found)"
VTH_GROUP_FOUND="UNVERIFIED (no RVT .lib found)"
if [[ -n "$RVT_LIB_SS" && -f "$RVT_LIB_SS" ]]; then
    ICG_CELLS_FOUND="$(grep -B4 'clock_gating_integrated_cell' "$RVT_LIB_SS" 2>/dev/null \
        | grep -oE 'cell\s*\(\s*"?[A-Za-z0-9_]+"?\s*\)' \
        | sed -E 's/.*\([[:space:]]*"?([A-Za-z0-9_]+)"?[[:space:]]*\)/\1/' | sort -u | head -n 12 | tr '\n' ' ' || true)"
    [[ -z "$ICG_CELLS_FOUND" ]] && ICG_CELLS_FOUND="NONE matched clock_gating_integrated_cell"
    VTH_GROUP_FOUND="$(grep -m3 'threshold_voltage_group' "$RVT_LIB_SS" 2>/dev/null | tr '\n' '; ' || true)"
    [[ -z "$VTH_GROUP_FOUND" ]] && VTH_GROUP_FOUND="NOT PRESENT in .lib (dc_synth.tcl will set default_threshold_voltage_group explicitly)"
fi

# -----------------------------------------------------------------------------
# 4. PNR_TOOL Recommendation (Decision D8)
# -----------------------------------------------------------------------------
ICC2_COLLATERAL_OK=0
if [[ -n "$RVT_NDM" && -n "$TECH_TF" && -n "$TLUP_CMAX" && -n "$TLUP_CMIN" ]]; then
    ICC2_COLLATERAL_OK=1
fi
INNOVUS_COLLATERAL_OK=0
if [[ ( -n "$TECH_LEF" || "$LEF_HAS_TECH_LAYERS" == "YES" ) && ( -n "$QRC_TECH" || ( -n "$CAP_CMAX" && -n "$CAP_CMIN" ) ) ]]; then
    INNOVUS_COLLATERAL_OK=1
fi

PNR_TOOL_RECOMMENDED="icc2"
PNR_TOOL_REASON="Default primary flow (SAED32 EDK is native Synopsys: NDM + .tf + .tluplus)."
if [[ "$ICC2_COLLATERAL_OK" -eq 1 && "$INNOVUS_COLLATERAL_OK" -eq 0 ]]; then
    PNR_TOOL_RECOMMENDED="icc2"
    PNR_TOOL_REASON="ICC2 collateral complete (NDM/TF/TLUPlus); Cadence tech.lef/capTable/QRC missing."
elif [[ "$ICC2_COLLATERAL_OK" -eq 0 && "$INNOVUS_COLLATERAL_OK" -eq 1 ]]; then
    PNR_TOOL_RECOMMENDED="innovus"
    PNR_TOOL_REASON="Cadence collateral complete (tech.lef + capTable/QRC); ICC2 NDM/TLUPlus missing."
elif [[ "$ICC2_COLLATERAL_OK" -eq 1 && "$INNOVUS_COLLATERAL_OK" -eq 1 ]]; then
    if [[ -n "${TOOL_PATH[icc2_shell]}" || -z "${TOOL_PATH[innovus]}" ]]; then
        PNR_TOOL_RECOMMENDED="icc2"
        PNR_TOOL_REASON="Both ICC2 and Innovus collaterals present; ICC2 selected as native SAED32 primary (Innovus also supported)."
    else
        PNR_TOOL_RECOMMENDED="innovus"
        PNR_TOOL_REASON="Both collaterals present and innovus binary detected without icc2_shell."
    fi
elif [[ -z "$SAED32_ROOT" ]]; then
    PNR_TOOL_RECOMMENDED="icc2"
    PNR_TOOL_REASON="SAED32_ROOT not installed in this sandbox; defaulting to icc2 (re-run on UIUC VM)."
fi

echo "[DAY0] PNR_TOOL recommendation: ${PNR_TOOL_RECOMMENDED} (${PNR_TOOL_REASON})"

# -----------------------------------------------------------------------------
# 5. Emit saed32_paths.tcl
# -----------------------------------------------------------------------------
cat > "$TCL_OUT" <<EOF
# =============================================================================
# AUTO-GENERATED by flow/scripts/day0/day0_check.sh on $(date -u '+%Y-%m-%dT%H:%M:%SZ')
# Host: $(hostname) | DO NOT COMMIT (git-ignored)
# =============================================================================

set SAED32_ROOT "${SAED32_ROOT}"
set PNR_TOOL_RECOMMENDED "${PNR_TOOL_RECOMMENDED}"

set SAED32_CORNER_SS "${CORNER_SS}"
set SAED32_CORNER_FF "${CORNER_FF}"
set SAED32_CORNER_TT "${CORNER_TT}"
set SAED32_SRAM_MACRO "${SRAM_CHOSEN}"

# Synopsys .db libraries
set SAED32_RVT_DB_SS "${RVT_DB_SS}"
set SAED32_RVT_DB_FF "${RVT_DB_FF}"
set SAED32_RVT_DB_TT "${RVT_DB_TT}"
set SAED32_HVT_DB_SS "${HVT_DB_SS}"
set SAED32_HVT_DB_FF "${HVT_DB_FF}"
set SAED32_HVT_DB_TT "${HVT_DB_TT}"
set SAED32_LVT_DB_SS "${LVT_DB_SS}"
set SAED32_LVT_DB_FF "${LVT_DB_FF}"
set SAED32_LVT_DB_TT "${LVT_DB_TT}"
set SAED32_SRAM_DB_SS "${SRAM_DB_SS}"
set SAED32_SRAM_DB_FF "${SRAM_DB_FF}"
set SAED32_SRAM_DB_TT "${SRAM_DB_TT}"

# Liberty .lib libraries (Innovus MMMC)
set SAED32_RVT_LIB_SS "${RVT_LIB_SS}"
set SAED32_RVT_LIB_FF "${RVT_LIB_FF}"
set SAED32_RVT_LIB_TT "${RVT_LIB_TT}"
set SAED32_HVT_LIB_SS "${HVT_LIB_SS}"
set SAED32_HVT_LIB_FF "${HVT_LIB_FF}"
set SAED32_HVT_LIB_TT "${HVT_LIB_TT}"
set SAED32_LVT_LIB_SS "${LVT_LIB_SS}"
set SAED32_LVT_LIB_FF "${LVT_LIB_FF}"
set SAED32_LVT_LIB_TT "${LVT_LIB_TT}"
set SAED32_SRAM_LIB_SS "${SRAM_LIB_SS}"
set SAED32_SRAM_LIB_FF "${SRAM_LIB_FF}"
set SAED32_SRAM_LIB_TT "${SRAM_LIB_TT}"

# ICC2 NDM reference libraries
set SAED32_RVT_NDM  "${RVT_NDM}"
set SAED32_HVT_NDM  "${HVT_NDM}"
set SAED32_LVT_NDM  "${LVT_NDM}"
set SAED32_SRAM_NDM "${SRAM_NDM}"

# Physical LEF files
set SAED32_TECH_LEF "${TECH_LEF}"
set SAED32_RVT_LEF  "${RVT_LEF}"
set SAED32_HVT_LEF  "${HVT_LEF}"
set SAED32_LVT_LEF  "${LVT_LEF}"
set SAED32_SRAM_LEF "${SRAM_LEF}"
set SAED32_SITE_NAME "${LEF_SITE_NAME}"

# Synopsys Tech / Extraction / Antenna / GDS map
set SAED32_TECH_TF     "${TECH_TF}"
set SAED32_TLUP_CMAX   "${TLUP_CMAX}"
set SAED32_TLUP_CMIN   "${TLUP_CMIN}"
set SAED32_TLUP_NOM    "${TLUP_NOM}"
set SAED32_TLUP_MAP    "${TLUP_MAP}"
set SAED32_ANTENNA_TCL "${ANTENNA_TCL}"
set SAED32_GDSOUT_MAP  "${GDSOUT_MAP}"

# Cadence extraction collateral
set SAED32_CAP_CMAX        "${CAP_CMAX}"
set SAED32_CAP_CMIN        "${CAP_CMIN}"
set SAED32_QRC_TECH        "${QRC_TECH}"
set SAED32_CADENCE_GDS_MAP "${CADENCE_GDS_MAP}"

# Reference GDSII files
set SAED32_RVT_GDS  "${RVT_GDS}"
set SAED32_HVT_GDS  "${HVT_GDS}"
set SAED32_LVT_GDS  "${LVT_GDS}"
set SAED32_SRAM_GDS "${SRAM_GDS}"

# Physical verification runsets
set SAED32_ICV_DRC_RS  "${ICV_DRC_RS}"
set SAED32_ICV_LVS_RS  "${ICV_LVS_RS}"
set SAED32_CALIBRE_DRC "${CALIBRE_DRC}"
set SAED32_CALIBRE_LVS "${CALIBRE_LVS}"

# Verilog simulation models
set SAED32_RVT_V  "${RVT_V}"
set SAED32_HVT_V  "${HVT_V}"
set SAED32_LVT_V  "${LVT_V}"
set SAED32_SRAM_V "${SRAM_V}"

# Reference cell names
set SAED32_DRIVE_CELL    "NBUFFX4_RVT"
set SAED32_DRIVE_PIN     "Y"
set SAED32_ICG_CELLS     [list CGLPPRX2_RVT CGLPPRX8_RVT]
set SAED32_CLK_BUFS      [list NBUFFX2_RVT NBUFFX4_RVT NBUFFX8_RVT NBUFFX16_RVT]
set SAED32_CLK_INVS      [list INVX2_RVT INVX4_RVT INVX8_RVT INVX16_RVT]
set SAED32_FILLER_CELLS  [list SHFILL128_RVT SHFILL64_RVT SHFILL3_RVT SHFILL2_RVT SHFILL1_RVT]
set SAED32_TIE_CELLS     [list TIEH_RVT TIEL_RVT]
EOF

# -----------------------------------------------------------------------------
# 6. Emit saed32_paths.mk
# -----------------------------------------------------------------------------
cat > "$MK_OUT" <<EOF
# AUTO-GENERATED by flow/scripts/day0/day0_check.sh on $(date -u '+%Y-%m-%dT%H:%M:%SZ')
# DO NOT COMMIT (git-ignored)
SAED32_ROOT          ?= ${SAED32_ROOT}
PNR_TOOL             ?= ${PNR_TOOL_RECOMMENDED}
SAED32_CORNER_SS     ?= ${CORNER_SS}
SAED32_CORNER_FF     ?= ${CORNER_FF}
SAED32_CORNER_TT     ?= ${CORNER_TT}
SAED32_SRAM_MACRO    ?= ${SRAM_CHOSEN}
SAED32_RVT_V         ?= ${RVT_V}
SAED32_HVT_V         ?= ${HVT_V}
SAED32_LVT_V         ?= ${LVT_V}
SAED32_SRAM_V        ?= ${SRAM_V}
SAED32_ICV_DRC_RS    ?= ${ICV_DRC_RS}
SAED32_ICV_LVS_RS    ?= ${ICV_LVS_RS}
SAED32_CALIBRE_DRC   ?= ${CALIBRE_DRC}
SAED32_CALIBRE_LVS   ?= ${CALIBRE_LVS}
SAED32_GDSOUT_MAP    ?= ${GDSOUT_MAP}
SAED32_RVT_GDS       ?= ${RVT_GDS}
SAED32_HVT_GDS       ?= ${HVT_GDS}
SAED32_LVT_GDS       ?= ${LVT_GDS}
SAED32_SRAM_GDS      ?= ${SRAM_GDS}
EOF

# -----------------------------------------------------------------------------
# 7. Emit day0_inventory.md
# -----------------------------------------------------------------------------
cat > "$MD_OUT" <<EOF
# Day-0 SAED32 Environment & Collateral Inventory

- **Generated:** $(date -u '+%Y-%m-%dT%H:%M:%SZ')
- **Host:** \`$(hostname)\`
- **Dry-Run Mode:** \`${DRY_RUN}\`
- **Discovered \`SAED32_ROOT\`:** \`${SAED32_ROOT:-MISSING}\`
- **Recommended \`PNR_TOOL\`:** **\`${PNR_TOOL_RECOMMENDED}\`** — ${PNR_TOOL_REASON}

## 1. EDA Tool Availability

| Tool | Status | Path | Version |
|---|---|---|---|
EOF

for t in "${TOOLS[@]}"; do
    st="MISSING"
    [[ -n "${TOOL_PATH[$t]}" ]] && st="OK"
    echo "| \`${t}\` | ${st} | \`${TOOL_PATH[$t]:-—}\` | \`${TOOL_VER[$t]}\` |" >> "$MD_OUT"
done

cat >> "$MD_OUT" <<EOF

### License Environment Variables
- \`SNPSLMD_LICENSE_FILE\`: \`${LIC_SNPS:-UNSET}\`
- \`LM_LICENSE_FILE\`: \`${LIC_LM:-UNSET}\`
- \`CDS_LIC_FILE\`: \`${LIC_CDS:-UNSET}\`
- \`lmstat\` summary: \`${LMSTAT_SUMMARY}\`

## 2. SAED32 Collateral Matrix

| Asset | Status | Path |
|---|---|---|
| RVT \`.db\` (SS: \`${CORNER_SS}\`) | $(status_tag "$RVT_DB_SS") | \`${RVT_DB_SS:-MISSING}\` |
| RVT \`.db\` (FF: \`${CORNER_FF}\`) | $(status_tag "$RVT_DB_FF") | \`${RVT_DB_FF:-MISSING}\` |
| HVT \`.db\` (SS: \`${CORNER_SS}\`) | $(status_tag "$HVT_DB_SS") | \`${HVT_DB_SS:-MISSING}\` |
| LVT \`.db\` (SS: \`${CORNER_SS}\`) | $(status_tag "$LVT_DB_SS") | \`${LVT_DB_SS:-MISSING}\` |
| SRAM \`.db\` (SS) | $(status_tag "$SRAM_DB_SS") | \`${SRAM_DB_SS:-MISSING}\` |
| RVT \`.lib\` (SS) | $(status_tag "$RVT_LIB_SS") | \`${RVT_LIB_SS:-MISSING}\` |
| SRAM \`.lib\` (SS) | $(status_tag "$SRAM_LIB_SS") | \`${SRAM_LIB_SS:-MISSING}\` |
| RVT \`.ndm\` | $(status_tag "$RVT_NDM") | \`${RVT_NDM:-MISSING}\` |
| HVT \`.ndm\` | $(status_tag "$HVT_NDM") | \`${HVT_NDM:-MISSING}\` |
| LVT \`.ndm\` | $(status_tag "$LVT_NDM") | \`${LVT_NDM:-MISSING}\` |
| SRAM \`.ndm\` | $(status_tag "$SRAM_NDM") | \`${SRAM_NDM:-MISSING}\` |
| Tech \`.tf\` (Milkyway/ICC2) | $(status_tag "$TECH_TF") | \`${TECH_TF:-MISSING}\` |
| TLUPlus Cmax | $(status_tag "$TLUP_CMAX") | \`${TLUP_CMAX:-MISSING}\` |
| TLUPlus Cmin | $(status_tag "$TLUP_CMIN") | \`${TLUP_CMIN:-MISSING}\` |
| TLUPlus Map | $(status_tag "$TLUP_MAP") | \`${TLUP_MAP:-MISSING}\` |
| Antenna Tcl | $(status_tag "$ANTENNA_TCL") | \`${ANTENNA_TCL:-MISSING}\` |
| GDS-out Map | $(status_tag "$GDSOUT_MAP") | \`${GDSOUT_MAP:-MISSING}\` |
| RVT \`.lef\` | $(status_tag "$RVT_LEF") | \`${RVT_LEF:-MISSING}\` |
| SRAM \`.lef\` | $(status_tag "$SRAM_LEF") | \`${SRAM_LEF:-MISSING}\` |
| Cadence \`tech.lef\` | $(status_tag "$TECH_LEF") | \`${TECH_LEF:-MISSING}\` |
| Cadence Cmax \`.cap\` | $(status_tag "$CAP_CMAX") | \`${CAP_CMAX:-MISSING}\` |
| Cadence QRC tech | $(status_tag "$QRC_TECH") | \`${QRC_TECH:-MISSING}\` |
| RVT GDS | $(status_tag "$RVT_GDS") | \`${RVT_GDS:-MISSING}\` |
| SRAM GDS | $(status_tag "$SRAM_GDS") | \`${SRAM_GDS:-MISSING}\` |
| ICV DRC \`.rs\` | $(status_tag "$ICV_DRC_RS") | \`${ICV_DRC_RS:-MISSING}\` |
| ICV LVS \`.rs\` | $(status_tag "$ICV_LVS_RS") | \`${ICV_LVS_RS:-MISSING}\` |
| Calibre DRC deck | $(status_tag "$CALIBRE_DRC") | \`${CALIBRE_DRC:-MISSING}\` |
| RVT Verilog sim model | $(status_tag "$RVT_V") | \`${RVT_V:-MISSING}\` |
| SRAM Verilog sim model | $(status_tag "$SRAM_V") | \`${SRAM_V:-MISSING}\` |

## 3. Detailed Library Inspection

- **RVT PVT corners:** \`${RVT_PVTS}\`
- **HVT PVT corners:** \`${HVT_PVTS}\`
- **LVT PVT corners:** \`${LVT_PVTS}\`
- **SRAM PVT corners:** \`${SRAM_PVTS}\`
- **Detected \`SRAM1RW*\` macros:** \`${SRAM_CELL_LIST}\`
- **Selected SRAM macro:** \`${SRAM_CHOSEN}\` (Pins: \`${SRAM_PINS_FOUND}\`)
- **Detected ICG cells:** \`${ICG_CELLS_FOUND}\`
- **\`threshold_voltage_group\` attribute:** \`${VTH_GROUP_FOUND}\`
- **LEF SITE name:** \`${LEF_SITE_NAME}\` | **Tech LAYER in cell LEF:** \`${LEF_HAS_TECH_LAYERS}\` | **BUSBITCHARS:** \`${LEF_BUSBITCHARS}\`

## 4. Next Steps on UIUC VM
1. Review any \`MISSING\` items above. If \`SRAM1RW512x32\` is absent, switch \`sram_sp.sv\` to \`SRAM1RW256x32\`.
2. Run the <1-minute Day-0 smoke checks:
   - \`dc_shell -f flow/scripts/day0/smoke_dc.tcl\`
   - \`pt_shell -f flow/scripts/day0/smoke_pt.tcl\`
   - \`fm_shell -f flow/scripts/day0/smoke_fm.tcl\`
   - \`bash flow/scripts/day0/smoke_vcs.sh\`
   - \`innovus -no_gui -batch -files flow/scripts/day0/smoke_innovus.tcl\` *(only if \`PNR_TOOL=innovus\`)*
3. Launch baseline synthesis: \`make -C flow syn TAG=baseline\`
EOF

echo "[DAY0] Emitted:"
echo "  - ${TCL_OUT}"
echo "  - ${MK_OUT}"
echo "  - ${MD_OUT}"
exit 0
