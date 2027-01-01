# Armature

Run `zig-out/bin/scene3d run tests/scene3d/profiles/armature.json --out /tmp/arm-example` after `zig build scene3d`. Vertex 2 turns about the elbow from `[2,0,0]` to `[1,1,0]`, passing through a 45° bend at frame 6. Vertex 4 blends both bones.

List uniquely named `bones` parent first. `parent` names an earlier bone; omit it for a root. `rest` is an invertible transform relative to the parent (object space for roots). Each local transform is `rest × pose`; optional `keys` animate `pose` with scene transform channels (XYZ radians or WXYZ quaternion). Both transforms default to identity. A pose matrix overrides keyed channels.

Each bone's `weights` lists zero-based `vertex` indices and optional nonnegative `weight` (default 1). Influences normalize per vertex; zero total leaves it unchanged. Default `mode` is `linear`. Use `dual_quaternion` only for rigid skin transforms: scale, shear and reflection in the final deformation are rejected. No automatic weighting, constraints or IK.
