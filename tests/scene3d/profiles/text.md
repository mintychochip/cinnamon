# TrueType text mesh

Place a TrueType font beside the case and use its basename as `file`. The
font is not downloaded, embedded or looked up in system directories.

```json
{
  "version": 1,
  "operations": [
    {"op":"text", "id":"title", "file":"LiberationSans-Regular.ttf",
     "text":"Title\nA B8", "size":2, "align":"center", "extrude":0.15}
  ],
  "inspect":[{"id":"title", "outputs":["mesh"]}]
}
```

`size` is the em in scene units (default 1), not measured cap height.
The first baseline lies on X at Y=0. LF starts a new line toward negative
Y. `line_height` is the baseline distance in em (default 1.2); `spacing`
adds em between glyph advances (default 0). `align` anchors each line's
advance width, including spaces, to X=0: `left` (default), `center` or
`right`. `extrude` is a positive distance from Z=0 toward +Z (default 0.1).
`resolution` samples each quadratic arc in 1–32 steps (default 6).

The native reader supports single sfnt TrueType files, Unicode cmap format
4 or 12, horizontal metrics and simple `glyf` outlines. Nested contours use
even-odd fill. Horizontal strips give triangular caps and quad walls. Use
nonintersecting contours: overlaps, touching loops and self-intersections
are unsupported and may fail or give incorrect geometry. Separate glyphs
are not unioned. No shaping, kerning, bidi, hint execution, variable-axis
adjustment, bevel, UVs or editable text data. Missing and composite glyphs
(including many accented letters), CFF and collections are unsupported.

Limits include 32 MiB per font, 1024 UTF-8 bytes per operation, 128 contours,
4096 encoded points and 2048 sampled segments per glyph, 16 million summed
squared segment counts, 200000 output vertices and 400000 faces. Empty or
whitespace-only geometry is rejected. Size and depth are at most 1e6;
line height must be positive and at most 100, and spacing within ±100.

To test locally with a font whose simple Latin `O` has one hole and whose
`A`, `B`, `8` are simple glyphs:

```sh
zig test src/scene3d/text.zig
zig build scene3d
python3 tests/scene3d/text.py zig-out/bin/scene3d /path/to/LiberationSans-Regular.ttf
```
