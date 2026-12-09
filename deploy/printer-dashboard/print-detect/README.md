# Print failure detector (set up 2026-12-09)

Obico's open failure-detection model (src/, AGPL-3.0, unmodified checkout of
TheSpaghettiDetective/obico-server at 933a685d, ml_api only) behind serve.py.

The wrapper's code (serve.py, frames.py) is not in this repository: the fprisc tree
is Sol-only (tools/sol-only-check.sol), and the wrapper drives Obico's Python model.
It lives where it runs, /Users/jq/obico-ml on the mini, a local git repository
(src/, venv/, weights/, logs/ and last/ are ignored there). This directory keeps the
launchd file and this README; the first copy of the code is in fprisc commit 9e252fd1.
Weights: weights/model-weights.onnx, sha256 checked against src/ml_api/model/model-weights.onnx.sha256.

- launchd agent cloud.cswine.print-detect (~/Library/LaunchAgents), gunicorn, 100.107.153.43:6740 and 127.0.0.1:6740
- POST /detect (image bytes): used by coscad `print.sol detect`
- GET /check/<printer> (loopback, from the printer host): used by the DETECT SPAGHETTI button; frames.py
  reads one picture from the host's loopback camera listener named in the request headers
- GET /last/<printer>.jpg: the picture last judged for the button, boxes drawn
- Cut-offs: DETECT_WARN 0.25, DETECT_FAIL 0.50 (environment variables)
- Restart: launchctl kickstart -k gui/$(id -u)/cloud.cswine.print-detect ; logs in logs/
- This agent cannot reach the printers on the LAN (macOS local-network privacy), only loopback.
