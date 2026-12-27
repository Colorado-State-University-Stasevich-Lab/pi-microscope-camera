# Pi microscope camera

A small microscope camera you control from a web page. Any phone or computer on the same Wi-Fi can view, focus and take full-resolution photos. It runs on a battery or a power cable, and starts by itself when you turn it on.

![The camera page with a sponge in view](docs/camera_page.png)

*The camera page. The picture in it is a real photo of a sponge, taken with this microscope.*

![A sponge through the microscope, with a thin brown thread](docs/sponge.jpg)

*A sponge with a thin brown thread on it, to the right of the center. The thread is about 11 to 20 µm wide where it is sharpest. The view is about 5.9 mm wide, with the front of the lens about 55 mm from the sample. The scale bar comes from the ruler photo below.*

![Red ruler markings through the microscope](docs/ruler.jpg)

*Ruler markings at exactly the same magnification as the sponge above. The red lines are 1 mm apart. The camera saves photos at 4056 x 3040 pixels; these copies are smaller.*

It also works on a phone:

![The page on a phone](docs/camera_page_phone.png)

- Live view with zoom, and a focus score that peaks when the image is sharpest
- 12 megapixel photos (JPEG, with an optional raw DNG file), sorted into folders
- Exposure, gain, white balance, contrast, sharpening and noise reduction
- Battery charge, safe shutdown and restart from the page

## Quick install

If you already have a Raspberry Pi with a working HQ Camera, run this on the Pi, as your normal user:

```
sudo apt install -y git
git clone https://github.com/Colorado-State-University-Stasevich-Lab/pi-microscope-camera
bash pi-microscope-camera/install_microscope_camera.sh
```

It ends with `READY` and the address to open, usually `http://raspberrypi.local:8000`. To update later, run `git -C pi-microscope-camera pull`, then run the installer again. Your photos and settings are kept.

## Using it

1. **Turn it on.** Tap the battery button once, then press and hold it until the lights count from 1 to 4. Wait about a minute.
2. **Open the page.** Join the same Wi-Fi as the Pi, open `http://raspberrypi.local:8000` and click **Start live view**. If the name does not open, use the Pi's number address from your router's device list, followed by `:8000`.
3. **Focus.** Light the sample. Set the magnification with the ring on the lens, then focus by moving the lens closer to or farther from the sample. At the highest magnification the gap is about 55 mm. Click the image to place the focus box on your sample. Go past the sharpest point, then come back until **Focus** reads close to 100%. Click **Reset best** when you change the sample or the light.
4. **Take photos.** Click **Take photo**. Photos appear under **Photos**; click one to open it, then save it. They are kept on the Pi in `microscope_photos`.
5. **Organize photos.** Under **Photos**, pick the folder that new photos go to, or make a new one. Click **Select photos** to move or delete several at once. Deleted photos go to **Recently deleted**, where you can move them back or delete them for good. They take up space until you do.
6. **Shut it down.** Click **Shut down** on the page, or double tap the battery button. Wait until the Pi's green light stops blinking, about 30 seconds, then press and hold the battery button to cut the power.

| Battery button | What it does |
|---|---|
| Tap, then hold | Turns it on |
| Double tap | Shuts down safely (set up in step 7 below) |
| Hold | Cuts the power. Use it only after the green light has stopped. |

Charge through the battery board's USB-C port, and leave the Pi's own power port empty. You can use the microscope while it charges.

## Building one

### Parts

- Raspberry Pi Zero 2 W (no header pins needed) and a small heat sink
- microSD card, 16 GB or larger
- Raspberry Pi HQ Camera, C/CS mount version
- Pi Zero camera cable (22-pin to 15-pin), 150 mm long
- [Waveshare 0.12–1.8× microscope lens](https://www.waveshare.com/100x-microscope-lens-for-pi.htm), C mount
- [PiSugar 3](https://docs.pisugar.com/docs/product-wiki/battery/pisugar3/pisugar-3-series) battery board for the Pi Zero (1200 mAh), with its screws. You can also [build it without the battery](#without-the-battery).
- Printed [tray and cover](#tray-and-cover), and six M2.5 x 8 mm screws (ten without the battery)
- USB-C charger and cable
- A stand that moves the lens up and down, and a light

### Steps

1. **Prepare the SD card.** In Raspberry Pi Imager, choose the Pi Zero 2 W and the 32-bit Raspberry Pi OS Bookworm (Debian 12). In its settings, enter the computer name `raspberrypi`, a user name, a password and your Wi-Fi, which must be 2.4 GHz. Turn on SSH. Put the card in the Pi.
2. **Fit the lens.** Keep the C-CS adapter ring on the camera, because this is a C-mount lens. Take off the dust cap and screw the lens in until it stops. Keep the camera facing down while it is open.
3. **Connect the camera.** With no power connected, pull out the black latch on each socket, slide the cable in straight under it with the metal contacts facing the circuit board, and push the latch back. The narrow end goes to the Pi. Do not touch the sensor. [This video](https://www.youtube.com/watch?v=zFAX4pH1BPA) shows how to connect the camera to a Pi Zero.
4. **Add the heat sink and battery.** Stick the heat sink on the black chip with the raspberry logo. Peel the film off the PiSugar's screw holes. Place the PiSugar under the Pi, with its spring pins against the underside of the Pi's 40 holes, and put in the four corner screws, finger-tight and even. The [PiSugar 3 guide](https://docs.pisugar.com/docs/product-wiki/battery/pisugar3/pisugar-3-series) has mounting videos, but its 3D-printed cases have no opening for the camera cable. Use the tray and cover below instead.
5. **Put it in the tray and cover.** Unplug the cable from the camera. Lay the battery in the tray, with the cable going down through the notch at the end and flat under the tray. Turn the camera so its cable socket is at the other end, by the SD card, and plug the cable in. Put four screws through the camera board into the tray's posts. Lower the cover so its guard slides into the notch, and put in two screws from under the tray. See [Tray and cover](#tray-and-cover).
6. **Start it and log in.** Tap the battery button, then press and hold until the lights count from 1 to 4. The first start takes a few minutes. On a computer on the same Wi-Fi, open PowerShell or Terminal and log in with your own user name:

   ```
   ssh YOUR_USER@raspberrypi.local
   ```

   Check that the camera is found. This should list `imx477`:

   ```
   rpicam-hello --list-cameras
   ```

7. **Install the battery software.** Run these on the Pi, and pick PiSugar 3 when it asks. The first line turns on I2C, which the battery needs.

   ```
   sudo raspi-config nonint do_i2c 0
   wget https://cdn.pisugar.com/release/pisugar-power-manager.sh
   bash pisugar-power-manager.sh -c release
   ```

   Then open `http://raspberrypi.local:8421`. Set double tap to the shell command `sudo shutdown now`, and safe shutdown at 10%.

8. **Install the camera page.** Run the two lines under [Quick install](#quick-install) on the Pi.
9. **Test it.** Start live view, focus and take one photo. Then shut down and start again. The camera page should come back by itself.

## Tray and cover

There is one print file for each version. Each holds both parts, lying the way they should print. No supports are needed.

| | With battery | Without battery |
|---|---|---|
| Print file | [`case_with_battery.stl`](case/case_with_battery.stl) | [`case_without_battery.stl`](case/case_without_battery.stl) |
| Power | PiSugar 3, charged by USB-C | 5 V supply in the Pi's power port |
| M2.5 x 8 mm screws | 6 | 10 |
| Height above the camera board | 43.5 mm | 31.2 mm |

The tray is the same for both, so you can change later by printing only the other cover. Settings to start with: PETG, 0.2 mm layers, 4 walls. The screws cut their own threads, so stop when they are snug. A heat sink up to 10 mm tall fits. The editable drawing for OpenSCAD is [`pi_camera_case.scad`](case/pi_camera_case.scad).

The camera cable turns down inside the cover and runs flat between the tray and the camera. The end wall is closed and reaches down past the tray, so the cable cannot catch on anything.

### With the battery

![Tray and cover with the battery, taken apart and assembled with a charging cable](docs/case_with_battery.png)

![Ports, buttons and lights through the openings in the cover](docs/ports_with_battery.png)

You can charge the battery, press both battery buttons, see the four lights, and use the Pi's mini HDMI and data USB ports. The Pi's own power port is covered on purpose, because the battery powers it.

### Without the battery

![Tray and cover without the battery, taken apart and assembled with a power cable](docs/case_without_battery.png)

![Ports through the openings in the cover](docs/ports_without_battery.png)

This version is lower and lighter, and suits a microscope that always has a power cable. Build it like the other one, with these changes:

- **Parts:** instead of the PiSugar and its charger, use a 5 V, 2.5 A supply with a micro USB plug.
- **Step 4:** add only the heat sink.
- **Step 5:** screw the Pi to the four posts inside the cover, with the heat sink toward the roof. Then put the cover on the tray.
- **Step 6:** plug the supply into the port marked PWR to start the Pi.
- **Step 7:** skip it. The camera page then shows the battery as "Not found", and everything else works the same.
- **Turning it off:** click **Shut down** on the page, wait until the green light stops blinking, then unplug it. Plug it in again to start it.

### Drawing

![Drawing with dimensions](docs/case_drawing.png)

The pictures are computer drawings, not photos. Both versions have been checked against PiSugar's 3D models of the boards but have not been test printed yet.

## If something does not work

| Problem | Try this |
|---|---|
| "No camera found" | Shut down, cut the power, and reseat both ends of the camera cable. |
| The page does not open | Check that both devices are on the same Wi-Fi. If the name fails, use the Pi's number address. |
| No battery percentage | Check that the four screws are snug, repeat the I2C line in step 6, then restart the Pi. |
| Keyboard does nothing | Plug it straight into the Pi's USB port. The USB hub we tried did not work. |
| Anything else | Run `journalctl -u microscope-camera -n 50` on the Pi to see the program's last messages. |

**Moving to another Wi-Fi network:** before you move it, log in, run `sudo nmtui`, choose "Edit a connection" and add the new network.

## Good to know

- The page has no password. Anyone on the same network can use it, including the shutdown button, so keep it on a network you trust.
- The installer sets up a service called `microscope-camera`, and lets the page run two commands without a password: shut down and restart.

## Changing the program

The program is `source/camera_server.py` and the page is `source/page.html`. After an edit, run `bash source/build_installer.sh` to build the installer again.

## Links

- [Video: connecting the camera to a Pi Zero](https://www.youtube.com/watch?v=zFAX4pH1BPA)
- [PiSugar 3 guide](https://docs.pisugar.com/docs/product-wiki/battery/pisugar3/pisugar-3-series) and [battery software](https://github.com/PiSugar/pisugar-power-manager-rs)
- [Picamera2](https://github.com/raspberrypi/picamera2), the camera library this program uses
