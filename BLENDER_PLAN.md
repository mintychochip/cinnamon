# scene3d goal: full headless Blender 5.0.1 parity in native Zig

**Status: OPEN — partial implementation.** The modeling CLI is a milestone,
not completion of the port.

## Goal

Match Blender 5.0.1's observable headless behavior through the `scene3d` Zig
library and batch CLI. A caller must be able to author, edit, evaluate, render,
save and reopen equivalent projects without a window, Blender installation,
Blender libraries or Python runtime. Use Blender only as a test reference.

The target is equivalent results, not identical API spelling. Scene JSON may
express context and inputs that Blender receives through an editor. Include
operations whose effects can be reproduced with explicit context, even if the
Blender operator normally requires an editor. Exclude the desktop interface,
window management, `bpy` syntax and execution of arbitrary Python add-ons.
Document each exclusion; missing implementation is not a reason to exclude it.

## Completion criteria

Keep the goal open until **all** of the following are demonstrated:

- [ ] Classify the pinned reference inventory and workflow corpus by behavior,
  context and parameter range. Every entry has evidence or a documented
  out-of-scope rationale. No unclassified entries remain.
- [ ] Pass the acceptance checks for every workstream below. No in-scope
  behavior remains unprobed, blocked, unsupported, failing or approximate.
  Use the differential testing rules below, including calibrated tolerances
  for images and stochastic simulations.
- [ ] Round-trip complete in-scope `.blend` projects in both directions,
  including linked data, animation, node graphs, materials and simulations.
  Verify evaluated results after reopening. Mesh-only import and patching an
  existing template do not qualify.
- [ ] Run representative end-to-end jobs with Blender and Python absent from
  the runtime environment. Independently replay frozen cases, fresh pinned
  Blender comparisons, negative controls and seeded holdouts.
- [ ] Publish a reproducible per-domain report with build IDs, case IDs,
  comparison results, exclusions and replay commands. Review the report for
  gaps before declaring completion. A green test suite alone is insufficient.

## Current implementation and next step

**Checkpoint: isolated native replay demonstrated for six jobs; full parity
remains open.** The test harness rejects deliberately corrupted results.
Workstream 2's release example passed: `python3 tests/scene3d/workflow.py zig-out/bin/scene3d --live`
checked an array/weld stack, linked source geometry and per-corner UVs against
Blender after OBJ, glTF and GLB re-import. That verifies this workflow, not
all of modeling. None of the seven workstreams has full parity evidence.

- **Scene and mesh core; modeling:** selected primitives, transforms, edits
  and modifier stacks pass reference cases. Context and parameter coverage
  remain unclassified.
- **Time and rigging; procedural geometry:** animation, armature and geometry
  node examples pass live comparisons. General graph and socket behavior
  remains unverified.
- **Rendering; authoring and simulation:** raster and path-traced examples
  render. Silhouette tests do not establish shading parity. The native physics
  profiles are approximations, not Blender bake/reload comparisons.
- **Production workflows:** geometry interchange works for tested formats.
  Blender reopens patched plain and compressed-input templates with a shared
  mesh, animated transform and shader link intact. The test checks evaluated
  points at frames 11, 1 and 6. Zig does not yet reconstruct or author these
  relationships; `.blend` still requires a topology-matched template.

The Blender 5.0.1 `a3db93c5b259` inventory snapshot links partial comparisons
for 61 of 2,441 operators, 20 of 83 modifiers, 9 of 29 constraints, 11 of 525
nodes and 1 of 60 sockets. A link can be indirect (for example, a geometry
socket contributes to evaluated mesh output). These are evidence counts, not
percent completion. Of 161 mesh operators, 123 have no mapped comparison.
The parity report now classifies unprobed entries against the plan's
boundaries: 852 of 2,380 unmapped operators and 2 node types are documented
out of scope (window/UI, selection-only, view navigation, session state,
modal transforms, scripting and layout-only entries, each with its
rationale in the report), leaving 1,528 operators in scope and unprobed.
Library linking, file interchange and render-visibility operators stay in
scope.

The new frozen and live probes cover nine edit-mode operations, linked and
detached copies after reparenting, six constrained matrices, four quad split
methods, and screw/build/mask/edge-split stacks. The surface probe exposed
reversed winding on an eight-step screw; the fix is checked on a closed tube
and a rising helix. Separate Blender ray queries compare raster mask, object
index, unlit color, world normals and axial depth on two transformed cubes.
These are pixel-center geometry checks, not rendered Cycles shading passes.

The n-gon probe compares clip and beauty splits of a convex pentagon, a
concave dart and an L hexagon (plus a quad and `min_vertices` cutoffs)
against frozen and live Blender captures, with corner UVs attached to each
oriented triangle loop. Non-planar faces and faces over 4096 corners stay
rejected, and beauty tie-breaking beyond the Delaunay criterion is unprobed.

The edit-layers probe compares those same five edits on meshes carrying a
UV layer plus point, face and corner scalar attributes, frozen and live,
under a vertex bijection with corner data attached to each oriented loop.
The edit-select probe adds individual multi-face extrude and inset on
adjacent cube faces and disjoint quads; an extrude wall's face and corner
data follow the earliest face around its source edge, as BMesh emits them.
Region extrude (`region:true`) shares cap vertices where the selected
faces' offset planes cross and walls only the region boundary; region
inset offsets only boundary edges, so inner faces share vertices on
internal edges. The probes cover adjacent cube faces, a coplanar slab and
a single face with layers. Bevel now interpolates layers with mean-value
coordinates inside each output face's source face (caps use their own
face; walls and vertex fans use the earliest face around the edge or
vertex), matching Blender on a cube and a stretched brick. Uneven region
inset, multi-segment bevel, the extrude operator's shrink/fatten
attribute extrapolation, and selection state beyond explicit component
lists remain unimplemented or unprobed.

Topology modes `vert_connect`, `dissolve_verts`, `dissolve_faces`,
`beautify`, `dissolve_limited`, `smooth`, `edge_rotate`, `edge_split`,
`bridge_loops` and `edge_face_add` join the mesh-edit probes (62 live
comparisons): connecting two vertices splits their shared face
along the diagonal, dissolving a vertex or face region merges incident
faces into their union boundary, beautify applies Delaunay edge flips,
limited dissolve merges angle-connected regions then removes straight
boundary vertices, and smooth runs simultaneous Laplacian passes toward
edge-neighbor means per enabled axis, edge rotation shifts both endpoints
along the union boundary of the edge's faces, and edge split duplicates
only vertices whose corner fan partitions at the selected edges.
`bridge_loops` expands two seed edges to their boundary or wire loops and
bridges equal-length loops with quads: closed-loop pairing follows the
probed rule (flip each walk so its polygon normal faces the other loop,
minimize total squared spoke length, wind quads flipped only when neither
walk flipped, and a nonzero `twist_offset` t rotates the pairing t + 1
steps, so -1 is a no-op); open wire paths pair in the nearer end-to-end
orientation. Corner and face data come from the face incident to each
loop segment. Unequal loop counts (Blender triangulates those),
`number_cuts`, profile/interpolation options and multi-loop chains stay
out of scope with an error, concentric coplanar loops (zero inter-loop
axis) are unprobed, and rotation alignment is verified only when each
seed is its loop's first authored edge, matching the oracle probes.
`edge_face_add` creates one face per selected edge component (simple
cycle or open path of at least two edges; single edges are ignored and
a cycle that already is a face is skipped): the walk starts at the
seed edge's first-created vertex and leaves via the other selected edge
there, face data comes from the seed edge's incident face, and corners
copy the loop at their vertex in the outgoing segment's face (the last
vertex uses its incoming segment). Branching selections, vertices-only
creation and layer donors for faceless wire loops stay out of scope;
Blender's winding for one symmetric non-planar wire loop flipped
chaotically under translation in probes and is not modeled (the
asymmetric case matches).

Object-level cases now cover `apply_transform` (all and per-component,
with children compensated), `join`, `origin` (median, bounds, cursor and
volume-mass centers, plus moving the origin onto the geometry), object
removal with Blender's child-clearing semantics, `separate` by loose
parts, `convert`, which bakes the evaluated frame-1 mesh into a fresh
data block and clears steps and shape keys, and `parent_clear` in its
clear, keep-transform and clear-inverse modes. Keep-transform decomposes
the frame-1 world matrix into signed column-length scales and a
largest-branch quaternion (euler objects read angles back through the
unnormalized quaternion matrix, as the reference stores them), matching
Blender on uniform, reflected and sheared parents and a quaternion
child; this model has no parent-inverse slot, so clear-inverse is a
no-op that keeps the parent. `make_single_user` unlinks shared mesh
data (shape keys included) before a diverging edit. The volume center of
zero-volume meshes stays out of scope with an error: Blender's fallback
center there is unreproduced.

**Next:** classify more of the unprobed inventory, starting with the
mesh-operator families around the probed edits. Keep the
unprobed inventory, untested parameter ranges, absent project writer and
simulation bake/reload gaps open. The upstream asset corpus has not been
imported or licensed for redistribution.

## Baseline and boundaries

Start with the local Linux x64 Blender 5.0.1 build `a3db93c5b259`. With factory
settings its public Python interface exposed 2,441 operator identifiers across
77 namespaces, including 161 mesh operators. These are discovery counts, not a
coverage denominator: some require an editor, and many behaviors (modifiers,
node evaluation, data properties) aren't operators at all.

Use the [5.0.1 test asset directory](https://github.com/blender/blender/tree/v5.0.1/tests/files)
as a second inventory. Directory names like `modifier_stack`, `depsgraph`,
`libraries_and_linking`, `io_tests`, `render` and `invalid_blendfiles` identify
workloads worth testing. Only directory metadata was inspected for this plan.
Start with original synthetic inputs. Before using an external asset, record
its origin, revision, digest and usage rights; do not assume it can be committed.
Keep external fixtures opt-in, offline and isolated with auto-execution disabled.

- Reference workers use the released executable, documented interfaces and
  original probes. No Blender implementation, upstream test scripts, bundled
  add-on source, decompilation or internal memory dumps.
- Implementation agents receive the neutral case, public behavior contract,
  reference artifacts and diff report. Give them a workspace without Blender
  sources, oracle scripts or reference executables. Keep expected outputs out of
  the candidate process. A separate runner compares after the candidate exits.
- Target observable results, not internal layout. Model selection, mode, cursor,
  active object, pivot and view explicitly when they matter. Represent gestures
  as sampled inputs where possible. Track window management, interactive UI,
  arbitrary Python add-ons and exact `bpy` compatibility separately; don't count
  them as supported because a related batch operation passes.

## Run the modeling CLI

```sh
zig build scene3d
zig-out/bin/scene3d run examples/scene3d/orrery.json --out zig-out/orrery
zig build test-scene3d
zig build test-scene3d-live
zig build scene3d-parity
```

For a path-traced example, run the [observatory](examples/scene3d/observatory.json)
with the optimized build. This exercises a linked camera target, orbit F-curve,
procedural shader, instancing, collection export, path tracing and compositing.

```sh
zig build scene3d -Doptimize=ReleaseFast
zig-out/bin/scene3d run examples/scene3d/observatory.json --out zig-out/observatory
```

The [orrery](examples/scene3d/orrery.json) builds a desk-sized planetary model,
instances markers, animates a planet and its moon and writes `noon.png`,
`midnight.png`, `orrery.gltf` and `result.json`. The glTF is a geometry snapshot,
not a container for the keyframes or shading. The `scene3d` build step installs just the CLI.

Use a fresh output folder. The CLI refuses to replace existing files, including
`result.json`. Read `result.json` only on success. Failures return
nonzero and print JSON on stderr with `error` and `operation` (zero-based,
null outside an operation). A failed filesystem write can leave partial files.
Case files are limited to 16 MiB. Use trusted working directories and cases;
these tools are not a sandbox. The standalone runtime needs neither Blender
nor Python. The [Zig API](src/scene3d/root.zig) uses an arena per job; retain
the arena and input bytes while using returned results.

## Version 1 scene contract

Every case has `version: 1`, `operations` and `inspect` arrays. `exports` and
`renders` are optional. See [cases](tests/scene3d/cases) for runnable JSON.
Each operation has `op` and a nonempty `id`. Create objects before using them.
Coordinates are right-handed, Z-up. Indices start at zero.

- **Creation:** `cube` and `plane` take `size` (2); `grid` also takes
  `x_segments`, `y_segments` (cell counts, 1 each). `sphere` takes `radius`
  (1), `segments` (32) and `rings` (16). `torus` also takes `minor_radius`
  (0.25). `cylinder` and `cone` take `radius`, `segments`, `depth` (2); cone
  also takes `radius2` (0). `circle` supports `fill` of `none`, `ngon` or
  `fan`. `icosphere` takes `radius` and `subdivisions` (1–9).
- **Custom data:** `mesh` takes XYZ `vertices`, polygon index lists `faces`
  and optional `edges`, including loose edges. Boundary edges are inferred.
  `uvs` is one pair per face corner in loop order. Each `attributes` entry
  has `name`, `domain` (`point`, `face` or `corner`) and scalar `values`.
  Caps are 4 million vertices, 4 million faces and 16 million corners per mesh.
- **Placement:** `transform` patches `location`, `scale` and either XYZ Euler
  `rotation` in radians or WXYZ `quaternion`. Alternatively supply a static
  affine `matrix` (four rows, column-vector convention) instead of TRS.
  `parent` takes `parent` ID and retains the local transform. Cycles fail.
  `parent_clear` takes `mode` of `clear` (detach, keeping the local
  transform), `keep_transform` (detach, decomposing the frame-1 world
  matrix into location, signed column-length scales and rotation; shear
  is dropped, animated and rigid-body objects are rejected) or
  `clear_inverse` (a no-op here: no parent-inverse slot exists to reset,
  and the parent is kept). Clearing a parentless object is a no-op.
  `make_single_user` gives the object its own copy of mesh data it shares
  with another object, shape keys included; a sole user is unchanged, and
  the reference's other single-user categories are not modeled.
  `join` merges the listed objects' authored meshes into the target in
  order (their modifiers are discarded, the target's stay), unioning
  attributes with zero fill, and removes them; shape keys, mismatched
  materials and objects still referenced by parents, constraints or
  geometry steps are rejected.
  `apply_transform` bakes the `location`/`rotation`/`scale` components named
  true (all by default) into the authored mesh and shape keys and resets
  them; direct children keep their world placement through an adjusted
  local matrix. Matrix-basis, animated or constrained objects and shared
  (linked) mesh data are rejected. `clear_transform` resets the named
  components (all by default) to identity without touching the mesh, and
  children follow the new placement; matrix-basis and rigid-body objects
  are rejected, and delta transforms are not modeled. `origin` moves the origin to the vertex
  mean, surface or volume center, or an explicit `point`, or shifts the
  geometry to the origin instead; `remove` deletes an unreferenced object
  (children become roots with their authored transform); `separate` splits
  loose parts into the listed new object IDs in component order.
- **Time:** `keyframe` takes an integer `frame` and at least one TRS channel.
  Unsorted sparse keys interpolate independently (linear, quaternion SLERP),
  holding endpoints. The last value for a channel at a duplicate frame wins.
  Use one rotation representation per track. `interpolation` on each starting
  key may be `linear`, `smooth` or `constant`. See animation profiles below.
- **Editing:** `extrude` and `inset` take a planar `face` (0) or a `faces`
  list applied per face in order (individual semantics), plus `distance`.
  Both also accept `region:true`: extrude shares caps and walls only the
  region boundary, inset offsets only boundary edges so inner faces share
  vertices on internal edges. Region inset requires `even` offset.
  (0.1). Inset requires convexity; `even` defaults to true (edge distance),
  false uses distance along the corner bisector. `bevel` offsets all edges by
  `distance` on closed convex solids, one segment. `subdivide` splits edges
  once. `merge` joins selected `vertices` at their centroid; `delete` takes
  `faces` or `vertices`. Edits affect the source even if listed after a
  modifier. Edits reject loose edges. All six edits preserve UVs and scalar
  point/face/corner attributes: new cap and wall corners copy their source
  corner, subdivision midpoints and face centers average theirs, a merge
  keeps the first listed vertex's point values, and bevel interpolates
  with mean-value coordinates inside each output face's source face.
- **Evaluation:** modifiers apply in declaration order. `mirror` takes `axis`
  (X, Y or Z; no weld). `array` takes `count` (2, up to 10,000) and constant
  `offset` ([2,0,0]). `weld` merges nearby vertices in the evaluated stack
  using `distance` (0.001). Unlike `topology` mode `weld`, this can join array
  or mirror copies without editing the linked source. It uses the same greedy
  clustering and layer restrictions as the [topology edit](tests/scene3d/profiles/topology.md),
  not Blender's connected-only mode. `triangulate` splits convex quads in the
  evaluated stack. Use `quad_method` of `fixed` (default), `fixed_alternate`,
  `shortest_diagonal` or `longest_diagonal` and `min_vertices` (default 4).
  Smaller faces and loose edges pass through. Larger planar faces use
  `ngon_method` of `beauty` (default, Delaunay flips after ear clipping) or
  `clip` (ear clipping alone), up to 4096 corners per face; non-planar and
  self-intersecting faces are rejected. See the [UV seam example](tests/scene3d/profiles/triangulate.json)
  and the [n-gon example](tests/scene3d/profiles/ngon.json). Beauty for quads is not implemented.
  `solidify` takes signed `thickness` (0.1). `subdivision`
  takes Catmull-Clark `levels` (1, up to 6), without limit projection.
  `boolean` takes `other` ID and `mode` (`union`, `difference`, `intersection`);
  use outward closed solids with convex planar faces, no UVs or attributes.
  This floating-point solver is not for self-intersecting or tiny features.
  `instances` realizes copies at the evaluated local vertices of `points`
  (another object ID), before the instanced object's transform. This is a
  procedural stack, not an interpreter for Blender node graphs.
- **Inspection:** each request takes an `id`, `frame` (default 1) and `outputs`.
  Choose `mesh`, `counts`, `normals` (face normals), `uvs`, `attributes`,
  `area`, `volume` (absolute signed sum for closed geometry), `world_matrix`
  or `world_bounds`. Geometry measurements are local. Bounds are the min and
  max of the eight transformed local bounding-box corners, not a tight hull.
- **Images:** `material` sets `color` to RGB bytes. Each `renders` entry has
  a PNG `file`, optional `ids` (default all objects), `frame` (1) and
  [camera and light options](src/scene3d/render.zig). The CPU rasterizer
  uses two-sided flat shading and a depth buffer. Choose `projection` of
  `orthographic` (`ortho_scale` vertical span) or `perspective` (`fov` in
  degrees). Set `eye`, `target`, `up`, `light`, `ambient`, `background`,
  `width` and `height` (each dimension up to 4096). `camera` on the request
  uses an object's evaluated transform (local −Z view, Y up). Raster `pass`:
  `beauty`, `albedo`, `normal` (world XYZ mapped to RGB), `depth` (grayscale
  with `depth_range` default `[0,100]`), `mask` or `object_index` (one-based
  big-endian RGB). Non-beauty passes use black for the background.
- **Files:** `import` reads `file` beside the case. Each `exports` entry takes
  `file`, optional `ids` (all by default) and `frame` (1), joining objects in
  world space. Use plain filenames, not paths. Formats: `.obj` polygons with
  optional UVs, `.stl` binary or single-solid ASCII input and binary output,
  [PLY](tests/scene3d/profiles/ply.md) point clouds or polygons,
  [USDA](tests/scene3d/profiles/usda.md) static polygon meshes and
  [glTF and GLB](tests/scene3d/profiles/glb.md) with hierarchy flattening.
  STL and glTF use float32 triangles. Their export excludes custom attributes,
  materials, loose edges and animation. [Blender 5.0.1 mesh import and
  template export](tests/scene3d/profiles/blend.md) supports plain or Zstandard
  input. Export requires an existing template with identical topology and UV
  layer presence. The CLI writes an uncompressed copy, replacing only the
  chosen mesh's position and UV data. **Never overwrite a source project.**

## Extended native profiles

Run any [profile JSON](tests/scene3d/profiles) like the orrery. For example:

```sh
zig-out/bin/scene3d run tests/scene3d/profiles/shader.json --out zig-out/shader
zig-out/bin/scene3d run tests/scene3d/profiles/animation.json --out zig-out/animation
```

- **Scene organization:** [collection example](tests/scene3d/profiles/collection.json).
  `empty` is a transform controller. `duplicate` copies `source`; `linked:true`
  shares authored mesh and shape keys but not the modifier list. `visibility`
  sets `hidden` for render selection. `collection` gathers existing `ids` and
  earlier `children` collections, preserving first occurrence. Pass `collection`
  instead of `ids` to an export or render request.
- **Modeling:** [curves and sweeps](tests/scene3d/profiles/curve.md),
  [TrueType text](tests/scene3d/profiles/text.md), [implicit surfaces](tests/scene3d/profiles/field.md),
  [topology edits](tests/scene3d/profiles/topology.md),
  [UV charts](tests/scene3d/profiles/uv.md), [deformation](tests/scene3d/profiles/deform.md),
  [lattice cages](tests/scene3d/profiles/lattice.md),
  [shrinkwrap](tests/scene3d/profiles/shrinkwrap.md),
  [surface generators](tests/scene3d/profiles/generate.md),
  [vertex colors and weights](tests/scene3d/profiles/paint.md),
  [sculpt brushes](tests/scene3d/profiles/sculpt.md), [geometry node graphs](tests/scene3d/profiles/nodes.md).
  Graphs are authored in scene JSON; they are not arbitrary Blender node trees.
- **Animation:** [example](tests/scene3d/profiles/animation.json). `shape_key`
  positions are full vertex arrays. Relative displacements are multiplied by
  optional point `weights` and a `strength` curve. Create basis geometry before
  adding keys. `fcurve` drives one `location`, `scale` or Euler `rotation`
  `axis` (0–2) in `replace`, `add` or `multiply` mode. A scalar curve uses
  `value` or strictly ordered `keys` with `frame` and `value`; interpolation
  is `linear`, `constant` or `bezier` with absolute `[frame,value]` handles
  `left` and `right`, monotone in time. Extrapolation is `hold`, `linear` or
  `cycle`. [NLA clips](tests/scene3d/profiles/nla.md) blend before scalar curves.
- **Rigging:** [armatures](tests/scene3d/profiles/armature.md) and ordered
  `constraint` operations in world space. `kind` supports `copy_location`,
  `copy_scale`, `copy_rotation`, `copy_transforms`, `limit_location`,
  `limit_scale`, `limit_distance`, `track_to` and `child_of`. Specify `target`
  except for location and scale limits (`min`/`max` XYZ vectors). Rotation,
  tracking, copy-transforms and child-of require full influence.
- **Simulation:** [rigid bodies](tests/scene3d/profiles/rigid_body.md),
  [cloth](tests/scene3d/profiles/cloth.md), [liquid](tests/scene3d/profiles/liquid.md),
  [particles and hair](tests/scene3d/profiles/particles.md). These are native
  solvers, not exact reproductions of Blender's physics engines. Queries replay
  deterministically from authored initial conditions, not cached bakes.
- **Imaging:** [strokes](tests/scene3d/profiles/strokes.md),
  [CPU path tracing](tests/scene3d/profiles/pathtrace.md), [shaders and image
  textures](tests/scene3d/profiles/shader.md), [compositing](tests/scene3d/profiles/compositor.md),
  [RGB sequencing](tests/scene3d/profiles/sequence.md). Sequencing combines
  named renders in memory; output is a PNG frame, not a movie or audio track.

## How to check compatibility

`zig build test` includes pure Zig tests. Offline differential tests need
Python 3 and use checked-in artifacts. Live tests also require the pinned
`blender` on PATH, with CPU Cycles. The suite compares case and adapter hashes,
replays deterministic cases, then exercises generated transforms. It retains
mismatches under `zig-out/scene3d/`. For primitives, edits and modifiers the
comparator requires a unique vertex correspondence, identical edges and
oriented polygons, ignoring only numbering, polygon order and starting corner.
The original cube tests remain index-sensitive. The boolean reference checks
volume, not identical polygon splitting. Separate workflow tests exercise both
directions of interchange. Image tests compare silhouettes and occlusion, not
shading parity; they reject a deliberately shifted mask.

```sh
python3 tests/scene3d/suite.py --self-test
# Linux, with Bubblewrap. Python drives the comparison outside each namespace.
# Inside: only a static CLI, a read-only case and a writable output directory.
zig build scene3d
python3 tests/scene3d/runtime.py zig-out/bin/scene3d
# Stage two independent captures per case for review; never auto-update fixtures.
python3 tests/scene3d/freeze.py
# Discover the public API without calling the enumerated operators.
blender -b --factory-startup --offline-mode --disable-autoexec --python-exit-code 1 \
  --python tests/scene3d/oracle/inventory.py -- zig-out/scene3d/inventory.json
```

`zig build scene3d-parity` depends on the live suite and writes
`zig-out/scene3d/parity.json`. The v2 report records the tested binary digest,
reference build, local workstreams, case digests, replay commands and gaps.
`families.*.entries` contains public writable RNA parameter bounds and static
choices. Follow `probes` to discrete input samples and inspections. Bounds
are not a claim of supported values. Running `parity.py` by itself produces
metadata only, not pass evidence. Each entry links to a limited comparison
or is marked unmapped. An operation
being listed, or even having one passing comparison, does not imply complete
behavior. The local profile checks exercise algorithms, file integrity and
invariants; the live differential checks are explicitly identified in output.

The original first milestone below checks the test harness. Its exit criteria
apply only to that milestone. All seven expansion workstreams are required
for the overall goal, including the separate native project compatibility track.

## First milestone: prove the test can fail

1. Define v1 for empty scenes, cube creation, transform assignment, evaluation
   and mesh inspection. Reject unknown operations and schema versions. Example:

```json
{
  "version": 1,
  "operations": [
    {"op":"cube", "id":"box", "size":2},
    {"op":"transform", "id":"box", "location":[1,2,3], "scale":[2,1,0.5]}
  ],
  "inspect": [{"id":"box", "frame":1, "outputs":["mesh", "world_matrix", "world_bounds"]}]
}
```

2. Write a trusted adapter translating only allowlisted operations to public
   `bpy` calls. Start a new process per case, reset to an empty scene, update
   the view layer and sample the evaluated dependency graph. Never interpolate
   input as Python. Proposed invocation:

```sh
blender --background --factory-startup --disable-autoexec --offline-mode \
  --python-exit-code 1 --python tests/scene3d/oracle/capture.py -- CASE OUT
```

3. Capture twice in fresh processes. Store normalized local vertices, edges,
   oriented polygon loops, world matrix and bounds plus a provenance manifest.
   The local probe measured 8 vertices, 12 edges, 6 quads and dimensions
   `(4, 2, 1)`. Derived world bounds are `(-1, 1, 2.5)` to `(3, 3, 3.5)`.
   Compare both local and world data so baking a transform cannot pass.
4. Before writing the Zig implementation, test the comparator against a copy:
   identical passes; perturb one vertex, reverse one face, remove a field and
   change a matrix entry independently. Each must fail with the right path.
   Missing artifacts, crashes, timeouts and invalid numbers never pass.
5. Implement just these operations in Zig. Replay offline with Blender absent,
   then compare live. Add identity, asymmetric scale, negative scale, nested
   transforms (extend schema for parenting), duplicate ID and missing ID cases.
   Contract errors belong in local tests unless Blender has equivalent behavior.
   Hold back generated transform combinations to detect fixture-specific code.

**Exit:** a clean checkout can replay frozen cases, intentional corruptions are
caught, and the same candidate passes fresh reference captures. No rendering,
`.blend` parsing or dependency-graph optimization in this slice.

## Differential testing rules

Run the same immutable case independently through each backend. The comparator
must not implement the feature under test. Use right-handed Z-up coordinates,
explicit units and radians, row-major matrix serialization with column-vector
application, and named attribute domains. Preserve raw outputs for diagnosis.

- Exact: IDs, counts, connectivity, flags, attribute domains and error categories.
  Test index order where public operations depend on it. Otherwise match by
  documented correspondence, rotate face starts without reversing winding and
  remap corner attributes together. Ambiguous matches need a stronger case,
  not a blind sort of positions.
- Numeric: initially require `abs(a-b) <= 1e-6 + 1e-5 * max(abs(a),abs(b))`
  for finite mesh components. Calibrate by quantity and scale before expanding.
  Compare rotations by angular distance, not quaternion sign. Sample animation
  at keys, between keys and out of order; compare cold and sequential evaluation.
- Images: fix CPU mode, resolution, seed, samples, color management and camera.
  Compare linear color, alpha, depth, normals and masks separately. Save expected,
  actual and heatmap. Establish pass-specific thresholds from repeated references
  and known defects before gating. A similar-looking render cannot certify mesh
  parity. For stochastic simulation use invariants and distributions over seeds;
  label approximations separately from deterministic matches.
- Files: verify semantic round trips in both directions with independent readers;
  never require identical compressed bytes. Track unsupported or lost fields.
- Report case, build, seed, frame, first divergent operation/path, expected and
  actual values, maximum error, artifact paths and a one-command replay. Bisect
  operation prefixes and shrink failing inputs while preserving dependencies.
  Commit minimized regressions. Never regenerate expected files during a test;
  review reference upgrades as separate diffs and retain prior baselines.

## Expansion order and acceptance evidence

Each row is a workstream, not one feature or one sprint. Within each, repeat
case → reference → failing diff → Zig implementation → offline and live replay.

1. **Scene and mesh core.** Collections, instances, linked data, transforms,
   cameras, lights, materials, attributes, normals and UVs. Prove parent changes,
   shared meshes and evaluated instances agree without mutating source data.
2. **Useful modeling CLI.** Primitives, selection, edit operations, extrusion,
   weld, bevel, mirror, array, subdivision, booleans and ordered modifier stacks.
   Add OBJ then glTF import/export. Gate the first usable release on a scripted
   multi-object model, evaluated topology and UVs, export and Blender re-import.
3. **Time and rigging.** Dependency scheduling, keyframes, interpolation,
   constraints, drivers with a bounded expression language, shape keys,
   armatures, skinning and nonlinear animation. Compare pose matrices and
   deformed points across frames, seeks, edits and dependency cycles.
4. **Procedural geometry.** Curves, text, surfaces, metaballs, point clouds,
   volumes, geometry nodes, fields, groups and instances. Compare intermediate
   sockets, attribute propagation and realized geometry, not just final counts.
5. **Rendering and imaging.** Start with a CPU visibility/depth renderer, then
   textures, shader nodes, lighting, shadows, path tracing, world, passes,
   compositing and color transforms. Keep real-time and offline reference
   profiles distinct. Gate on calibrated pass comparisons and scene suites.
6. **Authoring and simulation.** Sculpt, paint, brushes, Grease Pencil, hair,
   particles, rigid/soft bodies, cloth, fluids and caches. Replay strokes and
   compare sampled geometry, texture changes, contacts and bake/reload behavior.
7. **Production workflows.** Asset libraries, linking, overrides, tracking,
   masks, sequencing, audio timing, codecs, USD and Alembic. Test mixed projects,
   missing dependencies, frame accuracy and semantic interchange. Treat native
   `.blend` reading, writing and version migration as a separate compatibility
   track with its own corpus and loss reports, not a prerequisite for modeling.

After the core, independent teams can work on interchange, animation and render
probes against the same snapshots. Delay parallel implementations until the
schema and comparator have caught real defects in the first slice.

## What counts as covered

Generate a versioned inventory from public runtime metadata (operators, types,
properties, modifiers, constraints, nodes, sockets and formats) without executing
unknown operators. Add workflow cases that metadata misses. For each behavior
record reference build, context, parameter partitions, case IDs, comparator,
status and known gaps. Distinguish unprobed, blocked/context-only, unsupported,
failing, approximate and passing. Report by domain with exclusions visible;
never turn one passing default into full operator support.

Run small frozen cases on every local change, live cases on demand and seeded
stress suites before promoting a domain. Track cold startup, evaluation time,
peak memory and output size separately from correctness. Reassess scope and
schedule after measuring the first modeling slice; no full-parity date until
there is evidence for the remaining domains.
