# =============================================================================
# flow/openroad/render_layout.py
# Headless KLayout GDSII -> High-Resolution Publication-Quality PNG Renderer
# tailored for FreePDK45 / Nangate45 Open-Source Shadow Flow layouts.
#
# Renders crisp multi-metal ASIC die-shot PNGs where standard cells, M2-M6
# signal routing density, M7-M8 PDN core ring/mesh, and all 8 SRAM1RW512x32
# hard macros are unmistakably clear at full-chip scale (2048x2048).
#
# Usage:
#   QT_QPA_PLATFORM=offscreen klayout -zz -b -r flow/openroad/render_layout.py \
#       -rd input=flow/openroad/build/symmetric/tpu_top_symmetric.gds \
#       -rd output=docs/img/floorplan_b_symmetric_layout.png \
#       -rd width=2048 -rd height=2048
# =============================================================================

import os
import sys
import pya


def _var(name, default=None):
    return globals().get(name, default)


# High-contrast dark-background ASIC die-shot palette for FreePDK45 GDS layers:
#   (gds_layer, datatype): (fill_rgb, frame_rgb, dither_idx, width_px, visible)
# Note: (235, 0) OUTLINE is intentionally hidden because at full-chip scale
# 260k stdcell/filler outlines merge into solid white; hiding OUTLINE lets
# the real silicon routing fabric (M2-M6) and 4-bank SRAM macros shine!
LAYER_STYLES = {
    # Silicon foundation (subtle dark teal/violet beneath routing)
    (1, 0):   (0x163832, 0x163832, 0, 0, True),   # active
    (9, 0):   (0x3B1D5A, 0x3B1D5A, 0, 0, True),   # poly
    (10, 0):  (0x495057, 0x495057, 0, 0, False),  # contact
    # Metals 1..10 (rich, distinct EDA color stack)
    (11, 0):  (0x1D4ED8, 0x2563EB, 0, 0, True),   # metal1 (stdcell rails & SRAM sub-arrays)
    (13, 0):  (0x00B4D8, 0x00B4D8, 0, 0, True),   # metal2 (V local routing)
    (15, 0):  (0x10B981, 0x10B981, 0, 0, True),   # metal3 (H local routing)
    (17, 0):  (0xFBBF24, 0xFBBF24, 0, 0, True),   # metal4 (V intermediate routing & SRAM pins/PG)
    (19, 0):  (0xF97316, 0xF97316, 0, 0, True),   # metal5 (H upper routing)
    (21, 0):  (0xEC4899, 0xEC4899, 0, 0, True),   # metal6 (V upper routing)
    (23, 0):  (0xF43F5E, 0xFB7185, 5, 1, True),   # metal7 (H PDN mesh & core ring, stippled)
    (25, 0):  (0xE11D48, 0xFDA4AF, 5, 1, True),   # metal8 (V PDN mesh & core ring, stippled)
    (27, 0):  (0xA855F7, 0xC084FC, 0, 1, True),   # metal9
    (29, 0):  (0x7C3AED, 0xA78BFA, 0, 1, True),   # metal10
    # Vias hidden at full-chip view to preserve crisp metal tracks
    (12, 0):  (0x90E0EF, 0x90E0EF, 0, 0, False),
    (14, 0):  (0x90E0EF, 0x90E0EF, 0, 0, False),
    (16, 0):  (0xFFE6A7, 0xFFE6A7, 0, 0, False),
    (18, 0):  (0xFFBF69, 0xFFBF69, 0, 0, False),
    (20, 0):  (0xFF70A6, 0xFF70A6, 0, 0, False),
    (22, 0):  (0xFF758F, 0xFF758F, 0, 0, False),
    (24, 0):  (0xFFB3C1, 0xFFB3C1, 0, 0, False),
    # Hide 260k individual stdcell outlines
    (235, 0): (0x38BDF8, 0x38BDF8, 1, 0, False),
}


def main():
    input_gds = str(_var("input", ""))
    output_png = str(_var("output", ""))
    width = int(_var("width", 2048))
    height = int(_var("height", 2048))
    bg_color = str(_var("bg", "#090d14"))

    if not input_gds or not output_png:
        sys.stderr.write("[RENDER ERROR] Missing -rd input=... and/or -rd output=...\n")
        sys.exit(2)
    if not os.path.isfile(input_gds):
        sys.stderr.write(f"[RENDER ERROR] Input GDS not found: {input_gds}\n")
        sys.exit(1)

    out_dir = os.path.dirname(os.path.abspath(output_png))
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)

    view = pya.LayoutView()
    view.set_config("background-color", bg_color)
    view.set_config("grid-visible", "false")
    view.set_config("text-visible", "false")

    view.load_layout(input_gds, 0)
    view.add_missing_layers()

    it = view.begin_layers()
    while not it.at_end():
        lp = it.current()
        key = (lp.source_layer, lp.source_datatype)
        if key in LAYER_STYLES:
            fill_c, frame_c, dither, lwidth, vis = LAYER_STYLES[key]
            lp.fill_color = fill_c
            lp.frame_color = frame_c
            lp.dither_pattern = dither
            lp.width = lwidth
            lp.visible = vis
        else:
            lp.visible = False
        it.next()

    view.max_hier()
    view.zoom_fit()
    view.save_image(output_png, width, height)

    size_kb = os.path.getsize(output_png) / 1024.0
    print(f"[RENDER] Saved {output_png} ({width}x{height}, {size_kb:.1f} KB) from {input_gds}")


main()
