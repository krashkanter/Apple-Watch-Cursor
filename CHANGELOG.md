# Changelog

## Unreleased

- One guided setup on the Mac (Connect, Taps, Pointing, Try it, Go live), mirrored on the Watch with haptics.
- Pointing needs two swings from any comfortable rest instead of four matched sweeps, with live measured degrees, a hold ring, signal state and per-swing Redo. Finished swings survive a dropout.
- Taps are learned at your own pace; good taps are kept and weak ones get specific advice.
- Double taps are learned too: after six single taps, setup asks for four double taps at your normal speed. Quick pairs that blend into one vibration now switch the mouse; a burst that could be either does nothing. If your double taps can't be told apart from single taps, setup says so and asks for a slightly bigger gap instead of saving.
- Taps saved by an earlier version keep working as before, with a prompt to redo them. They are only replaced once the new ones are complete.
- Tapping or moving during "Hold still" starts that step again, so it can't make later taps seem too soft.
- The Watch keeps a local journal of why a tap did or did not count, in numbers only.
- Left and right wrists are detected. Pointing no longer skews when you face another way after setup. Profiles saved by 0.6 keep working.
- A runtime session keeps sensing with a dimmed display during setup, while the mouse is on, and for ten minutes of standby. Setup without progress lets it end after ten minutes, and so does Pause on the Watch.
- The mouse only goes live around a still arm. If the arm keeps moving, it stays off and the Watch says why.
- Long swings in the wrong direction get direction advice instead of "go further".

## 0.6.0 — Developer preview

- First public source and Mac developer package under the name Apple-Watch-Cursor (formerly WristPilot).
- Native standalone Watch app and Mac companion connected over local Bluetooth LE.
- Six-cue personal finger-to-thumb tap calibration.
- Four animated, automatically detected pointing sweeps using full 3D wrist orientation, including natural elbow-centered arcs.
- Single-tap left click, double-tap mouse-mode switching, primary-display-only control and Watch Recenter.
- One-time device trust, automatic reconnect, preview tap feedback and bounded local diagnostics.
- Setup, troubleshooting, development and hardware validation guides; MIT license.

Watch display dimming can still interrupt control. The Watch app requires development signing and installation with Xcode. The Mac developer download is ad hoc signed and unnotarized.
