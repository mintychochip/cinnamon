# Procedural path-tracing materials

```sh
zig build scene3d -Doptimize=ReleaseFast
zig-out/bin/scene3d run tests/scene3d/profiles/shader.json --out /tmp/shader
```

`shader.png` (128 × 128) shows a mottled teal and copper sphere over a UV
checkerboard. Increase the floor's `scale` to make smaller tiles. The sphere's
noise controls its color, roughness and metallic fraction. Its upward-facing
triangles also emit a little light. The graph runs on camera and bounce hits,
not in the rasterizer or on shadow tests.

On a `material` operation, `surface.shader.nodes` lists 1–64 nodes in evaluation
order. `inputs` lists zero-based **earlier** node indices. Connect at least one
output (`base_color`, `roughness`, `metallic`, `emission`) to a node index.
Outputs replace the corresponding material defaults. Colors are linear RGB,
clipped to 0–1. Scalar outputs take the first component, clipped to 0–1 or
0–1000 for emission. Specular stays constant; emission uses the final base color.

- No inputs: `base` reads the required sRGB byte `color` converted to linear;
  `color` uses a linear triple in `color`; `scalar` broadcasts `value` to all
  three components. Constants default to zero. `position` is world space;
  `normal` is the flat world normal facing the incident ray. `uv` gives
  `[u,v,0]` from barycentrically interpolated polygon-corner UVs, or zero
  without a UV layer. No automatic unwrap.
- One input: `x`, `y`, `z` broadcast a component. `sin` works componentwise
  in radians. `noise` gives smooth 3D lattice value noise; `checker` gives
  parity (0 or 1) of the sum of floored coordinates. Both multiply all three
  input coordinates by `scale` (default 1) before sampling.
- `ramp` uses the first component of one input. Supply 2–16 `stops` with
  strictly increasing `at` positions and RGB `color` triples, all in 0–1.
  Interpolation is linear, holding the end colors outside the stop range.
- `add`, `subtract`, `multiply` take two inputs componentwise. `mix` takes
  two vectors and a third input whose first component blends from the first
  to the second, clamped to 0–1.

Constants, scales and supplied UVs must be finite within ±1e12. Intermediate
vectors and scaled sample coordinates saturate at those bounds. A render
allows 256 million shader work units in addition to the [path tracer's
limits](pathtrace.md): every listed node costs one unit per hit, except
`noise` costs eight and `ramp` costs its stop count. Exceeding the budget
returns `RenderTooComplex`. No derivative filtering, bump mapping or shader import. Fine checks can alias; increase samples or lower scale.

Use `{"op":"image","file":"tile.png","inputs":[0]}` after `{"op":"uv"}`
to sample an image beside the case. The sampler uses repeating UVs, bottom-left
origin and bilinear interpolation in linear light. It accepts non-interlaced
8-bit gray, RGB, gray-alpha or RGBA PNGs up to 4096 per side and 64 MiB;
alpha is ignored. An image lookup costs 16 shader work units.
