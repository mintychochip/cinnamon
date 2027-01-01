# Procedural surfaces

```sh
zig build scene3d
zig-out/bin/scene3d run tests/scene3d/profiles/generate.json --out zig-out/generate
```

Check `result.json` for these vertex/edge/face counts and bounds (allow
roundoff). The ramp grows by one quad per frame.

- Tube: 16/24/8, (-1,-1,0) to (1,1,2).
- Ramp at frame 5: 10/13/4, (-2,0,0) to (2,2,1.5).
- Ramp at frame 9: 18/25/8, (-2,-2,0) to (2,2,3).
- Patch: 3/3/1, (0,0,0) to (1,0,1).
- Rail: 8/12/6, (0,-0.1,-0.1) to (2,0.1,0.1).
- Fold: 6/6/2, (0,0,0) to (1,1,1).

Use `{"op":"generate","id":"tube","mode":"screw","steps":8}` on an
existing mesh. Each operation evaluates in local coordinates in stack order.
Only options listed for that mode affect it. These are subsets, not full
Blender implementations.

- `screw`: rotate the profile about local `axis` X, Y or Z (default Z)
  through `angle` radians (default one positive revolution), moving a total
  `screw_offset` (default 0) along that axis in `steps` segments (16).
  Exactly one revolution in either direction with zero offset closes the
  seam (minimum 3 steps); stationary axis points are shared. No end caps,
  intersection cleanup or automatic winding correction. Use ordered edges
  for consistent normals. Avoid axial edges, zero-length edges and steps
  spanning a full turn. Helical quads need not be planar.
- `wireframe`: replace the input with independent capped square struts of
  side `thickness` (0.02), centered on each edge. No joint welding or miters.
  For this and `screw`, `edges` is a list of unique existing vertex pairs
  (zero-based); omitted or empty means all edges in ascending index order.
  Only selected endpoints contribute. Point attributes follow endpoints;
  UVs and face/corner attributes are unsupported for these two modes.
- `build`: show a prefix of faces, or edges if no faces, or points otherwise.
  Starts empty at `frame_start` (1), rounds down during `frame_duration`
  (100 frames), then restores the input including loose geometry. `reverse`
  (false) reverses time. No random order. Inspect counts only when empty.
- `mask`: retain points whose scalar point attribute named by `vertex_group`
  exceeds `threshold` (0); `invert:true` keeps the rest instead. Edges and
  faces require all their vertices; no cutting or interpolation.
- `edge_split`: separate face fans across edges where the normal angle exceeds
  `angle` (default π/6 radians, range 0 to π). Faces touching only at a point
  also separate. Use nondegenerate faces; edges with more than two faces fail.
  Loose edges stay with the first fan. No sharp-edge tags or custom normals.

Build, mask and edge split retain UVs and scalar attributes on surviving data.
