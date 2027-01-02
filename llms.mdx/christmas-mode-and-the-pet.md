# Christmas mode (/christmas-mode-and-the-pet)

<a id="christmas-mode-and-the-pet" className="command-anchor" />

## Christmas mode [#christmas-mode]

Christmas mode activates automatically in December. Snow falls across the welcome screen around a centered Sairen banner; sending a prompt shrinks the banner to a single greeting in the transcript.

| Setting | Behavior |
| --- | --- |
| `auto` (default) | Enabled in December. `SAIREN_CHRISTMAS=1` or `0` overrides the calendar for one launch. |
| `on` | Enabled year-round. |
| `off` | Disabled. |

Change the saved setting in `/settings christmas` or from the shell:

```bash
cin settings set christmas off
```

`/christmas` toggles Christmas mode for the current session only.

### Interactive snow bank [#interactive-snow-bank]

Snow piles up above the idle composer. Hover over the bank to pack nearby snow into a ball, drag along the bank to grow it, or flick and release to send it rolling. With `SAIREN_MOUSE=0`, snow still falls, but the bank is not interactive.

## The pixel pet [#the-pixel-pet]

`/pet` shows or hides a small pixel person who stands on the idle composer, blinks, wanders about, and waves when clicked. The choice is saved; `sairen settings set pet on` does the same. He steps out while a turn runs, while a preview is pinned, and in panes too short to spare his seven rows.