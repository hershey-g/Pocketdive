# Pairhop 0.5.3 · Developer handoff

Start with the [Mac menu](README.md). The phone browser handles viewing, the camera and the microphone on iPhone. The menu app owns the WebRTC session, display list, floating camera and voice routing. The native iPhone viewer is optional. [Connection paths](ARCHITECTURE.md) explains the differences.

## 1. Get a working tree

Clone [Pairhop](https://github.com/hershey-g/pairhop) or your fork.

```sh
git clone https://github.com/hershey-g/pairhop.git
cd pairhop
```

If you prefer to build without Git, download the [source ZIP](https://github.com/hershey-g/pairhop/archive/refs/heads/main.zip) from GitHub into an empty folder. In Terminal, run these commands from that folder.

```sh
unzip pairhop-main.zip
cd pairhop-main
```

The archive has no Git metadata. You can build and test it directly. For a Git checkout, branch from main with `git switch -c feature/my-change`. See the [contribution guide](CONTRIBUTING.md) before sharing changes.

The app IDs, Keychain services, signing identifiers, URL scheme and stored defaults keep their Pocketdive names, so installs keep working after the Pairhop rename. Clients from before the Pocketdive IDs may need new device pairing, login preferences and privacy approvals. Keep the old Keychain entries private. No automatic credential migration runs.

## 2. Build without sharing the Mac

Use Apple silicon, macOS 14 or newer, the macOS Command Line Tools and Go 1.26.12 or newer. Only native iOS development needs full Xcode. See the [web guide](Web/README.md) for the browser client and menu integration tests. The phone deployment target is iOS 18. For the simulator install an iPhone runtime in Xcode.

```sh
xcrun --sdk macosx --show-sdk-path
go version
bash setup-mac.sh
```

Both executables target Apple silicon and macOS 14. The build checks the architecture and deployment target in each Mach-O file to catch linker defaults from newer SDKs. The script verifies Go modules, tests and vets the host and builds **Pairhop.app** and **Pairhop-Mac.zip** in `dist/release.*/`. It verifies the extracted app signature and checks that the original microphone terms are present and no installer is packaged. Look for **PASS**. The self-test checks the simulated QR permission gate, menu sizing, icon, license, native pairing and the browser voice bridge on loopback ports 49721 and 49877. It leaves the Mac’s software, permissions, audio routing and login settings alone. A driver detection result of false is expected on a fresh Mac.

The build fetches [BlackHole 2ch 0.7.1](https://existential.audio/downloads/BlackHole2ch-0.7.1.pkg) over HTTPS and verifies the pinned SHA-256 and upstream Apple installer signature. For offline builds set `BLACKHOLE_PKG` to the absolute path of that original package. If upstream changes, verify its signature and review the terms before updating the package and license pins. Keep the binary out of Git. The user’s Mac independently downloads the pinned original only if voice setup is requested. Check the [release checklist](RELEASING.md) before distributing anything.

The default development signature is ad hoc. An updated binary can lose access even if an older copy appears enabled in System Settings. Use a consistent Apple signing identity across builds with `POCKETDIVE_SIGNER="Apple Development: …" bash setup-mac.sh` and the exact identity from `security find-identity -v -p codesigning`. See [Apple’s explanation of code identity](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/). For a public release the app still needs Developer ID signing and notarization. Do not disable Gatekeeper. If a synced folder adds Finder metadata to a loose copy, extract the ZIP directly into Applications.

**Optional simulator demo** — From the source root run `bash Demo.command`. The script builds the standalone helper on first use and launches a synthetic desktop. Press Return in that terminal to end the demo. Its localhost invitation is temporary. Use it to test layout and gestures without granting desktop permissions. Stop it before running another self-test. After Go changes, rebuild the helper with `(cd Host && go build -trimpath -o ../PairhopHost-Mac .)`.

## 3. Run the Mac menu app

1. Quit older copies, move Pairhop.app to Applications and open it. Click the parachute if needed. **Open ChatGPT** points to Skydive when it isn’t running. Start with Skydive muted, a physical microphone as Mac input and your usual speakers as output.
2. Allow **Screen Recording**. Reopen Pairhop if macOS asks. On a Mac missing the virtual microphone, **View license** expands the original text. **Agree & Install** downloads the signed driver directly from the publisher and requests administrator approval for just that signed component. Save work before restarting. **Continue without voice** keeps viewing and the camera available.
3. Allow **Accessibility** to sync Skydive’s microphone. This grants broad access. If the menu stalls on either grant, verify the corresponding Privacy & Security pane. For a stale beta entry, remove only Pairhop from that pane with **−**, use **+** to select the current copy in Applications and turn it on. The two switches under **Settings → Advanced** default to on. One changes the Mac input while unmuted, the other syncs Skydive’s mic using English button labels and may press Control–Space to reveal Skydive. An unmute from a connected iPhone or private viewer instead brings Skydive to the front if it has no mic button, presses **Session → Show Composer** if offered, and otherwise **Session → Start Voice**. A voice started that way is ended with **Session → Stop Voice** on mute, disconnect, a lost input or a startup timeout. The Mac mic stays held while that item is still enabled. A voice you started yourself is left alone. So is a confirmed voice after you change the Mac input. Starting voice without a Skydive window needs macOS 14.2 or later. If Pairhop restarts during a voice it started, stop it in Skydive. Leave **Open at login** off during development.
4. With setup complete, click the menu icon, scan the code with the iPhone camera and tap the link. Enter the phone’s six digits in the Mac menu and click **Connect my phone**. First test a wrong answer and dismissing the menu. Both must require a new scan. Verify that the menu closes before capture, the main display appears and every connected display can be viewed. Verify a switch both ways. Test pinch, pan and double-tap without moving the Mac pointer.
5. With the Skydive window closed, unmute from the phone and confirm that Skydive comes forward. Mute immediately. Check that **Session → Stop Voice** becomes disabled, the Mac input returns and the next unmute starts again. Then check **Camera**, flip, hide, **Unmute**, **Mute** and **Close**. Check the Mac input, wait for Skydive to show Listening, then speak. On Mac 0.5.3 and later the phone meter follows audio the Mac submits to BlackHole. On older Macs it shows the phone’s outgoing audio. The Skydive indicator is separate. Verify it follows a full sentence after a pause, including with the camera on. Tap **Stop listening** while speaking, then repeat while muted. Confirm that the microphone stays off and the camera and display stay connected. Test a stop during startup. Verify input restoration after confirmed mute, disconnect, screen lock and sleep. Check Skydive manually if its button cannot be found.
6. For the alternate desktop website or private viewer, end the current connection and use **Settings → Advanced**. Only one helper can run at a time. The [web guide](Web/README.md) explains browser approval. For a private viewer, choose **Use Pairhop XR or the iPhone app**, turn on **Sharing**, then choose **Pair a device**. To allow any device with an R1 invitation to request the main display and the first extended display together, turn on **Share a second display** before turning on **Sharing**. The option starts off each time you open the Mac app.

   Choose **Pairhop XR** from the main Pairhop menu, including when an iPhone is paired and idle. Confirm a live iPhone session or an in-progress reconnect takes priority. Turn on **Sharing** to open the QR. Use **Copy R1 invitation** only for local paste. Close the menu and verify local paste still works. Reopen **Pair a device** to see the QR again. The copy expires after one minute, when sharing stops, or when you choose **Clear clipboard copy**. Verify that a newer clipboard item stays in place. Turn off **Sharing** or choose **Back to paired iPhone** to resume the iPhone listener without a new pairing. Confirm that closing the menu before starting Sharing also resumes the listener.

### Test cellular on an enrolled Mac

Follow [the Cloudflare setup](Web/README.md#cloudflare-turn) once per beta Mac. Scan from Wi-Fi, then switch off Wi-Fi on the phone while keeping the same browser tab active. Keep the Mac physically secure, awake and unlocked. If the connection drops, expect capture to pause and return automatically once the phone tab is visible and service is available. Confirm the same tab still shows both screens and rotates without reconnecting. Check the selected route in the test harness. Confirm that voice and camera remain off after reconnection, enable them again and verify that both work. Repeat with a phone lock longer than two minutes and a phone tab reload. End the session on each side in separate tests and confirm the old QR fails. Only new QR pairing and individual connection attempts have deadlines.

## 4. Optional native iPhone app

Open `Pairhop.xcodeproj` in Xcode. Add your Apple Account under Xcode Settings → Apple Accounts. In the Pairhop target’s Signing & Capabilities panel choose your team, keep automatic signing on and replace the placeholder bundle identifier with a unique identifier you control. Keep that identifier stable for subsequent updates. No original developer profile or signing key is needed.

Pair the iPhone in Xcode Device Hub. On iOS 27 with Xcode 27, try Pair Nearby Device on the same Wi-Fi. A cable also works. Enable Developer Mode, confirm trust on the phone, select the physical phone as the run destination, and press Command-R. If iOS requests developer trust, verify the identity under Settings → General → VPN & Device Management. Personal-team installs may need periodic re-signing.

### Meta Ray-Ban Display developer setup

The iPhone target resolves Meta Wearables DAT 1.2.0 through Swift Package Manager. Use Xcode 27 or later. Install Meta AI on the physical iPhone, pair the glasses there, update the glasses firmware and enable Developer Mode in Meta AI. Use your own Apple signing team and iPhone bundle identifier. The callback scheme defaults to that bundle identifier with a `.wearables` suffix. If you override `META_CALLBACK_SCHEME`, keep it unique to your build.

Developer Mode uses the default `META_APP_ID` of `0` and an unset `CLIENT_TOKEN`. For a Wearables Developer Center release channel, override those values through local Xcode build settings and set the corresponding Apple team in Signing & Capabilities. Keep identifiers and tokens for your Meta project out of Git. The display uses Bluetooth LE and requires the Bluetooth usage description and `bluetooth-central` declaration. Bluetooth Classic accessories and glasses camera over Wi-Fi are outside this integration. The iPhone target signs with its own app-specific Keychain group and links the DAT display and core modules. DAT analytics and crash reporting are opted out. [Meta Display Access sample](https://github.com/meta/meta-wearables-dat-ios/tree/main/samples/DisplayAccess)

Start a viewer session with a synthetic Mac. Tap **Connect glasses**, grant Bluetooth if prompted, and finish authorization in Meta AI. Back in Pairhop, tap **Connect glasses** again to start Display. Select one monitor and tap **Show on glasses**. Confirm that only the requested snapshot appears and its time advances after another explicit tap. Check that the snapshot clears after 15 seconds, including during a stalled send, and on a monitor change, backgrounding, or disconnect. Verify on the hardware that a previously requested snapshot cannot reappear after leaving the viewer. On models without a lens display, confirm the phone viewer remains available.

Tap **Start live** once a desktop frame is visible on the iPhone. Watch a moving window or changing desktop for at least 10 seconds. Try **Both** when the Mac allows sharing two displays and the composed frame is visible on the phone. The send rate counts SDK completions. Measure visible motion and delay separately on the hardware. Tap **Stop live** and verify the lens clears. Repeat while switching displays, changing display approval, backgrounding Pairhop, and disconnecting. Confirm that Live clears and requires a new tap to start again. If the desktop feed pauses, verify that the lens clears after about two seconds, can resume while Live is waiting, and needs a new tap after about eight seconds without frames.

A simulator compile verifies the SDK is linked. Run the [simulator lens smoke test](Tests/MetaLensSmoke/README.md) for snapshot and Live checks with MockDeviceKit. Verify authorization, legibility, clearing and timing separately on the physical Display. Keep the app in the foreground. The lens path sends individual images over Bluetooth LE.

### Mac menu QR prototype

Build and run the iPhone target from Xcode. Leave the Mac menu on its default sharing path. On iPhone, open **Pair a computer**, choose **Scan QR code**, then scan the Mac menu QR. You can also paste the QR link into the pairing sheet. Enter the six digits shown in the app on the Mac and select **Connect my phone**. The main display should appear after approval. The iPhone saves the approved session’s rotating recovery key in its device-only Keychain. Switch Wi-Fi or reopen the app to reconnect to the same Mac session without a fresh QR. Verify that **End session** on the iPhone or on the Mac requires a fresh scan, and that **Pause** then **Resume** on the iPhone reconnects without one. Mac lock, sleep, and quitting Pairhop also revoke the session.

Run `node --test scripts/test_menu_transport.mjs` for the simulated channel checks. For a simulator session with the synthetic Go host, run Vite on `127.0.0.1:5173` as described in the [web guide](Web/README.md#develop-and-verify), then launch the helper with `-panel -demo -pocket -no-voice -local-pair`. Paste the helper’s private `pocket` link in a Debug build, or pass it as the last launch argument (`xcrun simctl launch booted local.pocketdive.client "<link>"`). Once the app shows the code, send `allow <six digits>` through the helper’s stdin. When it emits `session pocket`, send `visible` to acknowledge that the menu has closed. In a separate session, try an incorrect code and confirm that no frame appears. Check the camera scanner and actual Mac menu approval on a physical iPhone.

The viewer shows the Mac screen upright with a top bar, Screen tabs, pinch and pan, a zoom button and a bottom Mic and Camera bar. The expand button switches to the sideways full-bleed view (the shrink button comes back). Camera sends JPEG frames on the `pictures` channel exactly like the web app (chunks of up to 12288 bytes led by 0 or 1, `[2,0]` stops it). The mic button shows **Mic off** or **Mic on** and is disabled with a **Set up voice on Mac** hint when the Mac ran with `-no-voice`. When voice is allowed, the mic button sends 20 ms PCM packets over the control channel, shows the Mac's level as a ring and shows Skydive's state. Turning the mic off asks the Mac to confirm that Skydive stopped. To exercise this in the simulator, launch the helper with `-panel -demo -pocket -sync-voice -displays 1,5` (production signaling, no Vite needed). Grant the microphone first with `xcrun simctl privacy booted grant microphone local.pocketdive.client`, because granting it quits the app. Send `listening` and then `stopped <id>` (the id from the helper's `stop-listening` line) through stdin.

Simulator results on 18 Dec 2026: pairing, approval, first frame, relaunch recovery (10 to 14 s), background and resume, a 30 s helper freeze, Close, a wrong code, display switching, mic packets and levels, the listening state, a confirmed stop, an unconfirmed stop notice and mic shutoff on backgrounding all passed.

Check on a physical iPhone:

- Scanning the real Mac menu QR with the camera, and the local network permission prompt.
- Approving in the real Mac menu popover, including the `visible` acknowledgement when it closes.
- Real screen frames after macOS Screen Recording permission, Retina frame decode speed and the two real displays.
- Wi-Fi to cellular and Wi-Fi to Wi-Fi switches, and paths that need TURN.
- Auto-lock staying off while viewing, and Keychain recovery on the device.
- The microphone prompt, speech reaching Skydive through BlackHole, the level ring, Listening and a confirmed Mute, and a phone call or Siri interrupting a turn.

### Connection status checks

Use the synthetic host with a slow or stalled start, then interrupt it. Test on each platform you changed.

- Connecting and retry bars animate while work is pending, then stop on success, failure or disconnect.
- Check the native iOS Live Activity on the Lock Screen and, on supported models, the Dynamic Island. Check the Android/XR ongoing notification. Repeat with Live Activities or the optional notification permission off. Connecting must still work.
- Status stays generic. The only actions are mute (never unmute) and disconnect. Actions from an ended or replaced session do nothing. Leaving the app keeps the existing foreground safety rules.

## 5. Verify the optional native iPhone session

| Check | Expected result |
| --- | --- |
| Pair | In Settings → Advanced choose Use Pairhop XR or the iPhone app, enable Sharing, then choose Pair a device. In Pairhop on the phone choose Pair a computer → Scan QR code. Check the host name and IP before saving. |
| Connect | Open the saved Mac, check **Start with mic on**, then tap **Start session**. Repeat with the switch off. The Mac panel shows the peer and round-trip delay. |
| View | Single taps do nothing. Pinch up to 6×, drag to pan, double-tap to fill or reset. The Mac cursor must not move in response. |
| Control | Approve on the Mac. Slide to position the cursor, pinch to zoom and pan with two fingers. Verify no click until **Click**, and no drag until **Drop**. Revoke control and check that the cursor disappears. |
| Talk | Grant phone microphone access. When starting muted, tap **Mic off** to speak. Verify BlackHole becomes Mac input, the meter moves during speech and Skydive says Listening. Try a harmless command such as “Open Notes.” |
| Mute | Mute on the phone and check Skydive reports muted. Verify the prior physical input returns. Repeat by closing the session while live. Check manually if Skydive's button cannot be located. |
| Shortcut | Control–Option–Space on an external iPhone keyboard toggles Talk in a session. The same shortcut on the Mac toggles Skydive on its current input. It cannot activate the phone microphone. |
| Disconnect | X closes the session. Select another saved computer from the list. Backgrounding the app disconnects. |

### Connection and privacy boundaries

Private R1 viewers use a direct route to one private IPv4 address on TCP 49721. Prefer the same trusted Wi-Fi for initial setup. An existing VPN may work if the selected address is reachable. The native R1 protocol does not use TURN or NAT traversal. Do not port-forward the host. The Mac prefers en0, then another en interface, then another eligible address. After a network change, toggle Sharing and pair again if the address changed.

The R1 QR or text invitation contains a **reusable bearer credential** and certificate pin. Never send one in chat or commit it. The host uses the OS credential store. The iPhone uses its device-only Keychain. Forgetting a host removes only the viewer’s local copy. To revoke all invitations, stop sharing, then run the standalone helper locally with `-ip YOUR_PRIVATE_IP -reset -pair` after confirming the reset with the owner. Keep its output private, stop it with Control-C, restart menu sharing and re-pair. One authenticated session is allowed at a time.

The native iPhone and XR apps start in view-only mode. Only the Mac menu can authorize pointer actions, for the current connection or, for the paired iPhone, remembered. Every connection starts view only. When the paired iPhone asks for control, the menu offers **Allow and remember this iPhone**, **Allow once** and **Deny**. A remembered iPhone gets control on later requests without a prompt, only while the Screen Recording, Accessibility and unlocked screen checks pass. The approval is stored as a one way digest of that pairing’s trust key, so another pairing never matches. It never applies to an unconfirmed QR code, a private or XR viewer or a browser. **Revoke remembered pointer** in the menu removes it and stops active control. Forgetting or replacing the iPhone also removes it. **Stop remote control** ends only the current grant, so the remembered iPhone can ask again. The Mac menu and standalone hosts drop legacy pointer and keyboard requests. Skydive can act on spoken instructions. Other apps using the default microphone can receive the forwarded audio. There is no return audio. This prototype has not had an independent security audit.

## 6. Change the code

| Files | Responsibility |
| --- | --- |
| `Pairhop.swift`, `Link.swift` | SwiftUI device list, rotated scroll view, local gestures, QR scan, Keychain, pinned WebSocket and microphone conversion. |
| `MetaLens.swift` | Meta authorization, foreground lens session, temporary snapshots and Live desktop frames. |
| `Pairhop.xcodeproj`, `Info.plist` | iOS target, signing, camera, microphone and network descriptions. The macOS app builds separately. |
| `Mac/PairhopMac.swift`, `Mac/Panel.swift` | SwiftUI menu bar, helper lifetime, QR rendering, status events, login and permissions. |
| `Mac/MenuMark.swift`, `Mac/MenuPlacement.swift`, `Mac/SetupTest.swift` | Menu icon, screen bounds and simulated setup checks. |
| `Mac/MicrophoneSetup.swift` | Optional local microphone consent, package and license integrity, system authorization and installation. |
| `Host/pocket_voice.go`, `Host/pocket_voice_test.go` | Matches Mac audio levels and stop acknowledgments to the current request. |
| `Host/pocket.go`, `Host/pocket_pair.go`, `Host/pocket_recovery.go`, `Web/src/reconnect.ts`, `Web/src/pocket.ts`, `Mac/PhoneCamera.swift` | Menu pairing, WebRTC data channels, display frames, camera preview and microphone. |
| `Mac/Listening.swift`, `Mac/StopListening.swift`, `Mac/Audio.swift` | Skydive button matching, stop verification, global shortcut, Core Audio input selection and restoration. |
| `Mac/build.sh`, `setup-mac.sh` | Compile, sign, package the host, and validate BlackHole. The helper exits when the parent pipe closes. |
| `Web/` | Browser UI, encrypted pairing, WebRTC, display selection, microphone and camera. |
| `Host/webvoice.go`, `Mac/VoiceTest.swift` | Loopback authentication, local consent, 24 kHz frames, mute and synthetic verification. |
| `Host/main.go`, `Host/main_test.go` | TLS, shared credential, one peer, message validation, panel filtering, telemetry and synthetic test host. |
| `Host/native_darwin.go`, `Host/host_darwin.m`, `Host/voice_buffer.h`, `Host/native_windows.go` | OS capture and virtual audio endpoints. |

Private viewers open a pinned TLS WebSocket at `/session` and send JSON operations `frame`, `mic` and `mute`. Host-to-viewer binary messages are JPEG frames, capped at 15 fps. The original `{"op":"frame"}` request returns the main display. Private R1 accepts `main`, `second` and `pair` in `text`. On macOS, appending `-detail` requests a higher-resolution JPEG. The Windows host returns the main display at its regular resolution. With **Share a second display** enabled on a supported Mac, `second` returns the first extended display and `pair` returns one JPEG with the main display on the left. Either request falls back to the main display when the second display is unavailable. Pairhop XR 0.4 sends `"xr":"aura"` or `"xr":"android"` on each frame request. The private iPhone viewer sends `"xr":"ios"` and switches to `"xr":"meta"` while its Meta glasses mode is active. For these requests the host sends the text `XR1:1` or `XR1:2` immediately before the JPEG to report the number of permitted available displays. The self-reported viewer label appears alongside the connection address and has no effect on access. The Mac badge follows the Meta mode reported by the iPhone. Legacy requests receive the JPEG alone. A standalone Mac helper opts in with `-second-display`, and the synthetic demo supports both layouts. Viewer-to-host binary messages are mono 24 kHz signed 16-bit little-endian PCM. The Mac helper emits status lines over a private pipe. Its ready line contains the invitation. Keep it out of logs. When changing the protocol, check the host and viewer parsers and the existing tests.

### Regression checks

```sh
(cd Host && go test -race ./... && go vet ./...)
xcodebuild -quiet -project Pairhop.xcodeproj -scheme Pairhop -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath "$PWD/.build/ios" \
  CODE_SIGNING_ALLOWED=NO build
bash setup-mac.sh
```

A generic iOS build checks compilation only. Use the simulator for gesture layout, then a real phone for voice and camera. Rebuild the Mac app after any helper change. Keep the app identifiers stable for subsequent updates. If a shortcut does nothing, check for a global hotkey conflict and verify the current English labels in Listening.swift. If BlackHole is installed but absent from Core Audio, restart first. If the app is installed but unreachable, check the selected address, the Private sharing switch, local network permission, and whether another phone owns the session.

### Windows

On Windows x64 with Go installed, run from the source root in PowerShell.

```powershell
Set-Location Host
go build -trimpath -o ..\PairhopHost-Windows.exe .
Set-Location ..
.\PairhopHost-Windows.exe
.\PairhopHost-Windows.exe -ip YOUR_PRIVATE_IP -pair
```

Replace the placeholder with a listed private address. Windows voice requires VB-CABLE separately with CABLE Output selected as the recording input. This host does not implement the Mac Skydive integration. The Windows target has been cross-compiled only.

## Evidence and limits

The original devices ran the v0.3 iPhone and Mac apps. A silent authenticated test session triggered Skydive Listening and mute and restored the previous input. On 0.4.2, a physical iPhone browser paired to the Mac, showed its camera on the Mac and delivered a spoken request that Skydive acted on. The first attempt had no observed response. On the successful retry, Skydive requested microphone access about three seconds after the input changed. This timing is an observation from one setup. The Mac helper self-test uses synthetic data. See [browser tests](Web/README.md) and [current limits](ARCHITECTURE.md). Recheck real speech, hardware shortcuts, login launch, permissions, and a fresh driver installation on the target Mac. Do not infer those results from the local build.

### TestFlight

Local builds use `local.pocketdive.client`. For TestFlight, use the Apple Developer team and bundle identifier for your own App Store Connect app. Set `POCKETDIVE_RELEASE_TEAM` and `POCKETDIVE_RELEASE_BUNDLE_ID` in your release environment. Keep signing credentials and provisioning files out of the repository.

```sh
xcodebuild -project Pairhop.xcodeproj -scheme Pairhop -configuration Release -destination generic/platform=iOS \
  -archivePath "${TMPDIR:-/tmp}/Pairhop.xcarchive" archive \
  DEVELOPMENT_TEAM="$POCKETDIVE_RELEASE_TEAM" PAIRHOP_BUNDLE_ID="$POCKETDIVE_RELEASE_BUNDLE_ID" \
  -allowProvisioningUpdates
```

Use `PAIRHOP_BUNDLE_ID` so the embedded widget gets the `.LiveActivity` child identifier. Overriding `PRODUCT_BUNDLE_IDENTIFIER` would give every target the same one.

Bump `CURRENT_PROJECT_VERSION` before uploading through Xcode Organizer or your own App Store Connect release workflow. Keep the production bundle identifier stable across updates.

Away from home: the public pairing site's TURN enrollment belongs to that site owner's Vercel project, so this Mac is not enrolled. Use Tailscale on both the Mac and the iPhone instead. The helper offers its Tailscale 100.x address as a host candidate, so the phone reaches it through the tunnel on cellular.

Mac menu (local build in /Applications): pairing now survives a closed menu for 150 s and the menu reopens itself for the six digits. "Open Skydive" launches Skydive directly. The app is signed with the Apple Development identity so privacy grants survive rebuilds.
