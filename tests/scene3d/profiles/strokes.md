# Keyed stroke drawings

```sh
zig build scene3d
zig-out/bin/scene3d run tests/scene3d/profiles/strokes.json --out /tmp/strokes
```

`result.json` inspects frames 1, 21 and 11: a filled shape moves above a
stationary tapered wave. The midpoint `strokes.png` is 128×128. Each frame
has 26 vertices and 13 faces (one fill, four bevel triangles, eight quads).

Apply `strokes` to an `empty` object. Supply one or more `layers`, each with
nonempty `drawings` sorted by strictly increasing integer `frame`. A layer
can set `visible` (default true), XYZ `offset` (default zero), and ribbon
`normal` (default +Z). Layers share the object's material and depth buffer;
use offsets for depth separation, not list order.

Each drawing contains `strokes` (possibly empty). Its `interpolation` to the
next drawing defaults to `constant` (hold). `linear` and `smooth` (smoothstep)
blend positions and effective radii by stroke and point index. Counts, cyclic
and fill flags must match for those intervals. Join and smoothing settings
hold until the next key. Outside the keyed range the nearest drawing holds.

- `points`: two or more XY or XYZ coordinates in local units. XY implies Z=0.
- `thickness`: positive full width (default 0.05). `pressure`: optional
  positive width multiplier per point (default 1). Both are limited to 1e6.
- `cyclic`: close a path of at least three points without repeating the
  first. `fill`: also add a simple planar centerline polygon. Both default
  to false. Fill overlaps the ribbon; this is not a watertight solid.
- `join`: `miter` (default, bevel beyond four radii) or `bevel`. Ends are
  flat. `smoothing`: 0–16 passes of 1:2:1 averaging on positions and radii,
  keeping open endpoints fixed. Default 0.

Ribbons follow 3D centers with width perpendicular to the segment and layer
normal, not the camera. Choose a normal not parallel to any segment. Avoid
coincident points, projected reversals and very tight bends; no overlap
repair is applied. Coordinates are limited to magnitude 1e12 and all
keyed drawings together to 500,000 points.
