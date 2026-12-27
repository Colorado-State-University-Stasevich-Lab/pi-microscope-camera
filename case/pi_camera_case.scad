// Tray and cover for a Raspberry Pi Zero 2 W + PiSugar 3 (1200 mAh) on the back of a Raspberry Pi HQ Camera.
// Units: mm. z = 0 is the top of the tray plate. +x = camera socket end of the Pi, -y = the edge with the ports.
// Port, button and light positions come from PiSugar's own board and case models
// (github.com/PiSugar/PiSugar, folder model3). Battery size is from PiSugar's documentation.
// Both parts print without supports:
//   openscad -o tray.stl  -D 'part="tray_print"'  pi_camera_case.scad    (flat plate on the bed)
//   openscad -o cover.stl -D 'part="cover_print"' pi_camera_case.scad    (roof on the bed)
part = "assembly";   // tray, cover, electronics, camera, tray_print, cover_print, assembly
$fn = 48;  e = 0.01;

// ---- change these if your parts differ ----
heat_sink = 10;      // tallest heat sink that fits under the roof
post_h = 8;          // gap between the camera board and the tray, room for the cable
pilot = 2.1;         // hole for an M2.5 screw that cuts its own thread
clear = 2.9;         // hole an M2.5 screw passes through

// ---- electronics, stacked from the tray up ----
bat_t = 10;                      // battery 58 x 28.5 x 10
usbc_z = bat_t;                  // PiSugar parts hang 3 mm under its board
sug_z = bat_t + 3;               // PiSugar board, 1 mm thick
pi_z = sug_z + 2.5;              // Pi Zero board, 1.3 mm thick
pi_top = pi_z + 1.3;
head = 2;                        // height of the screw heads on the Pi

// ---- case ----
wall = 2;  roof = 2;  plate = 3;
ix = 39.2;  iy = 16.5;           // half of the inside length and width
ox = ix + wall;  oy = iy + wall;
inner = pi_top + 1.4 + heat_sink + 0.3;
cam = 15;                        // camera holes, 30 x 30
bx = 36;  by = 12;               // cover screws

function X(b) = b - 32.5;        // b = distance along the Pi from its SD card end
module rbox(l, w, h, r) hull() for (x = [-1, 1], y = [-1, 1]) translate([x*(l - r), y*(w - r), 0]) cylinder(r = r, h = h);
module corners(x, y) for (i = [-1, 1], j = [-1, 1]) translate([i*x, j*y, 0]) children();

module tray() difference() {
    union() {
        translate([0, 0, -plate]) rbox(ox, oy, plate, 4);
        translate([0, 0, -plate - post_h]) corners(cam, cam) cylinder(d = 7, h = post_h + e);
    }
    translate([0, 0, -plate - post_h - e]) corners(cam, cam) cylinder(d = pilot, h = post_h + plate - 1);   // screws from the camera side
    translate([0, 0, -plate - e]) corners(bx, by) cylinder(d = clear, h = plate + 1);                       // cover screws
    translate([34, -8.75, -plate - 1]) cube([20, 17.5, plate + 2]);                                         // camera cable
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
        difference() { rbox(ox, oy, inner + roof, 4);  translate([0, 0, -e]) rbox(ix, iy, inner + e, 2); }
        intersection() {
            rbox(ox, oy, inner + roof, 4);
            union() {
                for (i = [-1, 1], j = [-1, 1]) hull() {                                                      // screw columns, joined to the walls
                    translate([i*bx, j*by, 0]) cylinder(d = 6, h = inner + e);
                    translate([i*(bx + 3), j*(by + 4.5), 0]) cylinder(d = 3, h = inner + e); }
                translate([0, 0, pi_top + head + 0.8]) corners(29, 11.5) cylinder(d = 5, h = inner - pi_top - head - 0.8 + e);   // keep the stack down
                for (x = [-20, 20]) translate([x - 1, 15.5, 0]) cube([2, 2, inner + e]);                    // keep the stack centered
                translate([X(27), -17.5, 0]) cube([2, 2, inner + e]);
            }
        }
    }
    translate([0, 0, -e]) corners(bx, by) cylinder(d = pilot, h = 9);
    window(4.5, 23, bat_t - 1.5, pi_top + 6, 3);                          // custom button, four lights, mini HDMI
    window(33, 62, bat_t - 3.2, sug_z + 2.3, 3.4);                        // power button, USB-C charging
    window(33, 47.5, sug_z, pi_top + 6, 0);                             // micro USB for data; the Pi's power port stays covered
    translate([ix - 1, -8.75, -1]) cube([wall + 2, 17.5, pi_top + 6]);    // camera cable
    for (b = [22 : 5 : 42]) translate([X(b), -10, inner - e]) cube([2.5, 20, roof + 1]);         // vents over the chip
    for (b = [18 : 6 : 46]) if (abs(X(b) + 1.25 - 20) > 3 && abs(X(b) + 1.25 + 20) > 3) translate([X(b), iy - 0.5, pi_top + 1]) cube([2.5, wall + 1, 9]);
}

module electronics() {
    color("silver") translate([-29, -14.25, 0]) cube([58, 28.5, bat_t]);
    color("darkgreen") translate([-32.5, -15, sug_z]) cube([65, 30, 1]);
    color("gray") translate([X(48.5), -15.4, usbc_z]) cube([9, 7, 3]);
    for (b = [42.1, 9.6]) color("white") translate([X(b), -15.2, sug_z - 1.5]) cube([1.8, 2, 1]);
    color("darkgreen") corners(29, 11.5) translate([0, 0, sug_z + 1]) cylinder(d = 4.5, h = 1.5);
    color("green") translate([-32.5, -15, pi_z]) cube([65, 30, 1.3]);
    color("silver") corners(29, 11.5) translate([0, 0, pi_top]) cylinder(d = 4.5, h = head);
    color("silver") translate([X(7), -15.4, pi_top]) cube([11.2, 7.6, 3.4]);
    color("silver") for (b = [37.8, 50.3]) translate([X(b), -15.4, pi_top]) cube([7.5, 5.6, 2.7]);
    color("black") translate([X(61), -8.5, pi_top]) cube([4.9, 17, 1.3]);
    color("silver") translate([X(-2.3), -7.3, pi_top]) cube([15, 11, 1.3]);
    color("silver") translate([X(25), -7, pi_top]) cube([15, 14, 1.4 + heat_sink]);
}
module camera() translate([0, 0, -plate - post_h]) {
    color("darkgreen") translate([-19, -19, -1.6]) cube([38, 38, 1.6]);
    color("black") { translate([12, -11, 0]) cube([6.5, 22, 3]);  translate([0, 0, -12]) cylinder(d = 36, h = 10.4); }
    color("dimgray") translate([0, 0, -45]) cylinder(d = 39, h = 33);
}
module strip(p, w) for (i = [0 : len(p) - 2]) hull() for (q = [p[i], p[i + 1]]) translate([q[0], 0, q[1]]) cube([.4, w, .4], center = true);
module ribbon() color("white") { z = -plate - post_h + 2; strip([[18, z], [40, z], [45, z + 3], [47, z + 12], [46, pi_top - 1], [42, pi_top + 2.2], [37, pi_top + 1.6], [33.5, pi_top + .8]], 16); }

if (part == "tray") tray();
if (part == "cover") cover();
if (part == "electronics") electronics();
if (part == "camera") { camera(); ribbon(); }
if (part == "ribbon") ribbon();
if (part == "tray_print") rotate([180, 0, 0]) tray();
if (part == "cover_print") translate([0, 0, inner + roof]) rotate([180, 0, 0]) cover();
if (part == "assembly") { tray(); translate([0, 0, 0]) cover(); electronics(); camera(); ribbon(); }
