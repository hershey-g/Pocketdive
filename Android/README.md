# Pairhop for Android

Pairhop is a private R1 display viewer for Android 10 and newer. On Android XR it opens in a resizable 2D Home Space window. Resize or move the window with the system controls. On phones and tablets, rotate to landscape for a wider view. Use trusted Wi-Fi or a private VPN to reach the native host directly on TCP 49721. Never port-forward the host.

Away from home? Use a private VPN that lets this device reach the address in your invitation. The app does not set up a VPN, and you should not count on the Mac to tell it about other addresses.

## View and talk

- **Both** fits the main and second displays side by side when the Mac has **Share a second display** enabled. Choose **Main** or **Second** for one display. Second is available when the 0.4 Mac host reports a second display. Both and Main are also available on legacy hosts. If a second display cannot be captured, Pairhop shows Main until you select Second again.
- **Open second window** puts Main and Second in their own system windows on XR devices that support freeform windows. Move and resize them independently. Pairhop restores both windows and their zoom for this computer when a second display is already shared. The system manages window placement. On other devices, choose **Second** or **Both** in the viewer.
- **Fill** fills the workspace with the selected display. Pairhop remembers the layout and zoom for each saved computer. **Fit** restores the full frame. Zoom with **+** and **−**, pinch or scroll. Drag to pan. A tap only shows the controls and never clicks on your Mac. Double-tap to toggle fit and your previous zoom, and swipe sideways while fitted to switch displays in a single window. All gestures stay on this device.
- The controls fade after three idle seconds. Tap the desktop or select **Controls** to show them. The mic control and **Disconnect** stay available. The millisecond figure is the most recent smoothed frame request/response time, including the host’s capture and JPEG encoding.
- **Unmute** asks for microphone access. The teal **Sending mic audio** status reports audio from the XR device’s selected microphone. With an updated Mac, a separate Skydive status shows idle, starting, listening or that you need to check the Mac. Pairhop sends mic audio and a viewer device label to the host. While Skydive is starting, the status says it is not listening yet. The mic mutes when the main window loses focus, including to the second window, and stays muted until you choose **Unmute**. It does not automatically tell Skydive you are wearing a headset. Say that explicitly if it matters to your request. The app gives Skydive 20 seconds after the mic starts before showing “Check Skydive on Mac”. Listening confirmation appears immediately.
- The viewer tries to reconnect up to three times after a temporary failure while it is in the foreground. It reconnects muted. **Disconnect**, Back or leaving the app ends the session and stops retries. A rejected invitation requires you to pair again. The screen stays awake during foreground viewing.

## Loading and the session notification

A moving bar shows while the app connects, reconnects or waits for the first picture. It has no percentage.

While a session is live, one ongoing notification shows **Connecting**, **Loading desktop**, **Reconnecting** or **Connected**, the mic state and the Skydive status. It never shows the computer’s name or address. **Disconnect** ends the session. **Mute** appears only while mic audio is being sent, and nothing in the notification can turn the mic on. Opening the notification shade usually takes focus from Pairhop, which already mutes the mic. If the connection drops or a retry is due while the shade has focus, the session ends instead of reconnecting. The notification is removed when the session ends, including when you leave the app. It does not keep a session running in the background.

On Android 13 and newer, choose **Allow session notification** on the screen before **Start session**. Everything else works if you don’t.

## Viewing only, and display requests

This Android version only views your Mac. It has no remote pointer, trackpad or keyboard, in either window, and it never asks the Mac for control. Pinch, scroll, drag and double-tap change only the picture on this device. Display choice, voice and Skydive status work as described above. Display requests still require approval on the Mac.

Use **Share second** to ask for your Mac’s physical second display or **Add virtual** to ask for a virtual display. Approve the request on the Mac, then choose **Second**, **Both** or **Open second window**. With a second display already shared, **Use physical** or **Use virtual** requests a replacement for the same slot. Approve each switch on the Mac. Update the Mac companion if these actions are unavailable.

## Pair

1. On the Mac, choose **Private app sharing** from the Pairhop menu. Turn on **Share a second display** if you want to share both screens, then turn on **Sharing** and choose **Pair a device**. The second display setting starts off on each Mac app launch and can only be changed while Sharing is off. When enabled, anyone with a valid private invitation can request both displays. The standalone Windows host can show its R1 QR with its private address and the pairing option described in [HANDOFF](../HANDOFF.md).
2. Choose **Pair a computer → Scan QR code**, allow camera access and aim at the private code on the Mac. Pairhop tries the rear camera first, then other cameras exposed to it by Android. If a camera cannot open, retry scanning or use **Paste R1 invitation**. If your updated Mac app offers **Copy R1 invitation**, it puts the text on the Mac’s clipboard only. **Paste R1 invitation** reads the clipboard of the Android device running Pairhop. Use your own private transfer method if you already have one, or scan the Mac’s QR code. Pairhop reads one clipboard item when you choose Paste. If Pairhop loses focus while scanning, choose **Scan QR code** again. Keep the code private and clear any clipboard copies. The browser QR and six-digit flow are separate.
3. Check the name and IP against your computer and save. Select the saved computer, choose whether to **Start with mic on**, then choose **Start session**. The mic choice defaults to off and is saved per computer. A network retry always reconnects muted. To add another computer, return to the list and select **Pair a computer** again.
4. Use the menu next to a computer to forget it locally. To revoke a reusable invitation, reset the host credential following the handoff. Pair again after an address or key change. If the app can’t read saved computers, first unlock your device and choose **Retry**. If that fails, **Reset saved computers** removes all local invitations after confirmation so you can pair again.

Credentials are encrypted with an Android Keystore AES-GCM key in no-backup storage. The client checks the invitation’s SHA-256 digest of the full TLS leaf before sending the bearer, disables redirects and allows one active connection. Legacy sessions send frame, mic, mute and 24 kHz mono signed little-endian PCM. Updated hosts advertise Pairhop requests for display sharing on the authenticated connection. Frame requests select `pair`, `main` or `second`, with a `-detail` suffix for higher-resolution frames while zoomed. **Both** returns a single combined JPEG. A 0.4 host prefixes each JPEG with `XR1:1` or `XR1:2` to report available displays. A frame request identifies the viewer as `aura` for the Aura compute puck and `android` elsewhere. If the connection drops during a detail request, the viewer reconnects using normal-resolution frames. There is no return audio. Camera forwarding, browser recovery and separate Skydive stop control require the web path.

## Build and verify

Open this directory as a standalone Android project. The tested toolchain uses Gradle 9.3.1, JDK 25, Android SDK 36 and Android Gradle Plugin 9.1.1. No wrapper binaries or signing credentials are included. With Gradle on PATH, run from this directory:

```sh
gradle assembleDebug testDebugUnitTest lintDebug
```

The debug APK is in `build/outputs/apk/debug/`. The optional host test skips unless POCKETDIVE_DEMO points to a local helper. On a Mac with TCP 49721 free, use the synthetic host first. The test starts and stops the helper itself and keeps its invitation in memory.

```sh
mkdir -p ../.build
(cd ../Host && go build -o ../.build/demo .)
export POCKETDIVE_DEMO="$PWD/../.build/demo"
gradle testDebugUnitTest --rerun-tasks
```

For the emulator check, use a disposable emulator with an empty app vault and no real audio input. Set ANDROID_SERIAL to that emulator. Build both APKs, load them on that emulator and allow the simulated microphone. The script uses adb reverse for loopback, writes the disposable invitation to app-private storage and removes the forwarding rule on exit. The instrumentation reads and deletes the fixture, verifies encrypted storage and exercises JPEG, mic, mute, disconnect, reconnect and backgrounding.

```sh
gradle assembleDebug assembleDebugAndroidTest
adb install -r build/outputs/apk/debug/Pocketdive-debug.apk
adb install -r build/outputs/apk/androidTest/debug/Pocketdive-debug-androidTest.apk
adb shell pm grant app.pocketdive android.permission.RECORD_AUDIO
# Android 13 and newer. Without it the notification checks are skipped.
adb shell pm grant app.pocketdive android.permission.POST_NOTIFICATIONS
python3 check-demo.py
```

On an XR headset, check Home Space launch, independent resizing of Main and Second, controller or hand zoom and pan in each window with nothing moving on the Mac, switching between physical and virtual displays, camera access and QR scan, paste pairing, and focus loss during voice. On a physical Android phone, check real QR focus and rotation, mic permission denial and recovery, pinch and pan, lock and network loss, audio timing, mute and computer input restoration. Confirm real speech and Windows VB-CABLE routing independently. Synthetic frames and simulated audio cannot verify either.

## Beta and Play

Build the separate direct-install beta with `gradle assembleBeta` and the Play app bundle with `gradle bundleRelease`. Both outputs require signing outside the checkout. The beta uses `app.pocketdive.beta` and separate storage. No pairing information migrates between the two apps. See [Play checklist](play/checklist.md) and [listing text](play/listing.md).
