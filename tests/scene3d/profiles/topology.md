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
- `vert_connect`: supply exactly two `vertices` that share exactly one
  face without already sharing an edge; that face splits into two polygons
  along the new diagonal. Corner data stays with its source corner.
- `dissolve_verts`: supply `vertices` to remove one at a time in order.
  The faces around each vertex merge into their union boundary, which must
  form one simple loop (a vertex used twice by one face, or incident faces
  forming disjoint fans, fail with `UnsupportedDissolveVertex`). The merged
  face takes face data from the last incident face; each corner takes data
  from the incident face whose remaining path starts at that vertex.
- `dissolve_faces`: require `faces`. Each connected region merges into its
  union boundary, which must form one simple loop or the edit fails with
  `UnsupportedDissolveFaces`. Interior vertices disappear. The merged face
  takes face data from the region's first face, with corners following the
  boundary path each vertex starts.
- `beautify`: require selected triangle `faces`. Interior edges shared by
  two selected triangles flip while the Delaunay (in-circle) test improves,
  in the quad's plane. Corner data follows the outgoing edge's original
  loop; face data follows the later of the two flipped faces.
- `dissolve_limited`: set `distance` to the angle limit in radians (required,
  0 to π). Angle-connected regions of the `faces` (all when omitted) merge,
  then boundary vertices within the limit of straight are dissolved.
- `smooth`: set `factor` (required) and optional `repeat` (1) and `axes`
  ([true, true, true]). Chosen `vertices` (all when omitted) move toward
  their edge-neighbor mean per enabled axis, one simultaneous pass per
  repeat. Point and corner data stay attached to their vertices.
- `edge_rotate`: supply one or more `edges`, processed in order, plus
  optional `use_ccw` (false). Each two-face manifold edge's endpoints
  shift one step along the union boundary of its faces (successors
  counterclockwise, predecessors clockwise) and the boundary re-splits
  at the shifted chord; face sizes are preserved, swapping sides when
  the faces differ. Boundary, non-manifold and wire edges are skipped,
  as are edges whose shifted chord already exists; a selection with no
  two-face edge at all fails. Corner data follows the outgoing edge's
  original loop; face data follows the first incident face
  counterclockwise, the second clockwise.
- `edge_split`: supply one or more `edges`. At each endpoint of a selected
  edge, face corners stay joined only across unselected edges; every
  resulting corner sector, and every loose-edge end, gets its own copy of
  the vertex. A vertex left with a single sector is unchanged (one edge of
  a closed shell splits nothing), and a selected loose edge detaches onto
  fresh endpoints. Layers copy with their corners and points. This is the
  `EDGE` split type; the by-vertices type is not implemented.
- `bridge_loops`: supply exactly two seed `edges` and optional
  `twist_offset` (0). Each seed expands to its edge loop: the boundary or
  wire edges walked through vertices with at most two loop edges each, so
  a loop is a simple cycle or open path. A boundary seed's loop follows
  face traversal; a wire seed's loop follows the seed pair as written.
  Interior, non-manifold or branching seeds fail, as do loops of unequal
  length or mixed open/closed kinds. Closed loops pair by the probed
  rule: flip each walk so its polygon normal faces the other loop's
  centroid, walk A forward and B backward at the rotation minimizing
  total squared spoke length (ties put B's start nearest its partner),
  flip quad winding only when neither walk flipped, and rotate the
  pairing by `twist_offset + 1` more steps when the twist is nonzero
  (-1 is a no-op). Open paths pair in whichever end-to-end orientation
  is nearer, with fixed winding, and reject nonzero twist. Corner and
  face data come from the face incident to each loop segment (loop A's
  side preferred); corners on a wire side copy corner 0. Bridged wire
  edges stop being loose. `number_cuts`, profile and interpolation
  options, the `PAIRS`/`CLOSED` types and multi-loop chains are not
  implemented.
- `edge_face_add`: supply one or more `edges`. The selection must split
  into simple cycles or open paths (at most two selected edges per
  vertex); each component of at least two edges gets one new face, in
  first-listed order, while single edges are ignored and a cycle that
  already is a face is skipped (creating nothing fails). A component is
  seeded by its first listed edge: the walk starts at that edge's first
  vertex as created (face-traversal first for face edges, lower index
  for wire edges) and leaves via the other selected edge there, or via
  the seed edge itself at a path endpoint; open paths close back to the
  start. The new face follows walk order. Face data comes from the seed
  edge's incident face; each corner copies the loop at its vertex in the
  face of its outgoing segment, except the last walk vertex, which uses
  its incoming segment, with the other segment as fallback. When UVs or
  face/corner layers are present every donor must resolve, so a pure
  wire loop then fails instead of receiving Blender's zero fill.
  Vertices-only creation is not implemented.
- `fill_holes`: cap every disjoint directed boundary loop with one polygon,
  including outer rims. Use coherently oriented open shells with simple flat
  openings, not planar sheets. No size, nesting or collision detection. Only
  point attributes are supported. Loose wires do not define openings.
