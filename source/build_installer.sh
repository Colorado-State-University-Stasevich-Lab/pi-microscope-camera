#!/bin/bash
# Joins camera_server.py and page.html into the one-file installer.
cd "$(dirname "$0")"
{ cat <<'TOP'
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
TOP
cat camera_server.py
echo END_OF_SERVER_FILE
echo "cat > \"\$APP/page.html\" <<'END_OF_PAGE_FILE'"
cat page.html
echo END_OF_PAGE_FILE
cat <<'BOTTOM'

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
BOTTOM
} > ../install_microscope_camera_v7.sh
