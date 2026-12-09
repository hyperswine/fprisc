# Print-failure detector service (2026-12-09). Wraps the Obico ml_api detector
# (src/ml_api, AGPL-3.0, unmodified) so a camera frame can be posted directly.
#   POST /detect   body = JPEG or PNG bytes   -> {"verdict", "score", "detections", "ms"}
#   GET  /check/<printer>      loopback only, from the printer host (fprisc printcheck.fpr): headers
#                              x-camera-port, x-camera-gate, x-camera-mode name the host's own camera
#                              listener; one picture is read from it (frames.py) and judged. Adds
#                              "printer", "captured_at" and "text" (one line for people)
#   GET  /last/<printer>.jpg   the frame last judged for that printer, with the boxes drawn
#   GET  /hc       -> ok
# verdict: "ok" below WARN, "suspect" from WARN, "failure" from FAIL (highest box confidence).
import os, re, sys, threading, time
HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, os.path.join(HERE, "src", "ml_api"))
import cv2, numpy as np
from flask import Flask, request, jsonify
from lib.detection_model import load_net, detect
import frames

THRESH = 0.08   # Obico's own floor for a box to count
WARN = float(os.environ.get("DETECT_WARN", "0.25"))
FAIL = float(os.environ.get("DETECT_FAIL", "0.50"))
model = os.path.join(HERE, "src", "ml_api", "model")
net = load_net(os.path.join(model, "model.cfg"), os.path.join(model, "model.meta"),
               weights_path=os.path.join(HERE, "weights", "model-weights.onnx"))
app = Flask(__name__)

@app.get("/hc")
def hc():
    return "ok"

def judge(img):
    t = time.time()
    found = detect(net, img, thresh=THRESH, nms=0.4)
    ms = round((time.time() - t) * 1000)
    boxes = sorted(({"confidence": round(c, 3), "cx": round(b[0]), "cy": round(b[1]), "w": round(b[2]), "h": round(b[3])}
                    for _, c, b in found), key=lambda d: -d["confidence"])
    score = boxes[0]["confidence"] if boxes else 0.0
    verdict = "failure" if score >= FAIL else "suspect" if score >= WARN else "ok"
    return dict(verdict=verdict, score=score, detections=boxes, ms=ms, width=img.shape[1], height=img.shape[0])

def wording(result):
    n = len(result["detections"])
    if result["verdict"] == "ok":
        return "Looks right: no failure found" if n == 0 else "Looks right: %d faint mark%s, strongest %.2f" % (n, "" if n == 1 else "s", result["score"])
    if result["verdict"] == "suspect":
        return "Possible spaghetti: confidence %.2f in %d place%s; look at the camera" % (result["score"], n, "" if n == 1 else "s")
    return "Spaghetti likely: confidence %.2f in %d place%s" % (result["score"], n, "" if n == 1 else "s")

@app.post("/detect")
def run():
    img = cv2.imdecode(np.frombuffer(request.get_data(), dtype=np.uint8), cv2.IMREAD_COLOR)
    if img is None:
        return jsonify(error="body is not a JPEG or PNG image"), 400
    result = judge(img)
    return jsonify(text=wording(result), **result)

LAST = os.path.join(HERE, "last")
os.makedirs(LAST, exist_ok=True)
busy = threading.Lock()

@app.get("/check/<printer>")
def check(printer):
    port, gate, mode = request.headers.get("x-camera-port", ""), request.headers.get("x-camera-gate", ""), request.headers.get("x-camera-mode", "")
    if request.remote_addr != "127.0.0.1" or not re.fullmatch("[a-z0-9-]{1,32}", printer) or not re.fullmatch("[0-9]{1,5}", port) \
            or not re.fullmatch("[A-Za-z0-9_=+/.-]{8,128}", gate) or mode not in ("h264", "mjpeg"):
        return jsonify(error="bad request", text="Check failed: the request did not name a camera listener."), 400
    with busy:
        try:
            img = frames.picture(int(port), gate, mode)
        except frames.NoFrame as why:
            return jsonify(printer=printer, verdict="unknown", error=str(why), text="No camera picture: %s" % why), 503
        result = judge(img)
        for d in result["detections"]:
            cv2.rectangle(img, (d["cx"] - d["w"] // 2, d["cy"] - d["h"] // 2), (d["cx"] + d["w"] // 2, d["cy"] + d["h"] // 2), (0, 0, 255), 3)
        cv2.imwrite(os.path.join(LAST, printer + ".jpg"), img)
    app.logger.warning("check %s: %s %.3f", printer, result["verdict"], result["score"])
    return jsonify(printer=printer, captured_at=int(time.time()), text=wording(result), **result)

@app.get("/last/<printer>.jpg")
def last(printer):
    path = os.path.join(LAST, printer + ".jpg")
    if not re.fullmatch("[a-z0-9-]{1,32}", printer) or not os.path.isfile(path):
        return "", 404
    return app.response_class(open(path, "rb").read(), mimetype="image/jpeg")
