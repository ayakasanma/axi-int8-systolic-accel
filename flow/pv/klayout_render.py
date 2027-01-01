# =============================================================================
# flow/pv/klayout_render.py
# Headless KLayout GDSII -> High-Resolution PNG Renderer.
#
# Reusable for BOTH SAED32 commercial GDSII (M5 / UIUC VM) AND open-source
# OpenROAD GDSII (M6 shadow flow)!
#
# Usage:
#   QT_QPA_PLATFORM=offscreen klayout -zz -b -r flow/pv/klayout_render.py \
#       -rd input=flow/runs/exp3/outputs/tpu_top_pnr.gds \
#       -rd output=docs/img/tpu_top_gds.png \
#       -rd width=2400 -rd height=2400 \
#       [-rd lyp=path/to/layers.lyp] [-rd bg=#11161d] [-rd max_depth=-1]
# =============================================================================

import os
import sys
import pya


def _get_var(name, default=None):
    return globals().get(name, default)


def _apply_default_palette(view):
    """Apply clean, high-contrast color palette across metal/macro layers if no .lyp is provided."""
    palette = [
        0x4CC9F0,  # cyan (M1 / active)
        0x4895EF,  # blue (M2)
        0x4361EE,  # indigo (M3)
        0x7209B7,  # violet (M4)
        0xF72585,  # magenta (M5)
        0xFF9F1C,  # amber (M6)
        0x2EC4B6,  # teal (M7)
        0xE71D36,  # red (M8 PG)
        0xFFD166,  # gold (M9 PG)
        0x06D6A0,  # mint
        0xA8DADC,  # pale cyan
        0xF4A261,  # peach
    ]
    it = view.begin_layers()
    idx = 0
    while not it.at_end():
        lp = it.current()
        color = palette[idx % len(palette)]
        lp.fill_color = color
        lp.frame_color = color
        lp.dither_pattern = 1 if (idx % 3 == 0) else 5
        lp.visible = True
        idx += 1
        it.next()


def main():
    input_gds = _get_var("input")
    output_png = _get_var("output")
    width = int(_get_var("width", 2048))
    height = int(_get_var("height", 2048))
    lyp_file = _get_var("lyp", "")
    bg_color = str(_get_var("bg", "#0f141c"))
    max_depth = int(_get_var("max_depth", -1))

    if not input_gds or not output_png:
        sys.stderr.write(
            "[KLAYOUT-RENDER ERROR] Missing required -rd input=<file.gds> -rd output=<out.png>\n"
        )
        sys.exit(2)

    if not os.path.isfile(input_gds):
        sys.stderr.write(f"[KLAYOUT-RENDER ERROR] Input GDS not found: {input_gds}\n")
        sys.exit(1)

    out_dir = os.path.dirname(os.path.abspath(output_png))
    if out_dir and not os.path.isdir(out_dir):
        os.makedirs(out_dir, exist_ok=True)

    view = pya.LayoutView()
    view.set_config("background-color", bg_color)
    view.set_config("grid-visible", "false")
    view.set_config("text-visible", "false")

    view.load_layout(input_gds, 0)
    if lyp_file and os.path.isfile(lyp_file):
        view.load_layer_props(lyp_file)
    else:
        _apply_default_palette(view)

    if max_depth < 0:
        view.max_hier()
    else:
        view.min_hier_levels = 0
        view.max_hier_levels = max_depth

    view.zoom_fit()
    view.save_image(output_png, width, height)
    print(f"[KLAYOUT-RENDER] Rendered {input_gds} -> {output_png} ({width}x{height})")


main()
