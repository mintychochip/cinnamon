# Surface particles and hair

```sh
zig build scene3d
zig-out/bin/scene3d run tests/scene3d/profiles/particles.json --out /tmp/particles
cat /tmp/particles/result.json
```

The spray has 64 points at Z=2 on frame 25, none on frame 49 and 64 at
Z=0 when seeking back to frame 1. Empty meshes have no world bounds, so
request counts alone then. The 24 open hair tubes have 840 vertices,
1,560 edges and 720 quads. Remove `radius` for 168 vertices and 144 edges.

`{"op":"particles","id":"x"}` replaces the previous mesh of `x`.
Sampling uses local triangle areas and uniform barycentric positions, not
vertex counts. Choose `count` (default 100) or `density` (nonnegative
candidates per unit area, rounded to the nearest whole count). `seed`
(default 0, unsigned 64-bit) repeats the draw sequence on every evaluation.
Optional `density_attribute` names a point attribute in [0,1]: its
interpolated value is the probability of keeping each candidate.

- `mode:"emitter"` (default): emit loose points starting at `start_frame`
  (1). Set `end_frame` to distribute births evenly over an inclusive frame
  range instead of a burst. With `fps` (24, range 1–1000), points live for
  `lifetime` seconds (2, positive, exclusive end). Motion starts along the
  triangle normal at `speed` (1 unit/s) with constant local `gravity`
  ([0,0,-9.81] units/s²). No collisions or frame cache.
- `mode:"hair"`: static strands with `segments` (6, range 1–64) edges.
  `length` (1, positive) sets normal height, scaled by an optional [0,1]
  point `length_attribute`; zero suppresses a strand. `curvature` (0,
  ±100) offsets tips sideways in height units with quadratic falloff to
  the roots. `clump` (0–1, default 0) blends toward the nearest of the
  first `clumps` strands (4, range 1–64) with the same falloff. A positive
  `radius` sweeps open tubes with `sides` (5, range 3–32) instead of wires.

Upstream geometry is sampled at the requested frame, not historical births.
Use a triangulable surface with up to 500,000 triangles. Limits before masks:
100,000 candidates and 500,000 hair vertices. Speed, gravity components,
lifetime, length and radius are limited to magnitude 1e12. Input attributes
and UVs are not copied to the generated mesh.
