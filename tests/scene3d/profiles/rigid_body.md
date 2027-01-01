# Rigid bodies (v1)

```sh
zig build scene3d
zig-out/bin/scene3d run tests/scene3d/profiles/rigid_body.json --out zig-out/drop
```

In `zig-out/drop/result.json`, compare the last column of each `world_matrix`
with the mesh `world_bounds`. The passive base ends at Z=0. After one second
(frame 25) the rotated crate rests with its center near Z=0.5 and the ball
has bounced. Collision dimensions do not scale the visible mesh.

Each entry of `bodies` names a distinct unparented object by `id`. Its world
pose replaces the object transform, including scale. Use centered local geometry.
Specify `shape:"sphere"` with `radius` or `shape:"box"` with `dimensions`
(full local XYZ lengths). Dimensions, radius and `mass` (default 1) must each
lie in [0.000001, 1000000]. `active:false` fixes a body in place; the default
is active. `location`, `rotation` (XYZ radians), `velocity` (units/s) and
`angular_velocity` (rad/s) are world-space triples defaulting to zero.
Body `gravity` overrides global acceleration. `friction` (default 0.5) and
`restitution` (default 0) range from 0 to 1; contacts use the geometric mean
of friction and the larger restitution.

`physics` defaults: `start_frame:1`, `fps:24` (1–1000), `gravity:[0,0,-9.81]`,
`substeps:4` (1–64), `iterations:6` (1–32). At or before the start frame the
initial poses are returned. Each later query replays semi-implicit Euler steps
with pairwise impulses in array order. `dynamics.simulate(allocator, bodies,
options, frame)` returns caller-owned matrices in that order. Maximum 256 bodies,
one million steps, and 40 million steps × iterations × body count squared per
query. Vector magnitudes are limited to 1e9.

This is a discrete solver, not a Blender cache replay. Increase substeps for
fast motion; thin obstacles can be missed. Boxes use oriented separating axes
and one approximate contact point, so stacks and grazing hits can be unstable.
Spin changes through contact impulses; free spin ignores gyroscopic precession.
