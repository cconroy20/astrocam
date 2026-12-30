# Astrocam

A native macOS app for running Atik, ZWO ASI and FLIR/Teledyne Chameleon3 cameras. Each connected camera gets its own tab. The app finds cameras by itself, takes single frames or live streams, shows each frame with statistics and source measurement, and writes FITS and PNG files. It is written in Swift and SwiftUI. The camera layer calls Atik's own C library for Atik cameras, ZWO's ASI Camera SDK for ZWO cameras and Aravis (an open GenICam library) for the Chameleon.

The app was checked on hardware on 2026-12-30 with three cameras. The first is a Chameleon3 CM3-U3-31S4M (monochrome, 2048 × 1536, Sony IMX265, USB3 Vision) on a SuperSpeed link. The second is a ZWO ASI6200MM Pro (Sony IMX455, mono, 9576 × 6388, 3.76 µm, USB3, cooled) with SDK 1.41. The third is the Atik Apx26 of the earlier Atik Camera app, which this app grew from. The Atik and the Chameleon ran in two tabs at once, and so did the ZWO and the Chameleon.

## Install for collaborators

Open `Astrocam.dmg` and drag Astrocam to Applications. The app is for Apple Silicon Macs. It carries every library it needs, so nothing has to be installed from Homebrew. The app is not signed or notarized, so macOS blocks the first launch. Either of these opens it:

- Right-click (or Control-click) the app in the Finder, choose Open, then Open again in the dialog.
- Or run `xattr -dr com.apple.quarantine /Applications/Astrocam.app` in Terminal and open the app as usual.

The app asks for no permissions. It reaches the cameras through libusb, which needs none for a program that is not sandboxed. Only one program can hold a camera at a time, so quit SpinView or any other camera program before starting Astrocam. The app runs on macOS 14 and later (`LSMinimumSystemVersion` is 14.0). ZWO cameras are the exception: ZWO builds its library for macOS 15, so on macOS 14 the app starts, works with Atik and Chameleon cameras, and says that ZWO cameras need macOS 15.

## Building

    ./build.sh            # build/Astrocam.app and build/Astrocam.dmg
    ./build.sh install    # the same, then copy the app to /Applications

Requirements: an Apple Silicon Mac, Xcode or the Swift toolchain, and `brew install meson ninja pkg-config`.

Homebrew builds its libraries for the macOS of the build machine, which would put the app's minimum at that version. So `tools/build-deps.sh` builds the libraries from source for macOS 14, arm64 only, into `Vendor/deps` (not in git): libusb 1.0.30, libintl from gettext 1.0, PCRE2 10.50, GLib 2.90.3 and Aravis 0.8.37, the versions Homebrew has. It downloads each source tarball from its official URL and checks its SHA-256 against Homebrew's. libffi, libiconv, zlib and libxml2 come from macOS. A clean build takes about 90 seconds; a rerun skips what is built. `./build.sh` runs the script when `Vendor/deps` is missing, points SwiftPM at it, and builds the app. `swift run` uses Homebrew's Aravis (`brew install aravis`) unless `PKG_CONFIG_PATH` names `Vendor/deps/lib/pkgconfig`.

The build script builds the release binaries, assembles the app by hand, and copies in Aravis, GLib, GObject, GIO, GModule, libintl, PCRE2 and libusb, together with Atik's and ZWO's libraries. ZWO's license (`ASICamera2-license.txt`, MIT style) goes in the app's Resources. It rewrites each install name to `@rpath`, checks with `otool -L` that nothing refers to Homebrew or the build tree and with `vtool` that every library except ZWO's is built for macOS 14 or earlier, signs each library and then the app with an ad-hoc signature, and makes the disk image. Atik's library and the rebuilt libusb are both libusb 1.0 with compatibility version 7.0.0, so the app carries one copy, which the Atik and ZWO libraries load. ZWO's library asks for compatibility 5.0.0 or newer and imports 24 libusb functions, all present in the rebuilt copy. The program does not link ZWO's library. `Sources/CASI/shim.c` opens it with `dlopen` on first use and forwards each call, so a failed load leaves the other drivers working. It imports only long-standing libc++ and libSystem symbols, which suggests it loads on macOS 14, but that has not been tried on a macOS 14 machine.

`astrocheck` is a command-line smoke test built alongside the app:

    .build/release/astrocheck                    # Atik SDK, Aravis and ZWO SDK versions; the cameras found
    .build/release/astrocheck info [N]           # camera N (from the list): its settings and limits
    .build/release/astrocheck expose 0.02 a.fits # one 20 ms frame with min, max and mean; FITS copy
    .build/release/astrocheck exptest 0.001 0.005 0.02   # checks that the exposure read back matches the request
    .build/release/astrocheck live 0.01 100      # 100 frames of a live stream, with the frame rate
    .build/release/astrocheck region 0.1 2 1000 1000 800 600   # one frame at bin 2 and a subframe
    .build/release/astrocheck abort 10           # start a 10 s exposure, abort it, take a short one
    .build/release/astrocheck cool 15 25         # ZWO: cool to 15 C for 25 s, then switch the cooler off
    .build/release/astrocheck sim                # simulated camera: FITS round trip and star measurement

Set `ASTRO_CAMERA=N` to pick a camera other than the first. `ASTRO_SUB=x,y,w,h` and `ASTRO_BIN=n` give `live` a subframe and a bin. `format` and `longexp` are two more commands for checking pixel formats and long exposures.

## Cameras and tabs

At launch the app asks the three libraries for cameras on USB and opens a tab for each, up to four. It scans again every 2 seconds. A new camera gets a tab when plugged in. A scan skips a library while one of its cameras is connecting or exposing, so a scan never disturbs a running exposure. A camera that is unplugged leaves its tab in place with a hollow status dot. The tab reconnects when the same camera, known by its serial number, is plugged in again. Closing a tab (the × on it, or ⌘W) releases only that camera and the tab does not reopen until the camera is unplugged and plugged in again. The + button opens another camera that is present but has no tab, or the simulator. With no camera present the window offers the simulator.

Each tab has its own camera, queues, exposure, gain, display settings, zoom, subframe, loop, save folder and frame counter. Settings are saved per camera, by driver and serial number. Tabs run at the same time. A tab title gives the model and the end of the serial number. The dot shows idle, exposing or streaming, error, or disconnected. Menu commands and shortcuts (⌘↩ expose, ⌘L loop, ⌘. stop, ⌘S save, ⌘0 fit) act on the tab in front. ⇧⌘] and ⇧⌘[ move between tabs.

The last camera used comes to the front at launch. The app remembers it by serial number.

## The controls

The window keeps the layout of the Atik Camera app: the camera controls on the left, the image with its display rows in the middle, the levels, background, statistics and measurements on the right. A panel appears only for a camera that has what it controls. Click a section's header bar to collapse or expand it. The log is at the lower right.

The left column holds, from the top:

- Camera: model, sensor size, and for a Chameleon the USB link speed and the pixel format. A link below SuperSpeed shows a warning, because the frame rate then falls to a fraction of the camera's maximum.
- Cooling (Atik and ZWO): sensor temperature, cooler state and power, a setpoint, and Cool and Warm Up. The ZWO SDK has no gentle ramp, so Warm Up switches a ZWO's cooler off at once.
- Temperature (Chameleon): the camera body's own temperature (the camera has no cooler) and the frame rate measured while a loop runs.
- Simulator (simulated camera only): the scene (stars, galaxies, a backlit dot grid, a flat field, a dark frame) and its settings.
- Gain/offset (Atik and ZWO, collapsed at first): for an Atik, the presets low, medium and high, or a custom gain and offset. For a ZWO, the SDK's two presets (Highest DR and Lowest read noise, with their offsets) or a custom gain (0 to 700) and offset (0 to 200). The app saves a ZWO's gain and offset and sends them at each connection, since the camera forgets them when it loses power.
- Gain (Chameleon): gain in dB, 0 to 48, with a field and a slider, and the black level in percent. Auto gain and auto exposure are switched off at connection, so the values asked for are the values used.
- All camera options (collapsed at first). For an Atik camera: what the camera reports, the readout mode, the SDK's hot-pixel removal and the camera's option table. For a Chameleon: the pixel format (Mono8, Mono12p, Mono12Packed, Mono16), a frame-rate limit, whether binning adds or averages pixels, and mirroring in X and Y.
- Exposure: the time, quick values, a subframe, the number of frames and the gap between them. For a Chameleon or a ZWO the time is a field in µs, ms or s with a log slider, binning of 1× to 4× is a button row, and a loop is a live stream (video mode on a ZWO). Expose takes the set number of frames. Loop runs until Stop. A drag inside the dashed subframe outline on the image moves the region, and a drag on an edge or corner resizes it. A Chameleon rounds the region to its own steps (offsets of 2, widths of 8, heights of 2 pixels). A ZWO takes widths in multiples of 8 and heights in multiples of 2, counted in binned pixels, and the app keeps offsets even.
- Save file (collapsed at first): the format, automatic saving of each frame, the folder, a folder for each night, and a file prefix and object name. FITS holds the data. PNG holds the frame as displayed, at full resolution. Both writes the two files under one name.

The image fills the middle. Scrolling (wheel or trackpad) or a pinch zooms about the pointer. A click and drag moves the frame, and a double click fits the frame to the window. Above the image sit three labeled rows. Stretch sets the curve from the black level to the white level: linear, square root, squared (which brings out the bright end), asinh, log, or histogram equalization (Hist eq, which follows the frame's histogram so that each display shade covers roughly the same number of pixels). The row also holds Smooth, a grid (lines every set number of sensor pixels, spacing adjustable) and Fit. Smooth filters the displayed image with a box (mean over a square of radius r), a Gaussian (σ in pixels) or a median (3 × 3 or 5 × 5). Smoothing applies to the display and to PNG files only; the pixel readout, statistics, source measurements and FITS files use the raw data. Range sets how the black and white levels are chosen: percentile ranges, Astro (black 2.5σ below the median background, white 10σ above it, much like zscale in DS9), min to max, or manual. Beside it, Adapt lets each new frame set its own levels with the chosen range. Fixed keeps the current levels for new frames, so frames of different exposures can be compared. Color holds the color map (gray, heat, ice and rainbow as buttons; Other opens a menu of 26 more, from DS9, matplotlib and CMasher), a color bar from the black level to the white level, and Invert. With Manual levels, a sideways drag on the bar moves both levels, an upward drag narrows the range, and a downward drag widens it. The status bar gives the position and value of the pixel under the pointer. While a source is followed, the status bar also shows its FWHM, the number to watch while focusing. At its right end a units switch sets how positions and sizes are shown: sensor pixels, microns on the sensor, or arcseconds on the sky. The units apply to the pointer position, the grid spacing, the box size, and the source's position, FWHM, profile and plot. Microns use the pixel size the camera reports (or the XPIXSZ card of an opened file). Arcseconds use a plate scale in arcseconds per sensor pixel, which the user enters beside the switch; until it is set, lengths stay in pixels. In microns and arcseconds, positions are measured from the sensor's corner. The subframe fields stay in sensor pixels, since the camera reads them that way.

The right column shows the display levels and the background, then the frame stats, box and source panels once there is something to show:

- Display levels: a histogram with the black and white levels as orange lines. During a run, Adapt moves the levels 20% of the way toward each new frame's own levels, so noise does not make the display flicker; a large change, such as a new exposure time, is taken at once. The plotted range holds still until a level leaves it or the levels shrink to a small part of it. Dragging a line moves that level; dragging past either end of the plot reaches beyond the plotted range, faster the farther out the pointer goes. A level set by hand switches the display to manual levels and to Fixed. Switching back to Adapt restores the last automatic range.
- Background: removes the sky background from the display, the statistics and the measurements; files keep the raw data. Uniform takes a constant, Plane a tilted plane, Quad a quadratic surface, and Mesh follows the sky box by box (as SExtractor does), interpolated between box centers. The sky keeps its median level, so the corrected frame stays in the camera's units. The corrected frame and the model are real numbers, not whole counts. The display, the pixel readout and source measurements use the real values. The statistics count the values rounded to whole ADU. The estimate works in two passes. A first mesh from sigma-clipped boxes finds the sources: 8 × 8 pixel blocks whose median stands well above it, by itself or averaged with its neighbors (which catches faint extended light), are masked with a one-block margin. Block medians ignore hot pixels and cosmic rays. The boxes are then measured again without the masked pixels, each giving a sigma-clipped mode. Boxes mostly covered by sources, or standing well above their neighbors, are rejected. The fits reject boxes more than 2.5σ from the surface and refit until none are left, and the mesh fills rejected boxes from their neighbors and median-filters the grid. The panel reports the sky level and noise, the range of the background across the frame, the fraction masked and the boxes used. Show Model displays the background itself. The box size (256 pixels to start) should be larger than the largest sources. When too few boxes are clear for Plane or Quad, the fit falls back to a plane or a flat level; the panel reports the fallback. The removal runs off the main thread; a spinner in the status bar marks a removal in progress.
- Frame stats: size, subframe origin, and the frame's minimum, maximum, mean, median, standard deviation and saturated-pixel count.
- Box: a Shift-drag on the image draws a box. The panel gives the statistics inside the box. Clear removes the box.
- Source: a click near a star or other compact source measures the centroid, FWHM, peak, sky, flux and S/N. The flux is summed in a circular aperture and the sky is the median of an annulus around it. Both are set in sensor pixels in the panel (12 pixels, and 16 to 22 pixels, to start); raising the aperture past the annulus pushes the annulus out with it. The measurement follows the source from frame to frame, with a plot of FWHM over the frames. Profile opens a window with the radial profile (each pixel's value above the sky vs. its distance from the centroid, on a linear or log scale), marking half maximum, half the FWHM, the aperture and the sky annulus. Annulus draws the aperture and the sky annulus on the image; while they are shown, a drag on any of the three circles changes that radius.

File > Open FITS (⌘O) shows a saved frame: any 2-D FITS image with BITPIX 8, 16, 32, −32 or −64, with BSCALE and BZERO applied. Values outside 0–65535, and floating-point images that run from 0 to 1, are rescaled to fill 0–65535, and the log says so. The Image menu holds Fit to Window (⌘0), Reset Display (⇧⌘R: Astro levels that adapt to each frame, linear stretch, gray, no smoothing), Show Annulus (⇧⌘A), Clear Source (⌘K) and Clear Box (⇧⌘K). When a cooler is on, quitting asks whether to warm the cameras up first.

## ZWO notes

- The camera is read through ZWO's ASI Camera SDK 1.41, the Apple silicon build from INDI's indi-3rdparty (`Vendor/lib/libASICamera2.dylib`). Only one program can hold the camera. The SDK names cameras by index, so the app identifies each one by its serial number, which the SDK gives only for an open camera. A scan opens each new camera once, briefly, and remembers the serial until the number of cameras changes.
- Frames are RAW16. On the ASI6200 the counts span 0 to 65535. A full 9576 × 6388 frame takes about 1.05 s to read out over SuperSpeed, so a short single exposure takes that long. Exposures measured on 2026-12-30: 1 ms, 10 ms, 100 ms, 1 s and 5 s read back exactly, and the mean above the bias grew in proportion.
- Loop uses the SDK's video mode, which overlaps exposure and readout. Measured full frame at 10 ms: 2.1 frames/s, against about 0.95 frames/s for repeated single exposures. A 1600 × 1200 subframe ran at 10.5 frames/s. At 1 s the full frame gave 0.7 frames/s. A change of bin or subframe needs a new Loop.
- The range is 32 µs to 2000 s, gain 0 to 700 and offset 0 to 200. Auto exposure, auto gain and auto bandwidth are switched off at connection. The advanced section holds the USB bandwidth (40 to 100 percent), high-speed mode, hardware binning, flip and the anti-dew heater. With hardware binning off, a binned frame is averaged by the SDK.
- A single exposure that is aborted returns a partial image from the SDK. The app discards it.
- The SDK reports 0 for the temperature until its first read, a second or two after opening. The panel shows a dash until then. The cooler reached 19.3 °C from 23.4 °C with a 15 °C target in 40 s at 10 percent power.
- EGAIN in the FITS header is the SDK's electrons per count at the gain of the frame (0.78 at gain 0, 0.247 at 100, 0.078 at 200 on the ASI6200). It is the SDK's own figure and was not measured here. It is left out of binned frames.
- The camera has no shutter, so darks and biases need the lens capped.

## Chameleon notes

- The camera is read through Aravis 0.8, restricted to USB3 Vision. GigE Vision discovery is off, so macOS does not ask for local-network access.
- The exposure range is 11 µs to 32 s with the frame-rate limit off. Frame rates follow the exposure time and the USB link: 55 frames/s in Mono8 and about 31 frames/s in Mono16 (the link carries 177 MB/s). Mono12p and Mono12Packed need 75% of the Mono16 bandwidth.
- Counts are kept as the camera sends them. Mono8 runs from 0 to 255 and Mono12p and Mono12Packed from 0 to 4095. Mono16 holds the 12-bit data shifted up four bits, so full scale is 65520. The frame and the FITS header record the bit depth (BITDEPTH), the converter depth (ADCBITS) and the format (PIXFMT). The saturation count uses 99.2% of the format's full scale.
- Running free, the sensor exposes all the time. A new exposure time or gain then reaches only the frame after the one in progress. Expose therefore uses the camera's software trigger. The acquisition stays open between exposures. Each exposure starts on the trigger with the settings held at that moment. A run of exposures that switched between 2 s, 1 s, 2 ms and 0.5 ms returned each frame at its own time, with no frame dropped.
- The camera attaches its exposure time and gain to each frame (GenICam chunk data). The app drops a frame whose values do not match the request. The EXPTIME card is the camera's own figure.
- Loop runs the sensor free, for the full frame rate. A frame taken before a change of exposure or gain is dropped by the same check. A change from a long exposure (over 0.25 s) to a shorter one restarts the sensor, so the loop does not wait for the long exposure to end.
- The camera's gamma curve is off, which keeps the response linear.
- The pixel size comes from the camera when it reports one and is 3.45 µm otherwise.

## Files

File names combine the prefix, the object, the exposure and the UTC start time, for example `M42_30s_20261229T034512.120.fits`. With "A folder for each night" on, the files go in a subfolder named for the local date of the evening the night began, so a night that runs past midnight stays in one folder. The default folder is `~/Documents/Astrocam`.

The FITS files hold 16-bit unsigned data (BITPIX 16, BZERO 32768) with DATE-OBS, EXPTIME, IMAGETYP, OBJECT, INSTRUME, CAMSER, DRIVER (`atik`, `aravis` or `zwo`), binning, subframe origin and pixel size. Atik files add the sensor temperature and setpoint, the gain mode with gain and offset, the readout speed and the SDK version. ZWO files add the sensor temperature and setpoint, GAIN and OFFSET (the camera's own units), EGAIN, BITDEPTH, ADCBITS, PIXFMT and the SDK version. Chameleon files add BITDEPTH, ADCBITS, PIXFMT, GAIN in dB, BLKLEVEL, DEVTEMP, MIRROR when set, and the Aravis version. Row 0 of the camera's buffer is the first row in the file. The app shows that row at the top of the screen. DS9 and most FITS viewers put the first row at the bottom and show the frame flipped vertically. Siril reads the header's ROWORDER = 'TOP-DOWN' card and shows the frame upright.

## Layout

- `Sources/CAtik`: the Atik C headers, as a Swift module
- `Sources/CASI`: the ZWO ASI C header, as a Swift module
- `Sources/CAravis`: the Aravis header and module map (flags come from pkg-config)
- `Sources/AstroCore`: the camera layer (`Camera.swift` types and protocol, `Aravis.swift`, `ZWO.swift`, `Advanced.swift` for the Atik SDK camera, `Simulated.swift`, `Devices.swift`), FITS reading and writing, statistics, star measurement and display rendering
- `Sources/Astrocam`: the SwiftUI app (`Sessions.swift` holds the tabs and the scan, `Model.swift` is the state of one tab)
- `Sources/astrocheck`: the command-line smoke test
- `Vendor/lib`: Atik's arm64 library (from INDI's indi-3rdparty/libatik, SDK 2025.11.11), ZWO's (indi-3rdparty/libasi, SDK 1.41) and libusb, with @rpath install names
- `tools/make_icon.swift`: draws the app icon

For checking the layout the app has a snapshot hook: `ASTRO_SNAPSHOT=out.png` draws the window into a PNG and quits. `ASTRO_SIM=1` opens a simulator tab and takes a frame, `ASTRO_SIM2=1` opens a second simulator tab (with `ASTRO_SCENE2` and `ASTRO_EXP2`), `ASTRO_WITH_CAMERAS=1` also scans for cameras, `ASTRO_LOOP=1` loops, `ASTRO_TAB=N` brings tab N to the front, and `ASTRO_OPEN=file.fits` opens a file. `App.swift` lists the others.

## Known limits

- Two cameras of different makes run at once: an Atik with a Chameleon, and a ZWO with a Chameleon. Two cameras of the same make were not tried. Aravis opens each USB3 Vision camera as its own device, and the app gives each camera its own queue. The Atik SDK keeps a global device list, and its behavior with two Atik cameras open is not known. The scan skips a library while one of its cameras is exposing, so a second camera of the same make plugged in during a run appears after the run stops.
- Unplugging and replugging a camera while the app runs was not tried.
- The ZWO path was run with one camera. Two ZWO cameras, and hot-plugging one while another is open, were not tried. The SDK's camera index can change when the list changes, which the app handles by matching serial numbers when it opens a camera.
- The Atik camera was run open to room light, which saturates the whole sensor. A frame of a real scene through the Atik has not been checked in this app.
- The Chameleon's hardware triggers, user sets and color formats are not supported. Only the monochrome formats are converted.
- Background removal treats 65535 as saturated, so on 8-bit and 12-bit frames it does not keep saturated pixels at full scale.
- The app is not signed, so the first launch needs the steps under Install for collaborators.
- The app has not been run on macOS 14 or 15. The minimum versions in the binaries say it should run on 14, and ZWO cameras should need 15 at most.
