# Pairhop XR for Android

Pairhop XR is a private R1 display viewer for Android 10 and newer. On Android XR it opens in a resizable 2D Home Space window. Resize or move the window with the system controls. On phones and tablets, rotate to landscape for a wider view. Use trusted Wi-Fi or a private VPN to reach the native host directly on TCP 49721. Never port-forward the host.

## View and talk

- **Both** fits the main and second displays side by side in a single image when **Share a second display** is enabled on the Mac. With that setting off, a single-display Mac, or an older host, **Both** shows the main display. **Main** focuses on the primary display.
- **Fit**, **+**, and **−** work with standard XR selection, a pointer, or keyboard focus. You can also pinch up to 6×, drag to pan, or double-tap to fill or reset on a touchscreen. Single taps on the image and keyboard input never send desktop commands.
- **Unmute** asks for microphone access. The mint **Sending mic audio** status reports the Android microphone. Check Skydive’s Listening state on the Mac. **Mute** stops forwarding. The display stays awake while the live viewer is in the foreground. **Disconnect**, Back or leaving the app ends the session. The app also mutes when it pauses or loses foreground focus.

## Pair

1. On the Mac, choose **Add Pairhop XR** on the paired iPhone card if available, or choose **Settings → Advanced → Use Pairhop XR or the iPhone app**. Turn on **Share a second display** if you want to share both screens, then enable Sharing and choose **Pair a device**. The second display setting starts off on each Mac app launch and can only be changed while Sharing is off. When enabled, anyone with a valid private invitation can request both displays. The standalone Windows host can show its R1 QR with its private address and the pairing option described in [HANDOFF](../HANDOFF.md).
2. Choose **Pair a computer → Scan QR code**, allow camera access and aim at the private code on the Mac. Pairhop XR tries the rear camera first, then other cameras exposed to it by Android. If a camera cannot open, retry scanning or use **Paste R1 invitation**. If your updated Mac app offers **Copy R1 invitation**, it puts the text on the Mac’s clipboard only. **Paste R1 invitation** reads the clipboard of the Android device running Pairhop XR. Use your own private transfer method if you already have one, or scan the Mac’s QR code. Pairhop XR reads one clipboard item when you choose Paste. If Pairhop XR loses focus while scanning, choose **Scan QR code** again. Keep the code private and clear any clipboard copies. The browser QR and six-digit flow are separate.
3. Check the name and IP against your computer and save. Select the saved computer to connect. To add another computer, return to the list and select **Pair a computer** again.
4. Use the menu next to a computer to forget it locally. To revoke a reusable invitation, reset the host credential following the handoff. Pair again after an address or key change. If the app can’t read saved computers, first unlock your device and choose **Retry**. If that fails, **Reset saved computers** removes all local invitations after confirmation so you can pair again.

Credentials are encrypted with an Android Keystore AES-GCM key in no-backup storage. The client checks the invitation’s SHA-256 digest of the full TLS leaf before sending the bearer, disables redirects and allows one active connection. The only messages are frame, mic, mute and 24 kHz mono signed little-endian PCM. **Both** requests a single JPEG with `{"op":"frame","text":"pair"}`. **Main** uses the original `{"op":"frame"}` request. There is no return audio. Camera forwarding, browser recovery and separate Skydive stop control require the web path.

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
python3 check-demo.py
```

On an XR headset, check Home Space launch, resizing, controller or hand selection, camera access and QR scan, paste pairing, and the window losing focus during voice. On a physical Android phone, check real QR focus and rotation, mic permission denial and recovery, pinch and pan, lock and network loss, audio timing, mute and computer input restoration. Confirm real speech and Windows VB-CABLE routing independently. Synthetic frames and simulated audio cannot verify either.

## Beta and Play

The home screen includes an offline two-display sample and local privacy and license text. The sample uses the same gesture viewer as a live connection and needs no permissions. The debug instrumentation renders the empty list, pairing instructions and sample for the listing before seeding the synthetic invitation. It leaves production screenshot protection enabled.

Build the separate direct-install beta with `gradle assembleBeta` and the Play app bundle with `gradle bundleRelease`. Both outputs require signing outside the checkout. The beta uses `app.pocketdive.beta` and separate storage. No pairing information migrates between the two apps. See [Play checklist](play/checklist.md) and [listing text](play/listing.md).
