# RGB image sequencer (v1)

```sh
zig build scene3d
zig-out/bin/scene3d run tests/scene3d/profiles/sequence.json --out zig-out/sequence
```

The case renders `ring.png` and `orb.png` separately at 128 × 128. The incoming orb fades over the ring from frame 10 to 20. `middle.png` samples frame 15, so each channel is the rounded average of the two source bytes. Change `frame` to sample another instant or add another sequence with a different output `file`.

Each top-level `sequences` entry requires `file`, `width`, `height`, integer `frame` and `strips`. Output starts at `background` (RGB bytes, default black). A strip requires:

- `frames`: a nonempty ordered list of render `file` names from this case. Names are case-sensitive; the sequencer reads the RGB buffers, not files. No external media, audio or nested sequences.
- `start` and positive `duration`: active at `start` through `start + duration - 1`. Negative starts are allowed.

Optional strip settings:

- `channel` (1–65535, default 1): draw lower channels first. Later strips on the same channel draw on top. `opacity` (0–1, default 1) blends with the accumulated output in encoded RGB, rounding to bytes after each layer.
- `speed` (0–65536, default 1): select source index `floor((frame - start) * speed)`. Zero freezes playback. `reverse: true` reads the list backwards. After the list runs out, `hold` defaults to true (keep the last playback frame); false uncovers the layers below.
- `scale` (default `[1,1]`, absolute factors 0.000001–1000000, negative to mirror), `rotation` (clockwise degrees −360 to 360, default 0), then `offset` (integer pixels right and down, default `[0,0]`). Images start centered at native size. Sampling uses nearest neighbors at pixel centers; outside the image the lower layers remain visible.
- `transition`: `{"kind":"crossfade","frames":11}` ramps opacity from zero to the strip opacity, or use `"wipe"` to reveal columns from left to right. The first and last transition frames are the endpoints; length must be 2 through `duration`. Keep the outgoing strip underneath during the overlap.

Limits per composition: dimensions 1–4096 per side, 256 strips, 65536 named images and 65536 frame references total, and at most 256 million output pixels times active layers. Even inactive strips must reference valid renders.
