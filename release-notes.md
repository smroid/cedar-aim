# Cedar Aim Release Notes

## 1.3.7 (build 41)

Changes since 1.3.6 (build 40).

### Internal

- Upgraded to Flutter 3.50.2.

## 1.3.6 (build 40)

Changes since 1.3.5 (build 39).

### Goto

- "End goto" and "Re-align" are now icons (a raised hand, and a bullseye with
  a target cross) with small legends.

### Alignment

- In the setup align flow, once you tap the object your scope is pointed at,
  the "3. Tap object scope is pointed at" instruction is replaced by a
  "Re-align" icon. Tapping it re-finds the object near where you tapped and
  re-aligns on its current position, confirming with a message naming the
  object.

## 1.3.5 (build 39)

Changes since 1.3.4 (build 38).

### Display

- Text size is no longer affected by the phone's system font-size setting;
  it's controlled only by the app's own text size.
- Pinching to change text size now responds immediately and needs a smaller
  pinch.

### Fixes

- Fixed Bluetooth connections dropping and reconnecting every 50 minutes.
- The shutdown menu item now names the device it shuts down.

## 1.3.4 (build 38)

Changes since 1.3.3 (build 37).

### Fixes

- Fixed "Re-align" not responding to taps during a goto.

## 1.3.3 (build 37)

Changes since 1.3.2 (build 36).

### Fixes

- Fixed the menu closing immediately after opening on iOS.
- Widened the area along the screen edge where swiping opens the menu.

## 1.3.2 (build 36)

Changes since 1.3.1 (build 35).

### Connections

- When the device has joined a WiFi network, the Connection dialog's WiFi
  label now shows that network's name instead of always showing the device's
  own hotspot name.
- When the app reconnects, it now uses the device's reported WiFi mode in
  preference to the last saved one, which could be out of date.

### Fixes

- Fixed the "Send to support" button on iOS.

## 1.3.1 (build 35)

Changes since 1.3.0 (build 34).

### IMU calibration

- Added a Reset button to the IMU calibration display.

### Connections

- The Connections dialog now shows each connected client's device model
  (e.g. "iPhone", "Moto G5, Pixel 8") instead of just a count, for clients
  that report one.

## 1.3.0 (build 34)

Changes since 1.2.7 (build 33).

### WiFi connection handling

- Reworked how the app finds and reconnects to the device over WiFi: device
  identity and transport (WiFi vs. Bluetooth) are now tracked more reliably,
  with automatic one-time migration of existing saved settings.
- Added a `setCedarHostResolver` mechanism so products built on Cedar Aim
  (such as Hopper) can supply their own device-discovery logic. DIY Cedar
  itself is unaffected: it continues to use the device's fixed access-point
  address.
- Fixed several cases where the app could stall while reconnecting instead
  of promptly reporting a connection failure.

## 1.2.7 (build 33)

Changes since 1.2.6 (build 32).

### Fullscreen (web and Android)

- Added a fullscreen toggle button on web, mirrored opposite the drawer
  button, hidden automatically in standalone/PWA mode where browser bars
  are already removed.
- Added an iOS/iPadOS guidance dialog on web: since WebKit blocks the
  Fullscreen API there, the app now guides users to Add to Home Screen
  for edge-to-edge display instead.
- On Android, if the system status/navigation bar is swiped into view
  while the app is fullscreen, the fullscreen button now reappears as a
  way back to fullscreen, instead of requiring a long-press on the main
  display.

### Night vision theme

- Fixed scroll bar thumbs showing in the default (non-red) color instead
  of the night vision theme's red palette.

## 1.2.6 (build 32)

Changes since 1.2.4 (build 30).

### Drawer and connection management

- Reorganized the drawer: connection-related items (WiFi, Bluetooth pairing,
  paired devices, connection status) are now grouped under a new "Connection"
  sub-menu, below System.
- Bluetooth pairing control and paired-device management are now reached via
  a single "Bluetooth" item that opens a dialog, instead of two separate
  top-level items.
- The Bluetooth dialog now shows this device's current pairing status
  (Android only).
- Moved the "Connections" (active client count) view from the About screen
  into the Connection sub-menu, and clarified that it shows clients
  connected to the device, not this app's own connection.
- Added a connection status line (Android only) showing whether this device
  is currently connected via WiFi or Bluetooth. Tapping it opens a dialog to
  switch transports, or to pair over Bluetooth if not already paired.
  Switching to WiFi from Bluetooth re-enables the WiFi access point if
  needed, with a confirmation warning that you may need to reconnect to it
  in your mobile device's WiFi settings.

### Bluetooth reliability

- Fixed a bug where reconnecting to the same Bluetooth device (e.g. from the
  connection recovery dialog) could reset the reconnect backoff and cause
  more aggressive, less reliable re-pairing attempts.
- Increased the Bluetooth connection timeout so a slow-but-successful
  connection (e.g. right after the WiFi access point is disabled) is no
  longer abandoned and orphaned.

## 1.2.4 (build 30)

Changes since 1.2.3 (build 29).

### System status

- Added a CPU/thread usage report, accessible via a button in the load average
  dialog.

## 1.2.3 (build 29)

Changes since 1.2.0 (build 26).

### Image saving

- Saving an image now shows a confirmation snackbar.

## 1.2.0 (build 26)

Changes since 1.1.3 (build 25).

### Goto and navigation

- Implemented an alt-az goto variant.
- The goto dialog now preserves your target when switching between RA/Dec
  and alt-az entry.
- Azimuth is now shown using 16-point compass directions (e.g. "NNE")
  instead of degrees alone.
- The RA/Dec navigation button is now always shown in a consistent place,
  fixing cases where it could disappear or appear twice depending on
  focus/alignment skip settings.
- RA/Dec entry is no longer an advanced/expert-only feature.

### Preferences and UI

- Detection sensitivity is now adjustable via a slider, and is expert-only.
- Preference item labels are now tappable, not just their controls.
- Several preference items switched to a segmented-button style control.
- Various DIY-device visibility checks were simplified to rely on whether
  the corresponding UI implementation is actually available.

### Image saving

- Saved images now go to local device storage.
- Added iOS-specific settings for saving images locally.
- Saved image filenames now start with `cedar_img_`.

### Other fixes

- Fixed a menu sizing/visibility issue on iOS.
