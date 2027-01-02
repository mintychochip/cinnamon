# Images, 3D and video (/images-cad-models-and-video)

<a id="images-cad-models-and-video" className="command-anchor" />

Sairen renders images, 3D/CAD models, and video directly in the transcript or in a pinned preview area above the composer. Ghostty and kitty outside tmux draw real pixels; other terminals use half-block cells.

## Format overview [#format-overview]

| Feature | How to use | Formats | Size / limit |
| --- | --- | --- | --- |
| Send an image to the model | Ctrl-V in the composer (Alt-V on Windows) | PNG, JPEG, WebP, GIF | 3.75 MB each; PNGs up to 8,000 px per side |
| Inline transcript image | `![caption](path)` on its own line | PNG, JPEG, GIF, BMP, SVG natively; others (e.g. WebP) via `ffmpeg` | 16 MiB |
| CAD & 3D preview | `/modeling [VIEW] PATH` or `/pin PATH` | STEP, IGES, STL, OBJ, PLY, OFF, AMF, 3MF, glTF, DXF, Blockbench, Minecraft, VOX, FBX, COLLADA, USD, Rhino `.3dm` | 64 MiB (8 MiB for Minecraft JSON) |
| Video & live feeds | `/pin PATH` or `/pin URL` | MP4, WebM, MOV, MKV, AVI, TS, M4V, animated GIF, HTTP(S) media URLs | 8 fps, silent; requires `ffmpeg` |

## Send an image to the model [#send-an-image-to-the-model]

Ctrl-V reads from `wl-paste` on Wayland, `xclip` on X11, or `osascript` on macOS. On Windows press Alt-V, because Windows Terminal keeps Ctrl-V for text; PowerShell reads the picture. Each pasted image appears as a picture icon in your draft (requires a Nerd Font, built into Ghostty). You can paste several images, and Backspace removes one whole. The active model must accept images.

- PNG, JPEG, WebP, and GIF work up to 3.75 MB each. macOS and Windows convert the clipboard to PNG first.
- PNGs must fit within 8,000 pixels per side.
- Copies stay in `~/.local/state/sairen/images` (under `$XDG_STATE_HOME` if set) until you delete them.
- Your terminal's own paste shortcut continues to paste text.

## Show a file in a reply [#show-a-file-in-a-reply]

Put `![caption](path)` on its own line to draw a local file in the transcript. Ghostty and kitty outside tmux show real pixels; other terminals use half-block cells.

PNG, JPEG, GIF, BMP, and SVG work natively up to 16 MiB. For other formats such as WebP, Sairen tries `ffmpeg` if installed. For playback instead of a still frame, use `/pin demo.gif`, and remove a pin with `/unpin`.

## CAD formats [#cad-formats]

STEP, IGES, STL, OBJ, PLY, OFF, AMF, 3MF, and glTF models render from the front right and above in their own colours where present; DXF and other flat drawings face straight on. Everything is read natively with no CAD program required.

Blockbench `.bbmodel` cubes and meshes, Minecraft Java elements, and Bedrock cubes convert Y-up to Z-up. OBJ, glTF, Blockbench, and Minecraft support local textures, and Blockbench supports box UVs and mirrored layouts. Java resolves parent models and texture aliases under `assets/<namespace>/models` and `assets/<namespace>/textures`. Use `/modeling texture skin.png` for a Bedrock skin beside the geometry, and `/modeling texture off` to clear it.

| Format | Support and limits |
| --- | --- |
| MagicaVoxel (`.vox`) | Single grids and scene graphs with instanced grids and frame tracks. |
| FBX 7.x (ASCII & binary) | Pivots, materials, textures, and linear transform tracks; no skeletons. |
| COLLADA (`.dae`) | Textured triangles and polylist with static skinning; no animation. |
| USD (`.usda`, `.usdc`, `.usdz`) | ASCII mesh layers, a subset of static binary USDC polygon meshes (no transforms or time samples), and stored USDZ packages; no general external composition. |
| Rhino (`.3dm`) | Points, lines, and polylines only. A labeled thumbnail is a saved bitmap (possibly stale), not geometry you can rotate or measure. |

Models can be up to 64 MiB (8 MiB for Minecraft JSON). Files that cannot be drawn—including DWG, SolidWorks, and other native CAD formats—stay as clickable links.

## Explore a model [#explore-a-model]

Type `/modeling quad parts/bracket.step` to open a 2×2 view: angled and front on top, right and top on the bottom. Paths can contain spaces; prefix with `./` if the first word matches a view name.

<Callout type="info">
These are previews, not solid validation or dimensional checks. A warning indicates STEP faces skipped by the renderer.
</Callout>

### Camera, presets, and shading [#camera-presets-and-shading]

| Command | Effect |
| --- | --- |
| `/modeling front` / `right` / `top` / `iso` / `auto` | Switch view preset without a model call (`auto` is default and faces flat drawings head-on). Selecting a preset resets the camera. |
| `/modeling orbit 30 -15` | Relative yaw and pitch in degrees. |
| `/modeling zoom 2` | Absolute magnification (`0.1`–`32`). |
| `/modeling pan 10 -5` | Move right and down by percentages of the view. |
| `/modeling fit` | Clear pan and zoom. |
| `/modeling wireframe` / `xray` / `solid` / `uv` / `material` | Switch shading (`uv` shows a checker on mapped triangles; `material` shows lighting, metallic/roughness response, normal maps, and opacity where available). |

Controls affect all four quad tiles and persist across saves. With mouse reporting enabled, drag left to orbit, drag middle or right to pan, and scroll over the model to zoom. Click a named part to isolate it; click again to show everything.

### Scenes, animation, transforms, and history [#scenes-animation-transforms-and-history]

<a id="modeling-tree" className="command-anchor" />

- **`/modeling tree`** lists named objects and parents across STEP assemblies, OBJ, glTF, Blockbench, Bedrock, FBX, COLLADA, USD, and VOX scenes. Use `/modeling tree 4` to start at row four, or repeat the bare command to hide the list. `/modeling select NAME` accepts a name or ID; `/modeling all` clears the selection.

<a id="modeling-clips" className="command-anchor" />

- **`/modeling clips [START]`** lists animations. `/modeling play NAME` plays Blockbench bone tracks, glTF node transforms, skins and morphs, FBX transforms, or VOX frames. Control the timeline with `/modeling pause`, `/modeling time 1.25`, `/modeling play` (resume), and `/modeling stop` (rest pose). Blockbench evaluates a bounded numeric subset of Molang. Large models may play slowly.

<a id="modeling-gizmo-move" className="command-anchor" />

- **`/modeling gizmo move`** shows draggable XYZ axes (substitute `rotate`, `scale`, or `off`). For numeric edits, use `/modeling scale 2 1 1`, `/modeling rotate 0 0 90` (degrees), and `/modeling move 5 0 0`. These change the preview, not the source assembly. `/modeling explode 1` doubles part spacing, `/modeling reset` clears edits, and `/modeling export pose.glb` writes the posed triangles to a new file.

<a id="modeling-history" className="command-anchor" />

- **`/modeling history`** lists retained main-file revisions for this pin (up to 16 revisions and 128 MiB total in memory, excluding sidecars). `/modeling compare 1` shows changes from revision 1. `/modeling restore 1 copy.step` writes a new file without replacing the original.

<a id="modeling-section-z" className="command-anchor" />

- **`/modeling section z 3`** cuts at `Z = 3` (omit the coordinate for the midpoint). `/modeling dimensions` draws dimensioned elevations in preview units. `/modeling diff earlier.step` compares the current pin against a baseline—green additions, red removals, muted unchanged primitives—assuming matching scale and origin. `/modeling normal` leaves these views.

## Offline checks [#offline-checks]

`cin modeling` and the agent's `m.3d` use the same preview geometry without modifying the original file:

```bash
cin modeling band 18.2 1.8 6 ring.step
cin modeling inspect ring.step
cin modeling validate ring.step
cin modeling slice ring.step z
cin modeling verify ring.step fit.json
cin modeling export ring.step posed.glb --rotate 0,90,0
cin modeling check ring.step
cin modeling ring ring.step
cin modeling diff before.step after.step changes.ppm
cin modeling dimensions ring.step sizes.ppm
cin modeling section ring.step z 3 cut.ppm
cin modeling render ring.step new-preview.ppm
cin modeling tree arm.bbmodel
cin modeling inspect arm.bbmodel --select arm --clip wave --time 1
cin modeling render cube.geo.json skin.ppm --texture skin.png --mode uv --view front
cin modeling build examples/scene3d/orrery.json new-output
```

- `band` creates a straight circular STEP band from inner diameter, wall, and width in mm.
- `slice` reports transverse spans and contour measurements at an optional coordinate (default midpoint). Area, perimeter, and the minimum boundary gap for two loops are tessellation estimates.
- `validate` checks mesh topology, orientation, and intersections—not manufacturing safety.
- `verify` checks a JSON specification and exits 1 on mismatch. For example, `fit.json` can require a closed band with an absolute tolerance in mm:

  ```json
  {"units":"mm","tolerance":0.001,"closed":true,"ring":{"inner_diameter":18.2,"axial_width":6}}
  ```

- `inspect`, `render`, and `export` accept `--select NAME`, `--clip NAME --time 1`, `--texture skin.png`, `--scale X,Y,Z`, `--rotate X,Y,Z`, `--move X,Y,Z`, and `--explode FACTOR`. Export writes triangles only to OBJ, STL, glTF, GLB, or USDA—dropping materials, UVs, rigging, lines, and hierarchy.
- `inspect` reports bounds, surface area, edge counts, and a geometry fingerprint in JSON. Unknown units are `null` (STL and OBJ do not imply millimetres). Materials, winding, and animation are excluded from the fingerprint; retessellation can change it.
- `check` prints the same report but exits nonzero without a nonzero volume estimate. It checks edge counts and winding using exactly coincident vertices, not intersections or manufacturability.
- `ring` estimates diameters, axial width, and radial thickness for a straight circular band around Z, not a general jewelry design.
- `diff` compares preview coordinates without relying on vertex order.
- `render` writes a new quad PPM and refuses to overwrite an existing file. Its `--view` and `--mode` accept the same presets and display modes as the pin.
- `tree` returns all nodes and clip durations.
- `build` evaluates a native `scene3d` job and writes its requested exports, frames, and `result.json` to a new directory. From the repo root, run the last example above, then `/modeling quad new-output/orrery.gltf`.

A preview is not a lossless editor for any of the imported formats.

## Follow saves [#follow-saves]

Use `/pin path/to/part.step` (or have the agent call `m.pin path/to/part.step` in an interactive script) to watch an export change in one fixed image area above the composer, even between turns. Only the image updates—no captions, revision labels, or transcript entries are added.

Pin before exporting if you like. Missing or incomplete STEP saves leave the last good image visible; after two seconds without a usable replacement, the panel marks the preview stale. For other CAD formats, save via atomic replacement so partial files never appear. For models with external textures, materials, or buffers, save the main file last.

`/unpin` or `m.pin --clear` removes the preview. A pin follows files visible to this terminal, not unmerged edits in an isolated subagent workspace. Use ordinary image Markdown for a snapshot you want kept in the transcript.

## Video and live feeds [#video-and-live-feeds]

You can also pin a changing PNG, JPEG, or BMP, or play a local video with `/pin demo.mp4` (also WebM, MOV, MKV, AVI, TS, M4V, and animated GIF). For a live feed, use `/pin http://localhost:8080/live.m3u8` with a direct HTTP(S) media URL, not a web page. Only the slash command accepts URLs; `m.pin` stays local.

Video requires `ffmpeg` on `PATH` and plays silently at 8 frames per second. Outside tmux, Kitty and Ghostty show 384×192 pixel frames; other terminals use up to 80×40 half-block pixels depending on window size. The final frame stays visible. Pin again to replay or reconnect, or run `/unpin` to stop.

To try live updates, pin `/pin /tmp/bracket.step` and run:

```bash
zig run examples/live-step/revisions.zig -- bracket /tmp/bracket.step
```

from another shell. The same demo also accepts `enclosure` and `knob`.