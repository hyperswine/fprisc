# One camera picture from the printer host's own loopback camera listener (2026-12-09).
# The host (fprisc examples/printer-dashboard/cameraservice.fpr) serves each printer's camera on
# 127.0.0.1:<port>, to a request that carries its gate: JPEG parts (A1, P1S) or H.264 records
# (X1C, X2D). This service cannot reach the printers itself (macOS local-network privacy stops
# background agents), so the host names its listener in the check request (printcheck.fpr).
#   record = u32be length of what follows, kind byte (0 codec, 1 keyframe, 2 other), u32be ms, Annex B bytes
import os, socket, struct, tempfile, time
import cv2, numpy as np

SECONDS = 25
MAX_FRAME = 4 * 1024 * 1024


class NoFrame(Exception):
    pass


class Reader:
    def __init__(self, port, gate):
        self.conn = socket.create_connection(("127.0.0.1", port), timeout=5)
        self.conn.settimeout(SECONDS)
        self.until = time.time() + SECONDS
        self.buf = b""
        self.conn.sendall(("GET /stream HTTP/1.1\r\nhost: 127.0.0.1\r\nx-fpr-camera: %s\r\ncontent-length: 0\r\n\r\n" % gate).encode())
        head = self.upto(b"\r\n\r\n").decode("latin-1")
        if not head.startswith("HTTP/1.1 200"):
            rest = b""
            try:
                rest = self.conn.recv(400)
            except OSError:
                pass
            why = (self.buf + rest).decode("latin-1").strip() or head.split("\r\n")[0]
            raise NoFrame(why[:160])

    def more(self):
        if time.time() > self.until:
            raise NoFrame("the camera sent no picture in %d s" % SECONDS)
        piece = self.conn.recv(65536)
        if not piece:
            raise NoFrame("the camera stream ended")
        self.buf += piece

    def upto(self, mark):
        while mark not in self.buf:
            if len(self.buf) > MAX_FRAME:
                raise NoFrame("camera stream is malformed")
            self.more()
        out, self.buf = self.buf.split(mark, 1)
        return out

    def take(self, n):
        if n > MAX_FRAME:
            raise NoFrame("camera frame exceeds the size bound")
        while len(self.buf) < n:
            self.more()
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def close(self):
        try:
            self.conn.close()
        except OSError:
            pass


def jpeg_picture(r):
    head = r.upto(b"\r\n\r\n").decode("latin-1").lower()
    size = [int(line.split(":")[1]) for line in head.split("\r\n") if line.startswith("content-length:")]
    if len(size) != 1:
        raise NoFrame("camera part has no length")
    img = cv2.imdecode(np.frombuffer(r.take(size[0]), dtype=np.uint8), cv2.IMREAD_COLOR)
    if img is None:
        raise NoFrame("camera picture did not decode")
    return img


def video_picture(r):
    data, frames = b"", 0
    while frames < 6 and len(data) < MAX_FRAME:
        size = struct.unpack(">I", r.take(4))[0]
        if size < 5:
            raise NoFrame("camera record is malformed")
        body = r.take(size)
        kind = body[0]
        if kind == 1 or (kind == 2 and frames > 0):   # start at a keyframe
            data += body[5:]
            frames += 1
    with tempfile.NamedTemporaryFile(suffix=".h264", delete=False) as f:
        f.write(data)
    try:
        capture = cv2.VideoCapture(f.name, cv2.CAP_FFMPEG)
        img = None
        while True:
            ok, picture = capture.read()
            if not ok:
                break
            img = picture
        capture.release()
    finally:
        os.unlink(f.name)
    if img is None:
        raise NoFrame("video frames did not decode")
    return img


def picture(port, gate, mode):
    try:
        r = Reader(port, gate)
    except OSError:
        raise NoFrame("the host's camera listener did not accept")
    try:
        return video_picture(r) if mode == "h264" else jpeg_picture(r)
    except OSError:
        raise NoFrame("the camera stream stopped")
    finally:
        r.close()
