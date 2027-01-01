# Curve profile

`curve.json` sweeps a twisting rectangular section around a rational quarter
circle of radius 2. Its 25 rings give 100 vertices, 96 side quads and two
end faces. Remove `profile` for a 24-edge wire, or replace it with
`"bevel": 0.2, "segments": 12` for a round tube.

Use `op: "curve"`, a unique `id`, and `points` (at least two XYZ triples).
Choose `kind`:

- `poly` (default): straight segments.
- `bezier`: cubic segments. Supply one absolute XYZ coordinate per point in
  each of `handles_left` (incoming) and `handles_right` (outgoing). The first
  incoming and last outgoing handles are unused on open paths.
- `nurbs`: B-spline with optional positive `weights` per point (default 1,
  minimum 1e-50). `degree` defaults to min(3, point count minus one), must
  be 1–12 and less than point count. Open curves use uniform clamped knots
  unless `knots` supplies a nondecreasing vector of point count + degree + 1
  values, with each endpoint repeated degree + 1 times and interior knots
  repeated at most degree times. Cyclic curves use uniform periodic knots
  only and need not pass through their controls.

`resolution` is subdivisions per segment or nonempty knot span (default 1
for poly, 12 otherwise), not arc-length sampling. Set `cyclic: true` with
at least three controls to close without repeating the first point.

`bevel` is a positive circle radius (`segments` defaults to 8, minimum 3),
or a scale factor for a custom `profile` of at least three XY pairs. Supply
a simple polygon in either winding, without repeating the start. `caps`
defaults to true for open sweeps; cyclic sweeps join the last ring to the
first. Without `bevel` or `profile`, only vertices and loose edges are built.

`taper` (positive scale) and `tilt` (radians about the tangent) are optional
arrays, one number per control. They interpolate linearly along poly and
Bezier spans and with the rational basis on NURBS. Frames follow sampled
chords by parallel transport, distributing cyclic closure twist evenly.

Output is a sampled mesh, not editable spline data. Coincident consecutive
samples and sweep reversals are rejected. Tight bends, coarse sampling,
large twists and overlapping profiles may self-intersect; no intersection
repair, UVs or adaptive subdivision is provided. Input magnitudes are limited
to 1e50 and output to four million vertices.
