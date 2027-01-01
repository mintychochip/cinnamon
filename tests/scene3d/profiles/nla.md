# Layered transform clips

After `zig build scene3d`, run `zig-out/bin/scene3d run tests/scene3d/profiles/nla.json --out /tmp/nla-example`.
The box moves to `[2,0,1]` at frame 3 and `[4,0,2]` at frame 5. The first track loops back to the origin at frame 9. At frame 17 the box reaches X=8 with Z scale 2. Frame 18 holds X=8, but Z scale returns to 1.

Use one `nla` operation per object, after ordinary transform keys and before scalar drivers in evaluation order. Provide nonempty `tracks`, each with nonempty `clips` in ascending `start` order. Tracks and overlapping clips apply in array order, last on top. Track and clip `mute` default to false; their `influence` values (0–1, default 1) multiply. Muted clips still undergo validation.

- `start` is the scene frame aligned to the earliest local frame in `keys`. Use transform keys with `frame`, sparse `location`, `rotation` (XYZ radians), `quaternion` (WXYZ, overrides Euler), or `scale`. Interpolation from each key is `linear` (default), `smooth`, or `constant`. Unkeyed channels pass through. Matrix overrides are unsupported.
- Duration is the local frame span times `scale` times `repeat` (positive, both default 1). Fractional values are allowed. Interior cycle boundaries restart the clip; the final frame includes the last pose. A single key lasts one sample. `hold:true` extends the final result until the next unmuted clip starts on this track; it never extends backward.
- `blend_in` and `blend_out` are linear ramps in scene frames (default 0, nonnegative, sum at most the duration). A faded-out clip has zero weight even when held.
- `blend` defaults to `replace`, interpolating toward the keyed pose. `add` adds weighted values, including raw scale. `combine` adds location and Euler angles but multiplies scale by the weighted factor `1 + weight × (scale − 1)`. When either rotation uses a quaternion, replace takes the shortest arc and the other modes compose a weighted local rotation.
