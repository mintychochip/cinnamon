# `scene3d` and `m.3d` reference

Read this when authoring `scene3d` JSON operations, `verify` specs, or checking which profile doc covers a feature.

## `scene3d` CLI

```sh
zig-out/bin/scene3d run CASE.json --out NEW_DIR
```

- Max case file size: 16 MiB.
- Writes each export, render, sequence, and `result.json` with `exclusive: true`.
- Failed writes can leave partial files in `NEW_DIR`.
- Stderr on failure: `{"error":"<ErrorName>","operation":<0-based index or null>}`.

## Case JSON v1 top-level schema

```json
{
  "version": 1,
  "operations": [],
  "inspect": [{ "id": "box", "frame": 1, "outputs": ["counts", "world_bounds"] }],
  "exports": [{ "file": "out.glb", "ids": ["box"], "frame": 1 }],
  "renders": [{ "file": "out.png", "frame": 1, "options": {} }],
  "sequences": [],
  "bodies": [],
  "physics": {}
}
```

- `inspect` outputs: `mesh`, `world_matrix`, `world_bounds`, `counts`, `normals`, `uvs`, `attributes`, `area`, `volume`.
- `exports` and `renders` accept either `ids` or `collection` (not both; `AmbiguousSelection`). `.blend` export also takes `template` (plain filename in input dir) and optional `name`.
- `renders` accepts optional `camera` (object ID; local `-Z` view, `Y` up), `options`, `pathtrace`, `compositor`.

## Operations (strict keys for primitives, edits, modifiers)

Every op requires `op` and nonempty `id`. Extra keys fail with `UnknownField`.

- **Primitives:**
  - `cube`, `plane`: `size` (default 2)
  - `grid`: `size`, `x_segments`, `y_segments`
  - `sphere`: `radius` (1), `segments` (32), `rings` (16)
  - `circle`: `radius`, `segments`, `fill` (`none`, `ngon`, `fan`)
  - `icosphere`: `radius`, `subdivisions` (1–9)
  - `cylinder`: `radius`, `depth` (2), `segments`
  - `cone`: `radius`, `radius2` (0), `depth` (2), `segments`
  - `torus`: `radius`, `minor_radius` (0.25), `segments`, `rings`
- **Raw/import/scene:**
  - `empty`: no extra keys
  - `mesh`: `vertices`, `faces`, optional `edges`, `uvs`, `attributes` (`domain`: `point` | `face` | `corner`)
  - `import`: `file` (plain filename beside case), optional `name` (`.blend` only)
  - `duplicate`: `source`, optional `linked` (bool; shares base mesh + shape keys, not modifiers)
  - `collection`: `ids`, `children` (earlier collections)
  - `visibility`: `hidden` (bool; hides from `renders`, not `exports`)
  - `parent`: `parent` (object ID; rejects cycles)
  - `transform`: `location`, `scale`, and either `rotation` (XYZ Euler rad) or `quaternion` (WXYZ) — or `matrix` (4×4 row-major, column-vector) alone
  - `material`: `color` (`[r,g,b]` u8), optional `surface` (`roughness`, `metallic`, `specular`, `emission`, `shader`)
- **Base-mesh edits (mutate authored mesh, fail with `ShapeTopologyLocked` if shape keys exist):**
  - `extrude`: `face`, `faces`, `distance`
  - `inset`: `face`, `faces`, `distance`, `even`
  - `bevel`: `distance` (closed convex solids, 1 segment, no UVs/attributes)
  - `subdivide`: no extra keys
  - `merge`: `vertices`
  - `delete`: `vertices`, `faces`
  - `topology`, `uv`, `paint`: see profile docs below
- **Modifiers / evaluated steps (in declaration order):**
  - `array`: `offset`, `count`
  - `mirror`: `axis` (`X`, `Y`, `Z`; no weld)
  - `weld`: `distance`
  - `solidify`: `thickness`
  - `triangulate`: `quad_method` (`fixed`, `fixed_alternate`, `shortest_diagonal`, `longest_diagonal`), `ngon_method` (`beauty`, `clip`), `min_vertices`
  - `subdivision`: `levels` (1–6)
  - `boolean`: `other` (object ID), `mode` (`union`, `difference`, `intersection`)
  - `instances`: `points` (object ID whose evaluated local vertices place copies)
  - `shrinkwrap`, `deform`, `lattice`, `armature`, `nodes`, `strokes`, `sculpt`, `cloth`, `liquid`, `particles`, `generate`: see profile docs below
- **Animation & procedural creation:**
  - `keyframe`, `fcurve`, `nla`, `shape_key`, `constraint`, `curve`, `text`, `field`: see profile docs below

## Render, path tracer, shader, compositor

- **`render.options` (`src/scene3d/render.zig`):**
  - `width`, `height` (default 512, max 4096)
  - `pass`: `beauty`, `albedo`, `normal`, `depth` (`depth_range` default `[0,100]`), `object_index`, `mask`
  - `projection`: `orthographic` (`ortho_scale` default 4) or `perspective` (`fov` default 35°)
  - `eye` (`[4,-6,4]`), `target` (`[0,0,0]`), `up` (`[0,0,1]`), `light` (`[-3,-4,6]`), `ambient` (`0.25`), `background` (`[245,246,250]`)
- **`pathtrace` (`src/scene3d/pathtrace.zig`):** `samples` (8), `bounces` (3), `seed` (0), `sun` (1), `exposure` (1).
- **`surface`:** `roughness` (0.5), `metallic` (0), `specular` (0.04), `emission` (0, max 1000), optional `shader` (max 64 nodes; ops: `position`, `normal`, `uv`, `base`, `scalar`, `color`, `add`, `subtract`, `multiply`, `sin`, `x`, `y`, `z`, `noise`, `checker`, `image`, `mix`, `ramp`). `image` needs plain `.png` filename beside case.
- **`compositor` (`src/scene3d/compositor.zig`):** `nodes` (max 64), optional `output`, `color_space` (`linear` | `srgb`). Effects: `blur`, `sharpen`, `glare`, `color_balance`, `levels`, `hsv`, `exposure`, `gamma`, `invert`, `mix`, `vignette`.

## `m.3d` / `cin modeling` commands

```text
cin modeling tree|check|validate|ring PATH
cin modeling build JOB NEW_DIR
cin modeling band INNER_DIAMETER WALL WIDTH NEW.step
cin modeling verify PATH SPEC.json
cin modeling diff BEFORE AFTER [NEW.ppm]
cin modeling dimensions PATH NEW.ppm
cin modeling section PATH x|y|z [AT] NEW.ppm
cin modeling slice PATH x|y|z [AT]
cin modeling export PATH NEW.obj|NEW.stl|NEW.gltf|NEW.glb|NEW.usda [pose]
cin modeling inspect PATH [pose]
cin modeling render PATH NEW.ppm [pose] [--mode solid|wireframe|xray|uv|material] [--view iso|auto|front|right|top|quad]
```

Pose flags (`inspect`, `render`, `export` only):
- `--select NAME`
- `--clip NAME --time SECONDS` (must pass both; `SECONDS >= 0`)
- `--texture RELATIVE_FILE` (no leading `/`, no `..`, no `:`, no `\`)
- `--move X,Y,Z`, `--rotate X,Y,Z` (degrees), `--scale X,Y,Z`, `--explode FACTOR`

### `verify` spec JSON (`src/tools/modeling_requirements.zig`)

Allowed keys (strict; rejects unknown keys, empty object, or `tolerance` alone):
- `units`: nonempty string (exact match against format's known units; `null` fails)
- `tolerance`: number `>= 0` (absolute, default `0`)
- `extent`: `[x, y, z]` (`>= 0`)
- `bounds`: `[[minx, miny, minz], [maxx, maxy, maxz]]` (`min <= max`)
- `ring`: object with one or more positive `cad.ring.Report` fields (e.g. `inner_diameter`, `outer_diameter`, `radial_thickness`, `axial_width`)
- `closed`: bool (matches `report.volume != null`)

Example:
```json
{"units":"mm","tolerance":0.001,"closed":true,"ring":{"inner_diameter":18.2,"axial_width":6}}
```

## Formats (`src/scene3d/formats.zig`)

- `scene3d`: `obj`, `stl`, `gltf`, `glb`, `usda`, `ply` (plus `.blend` import and template-based export). Case-sensitive lowercase extensions.
- `m.3d export`: `obj`, `stl`, `gltf`, `glb`, `usda` (case-insensitive). Drops materials, UVs, rigging, lines, hierarchy; converts `mm` → `m` for `gltf`/`glb`/`usda` only.
- `m.3d` input formats: preview loaders in `src/tui/cad/` (includes STEP, IGES, DXF, 3MF, AMF, PLY, OFF, glTF, GLB, DAE, ASCII FBX, USDA, OBJ, STL, Blockbench `.bbmodel`, Minecraft Java/Bedrock `.geo.json`, MagicaVoxel `.vox`, Rhino thumbnail fallback).

## Profile docs (`tests/scene3d/profiles/`)

Open only the doc matching the feature you need:
- Geometry & editing: `curve.md`, `text.md`, `field.md`, `topology.md`, `uv.md`, `paint.md`, `deform.md`, `lattice.md`, `shrinkwrap.md`, `generate.md`, `sculpt.md`, `nodes.md`, `geometry_nodes.md`, `strokes.md`
- Animation & rigging: `armature.md`, `nla.md`
- Simulation: `rigid_body.md`, `cloth.md`, `liquid.md`, `particles.md`
- Rendering & post: `pathtrace.md`, `shader.md`, `compositor.md`, `sequence.md`
- Interchange: `glb.md`, `ply.md`, `usda.md`, `blend.md`
