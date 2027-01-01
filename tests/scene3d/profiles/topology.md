# Editing mesh topology

From the repository root:

```sh
zig build scene3d
zig-out/bin/scene3d run tests/scene3d/profiles/topology.json --out zig-out/topology
```

In `result.json`, the tile should have four upward triangles, with heat 3
at the new center. The closed shell has volume 1/6. The panel contains two
coincident but disconnected triangulated squares.

Use `{"op":"topology","id":"tile","mode":"flip_normals","faces":[2]}`
on an existing mesh. Indices are zero-based in the current mesh, not the
original. Use unique face indices. Edits preserve loose edges and remap UVs
and scalar attributes; ambiguous layer changes fail with `UnsupportedLayers`.

- `triangulate`, `flip_normals`, `poke`: omit `faces` or pass `[]` for all.
  Triangulation uses the export triangulator (including its f32 precision
  check and planar n-gon constraints). Flipping reverses polygon and corner
  order. Poke creates a triangle fan at the arithmetic mean and averages
  point and corner data there. Use simple planar faces whose center sees
  every edge; inverted or zero-area fan triangles are rejected.
- `split` and `duplicate` require `faces`. Split detaches the region at its
  shared points. Duplicate appends a disconnected copy in place. Both keep
  connections within the selection. Neither subdivides edges.
- `recalc_normals`: propagate winding across shared edges. Closed components
  use positive signed volume; open components keep their first face's winding.
  Non-orientable surfaces and edges with more than two incident faces fail.
- `weld`: set `distance` in local units (default `1e-6`, zero for exact
  matches). Representatives are chosen in increasing X then index order;
  matches are not transitive. The sweep stops with `WeldTooDense` after
  32 million candidate checks. Point attributes must match. Consecutive
  repeated corners collapse only without corner layers or UVs. Faces below
  three corners disappear; pinched faces fail. No overlapping-face cleanup.
- `dissolve`: supply one shared edge, e.g. `"edges":[[0,2]]` for triangles
  `[0,1,2]` and `[0,2,3]`. Requires opposite edge directions and a simple
  triangulable result. No UVs, corner layers or differing face attributes.
- `fill_holes`: cap every disjoint directed boundary loop with one polygon,
  including outer rims. Use coherently oriented open shells with simple flat
  openings, not planar sheets. No size, nesting or collision detection. Only
  point attributes are supported. Loose wires do not define openings.
