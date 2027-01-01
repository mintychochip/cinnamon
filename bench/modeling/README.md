# Local modeling benchmark

Build Cinnamon with `zig build`, then run from the repository root:

```sh
python3 bench/modeling/run.py
python3 bench/modeling/run.py /path/to/cinnamon
```

Python 3.8+ standard library only. No downloads or external assets. The runner
generates original fixtures in a temporary directory and removes them and the
PPMs on exit. A failed check exits nonzero. This checks correctness, not speed.

* A 48-sector spacer has 40 mm outside diameter, 24 mm bore, 8 mm wall and
  6 mm height along Z. STEP encodes a millimetre faceted BREP with annular
  caps built from quads, not a pair of solid cylinders. OBJ shares the quads;
  binary STL splits them into triangles. Both use the same numeric coordinates
  without unit metadata. Each must inspect as 40 × 40 × 6 and 384 triangles.
* Blockbench, Minecraft Java and Bedrock each describe one 8 × 6 × 4 brick.
  They become 8 × 4 × 6 in the Z-up preview. MagicaVoxel contains one
  occupied cell. Each expects 12 triangles.
* Smoke cases cover IGES, DXF, 3MF, AMF, PLY, OFF, glTF with an adjacent
  buffer, GLB, DAE, ASCII FBX and USDA. Each checks extents, format,
  triangles and all four views. A synthetic Rhino archive separately checks
  saved thumbnail pixels and refusal to treat a bitmap as geometry.
* Ring estimates must agree with the original dimensions. The runner also
  doubles the width in STEP and checks the revision delta, rejects a brick as
  a ring, verifies an open triangle fails `check`, and tests refusal to
  overwrite the original file.
* For each model `modeling inspect` must report the expected extent (absolute
  tolerance 0.0001), triangle count and zero skipped faces. `modeling render`
  must produce an 8-bit binary PPM with content in all four views. For OBJ
  and STL, foreground masks must match STEP at ≥98% intersection over union
  per quadrant. The mask assumes a flat background at the inset corner;
  color and shading need not match. This tests agreement, not a golden image.
* A truncated VOX must fail inspection. The runner checks input filenames
  and contents after every invocation, including that failure.
* Real split-color PNG fixtures must produce both colors in each view of an
  OBJ/MTL, glTF, Java JSON, `.bbmodel`, and Bedrock geometry with a skin.
* An animated Blockbench arm tests node and clip enumeration, selection,
  interpolation and looping. A dimension sheet, cut and colored revision
  comparison exercise the engineering views.
* `examples/scene3d/orrery.json` runs through the native backend. The two
  frame images must differ, and the glTF must reimport and render. The
  output directory is never reused. Run `python3 tests/live_step.py` for
  the independent PTY checks of both terminal rendering protocols, including
  preview transforms, gizmos, export and revision comparison and restore.
* `advanced.py` checks analytic STEP creation, sliced spans and bore, fit
  acceptance and rejection, triangle intersections, five posed mesh exports,
  resource-pack inheritance, material shading, binary USD crates, stored
  USDZ packages and instanced VOX grids.

For additional trusted local samples, stage a directory including sidecars:

```sh
python3 -B bench/modeling/corpus.py --binary zig-out/bin/cinnamon --clips --roundtrip --format glb ./fixtures
```

The report uses numeric IDs rather than filenames. This checks load, render
and reimport, not pixel fidelity or lossless preservation of scene data.
