---
name: 3d-modeling
description: Use when creating, editing, converting, rendering, measuring, or verifying 3D models and scenes with the native scene3d binary, srn modeling, m.3d, or m.pin (STEP, OBJ, STL, glTF/GLB, USDA, PLY, .blend, Blockbench, VOX).
---

# 3D modeling with `scene3d` and `m.3d`

Use the native Zig tools instead of writing ad-hoc mesh generators or calling Blender/Python at runtime. Neither `scene3d` nor `m.3d` modifies source files; both refuse to overwrite existing outputs.

## Pick the tool

- **Author or evaluate a parametric scene (primitives, edits, modifiers, booleans, animation, shaders, path tracing, PNG renders, multi-format export):**
  - `zig-out/bin/scene3d run CASE.json --out NEW_DIR` (standalone; builds with `zig build scene3d`, or `-Doptimize=ReleaseFast` for path tracing)
  - `m.3d build CASE.json NEW_DIR` (or `srn modeling build`) — runs the same `scene3d` engine and prints `result.json` on stdout
- **Inspect, measure, verify, diff, section, render, or export an existing design file:**
  - `m.3d` inside Sairen scripts, or `srn modeling` from a shell (same binary; see [reference.md](reference.md) for all flags and formats)
- **Create a straight circular STEP ring/band in mm:**
  - `m.3d band INNER_DIAMETER WALL WIDTH NEW.step` (`WALL` is radial thickness, not outer − inner)
- **Watch a changing model live in the terminal (Ghostty/kitty pixels, else half-blocks):**
  - `m.pin PATH` (interactive sessions only; `m.pin --clear` to remove). Replace non-STEP files atomically and write the main file last when sidecars change so partial reads never show.

Read [reference.md](reference.md) when authoring `scene3d` JSON ops, choosing export formats, checking profile docs under `tests/scene3d/profiles/`, or writing a `verify` spec.

## Workflow

1. **Confirm inputs and build if missing.** Check that `zig-out/bin/sairen` and/or `zig-out/bin/scene3d` exist (`zig build` installs `sairen`; `zig build scene3d` installs `scene3d`).
2. **Author the scene JSON (`version: 1`).** Start from the smallest working case (`examples/scene3d/orrery.json` for raster/animation, `examples/scene3d/observatory.json` for path tracing + shaders + compositor, or `tests/scene3d/cases/`). Required top-level keys: `version`, `operations`, `inspect` (may be `[]`). Optional: `exports`, `renders`, `sequences`, `bodies`, `physics`.
3. **Run into a fresh output directory.**
   - `zig-out/bin/scene3d run job.json --out out-1` (always use a new directory name per iteration)
   - On failure, read stderr JSON `{"error":"...","operation":N}` — `operation` is the 0-based index into `operations`, or `null` outside an operation (deferred evaluation failures still report the originating op index).
4. **Check geometry and requirements with `m.3d` / `srn modeling`.**
   - `m.3d inspect FILE` — JSON report: `format`, `units` (`null` when unknown), `skipped_faces`, `objects`, `animations`, `mesh` (bounds, extent, area, volume, edge counts, fingerprint)
   - `m.3d check FILE` — same report, exits `1` when `mesh.volume` is `null` (open or inconsistently wound by exact edge coincidence)
   - `m.3d validate FILE` — checks topology, orientation, and intersections; exits `1` if `passed` is `false`
   - `m.3d verify FILE SPEC.json` — checks `units`, `tolerance`, `extent`, `bounds`, `ring`, `closed`; exits `1` on mismatch or any skipped face
   - `m.3d slice FILE x|y|z [AT]` — JSON contour/span measurements (default midpoint)
   - `m.3d diff BEFORE AFTER [changes.ppm]` — compares tessellations by coordinates (green added, red removed)
   - `m.3d tree FILE` — lists nodes and animation clips before using `--select` or `--clip`
5. **Render views to visually verify.**
   - From `scene3d`: add `renders` entries (writes PNG; supports `beauty`, `albedo`, `normal`, `depth`, `object_index`, `mask`, optional `pathtrace` and `compositor`).
   - From `m.3d`: `render FILE out.ppm [--view iso|auto|front|right|top|quad] [--mode solid|wireframe|xray|uv|material]`, `section FILE x|y|z [AT] cut.ppm`, `dimensions FILE sizes.ppm`. These write 960×640 P6 PPMs.

## Traps

- **Fresh output paths only:** `scene3d run` requires exact 5 args (`run CASE --out NEW_DIR`) and opens output files with `exclusive: true`; `m.3d build` calls `createDir` so even an existing empty dir fails. `m.3d render/export/diff/section/dimensions/band` also refuse to overwrite.
- **Plain filenames in `scene3d` JSON:** `import`, `exports`, `renders`, `sequences`, `text`, and `shader` `image` nodes forbid `/`, `\`, `:`, NUL, and leading `.`. Input files live beside the case JSON; output files land inside `--out`.
- **Radians vs degrees:** `scene3d` JSON `transform.rotation` is XYZ Euler in **radians**; `m.3d --rotate X,Y,Z` is in **degrees**. Coordinates are right-handed Z-up; `camera` objects look down local `-Z` with `Y` up.
- **Case-sensitive extensions in `scene3d`:** `exports` require lowercase `.obj`, `.stl`, `.gltf`, `.glb`, `.usda`, `.ply` (or `.blend` with `template`). `m.3d export` accepts case-insensitive `.obj`, `.stl`, `.gltf`, `.glb`, `.usda` (no `.ply`/`.blend`).
- **Silent drops on export:** `m.3d export` writes posed triangles only (drops materials, UVs, rigging, lines, hierarchy) and divides known `mm` coordinates by 1000 for `gltf`/`glb`/`usda` only (`obj`/`stl` stay unitless). `scene3d` `exports` default to all objects including `visibility: hidden` (only `renders` skip hidden objects).
- **Strict per-op JSON keys:** primitives, edits, and modifiers reject extra keys with `UnknownField`. `transform` and `keyframe` reject mixing `matrix` with TRS or `rotation` with `quaternion`.
- **Base edits vs modifiers:** `extrude`, `inset`, `bevel`, `subdivide`, `merge`, `delete`, `topology`, `uv`, `paint` always mutate the authored base mesh even if placed after a modifier, and reject meshes with `shape_key`s (`ShapeTopologyLocked`). `bevel` rejects UVs/attributes (`UnsupportedMeshData`).
- **Boolean preconditions:** `boolean` requires outward closed solids with convex planar faces and no UVs or attributes. `mode` is `"union"`, `"difference"`, or `"intersection"`.
- **Physics conflict:** `bodies` (rigid bodies) fail with `ConflictingBodyTransform` if the object has a parent, NLA strips, keyframes, constraints, drivers, or non-default `transform`.
- **Skipped faces and Rhino:** nonzero `skipped_faces` means a partial preview (fails `verify` and `export`). Unsupported Rhino files can only fall back to a saved thumbnail via `render` with no pose/camera flags.
- **Docs vs Blender parity:** `BLENDER_PLAN.md` tracks what matches Blender 5.0.1 vs native approximations (physics, shaders, `.blend` template patching). Don't claim Blender parity or manufacturing safety from `validate`/`check`.
- **Repo tests:** if changing `src/scene3d/`, run `zig build test` and `zig build test-scene3d`; for `src/tools/modeling*.zig`, run `python3 bench/modeling/run.py` and `python3 bench/modeling/advanced.py` (no live model/network calls).

## Done

Report:
- Created/updated artifact paths (case JSON, exported models, rendered PNG/PPM paths).
- Geometry evidence from `inspect`/`check`/`validate`/`verify` (format, `units`, vertex/triangle counts, extent, volume or why `null`, `skipped_faces`, pass/fail).
- Any known limits (dropped fields on export, unmodeled units, unverified visual views, or `scene3d` approximation limits).
