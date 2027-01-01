# Painting vertex colors and weights

Run `zig-out/bin/scene3d run tests/scene3d/profiles/paint.json --out /tmp/paint`.
The example paints a ramp on a strip, normalizes it against a constant
weight and displaces along Z. In each row the `lift` values are 0, 1/2,
2/3 and the resulting heights are 0, 0.75, 1. A separate orange stroke
starts on the middle column. After one blur its `red` values are 1/3,
1/2, 1/3 in each row.

For `{"op":"paint","id":"x","mode":"fill","layer":"lift","value":0.5}`,
`lift` is a scalar point attribute usable as `deform.vertex_group`.
Alternatively set `channels:["red","green","blue"]` and `color:[1,0.5,0.25]`
for RGB. These are three independent scalar attributes, not a material or
an automatic viewport color. Names must be distinct, nonempty and cannot
replace face or corner attributes. Values, color components and `strength`
are in [0,1]. Strength defaults to 1 and blends from the previous value;
new layers start at zero. Painting does not change geometry or UVs.

- `fill` paints every point. The default target is 1 (white for RGB).
- `gradient` projects each vertex onto the local 3D segment from `start`
  to `end` (minimum length 1e-12), clamping beyond its ends. Interpolates
  `value` to `end_value` or `color` to `end_color`, default black to white.
- `brush` uses the same target as fill. Supply `points` as local XYZ
  triples and a `radius` (1e-12 to 1e50). One point is a dab; multiple
  points form a continuous stroke. The closest segment sets influence,
  even across disconnected surfaces. `falloff` is `smooth` (smoothstep),
  `linear` or `constant` inside the radius. Repeat operations to build up.
- `blur` moves existing values toward the mean of each point and its
  edge neighbors, simultaneously. `iterations` defaults to 1 (max 1000).
  Isolated points keep their values.
- `normalize` takes `groups` instead of `layer` or `channels`: list 2–64
  existing weight layers to divide by their per-vertex sum. Zero rows
  stay zero. Use after painting or blurring individual weights.

Each operation edits at most 32 million scalar entries. Brush strokes
allow at most 65,536 points and 100 million vertex × point visits. Blur
allows 100 million (vertex + edge) × layer × iteration visits.
