# Animated Geometry Nodes probe (scene3d v1)

The cube enters a Blender Geometry Nodes modifier through Group Input.
Scene Time supplies seconds at 30 fps. The graph stores `sin(position.x + seconds)`
as a point-domain float named `height`, reads it back with Named Attribute,
and uses Combine XYZ to feed Set Position's Z offset. Frames 0 and 15 check
both the spatial field and the half-second phase change.

Run from the repository root with Blender 5.0.1 and a built scene3d binary:

```sh
out=$(mktemp -d)
casefile=tests/scene3d/profiles/geometry_nodes.json
zig-out/bin/scene3d run "$casefile" --out "$out/native"
blender -b --factory-startup --disable-autoexec --offline-mode --python-exit-code 1 \
  --python tests/scene3d/oracle/geometry_nodes.py -- "$casefile" "$out/blender.json"
PYTHONPATH=tests/scene3d python3 - "$out" <<'PY'
from pathlib import Path
import sys
from suite import compare, load

out = Path(sys.argv[1])
sys.exit(compare(load(out / 'blender.json'), load(out / 'native/result.json')))
PY
```

The comparison checks vertex positions, faces, sorted edges, point attributes
and world bounds without remapping cube indices. The adapter only covers this
probe's nodes, not the instancing and random fields in `nodes.json`.
