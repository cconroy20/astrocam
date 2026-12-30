# Hardware checks

The stability changes of 2026-12-30 (commits 7d99b7b to 7544b36) were checked with the simulator only, because no camera was attached. Run these with the cameras on the powered hub. The command-line checks use `.build/release/astrocheck`, with `ASTRO_CAMERA=N` to pick a camera from the list that a bare `astrocheck` prints.

## Checks for each camera

- Press Stop at the start and in the middle of a long exposure (10 s or more). The window stays responsive, and the next exposure works.
- Close a tab during a long exposure, during a loop and while it connects. The tab goes at once. The camera opens again from the + menu.
- Quit during a loop. The app quits within a second or two.
- Unplug a camera during a long exposure and during a loop. Its tab shows a hollow dot and the other tabs keep running. Plug it in again: the same tab reconnects.
- Autosave of FITS and PNG during a loop writes one PNG for each FITS file.
- A dark on each camera: IMAGETYP, file name and the cap-the-lens note.

## Two cameras of the same make

- Two tabs of the same make loop at once without errors.
- Plug a second camera of the same make in while the first loops. It appears after the loop stops, and its tab is the right camera (compare the serial).
- Swap the two cameras between hub ports and replug them. Each tab reconnects to its own camera.

## Chameleon

- `astrocheck exptest 2 0.002 0.5 1 0.02`: each exposure returns at its own time.
- With `ASTRO_DEBUG=1`, a run of exposures prints no "dropped frame" lines and the log shows no chunk-value warning.
- A loop at 10 ms for a minute, with exposure changes and gain slider drags, never goes blank. The frame rate holds near 31 frames/s in Mono16.
- A change of pixel format or mirroring during an exposure shows the message to stop the exposure first.
- An exposure aborted early, followed by a new one, does not return the old frame.

## ZWO

- A loop at 1 s, then 10 ms, then 1 s labels each frame with the exposure it was taken at. The frames just after a change are held back, and none is stale.
- A loop at an exposure of several seconds returns each frame. Live reads now wait in 250 ms pieces. This is the riskiest of the changes.
- A scan during a loop shows no stall and no second tab for the same camera.
- Unplug during a loop. The tab reports the loss within a few seconds without using the CPU.
- Warm Up raises the target 5 °C per minute and ends with the cooler off. Quit and tab close with the cooler on switch it off at once.
- The setpoint shown is the value the camera applied (whole degrees, within its range).

## Atik

- A frame of a real scene, with the lens capped and then lit, has sensible counts.
- After a replug the tab connects to the same serial. With two Atik cameras, each tab keeps its own camera.
- Binning at 2×, 3× and 4×, full frame and with a subframe. Each frame is 1/k of the size in each axis, has the expected origin and keeps the unbinned mean. Note the maximum that ArtemisGetMaxBin reports for the Apx26. When the SDK refuses a binning, the app averages the frame itself.

## Settings and status (2026-12-30 changes)

- ZWO: set USB bandwidth 80, flip Horizontal, high-speed on and the anti-dew heater on. Quit the app, power-cycle the camera, start the app. The All camera options panel shows the same values after Connect, and the summary under its collapsed header matches. Typing 80 in the bandwidth field and pressing Return sends one value (80), not 8 then 80.
- ZWO: a camera that lacks high-speed mode or hardware binning shows those rows dimmed, with "Not supported by this camera" as the help.
- ZWO and Chameleon: run Loop with a slow hub or a low USB bandwidth setting until frames drop. The status line under Stop reads "Looping · x frames/s · frame n · dropped m" within about 2 s, and the count restarts from 0 with the next Loop.
- ZWO and Atik: the Cooling panel shows "Holding" with the target the camera applied after Cool. A setpoint typed outside the range (for the ZWO, its SDK range; for the Atik, -50 to +30 °C) is brought inside it.
- A failed Connect (unplug the 12 V supply of an Atik, or hold the camera open in another program) shows the reason in orange under the Connect button and as a banner over the image.

