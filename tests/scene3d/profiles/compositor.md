# Native RGB compositor (v1)

From the repository root:

```sh
zig build scene3d
zig-out/bin/scene3d run tests/scene3d/profiles/compositor.json --out zig-out/composite
```

`image.png` is a 128 × 128 render with two branches (sharpened edges and a glow) blended before the vignette. This is a native post-process on the opaque RGB raster, not an external renderer or a format for importing arbitrary graphs.

Each render may have `compositor: {nodes, color_space?, output?}`. Each node has an `id` (unique, 1–64 bytes), optional `input` (defaults to `source`, **not** the previous node), and `effect`, an object containing exactly one operation and its settings. References are case-sensitive: `source` is reserved for the original raster; all other inputs, including `mix.other`, must name earlier nodes. `output` may select any node or `source`; by default it selects the last node, or `source` for an empty array. All nodes are validated even if unused.

Byte input and output are sRGB. The default `color_space` is `linear`: decode sRGB before processing and encode once at the end. Set `srgb` to operate directly on normalized encoded channels. All operations use the chosen space, including HSV and blending. Intermediate RGB is float32, clipped to [0,1] after each node. No alpha, HDR, floating-point depth or external images. A raster depth preview can be processed as an ordinary RGB image.

## Effects

Example: `{"id":"soft","input":"source","effect":{"blur":{"radius":3}}}`. Parameters below show defaults unless marked required. Numeric values must be finite; bounds are inclusive unless noted.

- `blur`: normalized separable Gaussian with `radius=3` pixels, sigma half the radius, replicated edges. All radii are integers 1–32.
- `sharpen`: `radius=1`, `amount=1` (0–8). Adds amount times the difference from the Gaussian blur.
- `glare`: `threshold=0.7` (0–1), `radius=6`, `amount=1` (0–8). Scales each pixel to the portion of its Rec. 709 weighted brightness above threshold, then blurs and adds that contribution.
- `color_balance`: RGB triples `lift=[0,0,0]` (−1 to 1), `gamma=[1,1,1]` (0.1–10), `gain=[1,1,1]` (0–8). Add lift, clip, apply reciprocal gamma power, multiply by gain.
- `levels`: `black=0`, `white=1` (0–1, black strictly below white). Map these input endpoints to 0 and 1, clip and apply `gamma=1` (0.1–10).
- `hsv`: `hue=0` rotation in degrees (−360 to 360); `saturation=1` and `value=1` multipliers (0–8).
- `exposure`: required `stops` (−16 to 16); multiply by 2 raised to this power.
- `gamma`: required `gamma` (0.1–10); raise channels to its reciprocal.
- `invert`: `{}`; subtract each channel from 1.
- `mix`: required `other` reference; `factor=0.5` (0–1) interpolates from input to the blend result before clipping. `mode` defaults to `normal` (other); also `add`, `subtract` (input minus other), `multiply`, `screen`, `overlay`, `difference`, `darken`, `lighten`.
- `vignette`: `strength=0.7` (0–1) fractional darkening, smoothstep from `start=0.35` (0–0.99) to the corners. Distance uses pixel centers with each axis normalized to its half extent and corner distance 1.

## Per-render limits

Each side is 1–4096 pixels. At most 64 nodes; no cycles or forward references. Selecting `source` returns a copy after graph validation. Otherwise the full graph must fit both budgets:

- 32 million float RGB pixels total across source, one frame per node, and one shared scratch frame if any radius filter is present (384 MB maximum, excluding byte I/O and renderer storage).
- 256 million work units: per pixel, count 1 per point effect and `4 × radius + 4` per blur, glare or sharpen. Unused branches count too.
