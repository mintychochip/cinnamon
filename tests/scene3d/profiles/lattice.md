# Lattice

After `zig build scene3d`, run `zig-out/bin/scene3d run tests/scene3d/profiles/lattice.json --out /tmp/lattice-example`. The middle control lifts a sheet. Vertex 4 reaches Z = 0, 0.5 and 1 at frames 1, 6 and 11. At frame 11 vertex 3 reaches 0.125 (half influence), vertex 5 reaches 0.25 and the first row stays pinned.

- `resolution` gives X, Y, Z point counts (2–64 each, default `[2,2,2]`). `min` and `max` are opposite corners of the rest cage in mesh-local coordinates, default `[-1,-1,-1]` to `[1,1,1]`. Each span must be positive.
- `controls` lists unique zero-based `index` and XYZ `offset` pairs. For resolution `[U,V,W]` use `index = x + U*(y + V*z)`. Offsets are displacements in mesh-local units. Unlisted points stay at rest.
- `interpolation` is `linear` (trilinear) or `bspline` (default, uniform cubic on each axis). Out-of-range samples repeat the nearest boundary control. The spline smooths across knots rather than passing through them: at the center the middle control contributes `(2/3)^3` of its displacement.
- `strength` defaults to 1. Optional `keys` replace it with an animated scalar, using increasing frame numbers, linear interpolation by default and held endpoints. `vertex_group` multiplies strength by a named point attribute in [0,1]; `invert` uses one minus the weight. Only vertex positions change.

Reference for this linear-key profile: `blender -b --factory-startup --python-exit-code 1 -P tests/scene3d/oracle/lattice.py -- tests/scene3d/profiles/lattice.json /tmp/lattice-blender.json`. Compare coordinates with float tolerance (1e-5), connectivity exactly.
