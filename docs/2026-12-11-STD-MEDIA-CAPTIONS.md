# std/media: the CC button (11 December)

Record of work. std/media put a video's WebVTT tracks in the page but gave
its controls no way to show them, so captions were never seen. The video
platform found this when it added captions to its player.

## Why it is std's to do

The video is `View.own`ed: std/live leaves an owned element exactly as it
is, children included. An application cannot show a track by rendering
`<track default>` or by leaving it out, because the render never reaches the
element. Only the engine, which owns the element, can set a track's mode.

## What changed

- **Player:** two new fields. `captioned` says the video has caption or
  subtitle tracks. `captions` says one of them is showing. `Media.initial`
  sets them from the Video's tracks (`shown`).
- **Commands:** `ShowCaptions`, `HideCaptions` and `ToggleCaptions`
  (`captions-on`, `captions-off`, `toggle-captions`), and the `c` key in
  `Media.keys`.
- **The bar** gains `captionsButton`, between the volume and full screen. It
  is shown while `captioned`, and draws std/ui's new `CaptionsIcon`, or
  `CaptionsOnIcon` (underlined) while `captions`.
- **The engine** (std/mediajs):
  - `captions(p, want)` shows the track marked `default`, else the first,
    and disables the others;
  - `syncCaptions` keeps the two fields current on the text tracks' `change`,
    `addtrack` and `removetrack`;
  - a cue the file does not place is drawn with its bottom at 84% of the
    height, so it is not under the bar. Cues that set their own `line` are
    left alone.

An application changes nothing to get the button. Its tracks are its
`Video.tracks`, as before. One application that matches on `UI.Icon` would
need the two new arms; none in this tree does.

## Checks

- `tests/std/media.fpr` (golden): the new commands; `captioned` and
  `captions` for no tracks, a track, a track marked shown, and chapters only;
  the bar's CC button.
- `tests/check_live_media.cjs`: on `examples/media.fpr`'s video, the CC
  button is shown, shows the track (`player_captions` true), and `c` hides it,
  while the same element keeps playing. Every input is still acknowledged
  within 50 ms (captions 19 and 13 ms). 17/17 pass.
- `stdcheck` and `std-golden` pass.
- The video platform, built with this tree, showed whisper's captions on a
  playing video and hid them again, with no page errors.
