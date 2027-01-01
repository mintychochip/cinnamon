# Native PLY 1.0 geometry

Use `{"op":"import","id":"model","file":"model.ply"}` in `operations`
and `{"file":"copy.ply"}` in `exports`. Coordinates and winding are unchanged.
Import accepts ASCII and both binary byte orders. CLI export writes little-endian
binary; Zig callers can use `ply.encodeAscii` instead of `ply.encode`.

- At least one vertex with scalar `x`, `y`, `z`. Faces are optional. Polygon
  `vertex_indices` (or `vertex_index`) must be an integer list with at least
  three distinct, in-range indices and no repeated vertices. Export uses a
  byte count (255 corners maximum per face) and unsigned 32-bit indices.
- Vertex `s,t` (also `u,v` or `texture_u,texture_v`) become corner UVs.
  Export splits vertices at UV seams; UVs on unreferenced points are lost.
  Positions and UVs round to float32 on export.
- Vertex `red,green,blue` become three named point attributes in [0,1].
  Input accepts unsigned bytes, unsigned shorts or normalized floats. Export
  rounds to unsigned bytes. No color space conversion. Supply all channels
  or none. Export colored objects separately (scene joins reject attributes).
- Other fields and elements are consumed but discarded, including alpha,
  normals, loose edges, materials, face colors and per-face texcoord lists.
  Use standard PLY scalar types (8/16/32-bit integers, float32/64), finite
  numbers, LF or CRLF headers and integer list counts. No trailing payload.
- Limits: 64 elements, 256 properties per element, 4M records per element,
  16M items per list, 16M total corners, 4M vertices including seam splits.
  The CLI caps input at 128 MiB per file.

Run `zig test src/scene3d/ply.zig`, then `zig build scene3d` and
`python3 tests/scene3d/ply.py zig-out/bin/scene3d` with Blender 5.0.1 on PATH.
The live check exports colored points and textured quads from Blender,
round-trips through the CLI, and verifies them by reimporting in Blender.
