# Implicit surfaces

```sh
zig build scene3d
zig-out/bin/scene3d run tests/scene3d/profiles/field.json --out zig-out/field
```

`field.png` shows two merged metaballs with a cylindrical hole through the
bridge. `result.json` gives mesh counts and approximate volume. Add `normals`
to `outputs` for outward unit face normals.

`field` samples an origin-centered cube of side `size` (default 4) with
`resolution` cells per axis (4–128, default 32). Values below `iso` (default
0) are inside. The first of 1–256 `terms` sets the starting field. Each next
term combines its `shape` with the running result via `combine`: `union`
(default), `intersection`, or `difference` (subtract the new shape). `smooth`
is a nonnegative polynomial blend width in field units, default 0 for hard
edges. Leave both settings at default on the first term.

Use one tag per `shape`. Centers are local XYZ, defaulting to the origin.

- `{"sphere":{"radius":1}}` — radius defaults to 1.
- `{"box":{"half_size":[1,0.5,0.3]}}` — axis-aligned half extents.
- `{"cylinder":{"radius":0.5,"half_height":1}}` — capped, along Z.
- `{"torus":{"radius":1,"minor_radius":0.3}}` — around Z; minor radius must be smaller.
- `{"metaballs":{"balls":[{"center":[0,0,0],"radius":1}],"threshold":1}}`
  — 1–256 balls with sphere parameters. Field is `threshold` (default 1)
  minus summed densities `max(0,(4-(distance/radius)^2)/3)^3`. A lone ball
  crosses the default threshold at its radius. Unlike the analytic signed
  distances above, density differences are not lengths.

Dimensions and threshold range from 1e-6 to 1e6; center components, iso and
blend width are bounded by 1e6 in magnitude. Maximum work is 32 million
samples times (terms plus individual balls), and 500,000 triangles.
Marching tetrahedra shares vertices across grid edges. Empty surfaces and
nonpositive boundary samples after subtracting `iso` are rejected. Increase
`size` for clearance and `resolution` to capture thin features. Unsampled
components can disappear, sharp corners can round off, and exact lattice
hits can produce small triangles. This is a static mesh, not a live field.
