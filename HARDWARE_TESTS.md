# Hardware checks

The stability changes of 2026-12-30 (commits 7d99b7b to 7544b36) were checked with the simulator only, because no camera was attached. Run these with the cameras on the powered hub. The command-line checks use `.build/release/astrocheck`, with `ASTRO_CAMERA=N` to pick a camera from the list that a bare `astrocheck` prints.

## Checks for each camera

- Press Stop at the start and in the middle of a long exposure (10 s or more). The window stays responsive, and the next exposure works.
- Close a tab during a long exposure, during a loop and while it connects. The tab goes at once. The camera opens again from the + menu.
- Quit during a loop. The app quits within a second or two.
- Unplug a camera during a long exposure and during a loop. Its tab shows a hollow dot and the other tabs keep running. Plug it in again: the same tab reconnects.
- Autosave of FITS and PNG during a loop writes one PNG for each FITS file.
- A dark on each camera: IMAGETYP, file name and the cap-the-lens note.

## Audit fixes (2027-01-02, simulator and fake GigE camera only so far)

- Replug each camera with its power on and off. If the first try fails, the log says so once and the tab reconnects by itself.
- Leave a loop or a long sequence running with the Mac idle for an hour. The Mac does not sleep and no frame is missing.
- Start a cooled ZWO's Warm Up: the setpoint rises by 5 °C per minute, and the cooler reads off at the end.
- mvBlueCOUGAR-X and Chameleon, Loop with autosave: change the gain and the exposure. The first files after each change have the brightness that matches their header. The picture pauses briefly on the COUGAR.
- mvBlueCOUGAR-X and Chameleon, Button trigger: change the gain while the camera waits. Trigger Now still gives a frame.
- Atik, ZWO and Moravian, External trigger: wait more than a minute before the signal. The frame arrives, and DATE-OBS is the time of the signal.
- ZWO, Button trigger: wait more than a minute before Trigger Now.
- Loop on the ZWO at full frame with Mesh background: the picture keeps updating.
- Save a frame to an external exFAT drive.
- Connect one camera while another of the same make loops, and while another is unplugged: the loop does not pause.
- mvBlueCOUGAR-X: pull the network cable for 10 s during a pause between exposures. The tab shows a lost camera and reconnects.
- mvBlueCOUGAR-X: change the packet size after a Button-triggered frame. The change is accepted.
- mvBlueCOUGAR-X and Chameleon: set decimation and the look-up table, then reconnect. Both settings come back.
- Atik: restart the app with the cooler on and take a frame. The header has the setpoint (SET-TEMP).
- Two ZWO cameras: each tab opens the camera with the matching serial number.
- Moravian: a saved read mode and gain are in effect after a reconnect. The log has no warning.
- Close the tab of a connected camera and choose Scan Again. The tab comes back.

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
- A loop at an exposure of several seconds returns each frame. Live reads now wait in 50 ms pieces. This is the riskiest of the changes.
- Stop in a loop at 5 s and at 30 s exposures. The tab goes idle at once, and the camera is ready again within about 0.1 s (timestamps in the log). Then a loop at 1 ms and at 10 ms, with the frame rate and the dropped count compared with the 250 ms version: they should match, and the CPU load should not rise.
- A scan during a loop shows no stall and no second tab for the same camera.
- Unplug during a loop. The tab reports the loss within a few seconds without using the CPU.
- Warm Up raises the target 5 °C per minute and ends with the cooler off. Quit and tab close with the cooler on switch it off at once.
- The setpoint shown is the value the camera applied (whole degrees, within its range).

## Atik

- A frame of a real scene, with the lens capped and then lit, has sensible counts.
- After a replug the tab connects to the same serial. With two Atik cameras, each tab keeps its own camera.
- Binning at 2×, 3× and 4×, full frame and with a subframe. Each frame is 1/k of the size in each axis, has the expected origin and keeps the unbinned mean. Note the maximum that ArtemisGetMaxBin reports for the Apx26. When the SDK refuses a binning, the app averages the frame itself.

- Stop during the download of a full frame (an Apx26 takes a second or two). The tab goes idle at once and the stopped frame never appears. Expose again at once: the next frame arrives after the old download ends (at most about 2 s) and shows the new exposure's data, not the stopped one. If the camera reports an old frame as ready, `ArtemisStartExposure` does not clear `ArtemisImageReady`, and `begin()` needs to wait for it. Try `ArtemisStopExposure` in place of `ArtemisAbortExposure` and note whether either shortens the download. Close the tab and quit during a download: the camera closes within about 2 s, and a replug finds it healthy.

## Settings and status (2026-12-30 changes)

- ZWO: set USB bandwidth 80, flip Horizontal, high-speed on and the anti-dew heater on. Quit the app, power-cycle the camera, start the app. The All camera options panel shows the same values after Connect, and the summary under its collapsed header matches. Typing 80 in the bandwidth field and pressing Return sends one value (80), not 8 then 80.
- ZWO: a camera that lacks high-speed mode or hardware binning shows those rows dimmed, with "Not supported by this camera" as the help.
- ZWO and Chameleon: run Loop with a slow hub or a low USB bandwidth setting until frames drop. The status line under Stop reads "Looping · x frames/s · frame n · dropped m" within about 2 s, and the count restarts from 0 with the next Loop.
- ZWO and Atik: the Cooling panel shows "Holding" with the target the camera applied after Cool. A setpoint typed outside the range (for the ZWO, its SDK range; for the Atik, -50 to +30 °C) is brought inside it.
- A failed Connect (unplug the 12 V supply of an Atik, or hold the camera open in another program) shows the reason in orange under the Connect button and as a banner over the image.


## Triggers, pixel depth and GPIO (2026-12-30 changes, simulator only so far)

- ZWO with a trigger port: the Trigger row lists the sources and, for External, the edge, level and polarity the camera reports (compare with `ASIGetCameraSupportMode`). A camera with no trigger port shows no Trigger row.
- ZWO, Button: Expose shows "Waiting for trigger" with Trigger Now. Pressing it starts the exposure, a frame arrives and its FITS file has TRIGGER = 'button'. Stop during the wait returns the camera to idle and the next exposure works.
- ZWO, External, rising edge: drive the trigger input from a signal generator. A frame arrives on each edge, EXPTIME matches the exposure time, and Expose 5 takes five frames on five edges. Repeat for falling edge.
- ZWO, External, level high and low: the exposure lasts as long as the level. The TRIGGER card and the COMMENT about the nominal EXPTIME are in the header. Note whether the SDK reports the frame ready at the end of the level.
- ZWO: after a trigger run, Software and Loop work again (the camera is back in normal mode), and the live stream runs at the old frame rate.
- ZWO trigger output: set pin A, high, 1000 µs delay, 5000 µs length. Check the pulse on an oscilloscope on pin A. A length of 0 switches the pin off. Quit, power-cycle the camera and start the app: the pin settings come back at connection.
- Atik with an external trigger flag: External shows no edge, level or polarity rows. Expose waits (the panel says "Waiting for trigger") until a signal arrives at the trigger input. Note which camera state the SDK reports while armed, since the app treats idle and waiting as armed. Stop disarms the camera and the next software exposure runs at once.
- ZWO RAW8: choose 8-bit, take a frame and a loop. Counts run from 0 to 255, the FITS file is BITPIX 16 with BITDEPTH 8 and PIXFMT RAW8, and the frame rate of a loop rises. Quit and start again: the choice is restored. A camera without RAW8 shows no Pixel depth row.
- Atik 8-bit: choose 8-bit on a camera whose flags report 8-bit download. The frame is the right size with counts from 0 to 255 and BITDEPTH 8. Check that the image is not scrambled (the SDK buffer is assumed to hold one byte for each pixel).
- ZWO unity gain: on a camera whose gain range reaches electrons per ADU = 1 (an ASI294 or ASI533, for example), the Gain/offset presets list Unity gain. Choosing it sets the gain and the offset the SDK reports, and the FITS EGAIN is close to 1. The ASI6200 should list no unity preset.
- ZWO fan, fan speed, power LED and USB hub reset: each appears under Other controls only on a camera that lists it, and does what its name says. The values are restored after a power cycle. Reset on the USB hub drops the camera for a moment.
- ZWO Other controls: every writable control in `ASIGetControlCaps` that has no setting above appears with the SDK's range. Setting a value outside the range is brought inside it.
- Atik GPIO on a camera with the GPIO flag: the lines listed match the SDK's line count. Before wiring anything, set a line to Out, set its level and measure the pin, then set the line to In and measure again. This checks the assumption that a set bit in the direction mask is an output. The level of an input line follows a signal applied to the pin within 2 seconds.
- Atik option table: IDs 12, 13, 15, 18, 20 and 88 appear only on cameras that have them. Setting 12, 13, 18 or 20 takes effect and reads back.

## Moravian

The backend has never run on a camera. Start with `astrocheck info` and read the capability lines against the camera's data sheet. A camera on a powered hub is the best first test.

- A scan lists the camera by its ID. With the camera open in a tab, a second scan still lists it. If the library drops an open camera from its list, the + menu and the tab still work, because the app adds open cameras back, but note it.
- Orientation. A frame of a real scene, with north known, shows the same way up as the same scene through a ZWO or Atik camera. The backend reverses the library's rows on the reading that the library's first row is the bottom of the sensor. Check also that a subframe with the origin in the top left of the sensor lands there: the library counts subframe y from the top.
- Byte order and bit depth. Counts read sensibly (a capped dark sits near the bias, `GIP_BIAS_PIXEL_VALUE`), the saturation level matches `GIP_MAX_PIXEL_VALUE` and BITDEPTH in the FITS header, and the depth follows a change of read mode and of binning.
- Binning. At 2× and 3× the frame has the full sensor width and height divided by the bin, with no black strip. The backend passes the region in unbinned pixels and expects the binned size back; if `gxccd_read_image` fails with a size error, the region is meant in binned pixels. The library's `HWBinning` and `BinningSum` ini settings decide whether binning is in the sensor and whether it sums.
- Subframe. The smallest width and height the camera takes (the backend assumes 8 pixels) and whether it keeps an exact origin.
- Gain. The register range, the dB and times-signal values against the data sheet, and EGAIN against a measured conversion gain. The library has no gain read-back, so check that the value shown is the value in effect after a reconnect.
- Read modes. The list, the noise and speed of each, and whether the default mode is the one the data sheet calls default. A read mode change changes the maximum pixel value.
- Cooling. A setpoint 20 °C below ambient is reached at the ramp rate, and the power readout follows it. What the cooler does after Warm Up reaches ambient (whether the Peltier idles or still holds the air temperature). What the camera does when the app quits or the tab closes with the cooler on: the library's ramp runs inside the library, so it may stop at release. Whether the app's guess that a cooler is on at connection (power above 5%) is right after a restart.
- Fan and window heating: each setting is audible or measurable, and a saved value returns at connection.
- Filter wheel. The ini file names appear, the wheel moves to each filter, FILTER in the FITS header matches, and Reinit reads the list again. The wheel position at connection is unknown, so the menu shows "Not set" until the first change.
- Shutter and preflash are written for cameras that report them (CCD models) and were not written with a CMOS camera in mind. Check them only if the camera reports them.
- GPS. If the camera has a module, the status line shows a fix, and DATE-OBS from `gxccd_get_image_time_stamp` is within a second of the computer clock. It is not known whether the stamp is the start or the end of the exposure; the backend treats it as the start.
- Hardware trigger, now the Trigger row of the Exposure panel (External). The exposure waits with "Waiting for trigger", a pulse starts it, a frame arrives with TRIGGER = 'external', and Stop ends the wait without hanging the window. The panel offers no Button, edge or level choice, and the old toggle in All camera options is gone.
- Stop in the middle of a long exposure (`gxccd_abort_exposure` with no download), then a new exposure: the old frame does not come back.
- Unplug during an exposure and during a loop. The tab shows a hollow dot and reconnects at replug.
- A scan with the camera open and a loop running does not disturb the loop (the app skips the driver while a camera exposes).

## mvBlueCOUGAR-X (GigE Vision)

An mvBlueCOUGAR-X102kG (serial GX030417, firmware 2.35.2054.0) ran on 2026-12-31 on a direct cable to a USB gigabit adapter. The camera holds a persistent IP of 192.168.1.28. The Mac's adapter was set by hand to 192.168.1.100 with mask 255.255.255.0.

Results:

- Aravis discovery found the camera while the Mac's adapter was still on a self-assigned 169.254.x.x address. Control timed out until the adapter had an address on the camera's subnet.
- The first connection after launch failed once with "Can't connect to device". The second attempt opened the tab.
- `astrocheck info` reports 1600 x 1104 pixels of 9.0 µm, exposure 10 µs to 20 s, gain 0 to 48 dB, the formats Mono8, Mono10, Mono12, Mono12p, Mono12Packed and Mono16, five stored settings and the sensor temperature.
- With chunk data on, the camera sends the older GigE Vision chunk layout (payload type 0x4) by default. Aravis takes no image from that layout. Exposures failed with "empty frame". Since 2dc4c09 Astrocam sets the extended-chunk bit at connection. Aravis's chunk parser cannot read this camera's ChunkExposureTime ("No device set"). Astrocam therefore uses the frame status and drops one frame after a setting change.
- Single exposures and live view work in the app and in `astrocheck`. Live view runs at 49 frames/s with 1500-byte packets. `astrocheck exptest` passes at 5, 20 and 50 ms. Mono12 and Mono16 frames arrive whole.
- Automatic packet-size negotiation gave 576 bytes on one connection and 1500 bytes on a later one. At 576 bytes the first second of full-rate streaming lost most frames. Packets of 8000 bytes fail with the adapter's MTU of 1500.
- Pulling the Ethernet cable with the tab open: the tab reports the lost camera without a hang. The tab reconnects by itself when the cable is back.

Still to run:

- With the network setting off, no Local Network prompt appears at launch. Turn the setting on: the prompt appears once, and the camera's tab opens.
- Connect by IP address to an address on another subnet: the tab explains the subnet mismatch.
- Packet size with MTU 9000 on the adapter. Run `astrocheck live 0.01 300` and watch the resent and missing counts and the frame rate.
- The software-triggered exposure at 1 ms, 100 ms and 5 s, and a 5 s exposure canceled at 1 s.
- A change of exposure or gain during live view drops the frames taken before it. The next frame shows the new setting.
- The unit and range of the gain and the black level, and whether binning needs equal x and y.
- Region, binning, stored settings and triggers.

## Aravis triggers, output line and features (2026-12-30 changes, checked against the fake camera and the simulator only)

The fake GigE camera has Line0, one edge mode and no strobe, stored settings or listed features, so everything below that needs them is untested. `astrocheck armed` runs the trigger steps from the command line.

- Chameleon, Trigger row: Software, Button and External appear, with Input 0, 2 and 3 (the camera's Line0, Line2 and Line3), Start on Edge or Level, Signal Rising or Falling, and a Delay in µs. Compare with the TriggerSource and TriggerActivation entries in wxPropView or `arv-tool features`.
- Chameleon, Software: single exposures and the 2 s, 1 s, 2 ms, 0.5 ms sequence still return each frame at its own time, as before.
- Chameleon, Button: Expose shows "Waiting for trigger" and Trigger Now. The frame arrives after the press, TRIGGER reads 'button', and Stop during the wait leaves the camera ready for a Software exposure.
- Chameleon, External, rising edge on Line0: drive the input from a signal generator. A frame arrives on each edge and Expose 5 takes five. Repeat for falling edge and for Line2 and Line3 where the camera has them. The frame's EXPTIME is the camera's chunk value.
- Chameleon, External, Delay 1000 µs: the exposure starts about 1 ms after the edge (check with the output line on a scope). Delay 0 switches TriggerDelayEnabled off.
- Chameleon, External, Level: the camera exposes from the active edge to the other (ExposureMode TriggerWidth), and EXPTIME is the pulse width. After the run, Software and Loop work again, which needs ExposureMode back at Timed.
- Chameleon, Loop with a trigger set: Loop repeats triggered exposures and the panel says the live stream is off. With Software it streams as before.
- Output line (All camera options): switch it on for Line1 with ExposureActive and check the exposure on a scope. Try Invert, Delay and Duration on cameras that list them. Note which features the Chameleon reports only after the line is an output (StrobeDelay and StrobeDuration are not available while the line is an input, so those rows may not appear). Quit, power-cycle and start: the line comes back as it was left.
- Link limit (DeviceLinkThroughputLimit, with DeviceLinkThroughputLimitMode where the camera has it): at 50 MB/s the frame rate in Mono16 falls to the limit. At the maximum the rate is back to 31 frames/s. The value returns after a power cycle.
- Black level clamp and Defect pixel correction: each row appears only if the camera has the feature. Switch the clamp off and take a dark at gain 20 dB: the mean moves. Switch defect correction off and look for hot pixels in a dark.
- Sharpness, HDR mode, Shutter mode and Test pattern appear only where the camera reports them. A test pattern is not restored at the next connection.
- Gamma (GigE and other cameras that have it): 1 is linear. A value above 1 changes the counts, the collapsed panel shows "gamma 1.4", and the value returns at connection.
- Stored settings: Load UserSet1 changes the settings and the panel reads them back. Save writes the current settings into UserSet1 (confirm first). Switch the camera off and on with Start with set to UserSet1: the settings are back. Save is disabled for Default. Check that a saved set does not leave the camera in trigger mode.

## All cameras tab (2026-12-30, simulator only so far)

- Open two or more real cameras and start Loop on each. Choose View > Show All Cameras. Each tile shows its camera's frames, and the frame rate in the header matches the rate on the camera's own tab.
- Compare the loop frame rate of each camera with the tab closed and open, at the camera's full frame size. It should not change. A ZWO or Chameleon stream at its maximum rate is the hardest case.
- Change the stretch, the levels or the color map in one camera tab: the tile follows at the next frame.
- Unplug one camera during the loop: its tile shows a hollow dot and "Not connected", and the other tiles keep running. Plug it back in: the tile resumes.
- Set a hardware trigger on one camera and press Expose: its tile reads "Waiting for trigger".
- Hide a camera in the Cameras menu and close its tab: the tile and the menu entry go away. Close the All cameras tab during a loop: no camera stops.
