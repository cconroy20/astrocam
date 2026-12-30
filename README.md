# Atik Camera

A native macOS app for running an Atik camera: cooling, exposures, sequences, subframes, gain and readout settings, FITS files, and a quick look at each frame with statistics and source measurement. The app is written in Swift and SwiftUI and calls Atik's own C library, built for Apple Silicon, which ships inside the app.

The app was written for the Atik Apx26 (serial 31) on the MMT hub camera bench and tested with that camera on 2026-12-29. Other Atik CMOS and CCD cameras use the same library and should work, though only the Apx26 has been tried.

## Building and installing

    ./build.sh

The script builds `Atik Camera.app` and installs the app in /Applications (or ~/Applications when /Applications is not writable). Open the app from the Finder or the Dock like any other. Requirements: an Apple Silicon Mac, macOS 14 or later, and Xcode or the Swift toolchain. The Atik library and libusb are copied into the app, so the app needs nothing from Homebrew at run time.

`atikcheck` is a command-line smoke test built alongside the app:

    .build/release/atikcheck                 # SDK version and cameras on USB
    .build/release/atikcheck info            # connect and print the camera's settings and option table
    .build/release/atikcheck expose 1 a.fits # one 1 s frame, written to a.fits
    .build/release/atikcheck sim             # simulated camera: FITS round trip and star measurement

## Using the app

At launch the app looks for cameras on USB and connects when exactly one is found. The camera needs its 12 V supply as well as USB. Without a camera, "Simulated camera" in the camera menu gives a simulated sensor with a cooler model for trying the app. Only one program can hold the camera at a time, so quit the app before running the Python tools in ~/via/skynet/atik or the dot-grid panel.

The app keeps on-screen text short: hovering over a control or a readout shows what it does. A click on a section's header bar collapses or expands the section. The app remembers which sections are open, except Cooling, which opens at every launch. All camera options starts collapsed. The left column holds the camera controls:

- Cooling, just below the camera: sensor temperature, cooler state and power, a setpoint, and Cool and Warm Up.
- Simulator (simulated camera only): the scene and its settings. Stars is a star field with adjustable seeing, sky level and a sky gradient across the frame. Galaxies adds three large spirals (a grand-design spiral, a barred spiral and a flocculent spiral) and a scatter of smaller spirals, disks and ellipticals to the stars. The spirals have patchy arms with dust lanes and clusters of star-forming knots; their disks are as bright as the sky, as real disks are. Grid is a backlit dot grid with adjustable pitch, dot size, angle, blur, brightness and vignetting. Flat is an evenly lit field with vignetting and optional dust shadows. Dark is the capped sensor. A satellite trail can be switched on; the simulator draws no cosmic rays. The detector model works in electrons: shot noise, read noise, dark current that doubles every 6 °C, hot pixels, a pixel-to-pixel gain pattern, a 50,000 e⁻ full well, and the gain and offset of the chosen preset. Changes take effect with the next exposure.
- Gain/offset (collapsed at first): the Presets menu sets gain and offset together: low, medium or high (each with its gain and offset) or a custom pair.
- All camera options: what the camera reports about itself (hardware flags, cooler control, sensor type), the readout mode (PowerSave or Normal; Fast is left out because Apx cameras then return frames only through the SDK's streaming mode), a fixed cooler power level, the SDK's hot-pixel removal (off by default, since the removal alters pixel values), and the camera's option table with firmware versions. The table lists only the options Atik documents for Apx cameras. Settings that only some cameras have (preview readout, continuous exposing, CCD linearization and venetian-blind correction, the window heater) appear only for cameras that report them.
- Exposure: exposure time with quick values (a time below the 1 ms minimum is raised to 1 ms), a subframe, the number of frames and the gap between frames. Expose takes the set number of frames. Loop runs until Stop. ⌘↩ exposes and ⌘. stops. With Subframe on, a dashed orange outline marks the readout region on the image. A drag inside the outline moves the region; a drag on an edge or corner resizes it. A run ends with a message in the log when the camera stops answering or when no frame arrives within a minute of the exposure's end.
- Save file (collapsed at first): the file format, automatic saving of each frame, the folder, a folder for each night, and a file prefix and object name. FITS holds the data. PNG holds the frame as displayed, at full resolution: the stretch, levels, color map and Invert, without the grid or box. Both writes the two files under one name. In Save As, a name ending in .png writes the PNG.

The image fills the middle. Scrolling (wheel or trackpad) or a pinch zooms about the pointer. A click and drag moves the frame, and a double click fits the frame to the window. Above the image sit three labeled rows. Stretch sets the curve from the black level to the white level: linear, square root, squared (which brings out the bright end), asinh, log, or histogram equalization (Hist eq, which follows the frame's histogram so that each display shade covers roughly the same number of pixels). The row also holds Smooth, a grid (lines every set number of sensor pixels, spacing adjustable) and Fit. Smooth filters the displayed image with a box (mean over a square of radius r), a Gaussian (σ in pixels) or a median (3 × 3 or 5 × 5). Smoothing applies to the display and to PNG files only; the pixel readout, statistics, source measurements and FITS files use the raw data. Range sets how the black and white levels are chosen: percentile ranges, Astro (black 2.5σ below the median background, white 10σ above it, much like zscale in DS9), min to max, or manual. Beside it, Adapt lets each new frame set its own levels with the chosen range. Fixed keeps the current levels for new frames, so frames of different exposures can be compared. Color holds the color map (gray, heat, ice and rainbow as buttons; Other opens a menu of 26 more, from DS9, matplotlib and CMasher), a color bar from the black level to the white level, and Invert. With Manual levels, a sideways drag on the bar moves both levels, an upward drag narrows the range, and a downward drag widens it. The status bar gives the position and value of the pixel under the pointer. While a source is followed, the status bar also shows its FWHM, the number to watch while focusing. At its right end a units switch sets how positions and sizes are shown: sensor pixels, microns on the sensor, or arcseconds on the sky. The units apply to the pointer position, the grid spacing, the box size, and the source's position, FWHM, profile and plot. Microns use the pixel size the camera reports (or the XPIXSZ card of an opened file). Arcseconds use a plate scale in arcseconds per sensor pixel, which the user enters beside the switch; until it is set, lengths stay in pixels. In microns and arcseconds, positions are measured from the sensor's corner. The subframe fields stay in sensor pixels, since the camera reads them that way.

The right column shows the display levels and the background, then the frame stats, box and source panels once there is something to show:

- Display levels: a histogram with the black and white levels as orange lines. Dragging a line moves that level; dragging past either end of the plot reaches beyond the plotted range, faster the farther out the pointer goes. A level set by hand switches the display to manual levels and to Fixed. Switching back to Adapt restores the last automatic range.
- Background: removes the sky background from the display, the statistics and the measurements; files keep the raw data. Uniform takes a constant, Plane a tilted plane, Quad a quadratic surface, and Mesh follows the sky box by box (as SExtractor does), interpolated between box centers. The sky keeps its median level, so the corrected frame stays in the camera's units. The corrected frame and the model are real numbers, not whole counts. The display, the pixel readout and source measurements use the real values. The statistics count the values rounded to whole ADU. The estimate works in two passes. A first mesh from sigma-clipped boxes finds the sources: 8 × 8 pixel blocks whose median stands well above it, by itself or averaged with its neighbors (which catches faint extended light), are masked with a one-block margin. Block medians ignore hot pixels and cosmic rays. The boxes are then measured again without the masked pixels, each giving a sigma-clipped mode. Boxes mostly covered by sources, or standing well above their neighbors, are rejected. The fits reject boxes more than 2.5σ from the surface and refit until none are left, and the mesh fills rejected boxes from their neighbors and median-filters the grid. The panel reports the sky level and noise, the range of the background across the frame, the fraction masked and the boxes used. Show Model displays the background itself. The box size (256 pixels to start) should be larger than the largest sources. When too few boxes are clear for Plane or Quad, the fit falls back to a plane or a flat level; the panel reports the fallback. The removal runs off the main thread; a spinner in the status bar marks a removal in progress.
- Frame stats: size, subframe origin, and the frame's minimum, maximum, mean, median, standard deviation and saturated-pixel count.
- Box: a Shift-drag on the image draws a box. The panel gives the statistics inside the box. Clear removes the box.
- Source: a click near a star or other compact source measures the centroid, FWHM, peak, sky, flux and S/N. The flux is summed in a circular aperture and the sky is the median of an annulus around it. Both are set in sensor pixels in the panel (12 pixels, and 16 to 22 pixels, to start); raising the aperture past the annulus pushes the annulus out with it. The measurement follows the source from frame to frame, with a plot of FWHM over the frames. Profile opens a window with the radial profile (each pixel's value above the sky vs. its distance from the centroid, on a linear or log scale), marking half maximum, half the FWHM, the aperture and the sky annulus. Annulus draws the aperture and the sky annulus on the image; while they are shown, a drag on any of the three circles changes that radius.

File > Open FITS (⌘O) shows a saved frame: any 2-D FITS image with BITPIX 8, 16, 32, −32 or −64, with BSCALE and BZERO applied. Values outside 0–65535, and floating-point images that run from 0 to 1, are rescaled to fill 0–65535, and the log says so. The Image menu holds Fit to Window (⌘0), Reset Display (⇧⌘R: Astro levels that adapt to each frame, linear stretch, gray, no smoothing), Show Annulus (⇧⌘A), Clear Source (⌘K) and Clear Box (⇧⌘K). When the cooler is on, quitting asks whether to warm the camera up first.

## Files

File names combine the prefix, the object, the exposure and the UTC start time, e.g. `M42_30s_20261229T034512.120.fits`. With "A folder for each night" on, the files go in a subfolder named for the local date of the evening the night began, so a night that runs past midnight stays in one folder.

The FITS files hold 16-bit unsigned data (BITPIX 16, BZERO 32768) with DATE-OBS, EXPTIME, IMAGETYP, OBJECT, INSTRUME, CAMSER, binning, subframe origin, pixel size, sensor temperature and setpoint, gain mode with gain and offset, readout speed and the SDK version. Row 0 of the camera's buffer is the first row in the file, as in the Python driver. The app shows that row at the top of the screen. DS9 and most FITS viewers put the first row at the bottom and show the frame flipped vertically. Siril reads the header's ROWORDER = 'TOP-DOWN' card and shows the frame upright.

## Apx26 notes

- The Apx26 has no shutter. Darks and biases are ordinary frames taken with the lens capped.
- The camera reports no optional hardware flags: no preview mode, window heater or 8-bit download.
- Temperatures and setpoints pass to the library in hundredths of a degree. The cooler power runs from 0 to 100.
- A full frame (6248 × 4176) takes 1.0–1.3 s to read out at the PowerSave speed.
- On 2026-12-29 all pixels read 65534 in a lit room, at exposures down to 1 ms. A frame with the lens capped has not yet been checked.

## Layout

- `Sources/CAtik`: the Atik C headers, as a Swift module
- `Sources/AtikCore`: the camera layer (SDK and simulated cameras), FITS reading and writing, statistics, star measurement and display rendering
- `Sources/AtikCamera`: the SwiftUI app
- `Sources/atikcheck`: the command-line smoke test
- `Vendor/lib`: Atik's arm64 library (from INDI's indi-3rdparty/libatik, SDK 2025.11.11) and libusb, both with @rpath install names
- `tools/make_icon.swift`: draws the app icon

For checking the layout, the app has a snapshot hook: `ATIK_SNAPSHOT=out.png` draws the window into a PNG and quits. `ATIK_SIM=1` connects the simulated camera and takes a frame, and `ATIK_OPEN=file.fits` opens a file. `App.swift` lists the other hooks.
