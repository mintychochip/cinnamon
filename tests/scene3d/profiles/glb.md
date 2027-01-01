# Native GLB and glTF geometry

Place `model.glb` beside `case.json` and run `zig build scene3d` then
`zig-out/bin/scene3d run case.json --out out`. Example `case.json`:

```json
{
  "version": 1,
  "operations": [{"op":"import", "id":"model", "file":"model.glb"}],
  "inspect": [{"id":"model", "outputs":["counts", "world_bounds", "uvs"]}],
  "exports": [{"file":"copy.glb"}, {"file":"copy.gltf"}]
}
```

The filename selects the format. `.glb` requires GLB 2 with one JSON and
one BIN chunk. `.gltf` accepts one base64 buffer or, for file imports only,
a regular sibling `.bin` (no paths, hidden files, symlinks or remote URIs).
No image or material resources are loaded. Exports are self-contained.

Import bakes the default scene (first scene if unspecified), including
nested matrix or TRS transforms and repeated mesh references. Without
scenes, all root nodes are used; without nodes, all meshes are used once.
The result is one Z-up mesh, not an editable graph. Reflections reverse
triangle winding and corner UVs together. Export triangulates and writes
one Y-up mesh primitive with float32 positions, splitting vertices at UV
seams. Coordinates may round. No materials, normals, cameras, lights,
loose edges or custom attributes are transferred.

Only TRIANGLES with dense float32 POSITION and optional float32 TEXCOORD_0
are supported. Use the same UV presence across all primitives. Interleaved
vertex data and unsigned 8/16/32-bit indices are accepted. No sparse or
compressed geometry, required extensions, animation, skins, morph targets
or GPU instancing. The flattened mesh is limited to 4M vertices and 4M
triangles; the CLI limits input files to 128 MiB each.

Run `zig test src/scene3d/formats.zig` for round trips and negative cases.
