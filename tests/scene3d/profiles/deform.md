# Local deformation

Run `zig-out/bin/scene3d run tests/scene3d/profiles/deform.json --out /tmp/ribbon`.
The two snapshots show a tapered ribbon with a pinned end and a moving wave.
`{"op":"deform","id":"ribbon","mode":"twist","axis":"Z","angle":1.57}`
adds a modifier in stack order. Positions are local; connectivity, UVs and
attributes are retained. Supply either `weights` (one number in [0,1] per
input vertex) or `vertex_group` (name of a scalar point attribute in that
range). `invert:true` reverses the mask. No mask means full influence.

- `twist`, `bend`: `angle` in radians (falls back to `factor`, default 0.5).
  `taper`, `stretch`: use `factor`. `axis` is X, Y or Z (default Z).
  `limits` defaults to [0,1], fractions of the current longitudinal bounds.
  The origin stays at zero; limits clip the coordinate used by the modifier,
  with tangent extensions for bend. X/Y bend along Z; Z bends along X.
  A zero-length interval gives identity. No origin object or axis locks.
- `smooth`: `iterations` (1, max 1000 and 100 million vertex+edge visits),
  `factor` (0.5). Averages edge midpoints; isolated vertices target zero.
  `axes` is a boolean XYZ mask (all true); also supported by `cast`.
- `cast`: sphere only, toward `size` (0 uses mean distance to origin),
  `factor` (0.5), hard influence `radius` (0 unlimited).
- `displace`: constant white input along `axis`, distance `strength` (1)
  times one minus `mid_level` (0.5). No textures or normal direction.
- `wave`: single radial Gaussian pulse in XY around `start` ([0,0]),
  displacing Z by signed `height` (0.5). Radius is `speed * (frame - time_offset)`
  with speed 0.25 and time offset 0 by default. `width`
  (1.5) is the half-support; `narrowness` (1.5) scales the Gaussian.
  No cycling, falloff, damping or texture.

Only the fields listed for each mode affect it. These are subsets, not
complete Blender modifier settings. Run `python3 tests/scene3d/deform.py
zig-out/bin/scene3d` with `blender` on PATH for live vertex comparisons.
