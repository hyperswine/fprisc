# Printer dashboard: camera failures are no longer silent (2026-11-30)

Owner report: on 3dprint.cswine.cloud the camera sometimes works and sometimes
does not, with nothing to say why.

## What the production logs showed

`~/printer-host/logs` on the mini held no camera lines at all. The camera
service discarded every failure: connect, TLS, RTSP handshake and stream errors
all ended in a bare `Fault`, the viewer got `503 Camera unavailable`, the gateway
replaced that with `503 Native service refused`, and the browser player caught
the error and showed "Camera interrupted · reconnecting…" forever.

What the logs did show:

- The host has been restarted about 60 times since October. Six of those were
  the watchdog killing a host that stopped answering `/health` (most recently
  2026-11-29 14:32, a day after the H.264 deployment). While the host hangs,
  nothing on the page works, cameras included.
- Many `TLS failure op=4 errno=32` lines (a write to a closed connection) with
  no indication of which connection.
- Nothing since the 2026-11-29 14:32 restart.

So the cause of the intermittent failure is not known yet. This change makes
the next occurrence say what it is.

## Server (`examples/printer-dashboard/cameraservice.fpr`, `gateway.fpr`)

Each camera writes dated lines to stderr (`host.stderr.log` in production):

```
2026-11-30T08:21:25Z camera x1c: viewer joined (1 watching); starting source, connection 1
2026-11-30T08:21:26Z camera x1c: first frame 1147 ms after the source started
2026-11-30T08:21:34Z camera x1c: source failed 1015 ms after it started (1 watching): RTSP handshake failed at DESCRIBE answered 401 (access code refused)
2026-11-30T08:21:41Z camera x1c: source failed 5007 ms after it started (1 watching): could not connect to the printer camera at 192.168.0.250:322: timed out
```

Reasons cover: connect, TLS, each RTSP step (DESCRIBE, SETUP, PLAY: no reply,
write failed, or the status answered), the stream ending (printer closed it,
read error, unreadable bytes, keepalive failed, the manager not accepting a
frame within 500 ms), the snapshot decoder (HTTP status, no JPEG, stale,
no answer; logged on change only), and refusals (8 viewers, 16 pending).

The last reason is kept and published: `/stats` and the dashboard's status
gain `camera_problem`, `camera_problem_at` and `camera_faults`, and the card
shows "Last camera problem on the server". A viewer that gets no picture is
answered `503 Camera unavailable: <reason>`, and the gateway now passes that
text on (and logs its own proxy failures) instead of a fixed message.

## Browser (`videoplayer.fpr`)

Every attempt has a visible state, in the status line and over the picture:
connecting and waiting for the first picture with elapsed seconds, live with
the frame rate, or interrupted with the reason and the retry delay. Reasons:
the server's text for an HTTP refusal, "signed out; reload the page" for 401,
the decoder's error, an unsupported codec (checked before decoding), the
network error, the server ending the stream.

A once-a-second watchdog ends three stuck states that previously showed stale
text for ever: no answer for 30 s, no data for 8 s, data but no picture for
10 s. A readout under the picture gives attempt, HTTP status, bytes, pictures,
data age, decoder queue and the last problem; its tooltip holds the last
twelve events, which also go to the console as `[camera ID] ...`. The retry
delay now resets once a picture arrives (it used to stay at 10 s after a few
interruptions until the camera was switched off).

## Checked

- Live against the idle X1C with `tests/camera_h264_live.fpr`: a good stream,
  a wrong access code and an unreachable address, each logged and answered
  with its reason.
- `tests/check_printer_camera_player.cjs` (new): fake cameras that refuse,
  answer 401, end, and stall, plus a replay of a captured X1C stream; the
  player shows each state and retries.
- The host starts in demo mode and serves `/health`, `/` and the 401 on the
  camera route.

Not checked: the signed-in page end to end with this build (the gateway's
passed-on reason and the new card line), and the A1/P1S JPEG and snapshot
paths against a printer. Not deployed.

## First cause found: the keepalive raced a pending read

The new log lines named the first real cause the same day. Every X1C and X2D
stream on the production host ended about 5 seconds after it started with
"keepalive could not be written to the printer"; the player reconnected, so the
picture kept dropping every few seconds.

The H.264 loop reads with `attemptRead`, which may return `ReadWait` and leave
a read pending in the TLS engine. Every 4 seconds the same loop wrote an RTSP
`GET_PARAMETER`. The engine refuses a different operation while one is pending
(`machine/unix/tls_openssl.c`: "resume or close the pending TLS operation"), the
transport then aborted the connection, and the failure was `OutcomeUnknown`.
Whether a read is pending at the instant the keepalive falls due is timing: a
20 second run from the development Mac passed, the same binary on the
production host failed at 13 seconds.

The loop now remembers whether its last read is still pending and sends the
keepalive only when it is not. With 30 pictures a second that delays it by tens
of milliseconds against a 10 second session timeout. If no data arrives for
5 seconds past the due time the stream ends with a reason that says so. The
failure text now carries the cause inside `OutcomeUnknown`.

Checked with `tests/camera_h264_live.fpr` run on the production host against
the X1C: 120 seconds of steady video, 12.2 MB, no failure line. Not checked:
the X2D with the fixed build, and the fix in the deployed host.
