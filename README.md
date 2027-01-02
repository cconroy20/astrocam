# Astrocam

Astrocam is a Mac app for running astronomical and machine-vision cameras. Each camera opens in a tab. The app takes single frames, sequences and live streams, measures stars and sky, and writes FITS and PNG files. A built-in simulator works with no camera attached.

| Camera | Library | Tested on |
| --- | --- | --- |
| Atik | Atik SDK 2025.11.11 | Apx26 |
| ZWO ASI | ASI Camera SDK 1.41 | ASI6200MM Pro |
| FLIR/Teledyne Chameleon3 (USB3 Vision) | Aravis 0.8 | CM3-U3-31S4M |
| GigE Vision | Aravis 0.8 | Balluff mvBlueCOUGAR-X102kG |
| Moravian Instruments | gxccd 0.11.3 | no camera yet |

[HARDWARE_TESTS.md](HARDWARE_TESTS.md) lists the checks that still need a camera.

## Installation

Download [Astrocam.dmg](https://github.com/cconroy20/astrocam/releases/latest/download/Astrocam.dmg), open the disk image and drag Astrocam to Applications. The app needs an Apple Silicon Mac with macOS 14 or later (macOS 15 for ZWO cameras). No other software is required.

The app is not signed with a developer certificate, so macOS blocks the first launch. Open System Settings > Privacy & Security and click Open Anyway beside the message that names Astrocam. The Terminal command `xattr -dr com.apple.quarantine /Applications/Astrocam.app` does the same.

Only one program can hold a camera at a time. Quit SpinView, eBUS Player or any other camera program first.

## Cameras and tabs

Astrocam looks for USB cameras every 2 seconds and opens a tab for each, up to four. The + button opens further cameras and the simulator. Settings are saved for each camera by serial number.

The mark on a tab is a dot for an idle camera, a play sign during an exposure or loop, an exclamation mark after an error and a hollow dot for a disconnected camera. An unplugged camera keeps the tab and reconnects when plugged in again.

Closing a tab releases the camera. The camera stays closed until the next replug, or until Scan Again or the + button is used. The app asks for confirmation during a run or with the cooler on.

View > Show All Cameras shows the latest frame of each open camera in a grid. Click a header to go to the tab of that camera. Double-click a tile to enlarge the picture.

## Exposures

The camera controls are on the left of the window. A panel or row appears only if the camera has the feature. The help text of a disabled control gives the reason. Typed values take effect on Return or when the field loses focus.

- Expose takes the set number of frames. Loop runs until Stop. On ZWO, Chameleon and GigE cameras a loop is a live stream.
- The frame type (Light, Dark, Bias or Flat) goes in the file name and the header. A bias uses the shortest exposure of the camera. The panel gives a reminder to cap the lens if the camera has no shutter.
- A subframe is set with the x, y, w and h fields, by dragging the dashed outline on the image, or with Use as Subframe in the Box panel. Cameras round the region to fixed steps. Frame stats shows the region that was read.
- A binning that the camera does not offer is done in the app by averaging pixels.
- The app keeps the Mac awake during exposures and while a cooler runs.

### Triggers

- Software starts each exposure at once.
- Button waits for Trigger Now, a test of the trigger path without a cable.
- External waits for a signal at the trigger input. The edge or level, polarity and delay appear if the camera offers a choice.

Each frame of a sequence waits for a separate trigger. With a level trigger the signal sets the exposure length, and EXPTIME in the header is the nominal value.

### Cooling

Cool holds the sensor at the setpoint. Warm Up raises the temperature slowly and then switches the cooler off. An Atik camera controls the ramp internally. For a ZWO camera the app raises the target by 5 °C per minute. Leave the app open until the cooler reads off. With a cooler on, the app asks before quitting.

## Display

The display settings change only the picture and PNG files. The pixel readout, measurements and FITS files use the raw counts.

- Scroll or pinch to zoom, drag to pan and double-click to fit.
- Stretch sets the curve between the black and white levels. Smooth applies a box, Gaussian or median filter.
- Range chooses the levels: percentiles, Astro (2.5σ below to 10σ above the median sky), min to max, or manual. Adapt sets new levels for each frame. Fixed keeps the levels, for comparing frames.
- The level lines in the histogram can be dragged. A drag on the color bar also changes manual levels.
- The units switch in the status bar shows positions and sizes in pixels, microns or arcseconds. Arcseconds need a plate scale.

File > Open FITS opens any 2-D FITS image.

## Measurements

- Source. Click a star to measure the centroid, FWHM, peak, flux and S/N. The app follows the star from frame to frame and plots the FWHM, which is useful for focusing. Profile opens the radial profile. In a wide annulus the profile draws a sample of the pixels, and the mean curve uses all. Annulus draws the aperture and sky annulus on the image. Drag a circle to change the radius.
- S/N includes the sky noise and the photon noise of the source. The photon noise assumes one electron per count unless the SDK reports the gain, so S/N is approximate for bright sources.
- Box. Shift-drag to draw a box. The panel gives the statistics, and Stats opens a histogram of the counts.
- Background. Removes the sky from the display and the measurements. FITS files keep the raw data. The model is a constant, a plane, a quadratic surface or a mesh similar to that of SExtractor, fitted with the sources masked. Set the mesh box larger than the largest source.

## Files

Save Frame writes the frame on screen. Autosave each frame writes new frames as they arrive, up to the size limit set for one run. A warning triangle stays on the tab if autosave stops or frames are skipped. Automatic names never replace a file.

Files go in `~/Documents/Astrocam` unless another folder is chosen. Names combine the prefix, object or frame type, exposure and UTC start time, for example `M42_30s_20261229T034512.120.fits`. A folder for each night uses the local date of the evening.

FITS files hold 16-bit unsigned counts as sent by the camera. An 8-bit frame runs from 0 to 255 and a 12-bit frame from 0 to 4095. Mono16 on the Chameleon is 12-bit data shifted up by four bits. Color cameras save raw Bayer data with a BAYERPAT card.

| Cards | Content |
| --- | --- |
| DATE-OBS, DATE-END, MJD-OBS | start and end of the exposure, UTC |
| EXPTIME, IMAGETYP, TRIGGER | exposure in seconds, frame type, trigger source |
| FRAMENUM, SEQCOUNT | number in the run, length of the sequence |
| OBJECT, TELESCOP, FILTER, FOCALLEN | as typed in Save file |
| INSTRUME, CAMSER, DRIVER | camera, serial number, library |
| XBINNING, XORGSUBF, XPIXSZ, PIXSCALE | binning, subframe origin, pixel size (µm), plate scale (arcsec per pixel) |
| GAIN, OFFSET, BLKLEVEL, EGAIN | gain settings in camera units; EGAIN is the SDK value in electrons per count |
| BITDEPTH, ADCBITS, PIXFMT, MIRROR | pixel format |
| ROWORDER | TOP-DOWN: the first row is the top of the picture |

Cooled cameras add the sensor temperature and setpoint. The start time of an externally triggered frame is estimated to a few tenths of a second, as noted in the DATE-OBS comment. DS9 draws the first row at the bottom, so the picture appears flipped vertically.

## Camera notes

### ZWO

- A full ASI6200 frame takes approximately 1 s to read. A full-frame loop at 10 ms runs at 2.1 frames/s.
- The unity gain preset appears if the camera reaches one electron per count. The ASI6200 does not.
- Closing the tab or quitting offers to switch the cooler off or leave the cooler on.

### Chameleon

- Exposures run from 11 µs to 32 s. A full-frame loop reaches 55 frames/s in Mono8 and 31 frames/s in Mono16. The Camera panel warns of a USB link below SuperSpeed.
- The app checks the exposure and gain that the camera attaches to each frame. Frames taken before a change of settings are dropped.

### GigE Vision

- Camera > Look for Network (GigE) Cameras turns on the search. The search is off at first. macOS asks for Local Network access when the search is turned on.
- Camera > Connect by IP Address opens a camera directly. The camera and the Mac adapter must be on the same subnet, or both on link-local addresses (169.254.x.x).
- Allow incoming connections for Astrocam if the macOS firewall is on.
- Jumbo frames need an MTU of 9000 on the Mac adapter and the switch. Raise the packet delay in All camera options if packets are lost.

### Moravian

- Filter names come from the `[filters]` section of `gxccd.ini` in `~/.config`. Without the file the filters are numbered.
- The library has no cooler switch. Warm Up moves the target to the air temperature at the set ramp rate.
- Ethernet adapters and external filter wheels are not supported.

## Known limits

- The Moravian driver has not run on a camera.
- Trigger inputs and outputs have not been tested on any camera. Aravis triggers were tested with the simulated camera of that library.
- Two cameras of different makes run at once. Two cameras of the same make have not been tried.
- Replugging has been tested only with the simulator.
- The app has not been run on macOS 14 or 15.
- Background removal recognizes saturated pixels only in 16-bit frames.

## Building from source

    brew install meson ninja pkg-config
    ./build.sh            # build/Astrocam.app and build/Astrocam.dmg
    ./build.sh install    # also copies the app to /Applications

Xcode or the Swift toolchain is required. The first build also compiles Aravis, GLib and libusb for macOS 14 into `Vendor/deps`.

| Folder | Content |
| --- | --- |
| `Sources/Astrocam` | the SwiftUI app |
| `Sources/AstroCore` | camera drivers, FITS, statistics and star measurement |
| `Sources/astrocheck` | command-line camera checks |
| `Sources/CAtik`, `CASI`, `CMoravian`, `CAravis` | C headers and loaders of the camera libraries |
| `Vendor` | the camera libraries and licenses |

### Tests

The self-checks run on simulated cameras and take approximately a minute:

    ASTRO_TEST=checks ASTRO_SIM_TRIGGER=3 ASTRO_SIM_SIZE=1200x900 build/Astrocam.app/Contents/MacOS/Astrocam

`astrocheck` tests a real camera from the command line. `ASTRO_CAMERA=N` picks a camera from the list.

    .build/release/astrocheck                      # list the cameras
    .build/release/astrocheck info                 # settings and limits
    .build/release/astrocheck expose 0.02 a.fits   # one frame
    .build/release/astrocheck live 0.01 100        # frame rate of a live stream

The comments in `Sources/astrocheck/main.swift` describe the other commands. GigE code can be tested with `arv-fake-gv-camera-0.8 -i 127.0.0.1` from Aravis and `ASTRO_IP=127.0.0.1`. The environment variables for window snapshots are listed in `Sources/Astrocam/App.swift`.
