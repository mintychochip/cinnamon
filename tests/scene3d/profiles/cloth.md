# Cloth

```sh
zig build scene3d
zig-out/bin/scene3d run tests/scene3d/profiles/cloth.json --out /tmp/cloth
```

Read `/tmp/cloth/result.json`. The grid starts flat at frame 1. Its first-row
corners (vertices 0 and 8) stay fixed as the sheet falls onto a sphere.
The last request seeks backward to frame 8. Each evaluation replays from the
supplied mesh at rest, independent of request order. Frames at or before
`start_frame` return the original mesh. Only positions change; topology, UVs
and attributes are shared.

Add `{"op":"cloth","id":"x"}` after creating object `x`. Optional fields:

- `start_frame` (1), `fps` (24, range 1–1000), `substeps` (4 per frame)
  and `iterations` (6 per substep). Both counts allow 1–64.
- `gravity` ([0,0,-9.81], local units/s²), `damping` (0.01, fraction of
  displacement removed per substep), `pins` (empty, unique zero-based vertex
  indices). Pins override contacts.
- `structural` (1, edges), `shear` (0.8, quad diagonals), `bend` (0.15,
  distances across adjacent faces). These are correction fractions per
  iteration, not material constants. They and damping range from 0 to 1.
- `floor_z` and `sphere` are disabled by default. Supply a local floor height
  and/or `{"center":[0,0,-0.8],"radius":0.5}`. Radius must be positive;
  the sphere must be entirely above or tangent to the floor. Gravity and
  collider components are limited to magnitude 1e12.

This is an independent equal-mass Verlet solver, not Blender parity. Bending
resists distance changes, not signed angles. Only triangles and quads are
accepted, with at most two faces per edge. Loose edges act as strings.
Contacts project individual vertices against static shapes; no swept tests,
face contacts, friction model, self-collision or other scene colliders. Fast
motion can tunnel. Increasing substeps or iterations changes the response.
Transforms do not drive the simulation; animated upstream geometry supplies
one rest snapshot at the requested frame, not a motion history.

Per evaluation: 1–100,000 vertices, at most 300,000 explicit edges, 150,000
faces, 10,000 elapsed frames and 50 million work units (elapsed frames ×
substeps × iterations × (vertices + active distance links)).
