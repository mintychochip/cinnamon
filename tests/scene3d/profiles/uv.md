# Corner UV editing

```sh
zig build scene3d
zig-out/bin/scene3d run tests/scene3d/profiles/uv.json --out zig-out/uv
```

Compare `result.json` with `fold.obj` (`vt` and face texture indices).
The fold has twelve UV pairs, in polygon order and then vertex order within
each polygon. The first two quads share UVs along edge 2–3. The third is
packed separately across the cut at 4–5, without splitting mesh vertices.

`{"op":"uv","id":"fold","mode":"unwrap","seams":[[4,5]]}` replaces the
single UV layer on all faces. Coordinates are local; no view or selection
is involved. Only the settings listed for each mode apply.

- `planar`: normalize the two projected axes to the bounds of face vertices
  (constant components map to 0.5). `axis` is `z` by default (XY); `x`
  projects YZ and `y` projects ZX.
- `cube`: choose the dominant signed normal per polygon, with the same
  normalization and U flipped for negative normals. Sides can overlap.
- `cylindrical` and `spherical`: longitude around `axis` through the local
  origin, with normalized height or latitude respectively. Use centered
  geometry and faces spanning less than half a revolution. At the longitude
  cut U may exceed 1 for repeat sampling. Poles borrow the face's mean U.
  Flat cylinder caps project separately and may overlap the sides.
- `unwrap`: rigidly unfold simple, planar, consistently wound faces around
  their shared edges and pack the resulting charts. `seams` lists undirected
  zero-based vertex pairs on polygon edges, for this operation only. Supply
  enough cuts to open curved or closed surfaces; inconsistent unfolding
  cycles fail with `NeedsSeams`. No stretch solver or self-overlap detection.
- `pack`: keep existing UVs connected across an edge only when both endpoint
  pairs match exactly. Optional `seams` also block traversal. A cut need not
  disconnect a chart if another path exists. Both packing modes reject
  non-manifold edges and center each island in its own square grid cell in
  first-face order. `margin` is the inset per side as a fraction of cell
  width (default 0.02, range `[0,0.5)`). Scaling preserves each island's
  aspect ratio, not relative texel density. No rotation or nesting.
- `transform`: scale existing UVs by `scale` (default `[1,1]`), then rotate
  by `rotation` radians counterclockwise around `pivot` (default `[0.5,0.5]`
  for both scale and rotation), then add `offset`. Rotation and offset default
  to zero. No clipping. Both `transform` and `pack` require UVs.
