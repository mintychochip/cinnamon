# Native USDA polygon geometry

Place `tile.usda` beside a case containing:

```json
{
  "version": 1,
  "operations": [{"op":"import", "file":"tile.usda", "id":"tile"}],
  "inspect": [{"id":"tile", "outputs":["mesh", "uvs"]}],
  "exports": [{"file":"copy.usda", "ids":["tile"]}]
}
```

Run `zig build scene3d` and `zig-out/bin/scene3d run case.json --out out`.
The native Zig codec needs no USD library or Blender installation. The `.usda`
export is one static right-handed, Z-up mesh in meters, with subdivision off.
Positions and UVs round to finite float32; polygon order and indexing survive
without triangulation. Loose edges, custom attributes and shading are not exported.

Import reads a narrow subset of `#usda 1.0` text, not a composed USD stage:

- One `def Mesh` optionally inside a single chain of up to 32 `def Xform`
  wrappers. Apply transforms before export: even identity `xformOp` properties
  and `xformOpOrder` are rejected. No animation, actions, time samples,
  references, sublayers, variants, material bindings or other prim types.
- Use `upAxis = "Z"` and `metersPerUnit = 1`. Other explicit values are
  rejected. Missing metadata means raw coordinates, not USD stage fallbacks.
  Only the exported layer fields, `doc`, `active = true`, Blender's generated
  root marker and object/data name strings are recognized as metadata.
- `point3f[] points`, `int[] faceVertexCounts` and `int[] faceVertexIndices`
  are required. Each polygon needs at least three distinct, in-range indices
  with no repeats. Limits: 4M vertices, 1–4M faces and 16M corners. The CLI
  caps input at 128 MiB. No planarity or manifold checks.
- `orientation` defaults to `rightHanded`; `leftHanded` reverses each polygon
  and its UV corners together. Only explicit `subdivisionScheme = "none"`
  or an omitted scheme is accepted; always reads the control cage.
- Optional `texCoord2f[] primvars:st` needs `interpolation = "faceVarying"`
  and one pair per corner, without a separate index array. `float3[] extent`
  and face-varying `normal3f[] normals` are parsed but discarded. Unknown
  properties are rejected. No USDC, USDZ or external resources.

Run `zig test src/scene3d/usda.zig` for native checks. With Blender 5.0.1
on PATH, `python3 -B tests/scene3d/usda.py zig-out/bin/scene3d` checks both
import directions on a pentagon and triangle sharing an edge with a UV seam.
