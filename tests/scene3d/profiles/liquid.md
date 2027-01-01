# Liquid particles

```sh
zig build scene3d
zig-out/bin/scene3d run tests/scene3d/profiles/liquid.json --out /tmp/liquid
```

Inspect `/tmp/liquid/result.json`. At frame 1 a block of 27 points starts
above the floor. By frame 16 it has fallen and spread on contact. The last
request seeks back to frame 4 during free fall. No surface is generated;
inspect the points or instance geometry on them to visualize the fluid.

Add `{"op":"liquid","id":"drop"}` after creating the object. Sample the
**volume** with one vertex per particle, roughly `spacing` apart. A cube
primitive supplies only its corners. The output keeps point order but
removes edges, faces, UVs and input attributes, even at or before the start
frame. Every request replays from that frame's upstream geometry snapshot,
not a history of animated transforms or meshes. All values are local.

Optional fields (defaults in parentheses):

- `spacing` (0.1, range 1e-5–1e4) sets the rest lattice pitch.
- `bounds_min` ([-2,-2,-2]) and `bounds_max` ([2,2,2]) constrain particle
  centers. Each min must be strictly below its max. Start inside or on the box.
- `gravity` ([0,0,-9.81] units/s²), `velocity` ([0,0,0] units/s, common
  initial velocity). Bounds and both motion vectors allow magnitudes up to
  1e6 per component. `velocity_attributes` (false) exports `velocity_x`,
  `velocity_y`, `velocity_z` as scalar point attributes in units/s.
- `start_frame` (1), `fps` (24, 1–1000), `substeps` (4 per frame, 1–64),
  `iterations` (4 density projections per substep, 1–32). `viscosity`
  (0.05, 0–1) is an XSPH neighbor smoothing fraction per substep.

This equal-mass position-based fluid approximates incompressibility by
projecting excess Poly6 density within twice the spacing. Underdense free
surfaces exert no suction. A short-range repulsion limits overlaps. Box
contacts remove outward velocity; there are no other colliders, boundary
density samples, friction, surface tension, emitters or adaptive timesteps.
Expect some compression, especially near walls. Speed is capped at half a
spacing per substep and corrections at 0.2 spacing per iteration. Increase
substeps for fast motion. Changing the timestep changes the result.

Per evaluation: 1–20,000 points, at most 10,000 elapsed frames and 3 million
point visits (points × elapsed frames × substeps × (iterations + 1)).
Spatial grid searches allow 60 million candidate pair checks in total and
400,000 interacting pairs per grid build. Reduce packing or duration if
`LiquidTooLarge` is reported.
