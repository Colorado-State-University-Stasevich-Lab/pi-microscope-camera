#!/usr/bin/python3
"""Microscope camera web page for a Raspberry Pi with the HQ camera.

Open http://<pi-name>.local:8000 from any computer on the same network.
Photos are saved in ~/microscope_photos. Needs only python3-picamera2.
"""
import io
import json
import logging
import math
import os
import re
import shutil
import socket
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlsplit

import numpy as np
from PIL import Image

HERE = Path(__file__).resolve().parent
PORT = int(os.environ.get("CAMERA_PORT", "8000"))
PHOTOS = Path(os.environ.get("CAMERA_PHOTOS", Path.home() / "microscope_photos"))
THUMBS = PHOTOS / ".thumbs"
DELETED = ".deleted"         # photos wait here until they are deleted for good
FOLDER_NAME = r"[A-Za-z0-9_-][A-Za-z0-9 _-]{0,39}"
PHOTO_NAME = r"[A-Za-z0-9_-]+\.jpg"
SETTINGS_FILE = Path(os.environ.get("CAMERA_SETTINGS", Path.home() / ".microscope_camera.json"))

LIVE_SIZE = (1024, 768)
LIVE_RAW = (2028, 1520)      # this sensor mode sees the whole field; faster ones crop it
LIVE_FRAME_US = 66666        # 15 frames per second
STALL_SECONDS = 45

DEFAULTS = {
    "auto_exposure": True, "exposure_us": 20000, "gain": 1.0, "ev": 0.0,
    "auto_white": True, "red": 2.5, "blue": 2.0,
    "brightness": 0.0, "contrast": 1.0, "saturation": 1.0, "sharpness": 1.0, "denoise": 1,
    "rotate": False, "zoom": 1, "cx": 0.5, "cy": 0.5,
}
LIMITS = {
    "exposure_us": (100, 1000000), "gain": (1, 16), "ev": (-3, 3), "red": (0.2, 8), "blue": (0.2, 8),
    "brightness": (-1, 1), "contrast": (0, 4), "saturation": (0, 4), "sharpness": (0, 8),
    "denoise": (0, 2), "zoom": (1, 8), "cx": (0, 1), "cy": (0, 1),
}
log = logging.getLogger("camera")


def clean_settings(given):
    """Keep known settings only, with the right type and inside their limits."""
    out = {}
    for key, value in given.items():
        if key not in DEFAULTS:
            continue
        if isinstance(DEFAULTS[key], bool):
            out[key] = bool(value)
            continue
        value = float(value)
        if not math.isfinite(value):
            raise ValueError(f"{key} is not a number")
        low, high = LIMITS[key]
        value = min(high, max(low, value))
        out[key] = int(round(value)) if isinstance(DEFAULTS[key], int) else value
    return out


def view_field(s):
    """The part of the full field that the live view shows: x, y, width, height (0 to 1)."""
    size = 1.0 / s["zoom"]
    x = min(1 - size, max(0, s["cx"] - size / 2))
    y = min(1 - size, max(0, s["cy"] - size / 2))
    return x, y, size, size


def focus_box(s):
    """Where the focus score is measured, as a part of the live view."""
    fx, fy, fw, fh = view_field(s)
    size = 0.25 if s["zoom"] == 1 else 0.5
    x = min(1 - size, max(0, (s["cx"] - fx) / fw - size / 2))
    y = min(1 - size, max(0, (s["cy"] - fy) / fh - size / 2))
    return x, y, size, size


def focus_score(gray):
    """Contrast between nearby pixels, divided by brightness so that light changes matter less."""
    h, w = gray.shape[0] // 2 * 2, gray.shape[1] // 2 * 2
    g = gray[:h, :w].astype(np.float32)
    g = (g[0::2, 0::2] + g[1::2, 0::2] + g[0::2, 1::2] + g[1::2, 1::2]) / 4
    dx, dy = g[:, 2:] - g[:, :-2], g[2:, :] - g[:-2, :]
    return float(1e4 * (np.mean(dx * dx) + np.mean(dy * dy)) / max(float(g.mean()), 4.0) ** 2)


class LatestFrame(io.BufferedIOBase):
    """Holds the newest live frame for every browser that is watching."""

    def __init__(self):
        self.frame, self.number, self.at = None, 0, time.monotonic()
        self.changed = threading.Condition()

    def writable(self):
        return True

    def write(self, data):
        with self.changed:
            self.frame = bytes(data)
            self.number += 1
            self.at = time.monotonic()
            self.changed.notify_all()
        return len(data)


class Camera:
    def __init__(self):
        self.lock = threading.Lock()          # one camera operation at a time
        self.saving = threading.Lock()        # held until a photo is safely on the card
        self.live = LatestFrame()
        self.cam = None
        self.ready = self.busy = False
        self.on = False                       # live view starts off, which saves battery
        self.error = ""
        self.meta = {}
        self.focus, self.focus_seq = 0.0, 0
        self._crop, self._crop_at, self._crop_ready = None, 0.0, threading.Event()
        self.settings = dict(DEFAULTS)
        try:
            self.settings.update(clean_settings(json.loads(SETTINGS_FILE.read_text())))
        except (OSError, ValueError, TypeError, AttributeError):
            pass

    # ---- starting -------------------------------------------------------
    def run(self):
        """Open the camera, trying again until it is there, then watch for a stall."""
        threading.Thread(target=self._focus_loop, daemon=True).start()
        while not self.ready:
            try:
                from picamera2 import Picamera2
                if not Picamera2.global_camera_info():
                    # The camera list is read once per process, so start afresh to look again.
                    self.error = "No camera found. Turn the Pi off and check both ends of the ribbon cable."
                    log.error(self.error)
                    time.sleep(30)
                    os._exit(1)
                with self.lock:
                    self.cam = Picamera2()
                    self.cam.pre_callback = self._on_frame
                self.ready, self.error = True, ""
                log.info("Camera ready, live view off")
            except Exception as err:
                log.exception("Could not start the camera")
                self.error = f"The camera did not start: {err}. Is another camera program open on the Pi?"
                time.sleep(10)
                os._exit(1)               # systemd starts the program again
        while True:
            time.sleep(5)
            if self.on and time.monotonic() - self.live.at > STALL_SECONDS:
                log.error("No frames for %s s, restarting", STALL_SECONDS)
                os._exit(1)

    def _start_live(self):
        config = self.cam.create_video_configuration(
            main={"size": LIVE_SIZE, "format": "YUV420"}, raw={"size": LIVE_RAW}, buffer_count=4,
            controls=self._controls())
        self.cam.configure(config)
        self._crop_to_zoom()
        try:
            from picamera2.encoders import MJPEGEncoder
            encoder = MJPEGEncoder(bitrate=18000000)
            encoder.framerate = 15
        except (ImportError, RuntimeError):
            from picamera2.encoders import JpegEncoder
            encoder = JpegEncoder(q=80)
        from picamera2.outputs import FileOutput
        self.cam.start_recording(encoder, FileOutput(self.live))

    # ---- settings -------------------------------------------------------
    def _controls(self):
        s = self.settings
        c = {"Brightness": s["brightness"], "Contrast": s["contrast"], "Saturation": s["saturation"],
             "Sharpness": s["sharpness"], "NoiseReductionMode": s["denoise"]}
        if s["auto_exposure"]:
            c.update(AeEnable=True, ExposureTime=0, AnalogueGain=0.0, ExposureValue=s["ev"],
                     FrameDurationLimits=(LIVE_FRAME_US, 200000))
        else:
            frame = max(LIVE_FRAME_US, s["exposure_us"] + 1000)
            c.update(AeEnable=False, ExposureTime=s["exposure_us"], AnalogueGain=s["gain"],
                     FrameDurationLimits=(frame, frame))
        if s["auto_white"]:
            c["AwbEnable"] = True
        else:
            c.update(AwbEnable=False, ColourGains=(s["red"], s["blue"]))
        return c

    def _crop_to_zoom(self):
        props = self.cam.camera_properties
        x0, y0, w, h = props.get("ScalerCropMaximum") or (0, 0, 0, 0)
        if not w or not h:
            x0, y0, (w, h) = 0, 0, props["PixelArraySize"]
        width = min(w, h * LIVE_SIZE[0] // LIVE_SIZE[1])
        height = min(h, w * LIVE_SIZE[1] // LIVE_SIZE[0])
        x0, y0 = x0 + (w - width) // 2, y0 + (h - height) // 2
        fx, fy, fw, fh = view_field(self.settings)
        self.cam.set_controls({"ScalerCrop": (x0 + int(fx * width), y0 + int(fy * height),
                                              int(fw * width) // 2 * 2, int(fh * height) // 2 * 2)})

    def change(self, given):
        new = clean_settings(given)
        with self.lock:
            self.settings.update(new)
            if self.ready and self.on:
                self.cam.set_controls(self._controls())
                self._crop_to_zoom()
            tmp = SETTINGS_FILE.with_suffix(".tmp")
            tmp.write_text(json.dumps(self.settings))
            tmp.replace(SETTINGS_FILE)

    def switch_live(self, on):
        """Turn the live view on or off for everyone. Off stops the camera itself."""
        if not self.ready:
            raise RuntimeError("The camera is not running yet")
        with self.lock:
            if on == self.on:
                return
            if on:
                try:
                    self._start_live()
                except Exception as err:
                    log.exception("Could not start the live view")
                    threading.Timer(1, os._exit, (1,)).start()      # systemd starts it afresh
                    raise RuntimeError(f"The live view did not start: {err}. The camera program is "
                                       "restarting, so try again in half a minute.") from err
                self.live.at = time.monotonic()
            else:
                self.cam.stop_recording()
            self.on = on

    # ---- live measurements ----------------------------------------------
    def _on_frame(self, request):
        """Runs for every frame, so it only copies what the focus score needs."""
        if self.busy:
            return
        now = time.monotonic()
        if now - self._crop_at < 0.15:
            return
        self._crop_at = now
        try:
            from picamera2 import MappedArray
            self.meta = request.get_metadata()
            x, y, w, h = focus_box(self.settings)
            W, H = LIVE_SIZE
            with MappedArray(request, "main") as m:
                self._crop = np.array(m.array[int(y * H):int((y + h) * H), int(x * W):int((x + w) * W)])
            self._crop_ready.set()
        except Exception:
            log.exception("Could not read the live frame")

    def _focus_loop(self):
        while True:
            self._crop_ready.wait()
            self._crop_ready.clear()
            self.focus = focus_score(self._crop)
            self.focus_seq += 1

    def live_values(self):
        m = self.meta
        red, blue = m.get("ColourGains", (self.settings["red"], self.settings["blue"]))
        return {"exposure_us": m.get("ExposureTime", self.settings["exposure_us"]),
                "gain": m.get("AnalogueGain", self.settings["gain"]), "red": red, "blue": blue}

    def status(self):
        return {"ready": self.ready, "on": self.on, "busy": self.busy, "error": self.error, "settings": self.settings,
                "live": self.live_values(), "focus": self.focus, "focus_seq": self.focus_seq,
                "field": view_field(self.settings), "box": focus_box(self.settings)}

    # ---- photos ---------------------------------------------------------
    def photo(self, label="", dng=False, folder=""):
        place = folder_path(folder)
        with self.saving:
            place.mkdir(exist_ok=True)
            thumbs_path(folder).mkdir(exist_ok=True)
            return self._photo(label, dng, folder)

    def _photo(self, label, dng, folder):
        """Take one 12 megapixel photo of the whole field, with the exposure of the live view."""
        if not self.ready:
            raise RuntimeError("The camera is not running yet")
        if shutil.disk_usage(PHOTOS).free < 300e6:
            raise RuntimeError("The SD card is almost full. Copy photos off the Pi, delete them, then empty Recently deleted.")
        place = folder_path(folder)
        label = re.sub(r"[^A-Za-z0-9_-]+", "_", str(label)).strip("_")[:40]
        name = time.strftime("%Y-%m-%d_%H%M%S") + (f"_{label}" if label else "")
        if not self.lock.acquire(timeout=30):
            raise RuntimeError("The camera is busy")
        try:
            if not self.on:                   # run briefly so auto exposure can settle
                self._start_live()
                time.sleep(3)
            self.busy = True
            now = self.live_values()
            controls = self._controls()
            exposure = int(now["exposure_us"])
            controls.update(AeEnable=False, ExposureTime=exposure, AnalogueGain=float(now["gain"]),
                            AwbEnable=False, ColourGains=(float(now["red"]), float(now["blue"])),
                            FrameDurationLimits=(100000, max(100000, exposure + 1000)))
            controls.pop("ExposureValue", None)
            self.cam.stop_recording()
            files = []
            try:
                # YUV needs half the memory of RGB, which matters on a Pi Zero 2 W.
                self.cam.configure(self.cam.create_still_configuration(
                    main={"format": "YUV420"}, buffer_count=1, controls=controls))
                shape = dict(self.cam.camera_configuration()["main"])
                self.cam.start()
                for _ in range(6):            # wait until the exposure we asked for has arrived
                    request = self.cam.capture_request()
                    meta = request.get_metadata()
                    if abs(meta.get("ExposureTime", exposure) - exposure) <= max(100, exposure * 0.05):
                        break
                    request.release()
                    request = None
                if request is None:
                    request = self.cam.capture_request()
                    meta = request.get_metadata()
                try:
                    if dng:
                        request.save_dng(str(place / f"{name}.dng"))
                        files.append(f"{name}.dng")
                    data = request.make_buffer("main")
                finally:
                    request.release()
                self.cam.stop()
            finally:
                if self.cam.started:
                    self.cam.stop()
                if self.on:
                    self._start_live()
                    self.live.at = time.monotonic()
                self.busy = False
        except Exception as err:
            log.exception("Photo failed")
            if self.on and not self.cam.started:   # the live view did not come back: start afresh
                threading.Timer(1, os._exit, (1,)).start()
            raise RuntimeError(f"The photo failed: {err}") from err
        finally:
            self.busy = False
            self.lock.release()
        size = save_jpeg(data, shape, place / f"{name}.jpg", thumbs_path(folder) / f"{name}.jpg", self.settings["rotate"])
        files.insert(0, f"{name}.jpg")
        (place / f"{name}.json").write_text(json.dumps({
            "exposure_us": meta.get("ExposureTime"), "analogue_gain": meta.get("AnalogueGain"),
            "digital_gain": meta.get("DigitalGain"), "colour_gains": meta.get("ColourGains"),
            "settings": self.settings}, indent=1))
        return {"name": files[0], "files": files, "folder": folder, "width": size[0], "height": size[1]}


# ---- folders ------------------------------------------------------------
# A folder is a normal folder inside PHOTOS, one level deep. "" is PHOTOS itself.
# Whatever changes files holds camera.saving, so it never meets a half-saved photo.
def folder_path(name):
    if name == "" or name == DELETED or (isinstance(name, str) and re.fullmatch(FOLDER_NAME, name)):
        return PHOTOS / name
    raise ValueError("That is not a folder name")


def thumbs_path(name):
    folder_path(name)
    return THUMBS / name


def photo_names(folder):
    place = folder_path(folder)
    if not place.is_dir():
        return []
    return sorted((p.name for p in place.iterdir() if re.fullmatch(PHOTO_NAME, p.name)), reverse=True)


def list_photos(folder, count):
    names = sorted((p.name for p in PHOTOS.iterdir() if p.is_dir() and re.fullmatch(FOLDER_NAME, p.name)),
                   key=str.lower)
    if folder not in ("", DELETED) and folder not in names:
        folder = ""                           # removed or renamed from another computer
    photos = photo_names(folder)
    return {"folder": folder, "photos": photos[:count], "total": len(photos), "main": len(photo_names("")),
            "deleted": len(photo_names(DELETED)),
            "folders": [{"name": n, "count": len(photo_names(n))} for n in names]}


def new_folder_name(given):
    name = re.sub(r"[^A-Za-z0-9 _-]+", "_", str(given)).strip()[:40].strip()
    if not name:
        raise ValueError("Type a name for the folder")
    if folder_path(name).exists():
        raise ValueError(f"There is already a folder called {name}")
    return name


def photo_files(folder, name):
    """Everything that belongs to one photo, the photo itself last."""
    if not isinstance(name, str) or not re.fullmatch(PHOTO_NAME, name):
        raise ValueError("That is not a photo name")
    stem, place = name[:-4], folder_path(folder)
    return [thumbs_path(folder) / name, place / f"{stem}.json", place / f"{stem}.dng", place / name]


def move_photos(names, source, target):
    """Move photos with their raw files, settings and small pictures. Never replaces a file."""
    if source == target:
        return 0
    if target not in ("", DELETED) and not folder_path(target).is_dir():
        raise ValueError("That folder is not there any more")
    folder_path(target).mkdir(exist_ok=True)
    thumbs_path(target).mkdir(exist_ok=True)
    moved = 0
    for name in names:
        old = photo_files(source, name)
        if not old[-1].is_file():
            continue                          # already moved from another computer
        new, n = name, 2
        while any(p.exists() for p in photo_files(target, new)):
            new, n = f"{name[:-4]}_{n}.jpg", n + 1
        for a, b in zip(old, photo_files(target, new)):
            if a.is_file():
                a.rename(b)
        moved += 1
    return moved


def delete_photos(names, folder):
    """Photos go to Recently deleted first. Deleting them there is for good."""
    if folder != DELETED:
        return move_photos(names, folder, DELETED)
    gone = 0
    for name in names:
        files = photo_files(folder, name)
        gone += files[-1].is_file()
        for p in files:
            p.unlink(missing_ok=True)
    return gone


def change_folder(name, to):
    """Rename a folder, or remove it when "to" is None. Its photos then go to Recently deleted."""
    if name in ("", DELETED) or not folder_path(name).is_dir():
        raise ValueError("That folder is not there any more")
    if to is None:
        move_photos(photo_names(name), name, DELETED)
        shutil.rmtree(thumbs_path(name), ignore_errors=True)
        try:
            folder_path(name).rmdir()
        except OSError as err:
            raise RuntimeError("The photos were moved to Recently deleted, but the folder stays "
                               "because it holds other files") from err
        return ""
    to = new_folder_name(to)
    folder_path(name).rename(folder_path(to))
    if thumbs_path(name).is_dir():
        shutil.rmtree(thumbs_path(to), ignore_errors=True)
        thumbs_path(name).rename(thumbs_path(to))
    return to


def pisugar(question):
    """Ask the PiSugar battery program one question. None if it is not there."""
    try:
        with socket.create_connection(("127.0.0.1", 8423), timeout=2) as s:
            s.sendall(f"get {question}\n".encode())
            for line in s.makefile():
                if line.startswith(question + ":"):      # other lines are button events
                    return line.split(":", 1)[1].strip()
    except (OSError, ValueError):
        pass
    return None


class PiHealth:
    """Battery, temperature and free space, read every 20 seconds."""

    def __init__(self):
        self.now = {"battery": None, "plugged": False, "temp": None, "free_gb": 0.0}
        self.read()
        threading.Thread(target=self._loop, daemon=True).start()

    def _loop(self):
        while True:
            time.sleep(20)
            try:
                self.read()
            except Exception:
                log.exception("Could not read the battery or temperature")

    def read(self):
        try:
            battery = float(pisugar("battery"))
            battery = battery if math.isfinite(battery) else None
        except (TypeError, ValueError):
            battery = None
        plugged = battery is not None and pisugar("battery_power_plugged") == "true"
        try:
            temp = int(Path("/sys/class/thermal/thermal_zone0/temp").read_text()) / 1000
        except (OSError, ValueError):
            temp = None
        self.now = {"battery": battery, "plugged": plugged, "temp": temp,
                    "free_gb": shutil.disk_usage(PHOTOS).free / 1e9}


def shut_down(camera, restart=False):
    """Turn the Pi off or restart it, after any photo in progress has been written."""
    if not camera.saving.acquire(timeout=60):
        raise RuntimeError("A photo is still being saved. Try again in a moment.")
    try:
        os.sync()
        # The installer allows exactly these two commands without a password.
        action = "reboot" if restart else "poweroff"
        done = subprocess.run(["sudo", "-n", "/usr/bin/systemctl", action],
                              capture_output=True, text=True, timeout=30)
    except subprocess.TimeoutExpired as err:
        raise RuntimeError("The Pi did not answer the shutdown command") from err
    finally:
        camera.saving.release()
    if done.returncode:
        raise RuntimeError(f"The Pi could not shut down: {done.stderr.strip()}")


def save_jpeg(data, shape, path, thumb_path, rotate):
    (w, h), stride = shape["size"], shape["stride"]
    chroma = data[stride * h:]
    Y = data[:stride * h].reshape(h, stride)[:, :w]
    U = chroma[:stride // 2 * (h // 2)].reshape(h // 2, stride // 2)[:, :w // 2]
    V = chroma[stride // 2 * (h // 2):stride * h // 2].reshape(h // 2, stride // 2)[:, :w // 2]
    if rotate:
        Y, U, V = Y[::-1, ::-1], U[::-1, ::-1], V[::-1, ::-1]
    small = np.dstack([Y[::8, ::8], U[::4, ::4], V[::4, ::4]])
    Image.fromarray(small, "YCbCr").save(thumb_path, "JPEG", quality=80)
    try:
        from simplejpeg import encode_jpeg_yuv_planes
        jpeg = encode_jpeg_yuv_planes(*(np.ascontiguousarray(p) for p in (Y, U, V)), 95)
        path.write_bytes(jpeg)
    except ImportError:                       # older system: slower and needs more memory
        full = np.empty((h, w, 3), np.uint8)
        full[..., 0] = Y
        for i, plane in ((1, U), (2, V)):
            for dy in (0, 1):
                for dx in (0, 1):
                    full[dy::2, dx::2, i] = plane
        Image.fromarray(full, "YCbCr").save(path, "JPEG", quality=95)
    return w, h


class Handler(BaseHTTPRequestHandler):
    timeout = 60
    camera = health = None

    def log_message(self, *args):
        pass

    def reply(self, body, kind="application/json", code=200, extra=()):
        if not isinstance(body, bytes):
            body = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for key, value in extra:
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        url = urlsplit(self.path)
        try:
            if url.path == "/":
                self.reply((HERE / "page.html").read_bytes(), "text/html; charset=utf-8")
            elif url.path == "/stream.mjpg":
                self.stream()
            elif url.path == "/api/status":
                self.reply({**self.camera.status(), "pi": self.health.now})
            elif url.path == "/api/photos":
                query = parse_qs(url.query)
                count = query.get("count", ["60"])[0]
                self.reply(list_photos(query.get("folder", [""])[0], int(count) if count.isdecimal() else 60))
            elif url.path.startswith(("/photos/", "/thumbs/")):
                self.file(url)
            else:
                self.reply({"error": "Not found"}, code=404)
        except (ConnectionError, TimeoutError):
            pass

    def file(self, url):
        folder, _, name = unquote(url.path.split("/", 2)[2]).rpartition("/")
        try:
            path = (thumbs_path if url.path.startswith("/thumbs/") else folder_path)(folder) / name
        except ValueError:
            path = None
        if not path or not re.fullmatch(r"[A-Za-z0-9_-]+\.(jpg|dng|json)", name) or not path.is_file():
            self.reply({"error": "Not found"}, code=404)
            return
        kinds = {".jpg": "image/jpeg", ".dng": "image/x-adobe-dng", ".json": "application/json"}
        self.send_response(200)
        self.send_header("Content-Type", kinds[path.suffix])
        self.send_header("Content-Length", str(path.stat().st_size))
        if "download" in url.query:
            self.send_header("Content-Disposition", f'attachment; filename="{name}"')
        self.end_headers()
        with path.open("rb") as f:
            shutil.copyfileobj(f, self.wfile)

    def stream(self):
        self.send_response(200)
        self.send_header("Cache-Control", "no-cache, private")
        self.send_header("Content-Type", "multipart/x-mixed-replace; boundary=FRAME")
        self.end_headers()
        live, seen = self.camera.live, -1
        while True:
            with live.changed:
                live.changed.wait_for(lambda: live.number != seen and live.frame, timeout=STALL_SECONDS)
                frame, seen = live.frame, live.number
            if not frame:
                return
            self.wfile.write(b"--FRAME\r\nContent-Type: image/jpeg\r\nContent-Length: %d\r\n\r\n" % len(frame))
            self.wfile.write(frame)
            self.wfile.write(b"\r\n")

    @staticmethod
    def names(body):
        names = body.get("photos")
        if not isinstance(names, list):
            raise ValueError("Send a list of photos")
        return names

    def do_POST(self):
        try:
            # A web page from elsewhere cannot send this type without permission.
            if self.headers.get("Content-Type") != "application/json":
                return self.reply({"error": "Send JSON"}, code=415)
            length = int(self.headers.get("Content-Length", 0))
            if not 0 <= length <= 50000:
                return self.reply({"error": "Too long"}, code=413)
            body = json.loads(self.rfile.read(length) or b"{}")
            if not isinstance(body, dict):
                raise ValueError("Send a JSON object")
            if self.path == "/api/settings":
                self.camera.change(body)
                self.reply({"ok": True})
            elif self.path == "/api/live":
                self.camera.switch_live(bool(body.get("on")))
                self.reply({"ok": True})
            elif self.path == "/api/shutdown":
                if body.get("confirm") is not True:
                    raise ValueError('Send {"confirm": true} to shut down')
                shut_down(self.camera, body.get("restart") is True)
                self.reply({"ok": True})
            elif self.path == "/api/defaults":
                self.camera.change(DEFAULTS)
                self.reply({"ok": True})
            elif self.path == "/api/photo":
                self.reply(self.camera.photo(body.get("label", ""), bool(body.get("dng")),
                                             body.get("folder", "")))
            elif self.path == "/api/photos/move":
                with self.camera.saving:
                    self.reply({"count": move_photos(self.names(body), body.get("folder", ""), body.get("to", ""))})
            elif self.path == "/api/photos/delete":
                with self.camera.saving:
                    self.reply({"count": delete_photos(self.names(body), body.get("folder", ""))})
            elif self.path == "/api/folders/new":
                with self.camera.saving:
                    name = new_folder_name(body.get("name", ""))
                    folder_path(name).mkdir()
                    self.reply({"folder": name})
            elif self.path == "/api/folders/rename":
                with self.camera.saving:
                    self.reply({"folder": change_folder(body.get("folder", ""), str(body.get("name", "")))})
            elif self.path == "/api/folders/delete":
                with self.camera.saving:
                    self.reply({"folder": change_folder(body.get("folder", ""), None)})
            else:
                self.reply({"error": "Not found"}, code=404)
        except (ConnectionError, TimeoutError):
            pass
        except (ValueError, TypeError) as err:
            self.reply({"error": str(err)}, code=400)
        except (RuntimeError, OSError) as err:
            self.reply({"error": str(err)}, code=500)


class Server(ThreadingHTTPServer):
    daemon_threads = True
    address_family = socket.AF_INET6          # also answers IPv4 (see server_bind)

    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()


class Server4(ThreadingHTTPServer):
    daemon_threads = True


def main():
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    THUMBS.mkdir(parents=True, exist_ok=True)
    Handler.camera = Camera()
    Handler.health = PiHealth()
    threading.Thread(target=Handler.camera.run, daemon=True).start()
    try:
        server = Server(("::", PORT), Handler)
    except OSError:                           # IPv6 is turned off
        server = Server4(("0.0.0.0", PORT), Handler)
    log.info("Camera page on port %s", PORT)
    server.serve_forever()


if __name__ == "__main__":
    main()
