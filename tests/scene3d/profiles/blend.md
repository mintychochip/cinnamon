# Native `.blend` mesh import and template export

```json
{"op":"import","id":"x","file":"foo.blend","name":"Cube"}
```

Use the exact case-sensitive **mesh data-block name**, not an object name.
Omit `name` for the first mesh in file order. Blender 5.0.1 uncompressed and
Zstandard saves are supported (128 MiB unpacked, 8 MiB compression window).
The reader targets `BLENDER17-01v0500` (little-endian, 64-bit pointers)
and uses the embedded SDNA layout. Blender is not needed at runtime.

The result is local, unevaluated geometry: positions, edges (including loose
edges, sorted and undirected), polygons in loop order and the active named
corner UV map, if set. Apply object transforms and modifiers before saving
if needed. No scene hierarchy, materials, shape keys, animation, linked
libraries, legacy files, or other attributes are imported.
Only array-backed geometry attributes are supported. Counts are limited to
4 million vertices and faces each and 16 million edges and corners each.

## Export with a template

```json
{
  "version": 1,
  "operations": [
    {"op":"import","file":"source.blend","name":"Cube","id":"x"},
    {"op":"transform","id":"x","location":[1,0,0]}
  ],
  "inspect": [],
  "exports": [{"file":"output.blend","ids":["x"],"template":"source.blend","name":"Cube"}]
}
```

Export copies the unpacked template and replaces only positions and active
UVs (float32). The evaluated, joined mesh must match the vertex count, edge
set including loose edges, polygon and corner order, and presence of an
active UV map. Export writes world coordinates directly into local mesh data;
use identity object transforms in the template to avoid applying transforms
twice. All users of a shared mesh see the change. Other blocks, including
modifiers, animation and scripts, remain intact: use trusted templates only.

To generate synthetic compressed and plain templates, export through the CLI,
and verify both files in Blender 5.0.1:

```sh
zig build scene3d
python3 -B tests/scene3d/blend_roundtrip.py zig-out/bin/scene3d
```

## Reproduce the fixture check

From the project root with Blender 5.0.1 and Zig 0.17.1:

```sh
tmp=$(mktemp -d)
blender -b --factory-startup --python-exit-code 1 \
  --python tests/scene3d/oracle/blend.py -- "$tmp/blend-fixture.blend"
zig test src/scene3d/blend.zig --test-no-exec -femit-bin="$tmp/check"
(cd "$tmp" && ./check)
```

The generated mesh `Cube` belongs to `FixtureObject`. Its applied dimensions
are (2, 4, 6), with bounds (4, -4, 0) to (6, 0, 6), 8 vertices, 12 edges,
6 quads and 24 UV corners. The fixture test skips when `blend-fixture.blend`
is absent in the test working directory.
