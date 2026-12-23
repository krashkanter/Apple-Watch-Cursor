# Troubleshooting

## The pointer freezes when the Watch dims

During setup, while the mouse is on, and for up to ten minutes of standby, the Watch app requests a physical-therapy extended runtime session so sensors and Bluetooth can continue with a dimmed display. It ends on pause, disconnect or finish, after ten minutes of setup without progress, and watchOS stops it after one hour. watchOS only allows it to start while the app is active, and may refuse or end it. If the Mac shows **Watch asleep**, raise your wrist or tap the Watch screen; setup continues by itself. After ten idle minutes in standby it ends to save battery; raise your wrist to continue.

## The Watch will not connect

Allow Bluetooth on both devices and open both apps. Mac Bluetooth advertising starts automatically; check **Start Bluetooth** if stopped. On Watch use **Connection / Connect to Mac → Find Mac** if needed. Click **Trust this Watch** on Mac once. Do not look for a pairing code.

Automatic reconnect resumes when the preferred Mac returns. **Disconnect** on Watch intentionally stops retries until Find Mac is selected again. **Forget Watch** on Mac revokes trust and requires approval again. A reconnect leaves live mouse control off.

For installation failures, check the physical Watch destination, Xcode device support, development team, identifiers, Developer Mode and device pairing. Keep the Watch awake/unlocked and the paired iPhone nearby and USB-connected when required by the development connection. Wi-Fi can help Xcode device discovery; the app's runtime transport is Bluetooth LE.

## A pointing swing is not accepted

Read the orange line: it says what was measured. Swing the whole forearm from your elbow, past the number shown, then come back. If you are told the hold is shaky, rest your elbow on the desk; the limit also relaxes after three and six seconds. If the two swings are "too close", make the right swing flatter. A rejected swing never erases a finished one or the saved mapping.

## Double tap does not switch the mouse

Open setup on the Mac, choose **Redo taps** and double-tap at your normal speed when asked. Taps saved before double taps were learned keep working, but only recognize pairs roughly 0.7 to 0.8 seconds apart. Keep the arm still: a shake while the wrist turns never counts. Very quick pairs, under about 0.3 seconds apart, look too much like a single tap to be safe, so setup asks for a slightly bigger gap. Double-tapping much slower than you taught it gives two clicks instead.

`tap-events.json` in the Watch app's Documents folder says why each tap did or did not count, with strengths and timing.

## The Watch detects taps but Mac does not click

First enable **Practice in preview** and check whether the dot flashes red and the received-tap counter increases. That feedback is independent of Accessibility and live input authorization.

If taps arrive, turn Practice off, grant Accessibility and double finger tap to enter mouse mode. Wait for centering and fresh wrist data. A single click has about a half-second delay because a second tap may change the gesture into a mode toggle. Double taps intentionally produce no clicks.

If taps do not arrive, check connection state and Watch display wakefulness. If taps are not detected on Watch either, refit the strap and redo the tap setup. Raw acceleration sampling must remain fast enough; the app reports sensor-rate problems.

## Directions or sensitivity feel wrong

Redo pointing from **Open setup…**. It learns signs and range, then clears manual flips and resets the speed. Use **Reverse left/right**, **Reverse up/down**, or the **Up/down speed** slider for subsequent adjustment. **Recenter** resets neutral, not the axis mapping; hold still while it finds center.

Only the primary display is controlled. Moving the hardware mouse to another display does not change that target.

## Pause, reset and remove

Use Pause on Mac, Watch or the Mac menu bar. Escape pauses while the Mac app is focused. Watch Pause stops sensors; **Get ready** resumes them. Mouse control starts off after a restart/reconnect.

To reset connection trust, use **Forget Watch** on Mac, then reconnect and approve. To replace calibrations, rerun them; failed attempts retain the previous working profile.

To uninstall, quit the Mac app, remove it from Applications (or its local build folder), delete the Watch app, and remove its Accessibility entry in System Settings. Delete `~/Library/Application Support/Apple-Watch-Cursor` to remove Mac journals. Legacy prototype journals may remain in `~/Library/Application Support/WristPilot`.

Calibration and trusted-device settings are stored in the app's local preferences under its bundle identifier. For the shipped legacy Mac identifier, an optional full preference reset is:

```sh
# Quit the Mac app first. This clears calibration, trust, and settings.
defaults delete dev.yiheng.wristpilot.mac
```

Use your own identifier if you changed it. Removing the Watch app removes its app data, including the locally stored motion recordings.

## Reporting a problem

[Open a GitHub issue](https://github.com/intelc/Apple-Watch-Cursor/issues) with app version, device/OS versions, exact step and observed message. Include whether waking the display resumes motion. Do not post device identifiers, provisioning profiles, signing files or raw personal recordings. For security-sensitive details follow [SECURITY.md](../SECURITY.md).
