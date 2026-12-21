# Pocketdive for Android

This is the private R1 viewer for Android 10 and newer. It works with the existing native host protocol. It uses a direct connection to the primary display on TCP 49721. Use trusted Wi-Fi or a private VPN. Never port-forward the host.

## Pair

1. On the Mac, choose **Settings → Advanced → Use the private iPhone app**, enable Sharing and choose **Pair iPhone app**. Those existing labels also apply to Android. The standalone Windows host can show its R1 QR with its private address and the pairing option described in [HANDOFF](../HANDOFF.md).
2. Choose **Pair a computer** and scan the private code. Camera access is only used to scan. If you already have the R1 text on the phone, **Paste R1 invitation** reads the clipboard once. Keep the code private and clear any clipboard copies. The browser QR and six-digit flow are separate.
3. Check the name and IP against your computer and save. Tap the saved computer to connect. Pinch up to 6×, drag locally or double-tap to fill or reset. Rotate to landscape for a wider view. Single taps and keyboard input send no desktop commands.
4. **Unmute** requests microphone permission. Other apps using the computer's input may hear you. **Mute** stops forwarding. Check the computer's mic indicator separately. **Disconnect**, Back or leaving the app ends the session. A paused app stops sending voice.
5. Use the menu next to a computer to forget it locally. To revoke a reusable invitation, reset the host credential following the handoff. Pair again after an address or key change.

Credentials are encrypted with an Android Keystore AES-GCM key in no-backup storage. The client checks the invitation’s SHA-256 digest of the full TLS leaf before sending the bearer, disables redirects and allows one active connection. The only messages are frame, mic, mute and 24 kHz mono signed little-endian PCM. There is no return audio. Display selection, camera forwarding, browser recovery and separate Skydive stop control require the web path.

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

On a physical Android device, check real QR focus and rotation, mic permission denial and recovery, pinch and pan, lock and network loss, audio timing, mute and computer input restoration. Confirm real speech and Windows VB-CABLE routing independently. Synthetic frames and simulated audio cannot verify either.

## Beta and Play

The home screen includes an offline sample and local privacy and license text. The sample uses the same gesture viewer as a live connection and needs no permissions. The debug instrumentation renders the empty list, pairing instructions and sample for the listing before seeding the synthetic invitation. It leaves production screenshot protection enabled.

Build the separate direct-install beta with `gradle assembleBeta` and the Play app bundle with `gradle bundleRelease`. Both outputs require signing outside the checkout. The beta uses `app.pocketdive.beta` and separate storage. No pairing information migrates between the two apps. See [Play checklist](play/checklist.md) and [listing text](play/listing.md).
