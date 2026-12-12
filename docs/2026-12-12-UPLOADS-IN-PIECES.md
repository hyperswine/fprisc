# Uploads in pieces: std/view uploadPieces (12 December)

Date: 12 December 2026. Kind: record of work. Base: branch
`livejs-frame-timing` (c1bdcd15), for 0.23.0.

## Why

`View.uploadWith` sends the chosen file as base64 in ONE WebSocket message.
std/live reads at most 16 MiB a message (`WS.receiveOnly 16777216`) and closes
a connection that sends more (1009), so a file over about 12 MB never arrived:
the page reconnected and said nothing. The video platform's owner found it by
uploading a phone video from Safari on iOS; an 8 MB one went through.

## What changed

- **std/view `uploadPieces codec msg most`**: a file picker for files up to
  `most` bytes. The page checks the size before sending anything
  (`"large:SIZE:NAME"`), then announces the file (`"start:SIZE:NAME"`) and
  sends a piece only when the session asks (`"piece:AT:BASE64"`).
  `View.upload` reads the message: `UpStart name size`, `UpPiece at base64`,
  `UpTooLarge name size`, `UpBad why`. A piece is `pieceBytes` (3 MiB, a
  multiple of 3 so each piece's base64 stands alone; 4 MiB as base64). The
  base64 is left to the caller to decode off the turn.
- **std/live `askPiece sid at`**: asks the page for the piece at byte `at`
  (`Emit sid "upload"`); a negative `at` drops the file.
- **std/livejs**: the `data-file-most` path and the `live:upload` port, which
  reads `file.slice(at, at + pieceBytes)` and sends it.

The session asks for each piece after writing the last, so the pieces arrive
in order, one at a time, and the session always knows how far it has got
(the video platform shows "Receiving NAME: 12.6 MB of 35.6 MB (35%)").
`uploadWith` is unchanged for small files.

## Limits

- One upload per page at a time: choosing another file starts again.
- A dropped connection ends the upload (the session that asked is gone);
  the viewer chooses the file again. Resuming would need the session to
  outlive the connection and the page to re-announce the file.
- One piece in flight: an upload takes a round trip per 3 MiB on top of the
  transfer.

## Checks

- The video platform's `tests/upload.fpr` sends a clip in 16 KiB pieces over a
  real WebSocket as the page would (the session takes any piece length), and
  a file over the limit is refused.
- Its browser check (`tests/browser/upload.cjs`, headless Chromium) uploaded a
  35.6 MB .mov in 12 pieces, which was encoded, published and played.
- `tests/check_live_patch.cjs` passes.
