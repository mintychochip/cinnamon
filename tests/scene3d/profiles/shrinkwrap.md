# Shrinkwrap

```sh
zig build scene3d
zig-out/bin/scene3d run tests/scene3d/profiles/shrinkwrap.json --out zig-out/wrap
```

Add a modifier with `{"op":"shrinkwrap","id":"cloth","target":"roof"}`.
Both objects must already exist. The target is evaluated at the requested
frame, including its own modifiers and object hierarchy. Only local positions
on the wrapped object change. `weights` is optional, one number from 0 to 1
per input vertex, in stack order. A weight of 0 keeps the original position.

`method` selects one of:

- `nearest_surfacepoint` (default): closest point on a target triangle,
  including edge and corner regions.
- `nearest_vertex`: closest target vertex, including loose points.
- `project`: intersect triangles along a local `axis` (`x`, `y` or `z`, default
  `z`). `positive` defaults to true, `negative` to false. At least one must
  be enabled. Choose the closest hit within `limit` (0 means unlimited).
  Ray misses retain the input position.

This implements the on-surface mode. A positive `offset` retreats toward the
original point, and a negative one moves beyond the hit. The nearest methods
use target-space distances; projection uses the source axis. The differential
case checks a moving plane, offsets, masks, negative-axis hits, misses and
frame seeking against Blender 5.0.1. It does not establish equivalence for
nonuniform scales, equal-distance ties, complex polygons or degenerate meshes.
No target-normal projection, inside/outside modes or face culling. A query is
limited to 64 million vertex–triangle or vertex–vertex comparisons.
