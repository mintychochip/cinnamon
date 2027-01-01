# CPU path tracing

From the repository root:

```sh
zig build scene3d -Doptimize=ReleaseFast
zig-out/bin/scene3d run tests/scene3d/profiles/pathtrace.json --out /tmp/pathtrace
```

`pathtrace.png` shows a bronze sphere, a blue cube and a small warm emitter.
Remove `pathtrace` from the render request to use the rasterizer instead.
Set `bounces` to 0 to see only visible emission and direct sun with hard shadows.
Raise `samples` for less grain, especially from small emissive objects.

- `pathtrace`: `samples` 1–1024 per pixel (default 8), `bounces` 0–16 after
  the camera hit (3), unsigned 64-bit `seed` (0), `sun` 0–100 (1), and
  linear exposure multiplier `exposure` above 0 through 100 (1).
- `options` supplies the usual camera, including orthographic or perspective
  projection. `light` points toward the sun. Secondary rays that miss see
  `background` scaled by `ambient`; camera misses see the full background.
- The `material` operation takes sRGB byte `color` and an optional `surface`.
  `roughness` (0.5), `metallic` (0) and dielectric `specular` (0.04) each range
  from 0 to 1. Metals tint reflections and suppress diffuse light. `emission`
  scales the linear base color by 0–1000 (default 0). RGB clips before sRGB encoding.

This is a single-threaded, seeded Monte Carlo renderer, not Cycles. It uses
flat, opaque, two-sided triangles, Lambert diffuse and a normalized Phong lobe
(roughness below 0.01 is clamped). Supports [shader textures](shader.md), but no transmission or denoising.
The mesh triangulator requires simple faces, planar above four corners, and
nondegenerate projections at float32 precision. Loose edges are invisible.

Each dimension is 1–4096. Pixels × samples × (bounces + 1) cannot exceed
128 million. Per render: at most 65,536 instances, one million vertices,
500,000 triangles and 4096 corners per face. The sum of squared face sizes
is capped at 100 million. BVH traversal charges one unit per visited node
plus its leaf triangle count, capped at one billion units. If a job returns
`RenderTooComplex`, reduce geometry, resolution, samples or bounces.
