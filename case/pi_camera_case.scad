// Tray and cover for a Raspberry Pi Zero 2 W + PiSugar 3 (1200 mAh) on the back of a Raspberry Pi HQ Camera.
// Units: mm. z = 0 is the top of the tray plate. +x = camera socket end of the Pi, -y = the edge with the ports.
// Port, button and light positions come from PiSugar's own board and case models
// (github.com/PiSugar/PiSugar, folder model3). Battery size is from PiSugar's documentation.
// Both parts print without supports:
//   openscad -o case.stl  -D 'part="print"'       pi_camera_case.scad    (both parts on one plate)
//   openscad -o tray.stl  -D 'part="tray_print"'  pi_camera_case.scad    (flat plate on the bed)
//   openscad -o cover.stl -D 'part="cover_print"' pi_camera_case.scad    (roof on the bed)
part = "assembly";   // tray, cover, electronics, camera, print, tray_print, cover_print, assembly
battery = true;       // false: no PiSugar battery; the Pi hangs from the cover and its own power port is open
$fn = 48;  e = 0.01;

// ---- change these if your parts differ ----
heat_sink = 10;      // tallest heat sink that fits under the roof
post_h = 10;         // gap between the camera board and the tray, room for the cable
pilot = 2.1;         // hole for an M2.5 screw that cuts its own thread
clear = 2.9;         // hole an M2.5 screw passes through

// ---- electronics, stacked from the tray up ----
bat_t = 10;                      // battery 58 x 28.5 x 10
usbc_z = bat_t;                  // PiSugar parts hang 3 mm under its board
sug_z = bat_t + 3;               // PiSugar board, 1 mm thick
pi_z = battery ? sug_z + 2.5 : 3.2;   // Pi Zero board, 1.3 mm thick; without a battery there is room for screw heads under it
pi_top = pi_z + 1.3;
head = 2;                        // height of the screw heads on the Pi

// ---- case ----
wall = 2;  roof = 2;  plate = 3;
ix = 39.2;  iy = 16.5;           // inside: from the middle to the SD card end, and half of the width
bend = 4;                        // extra length at the camera cable end, so the cable can turn down inside
xe = ix + bend;                  // inside: from the middle to the cable end
ox = ix + wall;  oy = iy + wall;
slot = 17.5;                     // notch in the tray for the 16 mm wide camera cable
inner = pi_top + 1.4 + heat_sink + 0.3;
cam = 15;                        // camera holes, 30 x 30
bx = 36;  by = 12;               // columns in the corners of the cover; two opposite ones take screws

function X(b) = b - 32.5;        // b = distance along the Pi from its SD card end
module rbox(l, w, h, r) hull() for (x = [-1, 1], y = [-1, 1]) translate([x*(l - r), y*(w - r), 0]) cylinder(r = r, h = h);
// rounded box with the longer cable end
module body(x0, x1, w, h, r) translate([(x1 - x0)/2, 0, 0]) rbox((x0 + x1)/2, w, h, r);
module screws() for (i = [-1, 1]) translate([i*bx, i*by, 0]) children();
module corners(x, y) for (i = [-1, 1], j = [-1, 1]) translate([i*x, j*y, 0]) children();

module tray() difference() {
    union() {
        translate([0, 0, -plate]) body(ox, xe + wall, oy, plate, 4);
        translate([0, 0, -plate - post_h]) corners(cam, cam) cylinder(d = 7, h = post_h + e);
    }
    translate([0, 0, -plate - post_h - e]) corners(cam, cam) cylinder(d = pilot, h = post_h + plate - 1);   // screws from the camera side
    translate([0, 0, -plate - e]) screws() cylinder(d = clear, h = plate + 1);                               // cover screws
    translate([34, -slot/2, -plate - 1]) cube([20, slot, plate + 2]);                                       // camera cable
}

// opening in the port wall; its lower corners are cut at 45 degrees so the edge prints as a short bridge,
// and its outer edge slopes back so a fingertip reaches the buttons
flare = 1.5;
module outline(b0, b1, z0, z1, c) polygon([[X(b0) + c, z0], [X(b1) - c, z0], [X(b1), z0 + c], [X(b1), z1], [X(b0), z1], [X(b0), z0 + c]]);
module window(b0, b1, z0, z1, c) {
    translate([0, -iy + 1, 0]) rotate([90, 0, 0]) linear_extrude(wall + 2) outline(b0, b1, z0, z1, c);
    hull() { translate([0, -oy + flare, 0]) rotate([90, 0, 0]) linear_extrude(e) outline(b0, b1, z0, z1, c);
             translate([0, -oy, 0]) rotate([90, 0, 0]) linear_extrude(e) offset(delta = flare, chamfer = true) outline(b0, b1, z0, z1, c); }
}

module cover() difference() {
    union() {
        difference() { body(ox, xe + wall, oy, inner + roof, 4);  translate([0, 0, -e]) body(ix, xe, iy, inner + e, 2); }
        translate([xe, -slot/2 + 0.3, -plate - post_h + 1]) cube([wall, slot - 0.6, plate + post_h]);          // guard: closes the notch and shields the cable
        intersection() {
            body(ox, xe + wall, oy, inner + roof, 4);
            union() {
                for (i = [-1, 1], j = [-1, 1]) hull() {                                                      // screw columns, joined to the walls
                    translate([i*bx, j*by, 0]) cylinder(d = 6, h = inner + e);
                    translate([i*(bx + 3), j*(by + 4.5), 0]) cylinder(d = 3, h = inner + e); }
                if (battery) translate([0, 0, pi_top + head + 0.8]) corners(29, 11.5) cylinder(d = 5, h = inner - pi_top - head - 0.8 + e);   // keep the stack down
                else translate([0, 0, pi_top]) corners(29, 11.5) cylinder(d = 5.4, h = inner - pi_top + e);      // the Pi is screwed to these
                for (x = [-20, 20]) translate([x - 1, 15.5, 0]) cube([2, 2, inner + e]);                    // keep the stack centered
                translate([X(27), -17.5, 0]) cube([2, 2, inner + e]);
            }
        }
    }
    translate([0, 0, -e]) screws() cylinder(d = pilot, h = 9);
    if (battery) {
        window(4.5, 23, bat_t - 1.5, pi_top + 6, 3);                      // custom button, four lights, mini HDMI
        window(33, 62, bat_t - 3.2, sug_z + 2.3, 3.4);                    // power button, USB-C charging
        window(33, 47.5, sug_z, pi_top + 6, 0);                           // micro USB for data; the Pi's power port stays covered
    } else {
        translate([0, 0, pi_top - e]) corners(29, 11.5) cylinder(d = pilot, h = 8);
        window(4.5, 20.7, -5, pi_top + 6, 0);                             // mini HDMI
        window(35.5, 60.5, -5, pi_top + 6, 0);                            // micro USB for data and for power
    }
    for (b = [22 : 5 : 42]) translate([X(b), -10, inner - e]) cube([2.5, 20, roof + 1]);         // vents over the chip
    for (b = [18 : 6 : 46]) if (abs(X(b) + 1.25 - 20) > 3 && abs(X(b) + 1.25 + 20) > 3) translate([X(b), iy - 0.5, pi_top + 1]) cube([2.5, wall + 1, 9]);
}

module sugar() {
    color("silver") translate([-29, -14.25, 0]) cube([58, 28.5, bat_t]);
    color("darkgreen") translate([-32.5, -15, sug_z]) cube([65, 30, 1]);
    color("gray") translate([X(48.5), -15.4, usbc_z]) cube([9, 7, 3]);
    for (b = [42.1, 9.6]) color("white") translate([X(b), -15.2, sug_z - 1.5]) cube([1.8, 2, 1]);
    color("darkgreen") corners(29, 11.5) translate([0, 0, sug_z + 1]) cylinder(d = 4.5, h = 1.5);
}
module electronics() {
    if (battery) sugar();
    color("green") translate([-32.5, -15, pi_z]) cube([65, 30, 1.3]);
    color("silver") corners(29, 11.5) translate([0, 0, battery ? pi_top : pi_z - 2.4]) cylinder(d = 4.5, h = battery ? head : 2.4);
    color("silver") translate([X(7), -15.4, pi_top]) cube([11.2, 7.6, 3.4]);
    color("silver") for (b = [37.8, 50.3]) translate([X(b), -15.4, pi_top]) cube([7.5, 5.6, 2.7]);
    color("black") translate([X(61), -8.5, pi_top]) cube([4.9, 17, 1.3]);
    color("silver") translate([X(-2.3), -7.3, pi_top]) cube([15, 11, 1.3]);
    color("silver") translate([X(25), -7, pi_top]) cube([15, 14, 1.4 + heat_sink]);
}
module camera() translate([0, 0, -plate - post_h]) {
    color("darkgreen") translate([-19, -19, -1.6]) cube([38, 38, 1.6]);
    color("black") { translate([-18.5, -11, 0]) cube([6.5, 22, 3]);  translate([0, 0, -12]) cylinder(d = 36, h = 10.4); }
    color("dimgray") translate([0, 0, -45]) cylinder(d = 39, h = 33);
}
module strip(p, w) for (i = [0 : len(p) - 2]) hull() for (q = [p[i], p[i + 1]]) translate([q[0], 0, q[1]]) cube([.4, w, .4], center = true);
module ribbon() color("white") strip([[33.6, pi_top + .8], [38, pi_top + 1], [40.8, pi_top - 1], [41.4, pi_top - 3], [41.4, 1], [40.5, -3.5], [37, -5.4], [30, -5.6], [-28, -5.6], [-31.5, -6.4], [-33, -8.7], [-31.5, -11], [-28, -11.8], [-18.7, -11.8]], 16);
// The camera's cable socket faces the SD card end of the Pi, so the metal contacts face the board at both ends without twisting the cable.

if (part == "tray") tray();
if (part == "cover") cover();
if (part == "electronics") electronics();
if (part == "camera") { camera(); ribbon(); }
if (part == "ribbon") ribbon();
if (part == "print") { translate([0, -22, 0]) rotate([180, 0, 0]) translate([0, 0, 0]) tray();  translate([0, 22, inner + roof]) rotate([180, 0, 0]) cover(); }
if (part == "tray_print") rotate([180, 0, 0]) tray();
if (part == "cover_print") translate([0, 0, inner + roof]) rotate([180, 0, 0]) cover();
if (part == "assembly") { tray(); translate([0, 0, 0]) cover(); electronics(); camera(); ribbon(); }
