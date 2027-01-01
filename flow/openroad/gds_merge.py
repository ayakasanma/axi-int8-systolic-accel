# =============================================================================
# flow/openroad/gds_merge.py
# Headless KLayout DEF + StdCell GDS + Synthetic SRAM GDS -> Merged GDSII.
#
# Usage:
#   klayout -zz -b -r flow/openroad/gds_merge.py \
#       -rd design_name=tpu_top \
#       -rd in_def=flow/openroad/build/symmetric/tpu_top_routed.def \
#       -rd out_gds=flow/openroad/build/symmetric/tpu_top_symmetric.gds \
#       -rd tech_file=/opt/eda/pdk/nangate45/FreePDK45.lyt \
#       -rd lef_files="/opt/eda/pdk/nangate45/lef/NangateOpenCellLibrary.tech.lef,/opt/eda/pdk/nangate45/lef/NangateOpenCellLibrary.macro.mod.lef,flow/openroad/macros/SRAM1RW512x32.lef" \
#       -rd gds_files="/opt/eda/pdk/nangate45/gds/NangateOpenCellLibrary.gds,flow/openroad/macros/SRAM1RW512x32.gds"
# =============================================================================

import os
import sys
import pya


def _var(name, default=None):
    return globals().get(name, default)


def main():
    design_name = str(_var("design_name", "tpu_top"))
    in_def = str(_var("in_def", ""))
    out_gds = str(_var("out_gds", ""))
    tech_file = str(_var("tech_file", "/opt/eda/pdk/nangate45/FreePDK45.lyt"))
    lef_files_raw = str(_var("lef_files", ""))
    gds_files_raw = str(_var("gds_files", ""))

    if not in_def or not out_gds:
        sys.stderr.write("[GDS-MERGE ERROR] Missing -rd in_def=... and/or -rd out_gds=...\n")
        sys.exit(2)

    lef_list = [os.path.abspath(p.strip()) for p in lef_files_raw.split(",") if p.strip()]
    gds_list = [os.path.abspath(p.strip()) for p in gds_files_raw.split(",") if p.strip()]

    tech = pya.Technology()
    if os.path.isfile(tech_file):
        tech.load(tech_file)

    load_opts = tech.load_layout_options
    load_opts.lefdef_config.lef_files = lef_list
    load_opts.lefdef_config.dbu = 0.0005  # Match Nangate45 GDS DBU (0.5 nm = 2000 dbu/um)
    load_opts.lefdef_config.produce_obstructions = False
    load_opts.lefdef_config.produce_placement_blockages = False
    load_opts.lefdef_config.produce_regions = False
    load_opts.lefdef_config.produce_cell_outlines = True

    print(f"[GDS-MERGE] Reading routed DEF: {in_def}")
    layout = pya.Layout()
    layout.read(in_def, load_opts)
    layout.dbu = 0.0005

    top_cell = layout.top_cell()
    if top_cell is None:
        sys.stderr.write("[GDS-MERGE ERROR] No top cell found after reading DEF!\n")
        sys.exit(1)

    # Clear LEF abstract placeholder shapes on referenced cells before merging full GDS
    merged_cells = set()
    for gds_path in gds_list:
        if not os.path.isfile(gds_path):
            sys.stderr.write(f"[GDS-MERGE ERROR] GDS library not found: {gds_path}\n")
            sys.exit(1)
        print(f"[GDS-MERGE] Merging cell GDS library: {gds_path}")
        lib_ly = pya.Layout()
        lib_ly.read(gds_path)

        # Build name -> cell map for the source library
        for src_cell in lib_ly.each_cell():
            cname = src_cell.name
            if not layout.has_cell(cname):
                continue
            dst_idx = layout.cell_by_name(cname)
            dst_cell = layout.cell(dst_idx)
            dst_cell.clear()
            dst_cell.copy_tree(src_cell)
            merged_cells.add(cname)

    # Verify all referenced subcells (except VIA* generated cells) were merged
    missing = []
    for ci in top_cell.called_cells():
        cname = layout.cell(ci).name
        if cname not in merged_cells and not cname.startswith("VIA"):
            missing.append(cname)
    if missing:
        print(f"[GDS-MERGE WARN] Unmerged cells (kept LEF geometry): {missing[:10]} (total {len(missing)})")
    else:
        print(f"[GDS-MERGE] Merged {len(merged_cells)} cell masters cleanly (0 missing).")

    out_dir = os.path.dirname(os.path.abspath(out_gds))
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)

    save_opts = pya.SaveLayoutOptions()
    save_opts.format = "GDS2"
    save_opts.dbu = 0.0005
    layout.write(out_gds, save_opts)

    bb = top_cell.dbbox()
    size_mb = os.path.getsize(out_gds) / (1024.0 * 1024.0)
    print(
        f"[GDS-MERGE] Wrote {out_gds} ({size_mb:.2f} MB) | top={top_cell.name} | "
        f"bbox=({bb.left:.2f},{bb.bottom:.2f})->({bb.right:.2f},{bb.top:.2f}) um"
    )


main()
