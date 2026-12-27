#!/bin/bash
# Microscope camera installer for a Raspberry Pi. Run it as your normal user:
#   bash install_microscope_camera.sh
# Running it again updates the program. Photos and settings are kept.
set -euo pipefail
if [ "$(id -u)" = 0 ]; then echo "Run this without sudo: bash $0"; exit 1; fi
APP="$HOME/microscope-camera"
mkdir -p "$APP" "$HOME/microscope_photos"

echo "1/4 Checking the camera library"
if ! /usr/bin/python3 -c 'import picamera2' 2>/dev/null; then
  echo "    Installing it. This can take several minutes."
  sudo apt-get update
  sudo apt-get install -y python3-picamera2 --no-install-recommends
fi

echo "2/4 Copying the program to $APP"
cat > "$APP/camera_server.py" <<'END_OF_SERVER_FILE'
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
END_OF_SERVER_FILE
cat > "$APP/page.html" <<'END_OF_PAGE_FILE'
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Microscope camera</title>
<style>
:root{--bg:#f4f6ee;--card:#fff;--line:#d6dccc;--text:#17241b;--dim:#56655a;--green:#1E4D2B;--neon:#CFFC00;--go:#82C503;--warn:#D9782D;--bad:#E56A54}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--text);font:15px/1.4 system-ui,"Segoe UI",sans-serif}
header{background:var(--green);color:#fff;padding:10px 18px;display:flex;justify-content:space-between;align-items:center;border-bottom:4px solid var(--neon)}
header b{font-size:18px}header button{white-space:nowrap;margin-left:14px;padding:5px 12px}
dialog{border:0;border-radius:10px;padding:8px 22px 20px;max-width:380px;color:var(--text)}dialog::backdrop{background:#0e1811aa}
#yes{background:#b23a24;border-color:#b23a24;color:#fff;font-weight:600}
header span{color:var(--neon);font-size:14px}
body{height:100dvh;display:flex;flex-direction:column}
main{flex:1;min-height:0;display:grid;grid-template-columns:minmax(0,1fr) 350px;gap:14px;padding:12px 14px}
main.wide{grid-template-columns:minmax(0,1fr)}main.wide aside{display:none}
#left{container-type:inline-size;min-width:0;min-height:0;display:flex;flex-direction:column;background:var(--bg)}
#left:fullscreen{padding:10px}
#stage{flex:0 1 75cqw;min-height:0;container-type:size;display:flex;align-items:flex-start;justify-content:center}
#view{position:relative;background:#000;border-radius:8px;overflow:hidden;aspect-ratio:4/3;width:min(100cqw,133.33cqh);cursor:crosshair}
#chip{position:absolute;left:10px;top:10px;background:#0e1811cc;color:var(--neon);padding:3px 10px;border-radius:6px;font-weight:600;font-variant-numeric:tabular-nums;pointer-events:none}
#chip:empty{display:none}
#view img{width:100%;height:100%;display:block}
#view img.rot{transform:rotate(180deg)}
#box{position:absolute;border:2px solid var(--neon);border-radius:3px;pointer-events:none;box-shadow:0 0 0 1px #0008}
#msg{position:absolute;inset:0;display:none;flex-direction:column;gap:16px;align-items:center;justify-content:center;text-align:center;padding:30px;background:#0e1811dd;color:#fff;font-size:18px}
.bar{display:flex;flex-wrap:wrap;gap:8px;align-items:center;padding-top:12px;justify-content:center}
aside{min-height:0;overflow-y:auto;scrollbar-gutter:stable;padding-right:4px;display:flex;flex-direction:column;gap:8px}
.sec{background:var(--card);border:1px solid var(--line);border-radius:8px;flex:none}
summary{display:flex;align-items:center;gap:9px;padding:10px 14px;cursor:pointer;list-style:none;border-radius:8px}
summary::-webkit-details-marker{display:none}summary:hover{background:#eef3df}
summary::before{content:"";width:8px;height:8px;border:solid var(--green);border-width:0 2.5px 2.5px 0;transform:rotate(-45deg);flex:none}
details[open]>summary::before{transform:rotate(45deg)}
summary h2{flex:none}summary .dim{margin-left:auto;text-align:right;font-variant-numeric:tabular-nums}
.in{padding:0 14px 13px}
h3{font-size:14px;margin:16px 0 0;padding-top:12px;border-top:1px solid var(--line)}dl{margin:0;font-size:14px}dt{font-weight:600;margin-top:8px}dd{margin:0;color:var(--dim)}
h2{font-size:15px;margin:0;font-weight:600}
button,select,input[type=text]{font:inherit;color:var(--text);background:#fff;border:1px solid #b9c3b0;border-radius:6px;padding:7px 12px}
button{cursor:pointer}button:hover{background:#eef3df}button:disabled{opacity:.5;cursor:default}
button.on{background:var(--green);border-color:var(--green);color:var(--neon);font-weight:600}
button.main{background:var(--neon);border-color:var(--go);color:var(--green);font-weight:600}
:focus-visible{outline:2px solid var(--warn);outline-offset:2px}
.row{display:flex;justify-content:space-between;align-items:center;gap:8px;margin-top:8px}
.row output{color:var(--dim);font-variant-numeric:tabular-nums}
input[type=range]{width:100%;accent-color:var(--green);margin:4px 0 0}
input[type=range]:disabled{opacity:.4}
.pct{font-size:44px;font-weight:650;line-height:1;font-variant-numeric:tabular-nums}
.dim{color:var(--dim);font-size:13px}
#meter{height:18px;background:#e4e9d9;border-radius:8px;overflow:hidden;margin:10px 0}
#fill{height:100%;width:0;background:var(--go)}
canvas{width:100%;height:80px;display:block;background:#0e1811;border-radius:6px}
#photos{display:grid;grid-template-columns:repeat(3,1fr);gap:8px;margin-top:10px}
#photos a{display:block;color:var(--dim);font-size:11px;text-decoration:none;overflow-wrap:anywhere}
.ph{position:relative;min-width:0}.ph input{position:absolute;left:5px;top:5px;width:20px;height:20px;margin:0;accent-color:var(--green)}.ph:has(:checked) img{outline:3px solid var(--go)}
#folder,#moveto{flex:1;min-width:0;text-overflow:ellipsis}#s-photo button,#s-photo select{padding:6px 9px;font-size:14px;white-space:nowrap}.acts{display:flex;flex-wrap:wrap;gap:6px;margin-top:8px;align-items:center}[hidden]{display:none!important}
#dlgok.bad{background:#b23a24;border-color:#b23a24;color:#fff}
#photos img{width:100%;aspect-ratio:4/3;object-fit:cover;border-radius:4px;display:block;background:#000}
label.chk{display:flex;gap:8px;align-items:center;margin-top:9px;font-size:14px}
input[type=text]{width:100%}
#note{min-height:19px;margin-top:6px;text-align:center;font-size:13px;color:var(--dim)}
@media(max-width:1000px){main{grid-template-columns:minmax(0,1fr) 290px}}
@media(max-width:900px) and (orientation:portrait){body{height:auto;display:block}main,main.wide{display:block;padding:0 8px 20px}header{padding:8px 10px}header b{font-size:15px;white-space:nowrap}#top{display:none}header button{margin-left:7px;padding:5px 9px;font-size:14px}
#left{position:sticky;top:0;z-index:2;padding:8px 0;border-bottom:1px solid var(--line);margin-bottom:8px}#stage{container-type:normal;display:block}#view{width:100%}.bar{padding-top:8px;gap:6px}.bar button{padding:6px 9px;font-size:14px}aside{overflow:visible;padding:0}#side{display:none}}
</style></head><body><header><b>Microscope camera</b><div><span id="top"></span><button id="batt1" title="Open the battery page">Battery</button><button id="off">Shut down</button></div></header>
<dialog id="ask"><p><b>Turn the Pi off?</b></p><p>The camera page stops for everyone. After a shutdown, someone has to turn the Pi on again at the microscope. A restart takes about a minute.</p><div class="row"><button id="no" autofocus>Cancel</button><span><button id="again">Restart</button> <button id="yes">Shut down</button></span></div></dialog><dialog id="dlg"><form method="dialog"><p><b id="dlgt"></b></p><p id="dlgp"></p><input type="text" id="dlgi" maxlength="40" aria-labelledby="dlgt"><div class="row"><button type="button" id="dlgno">Cancel</button><button id="dlgok" class="main" value="ok"></button></div></form></dialog><main>
<div id="left">
 <div id="stage"><div id="view"><img id="live" alt="Live camera view"><div id="box"></div><div id="chip"></div><div id="msg"><span id="msgt"></span><button class="main" id="golive">Start live view</button></div></div></div>
 <div class="bar">
  <button class="main" id="snap">Take photo</button>
  <button id="onoff">Turn live off</button>
  <span class="dim">Zoom</span><span id="zooms"></span>
  <button id="full">Full screen</button><button id="side">Hide settings</button>
 </div>
 <div id="note" role="status">Click the image to choose where to focus.</div>
</div>
<aside>
 <details class="sec" id="s-focus"><summary><h2>Focus</h2><span class="dim" id="v-focus"></span></summary><div class="in">
  <div style="display:flex;justify-content:space-between;align-items:end"><div><span class="pct" id="pct">–</span> <span class="dim">of best</span></div>
  <button id="reset" style="white-space:nowrap">Reset best</button></div>
  <div id="meter"><div id="fill"></div></div><canvas id="trace"></canvas>
  <div class="row dim"><span id="score"></span><span id="best"></span></div>
 </div></details>
 <details class="sec" id="s-photo"><summary><h2>Photos</h2><span class="dim" id="v-photo"></span></summary><div class="in">
  <input type="text" id="label" maxlength="40" placeholder="Name (optional), for example plate1_A2" aria-label="Photo name">
  <label class="chk"><input type="checkbox" id="dng">Also save the raw file (DNG)</label>
  <label class="chk"><input type="checkbox" id="dl">Also download to this computer</label>
  <h3><label for="folder">Folder</label></h3>
  <div class="row"><select id="folder"></select><button id="newf">New folder</button></div>
  <div class="dim" id="where" style="margin-top:6px"></div>
  <div class="acts"><button id="select">Select photos</button><button id="renf">Rename folder</button><button id="delf">Delete folder</button></div>
  <div id="picked" hidden><div class="acts"><span class="dim" id="npick" role="status"></span><button id="all">Select all</button><button id="delp">Delete</button></div>
  <div class="row"><select id="moveto" aria-label="Move the selected photos to"></select><button id="move">Move</button></div></div>
  <div id="photos"></div><button id="more" style="margin-top:10px">Show more</button>
 </div></details>
 <details class="sec" id="s-exposure"><summary><h2>Exposure</h2><span class="dim" id="v-exposure"></span></summary><div class="in"><span id="aeb"></span>
  <div class="row"><label for="exp">Time</label><output id="expo"></output></div><input type="range" id="exp" min="0" max="1000">
  <div class="row"><label for="gain">Gain</label><output id="gaino"></output></div><input type="range" id="gain" min="1" max="16" step="0.1">
  <div class="row"><label for="ev">Auto target (EV)</label><output id="evo"></output></div><input type="range" id="ev" min="-3" max="3" step="0.1">
 </div></details>
 <details class="sec" id="s-white"><summary><h2>White balance</h2><span class="dim" id="v-white"></span></summary><div class="in"><span id="awbb"></span>
  <div class="row"><label for="red">Red</label><output id="redo"></output></div><input type="range" id="red" min="0.2" max="8" step="0.02">
  <div class="row"><label for="blue">Blue</label><output id="blueo"></output></div><input type="range" id="blue" min="0.2" max="8" step="0.02">
 </div></details>
 <details class="sec" id="s-image"><summary><h2>Image look</h2><span class="dim" id="v-image"></span></summary><div class="in">
  <div class="row"><button id="rotate">Rotate 180°</button><button id="gray">Black and white</button></div>
  <div class="row"><label for="brightness">Brightness</label><output id="brightnesso"></output></div><input type="range" id="brightness" min="-1" max="1" step="0.02">
  <div class="row"><label for="contrast">Contrast</label><output id="contrasto"></output></div><input type="range" id="contrast" min="0" max="4" step="0.05">
  <div class="row"><label for="saturation">Color</label><output id="saturationo"></output></div><input type="range" id="saturation" min="0" max="4" step="0.05">
  <div class="row"><label for="sharpness">Sharpening</label><output id="sharpnesso"></output></div><input type="range" id="sharpness" min="0" max="8" step="0.1">
  <div class="row"><label for="denoise">Noise reduction</label><select id="denoise"><option value="0">Off</option><option value="1">Fast</option><option value="2">High quality</option></select></div>
  <div class="row"><button id="defaults">Reset all settings</button></div>
 </div></details>
<details class="sec" id="s-pi"><summary><h2>Pi and battery</h2><span class="dim" id="v-pi"></span></summary><div class="in">
  <div class="row"><span>Battery</span><output id="batt"></output></div>
  <div class="row"><span>Pi temperature</span><output id="temp"></output></div>
  <div class="row"><span>Space for photos</span><output id="free"></output></div>
  <div class="row"><button id="battlink">Open battery page</button><button id="off2">Shut down or restart</button></div>
  <h3>Battery button on the Pi</h3>
  <dl><dt>Turn on</dt><dd>Tap once, then press and hold until the lights count from 1 to 4. This page is back in about a minute.</dd>
  <dt>Shut down safely</dt><dd>Double tap, or use the Shut down button here. Wait until the Pi's green light stops blinking.</dd>
  <dt>Cut the power</dt><dd>Press and hold. Do this only after the green light has stopped, because it can damage the photos and the SD card while the Pi is running.</dd></dl>
 </div></details>
</aside></main>
<script>
const $=id=>document.getElementById(id);let S=null,best=0,hist=[],lastSeq=-1,wasUp=false,held=null,busy=false,down=false,again=false,timer={};
async function api(path,body){const r=await fetch(path,body===undefined?{cache:'no-store'}:{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)});
 const j=await r.json();if(!r.ok)throw Error(j.error||r.status);return j}
function note(t,bad){$('note').textContent=t;$('note').style.color=bad?'#b23a24':''}
function resetBest(){best=0;hist=[]}
async function set(o,keep){Object.assign(S.settings,o);if(!keep)resetBest();try{await api('/api/settings',o)}catch(e){note(e.message,1)}paint()}
function seg(host,items,cur,cb){host.textContent='';for(const[l,v]of items){const b=document.createElement('button');b.textContent=l;b.className=v===cur?'on':'';b.style.marginRight='6px';b.onclick=()=>cb(v);host.append(b)}}
const e2s=us=>Math.log(us/100)/Math.log(10000)*1000,s2e=s=>Math.round(100*Math.pow(10000,s/1000));
const ms=us=>us<1000?us+' µs':us<1e5?(us/1000).toFixed(1)+' ms':(us/1e6).toFixed(2)+' s';
function slide(id,val,txt,off){const e=$(id);e.disabled=!!off;if(held!==id)e.value=val;$(id+'o').textContent=txt}
let segKey='';
function paint(){if(!S)return;const s=S.settings,m=S.live;
 const k=[s.zoom,s.auto_exposure,s.auto_white].join();
 if(k!==segKey){segKey=k;
  seg($('zooms'),[['1×',1],['2×',2],['4×',4],['8×',8]],s.zoom,v=>set({zoom:v}));
  seg($('aeb'),[['Auto',true],['Manual',false]],s.auto_exposure,v=>set(v?{auto_exposure:true}:{auto_exposure:false,exposure_us:Math.round(S.live.exposure_us),gain:Math.max(1,Math.min(16,S.live.gain))}));
  seg($('awbb'),[['Auto',true],['Locked',false]],s.auto_white,v=>set(v?{auto_white:true}:{auto_white:false,red:S.live.red,blue:S.live.blue}));}
 const ex=s.auto_exposure?m.exposure_us:s.exposure_us,g=s.auto_exposure?m.gain:s.gain,r=s.auto_white?m.red:s.red,b=s.auto_white?m.blue:s.blue;
 slide('exp',e2s(ex||100),ms(Math.round(ex)),s.auto_exposure);slide('gain',g,(+g).toFixed(1)+'×',s.auto_exposure);
 slide('ev',s.ev,(+s.ev).toFixed(1),!s.auto_exposure);slide('red',r,(+r).toFixed(2),s.auto_white);slide('blue',b,(+b).toFixed(2),s.auto_white);
 for(const i of['brightness','contrast','saturation','sharpness'])slide(i,s[i],(+s[i]).toFixed(2));
 if(held!=='denoise')$('denoise').value=s.denoise;
 $('gray').className=s.saturation===0?'on':'';$('rotate').className=s.rotate?'on':'';$('live').className=s.rotate?'rot':'';
 const tx=(i,t)=>{if($(i).textContent!==t)$(i).textContent=t};
 tx('v-exposure',(s.auto_exposure?'Auto, ':'')+ms(Math.round(ex))+', '+(+g).toFixed(1)+'×');tx('v-white',s.auto_white?'Auto':'Locked');
 tx('v-image',['brightness','contrast','saturation','sharpness'].every((i,n)=>s[i]===(n?1:0))&&s.denoise===1&&!s.rotate?'Standard':'Adjusted');
 const p=S.pi,bt=p.battery===null?'Not found':Math.round(p.battery)+'%'+(p.plugged?', charging cable in':'');
 tx('batt',bt);tx('batt1',p.battery===null?'Battery':'Battery '+Math.round(p.battery)+'%');tx('temp',p.temp===null?'Unknown':Math.round(p.temp)+' °C');
 tx('free',p.free_gb.toFixed(1)+' GB');tx('v-photo',p.free_gb.toFixed(1)+' GB free');tx('v-pi',p.battery===null?'':Math.round(p.battery)+'%');
 let[x,y,w,h]=S.box;if(s.rotate){x=1-x-w;y=1-y-h}Object.assign($('box').style,{left:x*100+'%',top:y*100+'%',width:w*100+'%',height:h*100+'%'})}
function focus(){if(S.focus_seq===lastSeq)return;lastSeq=S.focus_seq;const f=S.focus;if(!(f>0))return;best=Math.max(best,f);hist.push(f);if(hist.length>150)hist.shift();
 const p=Math.round(100*f/best);$('pct').textContent=p+'%';$('chip').textContent='Focus '+p+'%';$('v-focus').textContent=p+'%';$('fill').style.width=p+'%';$('fill').style.background=p>=95?'var(--go)':p>=70?'var(--warn)':'var(--bad)';
 $('score').textContent='Score '+f.toFixed(1);$('best').textContent='Best '+best.toFixed(1);
 const c=$('trace'),d=devicePixelRatio||1;c.width=c.clientWidth*d;c.height=80*d;const g=c.getContext('2d'),W=c.width,H=c.height,Y=v=>H-6*d-(H-14*d)*v/best;
 g.setLineDash([4*d,4*d]);g.strokeStyle='#C8C372';g.lineWidth=d;g.beginPath();g.moveTo(0,Y(best));g.lineTo(W,Y(best));g.stroke();g.setLineDash([]);
 g.strokeStyle='#CFFC00';g.lineWidth=2*d;g.beginPath();hist.forEach((v,i)=>g.lineTo(i/149*W,Y(v)));g.stroke()}
async function poll(){try{const n=await api('/api/status');if(down&&Date.now()-down<60000)throw 0;down=false;if(held&&S)n.settings=S.settings;
  S=n;
  const up=S.ready&&S.on;if(up&&!wasUp){$('live').src='/stream.mjpg?'+Date.now();resetBest()}if(!up&&wasUp){$('live').removeAttribute('src');$('pct').textContent='–';$('chip').textContent=$('v-focus').textContent='';$('fill').style.width=0}wasUp=up;$('onoff').textContent=S.on?'Turn live off':'Turn live on';$('onoff').className=S.on?'':'on';$('onoff').disabled=!S.ready;
  $('top').textContent=up?'Live':S.ready?'Live off':'Not ready';$('msg').style.display=up?'none':'flex';$('golive').hidden=!S.ready;$('msgt').textContent=S.ready?'Live view is off':S.error||'Starting the camera…';paint();if(up&&!S.busy)focus()}
 catch(e){wasUp=false;$('golive').hidden=true;$('top').textContent=down?again?'Restarting':'Shutting down':'Disconnected';$('msg').style.display='flex';$('msgt').textContent=down?again?'The Pi is restarting. This page comes back by itself in about a minute.':'The Pi is shutting down. Wait until its green light has stopped blinking (about 30 seconds), then press and hold the battery button to cut the power. To turn it on again, tap once, then press and hold until the lights count from 1 to 4.':'No connection to the Pi. Trying again…'}
 setTimeout(poll,200)}
function bind(id,make){const e=$(id);e.oninput=()=>{held=id;const o=make(+e.value);Object.assign(S.settings,o);paint();clearTimeout(timer[id]);timer[id]=setTimeout(()=>set(o),80)};
 e.onchange=()=>{setTimeout(()=>{if(held===id)held=null},400)}}
bind('exp',v=>({exposure_us:s2e(v)}));for(const i of['gain','ev','red','blue','brightness','contrast','saturation','sharpness','denoise'])bind(i,v=>({[i]:v}));
$('golive').onclick=$('onoff').onclick=async()=>{$('onoff').disabled=$('golive').disabled=true;note('');try{await api('/api/live',{on:!S.on})}catch(e){note(e.message,1)}$('golive').disabled=false};
$('off').onclick=()=>$('ask').showModal();$('no').onclick=()=>$('ask').close();
const power=async r=>{again=r;$('ask').close();$('off').disabled=true;try{await api('/api/shutdown',{confirm:true,restart:r});down=Date.now()}catch(e){if(e instanceof TypeError)down=Date.now();else note(e.message,1)}$('off').disabled=false};
$('yes').onclick=()=>power(false);$('again').onclick=()=>power(true);$('off2').onclick=$('off').onclick;
$('batt1').onclick=$('battlink').onclick=()=>window.open('http://'+location.hostname+':8421','_blank','noopener');
$('side').onclick=()=>{const w=document.querySelector('main').classList.toggle('wide');$('side').textContent=w?'Show settings':'Hide settings'};
if(!document.fullscreenEnabled)$('full').hidden=true;$('full').onclick=()=>document.fullscreenElement?document.exitFullscreen():$('left').requestFullscreen();
document.onfullscreenchange=()=>{$('full').textContent=document.fullscreenElement?'Exit full screen':'Full screen'};
{let o={focus:1,photo:1};try{o=JSON.parse(localStorage.sections)||o}catch(e){}
 for(const d of document.querySelectorAll('.sec')){const k=d.id.slice(2);d.open=!!o[k];d.ontoggle=()=>{o[k]=d.open?1:0;try{localStorage.sections=JSON.stringify(o)}catch(e){}}}}
$('reset').onclick=resetBest;$('rotate').onclick=()=>set({rotate:!S.settings.rotate},1);$('gray').onclick=()=>set({saturation:S.settings.saturation===0?1:0});
$('defaults').onclick=async()=>{await api('/api/defaults',{});resetBest()};
$('view').onclick=e=>{if(!S||!S.ready||!S.on)return;const r=$('view').getBoundingClientRect();let x=(e.clientX-r.left)/r.width,y=(e.clientY-r.top)/r.height;if(S.settings.rotate){x=1-x;y=1-y}
 const[vx,vy,vw,vh]=S.field;set({cx:vx+x*vw,cy:vy+y*vh})};
$('live').onerror=()=>{wasUp=false};
$('snap').onclick=async()=>{if(busy)return;busy=true;$('snap').disabled=true;note('Taking the photo. The live view pauses for a few seconds…');
 try{const p=await api('/api/photo',{label:$('label').value,dng:$('dng').checked,folder:dir===DEL?'':dir});note('Saved '+(p.folder?p.folder+'/':'')+p.name+' ('+p.width+' × '+p.height+')');
  if($('dl').checked)for(const n of p.files){const a=document.createElement('a');a.href=url('photos',p.folder,n)+'?download=1';a.download=n;document.body.append(a);a.click();a.remove();await new Promise(r=>setTimeout(r,600))}
  if(dir===DEL)dir='';photos()}catch(e){note(e.message,1)}
 busy=false;$('snap').disabled=false};
// Photos and folders. '' is the main folder, DEL is "Recently deleted".
const DEL='.deleted',MAIN='Main folder',url=(kind,f,n)=>'/'+kind+'/'+(f?encodeURIComponent(f)+'/':'')+encodeURIComponent(n),many=n=>n+(n===1?' photo':' photos');
let dir='',L=null,count=60,picking=false,picks=new Set(),asked=0;try{dir=localStorage.folder||''}catch(e){}
function options(e,list,cur){e.textContent='';for(const[v,t]of list){const o=document.createElement('option');o.value=v;o.textContent=t;e.append(o)}e.value=cur}
async function photos(){const me=++asked;try{const l=await api('/api/photos?count='+count+'&folder='+encodeURIComponent(dir));if(me!==asked)return;
 L=l;dir=l.folder;try{localStorage.folder=dir===DEL?'':dir}catch(e){}
 picks=new Set(l.photos.filter(n=>picks.has(n)));
 options($('folder'),[['',MAIN+' ('+l.main+')'],...l.folders.map(f=>[f.name,f.name+' ('+f.count+')']),[DEL,'Recently deleted ('+l.deleted+')']],dir);
 options($('moveto'),[['','Move to…'],...(dir?[['/',MAIN]]:[]),...l.folders.filter(f=>f.name!==dir).map(f=>[f.name,f.name])],'');
 $('where').textContent=dir===DEL?'These still take up space. Move them to a folder to get them back, or delete them for good.':'New photos are saved in this folder.';
 $('renf').hidden=$('delf').hidden=!dir||dir===DEL;$('more').hidden=l.total<=l.photos.length;$('select').hidden=!l.total;if(!l.total)picking=false;
 $('photos').textContent='';for(const n of l.photos){const d=document.createElement('div'),a=document.createElement('a'),i=document.createElement('img'),c=document.createElement('input');
  d.className='ph';a.href=url('photos',dir,n);a.target='_blank';i.loading='lazy';i.alt='';i.src=url('thumbs',dir,n);a.append(i,n);
  c.type='checkbox';c.checked=picks.has(n);c.setAttribute('aria-label','Select '+n);c.onchange=()=>{c.checked?picks.add(n):picks.delete(n);pick()};
  a.onclick=e=>{if(picking){e.preventDefault();c.click()}};d.append(a,c);$('photos').append(d)}
 pick()}catch(e){note(e.message,1)}}
function pick(){$('picked').hidden=!picking;$('select').textContent=picking?'Done':'Select photos';$('select').className=picking?'on':'';
 for(const c of $('photos').querySelectorAll('input'))c.hidden=!picking;
 $('npick').textContent=picks.size+' selected';$('all').textContent=L&&picks.size===L.photos.length?'Select none':'Select all';
 $('delp').textContent=dir===DEL?'Delete for good':'Delete';$('delp').disabled=!picks.size;$('move').disabled=!picks.size||!$('moveto').value}
function dialog(title,text,ok,value,bad){return new Promise(done=>{$('dlgt').textContent=title;$('dlgp').textContent=text;$('dlgp').hidden=!text;$('dlgok').textContent=ok;$('dlgok').className=bad?'bad':'main';
 const i=$('dlgi');i.hidden=value===undefined;i.value=value||'';$('dlg').returnValue='';$('dlg').onclose=()=>done($('dlg').returnValue==='ok'?i.hidden||i.value:null);$('dlg').showModal();(i.hidden?$('dlgno'):i).focus()})}
$('dlgno').onclick=()=>$('dlg').close();
async function change(work){try{await work()}catch(e){note(e.message,1)}await photos()}
async function each(path,extra){const all=[...picks];let n=0;for(let i=0;i<all.length;i+=100)n+=(await api(path,{folder:dir,photos:all.slice(i,i+100),...extra})).count;picks.clear();return n}
$('folder').onchange=()=>{dir=$('folder').value;count=60;picks.clear();picking=false;photos()};
$('more').onclick=()=>{count+=60;photos()};
$('select').onclick=()=>{picking=!picking;picks.clear();for(const c of $('photos').querySelectorAll('input'))c.checked=false;pick()};
$('all').onclick=()=>{picks=new Set(picks.size===L.photos.length?[]:L.photos);for(const c of $('photos').querySelectorAll('input'))c.checked=picks.size>0;pick()};
$('moveto').onchange=pick;
$('move').onclick=()=>change(async()=>{const v=$('moveto').value,to=v==='/'?'':v;note('Moved '+many(await each('/api/photos/move',{to}))+' to '+(to||MAIN))});
$('delp').onclick=async()=>{const good=dir===DEL,n=picks.size;if(good&&!await dialog('Delete '+many(n)+' for good?','This cannot be undone.','Delete for good',undefined,1))return;
 change(async()=>{const k=await each('/api/photos/delete');note(good?'Deleted '+many(k)+' for good':'Moved '+many(k)+' to Recently deleted')})};
$('newf').onclick=async()=>{const name=await dialog('New folder','New photos will be saved in it.','Create','');if(name===null)return;change(async()=>{dir=(await api('/api/folders/new',{name})).folder;count=60;picks.clear();picking=false;note('Photos are now saved in '+dir)})};
$('renf').onclick=async()=>{const name=await dialog('Rename folder','','Rename',dir);if(name===null||name===dir)return;change(async()=>{dir=(await api('/api/folders/rename',{folder:dir,name})).folder})};
$('delf').onclick=async()=>{const old=dir;if(!await dialog('Delete the folder '+old+'?',L.total?'Its '+many(L.total)+' will move to Recently deleted.':'It is empty.','Delete folder',undefined,1))return;change(async()=>{await api('/api/folders/delete',{folder:old});dir='';picks.clear();picking=false;note('Deleted the folder '+old)})};
poll();photos();
</script></body></html>
END_OF_PAGE_FILE

echo "3/4 Setting it to start when the Pi starts"
sudo tee /etc/systemd/system/microscope-camera.service >/dev/null <<UNIT
[Unit]
Description=Microscope camera web page
After=network.target
StartLimitIntervalSec=0

[Service]
User=$(id -un)
WorkingDirectory=$APP
ExecStart=/usr/bin/python3 -u $APP/camera_server.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
# Let the page's "Shut down Pi" and restart buttons run these two commands, and nothing else, without a password.
RULE="$(mktemp)"
echo "$(id -un) ALL=(root) NOPASSWD: /usr/bin/systemctl poweroff, /usr/bin/systemctl reboot" > "$RULE"
sudo visudo -cqf "$RULE"
sudo install -o root -g root -m 0440 "$RULE" /etc/sudoers.d/microscope-camera
rm -f "$RULE"
sudo systemctl daemon-reload
sudo systemctl enable microscope-camera.service
sudo systemctl restart microscope-camera.service

echo "4/4 Waiting for the camera"
ok=""
for _ in $(seq 40); do
  if /usr/bin/python3 - <<'CHECK' 2>/dev/null
import json, sys, urllib.request
s = json.load(urllib.request.urlopen("http://127.0.0.1:8000/api/status", timeout=3))
sys.exit(0 if s["ready"] else 1)
CHECK
  then ok=1; break; fi
  sleep 2
done
IP="$(hostname -I | awk '{print $1}')"
echo
if [ -n "$ok" ]; then
  echo "READY. On any computer on this network open:"
  echo "    http://$(hostname).local:8000"
  [ -n "$IP" ] && echo "or  http://$IP:8000"
else
  echo "The camera has not started. The last messages were:"
  journalctl -u microscope-camera -n 25 --no-pager || true
  exit 1
fi
