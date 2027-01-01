# Geometry nodes (scene3d v1)

```sh
zig build scene3d
zig-out/bin/scene3d run tests/scene3d/profiles/nodes.json --out /tmp/scene3d-nodes
```

`result.json` shows 81 cubes (648 vertices and 486 quads) on a moving radial
wave. The grid supplies points, not output faces. Each cube's size is stable
between frames; its center follows `0.45 * sin(4 * radius - frame / 24)` in Z.

Use `{"op":"nodes","id":"object","nodes":[...],"output":"last"}` in the
object's stack. Each node has a unique local `id`, an `op`, and ordered
`inputs` listing node IDs (omit for sources). References may point forward.
`output` names one geometry node. Branches share immutable geometry. Fields
are evaluated on each consumer's **input** points in object-local space, not
captured where declared. Store an attribute to preserve an earlier value.

## Geometry sockets, in order

- `input`: mesh entering this step. `primitive`: a nested `primitive` object
  using the usual primitive syntax including `op` and nonempty `id` (local,
  not registered in the scene). Supports plane, cube, grid, sphere, cylinder,
  cone and torus.
- `transform(mesh)`: nested `transform` with static `location`, XYZ `rotation`
  in radians and `scale`, or quaternion (wxyz) instead of rotation, or a 4x4
  affine `matrix` instead of TRS. Reflections don't support attributes.
- `join(mesh, ...)`: concatenates without welding. Multi-mesh joins require
  matching UV presence and no attributes.
- `set_position(mesh, position[, mask])` and `offset(mesh, delta[, mask])`:
  replace or add coordinates where the optional scalar mask is nonzero.
- `store_attribute(mesh, scalar)` adds or replaces the point attribute named
  by `name`. Other attributes and topology survive coordinate edits.
- `instance_on_points(points, source[, scale])`: realize a copy of the source
  mesh centered at its own origin translated to each point. Optional nonnegative
  scalar or XYZ scale is evaluated per point. Both inputs must be nonempty.
  Copies retain source attributes and UVs, not the points' attributes.

## Field sockets

- Sources: `position`, zero-based `index`, `frame`, `time` (frame divided by
  positive operation `fps`, default 24), `scalar` with `value`, `vector` with
  `vector:[x,y,z]`, `attribute` with an existing scalar point `name`, `random`
  in [0,1) from point index and optional unsigned 32-bit `seed` (default 0).
- `x`, `y`, `z`, `length`, `normalize` take one vector; `dot`, `cross` take
  two. A zero vector normalizes to zero. `combine(x,y,z)` takes three scalars.
- Component-wise unary: `sin`, `cos` (radians), `abs`, `floor`, `fract`.
  Binary: `add`, `subtract`, `multiply`, `divide`, `min`, `max`, `less`,
  `greater`. Comparisons yield 0 or 1. Scalars broadcast to all components.
  `select(mask, yes, no)` uses a nonzero scalar for yes. Fields are eager,
  including both alternatives and masked points; division by zero fails.

This is a native mesh subset, not a Blender node-tree reader. No other domains,
simulation state, implicit conversions from vectors to scalars, or lazy instances.
Cycles (even disconnected), missing references, wrong socket types and duplicate
IDs fail. Up to 256 nodes, 256 inputs per node and 128 bytes per node ID.
Normal mesh limits apply, plus aggregate budgets per evaluation of 16 million
geometry elements and 64 million point-field instructions. Field components
must be finite and at most 1e50 in magnitude.
