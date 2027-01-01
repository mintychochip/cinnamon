# Sculpt strokes

```sh
zig build scene3d
zig-out/bin/scene3d run tests/scene3d/profiles/sculpt.json --out zig-out/relief
```

Inspect `result.json` for two mirrored ridges on a grid with a protected center.
Each `sculpt` operation targets `id` and specifies `brush`, `radius` (1e-12 to
1e50 local units) and nonempty `points`. Each point has a local XYZ `position`
and optional `pressure` (0–1, default 1). The first point stamps immediately;
subsequent dabs are spaced by `spacing` times radius along the polyline
(default 0.25, range 0.01–10), interpolating pressure. No extra endpoint stamp.
Closer spacing builds up more displacement.

Each dab scales `strength` (default 0.5, range −1 to 1) by pressure and radial
`falloff`: `smooth` (smoothstep, default), `linear`, `sharp` (linear squared)
or `constant` inside the radius. `symmetry` is three booleans for X/Y/Z
reflections around the local origin, all off by default. Only the nearest
reflected center contributes per vertex; seam vertices stay on their planes.

- `draw`: displace by weighted radius along normalized `direction` (default +Z).
- `inflate`: same distance along current averaged incident face normals.
- `grab`: one point only; supply XYZ `delta` for the weighted translation.
- `pinch`: move toward the dab center; negative strength spreads vertices.
- `smooth`: blend toward the edge-neighbor mean. Requires nonnegative strength.
- `mask`: add weight to a point attribute, clamping to 0–1; negative erases.
  `mask` names the layer (default `sculpt_mask`). Other brushes multiply by
  one minus that layer's value; 1 fully protects and a missing layer protects
  nothing. Layer values must be in 0–1.

This is a static vertex brush, not a Blender stroke replay. Use dense geometry:
no adaptive remeshing, screen projection, visibility filtering or collision
prevention. Spherical influence can reach through thin surfaces. Each stroke
allows up to 65,536 points and dabs each and 64 million work units (dabs times
vertices plus one, also counting edges for smooth or face corners for inflate).
