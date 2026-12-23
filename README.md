# Pairhop

**Skydive in your pocket.** Scan the Mac menu’s QR code, enter the six digits from your phone on your Mac and see your displays in your phone browser. Talk to Skydive or show it what your phone camera sees. Browser gestures stay on your phone. The native Pairhop apps also offer optional touch control.

Pairhop is based on Pocketdive, free and open source under [GPL-3.0-only](LICENSE). The [GitHub repository](https://github.com/Samraaj/Pocketdive) and [source ZIP](https://pocketdive.ai/source/Pocketdive-source.zip) include the Mac menu app, phone website, pairing service, Go host and optional native iPhone viewer. [Verify the ZIP](HANDOFF.md#1-get-a-working-tree).

![Pocketdive sky and parachute](Web/public/sky.webp)

[Contribute](CONTRIBUTING.md) · [Privacy and permissions](PRIVACY.md) · [Security](SECURITY.md) · [License](LICENSE)

## Set up once

For screen sharing and camera only, open [pocketdive.ai](https://pocketdive.ai/) in Chrome on your Mac. Scan the QR code with your phone and confirm the digits on the Mac. [How to use the browser alone](Web/README.md#optional-desktop-website).

For voice and automatic sharing of every display, build the Mac menu app. You need an Apple silicon Mac with macOS 14 or later, Apple’s Command Line Tools and Go 1.26.12 or newer. From Terminal, clone the project and build it. If you already extracted the source ZIP, open its folder and run just the last command.

```sh
git clone https://github.com/Samraaj/Pocketdive.git
cd Pocketdive
bash setup-mac.sh
```

After the self-test passes, move **Pocketdive.app** from the printed output folder to Applications and open it. A local development build is ad hoc signed. Use your own build or a verified, notarized release. Never disable Gatekeeper to run someone else’s copy.

- Open [Skydive](https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac) in ChatGPT if prompted. Allow **Screen Recording** to see your displays.
- For voice, choose **Agree & Install** only if prompted. Pocketdive downloads the pinned BlackHole 2ch driver from its publisher. First install needs administrator approval and a restart. **View license** shows the full terms.
- Allow **Accessibility** so Pocketdive can control Skydive’s mic. You can also **Continue without voice** to use just your screens and camera.

## Connect

Click the parachute in the Mac menu bar. Scan the QR with your iPhone camera. In Mac 0.5.1 and later the link opens [pocketdive.ai](https://pocketdive.ai/). Check the address before connecting. **Enter the six digits shown on your own phone into the menu**, then click **Connect my phone**. Never use digits someone sent you. A wrong answer, dismissing the menu or waiting a minute cancels the attempt. Older Mac builds through 0.4.4 lack this check. Update before sharing.

Approving gives that phone access to every connected display and, when enabled, voice commands to Skydive. Pair in private. If an unexpected prompt appears, decline it. [See how pairing and recovery work](PRIVACY.md).

The main display opens automatically. Tap a screen to switch displays. Turn your phone sideways for a wider view with controls on the right. Pinch to zoom, drag to pan or double-tap to fill. For a newly attached display, reconnect. Keep your Mac awake and unlocked.

- **Unmute** lets you talk. Allow the phone microphone and wait for Skydive to say Listening. Other Mac apps using the default microphone may hear your voice too.
- **Mute** immediately cuts phone audio. With mic sync on, Pocketdive also asks Skydive to mute. **Stop listening** lets you stop both or retry while the phone is muted. Look for **Skydive mic off**. Your screens and camera stay connected.
- If the phone says **Check Skydive**, retry **Stop listening**. If it still cannot confirm, check Skydive’s mic on your Mac. Pocketdive waits for confirmation before restoring the previous Mac input.
- **Camera** opens a floating preview on the Mac. Keep it visible to Skydive. Tap again to hide it.
- **Close** on the phone or **End session** on the Mac stops sharing. Check that Skydive is muted and your original Mac microphone is restored.

Browser viewers do not send clicks or keystrokes. There is no Mac audio return. If a direct connection fails, [enrolled beta Macs](Web/README.md#cloudflare-turn) can use Cloudflare TURN.

## Use Meta glasses with the iPhone app

Pair the glasses in Meta AI and follow the [iPhone developer setup](HANDOFF.md#meta-ray-ban-display-developer-setup). On the Mac, open **Pairhop XR**, turn on **Sharing**, and choose **Pair a device**. On the iPhone, open **Pair a computer** and choose **Scan QR code**, or paste the R1 invitation. Keep it private. Tap the saved Mac to open the viewer over Wi-Fi or a private VPN.

Tap **Connect glasses** from the iPhone home screen once a Mac is saved, or from the private viewer. Finish authorization in Meta AI, return to Pairhop, and tap **Connect glasses** again.

Select **Main** or **Second**, then zoom and pan to the area you want. Tap **Start live** to keep sending the visible area to Meta Ray-Ban Display. **Both** is available for live view when the Mac shares two displays. Keep Pairhop in the foreground. **Stop live** clears the lens and keeps the iPhone viewer open. Live view also stops when a display changes or a connection ends. Tap **Start live** again when ready.

For a single image of **Main** or **Second**, tap **Show on glasses**. Tap **Refresh snapshot** for another image. Pairhop clears the snapshot after 15 seconds or when you switch displays, leave the app, or disconnect.

Live view sends successive images over Bluetooth. Updates can lag behind the iPhone, especially with two displays or a slow connection. After about two seconds without a fresh frame, the lens clears and waits for the next frame. After about eight seconds without one, live view ends. If the glasses stop responding to sends, reconnect them before starting live again. The rate shown on iPhone counts completed sends. Check update speed and readability on the physical glasses.

With the lens connected, tap **Mic off** to turn on the Bluetooth mic. On glasses without a display, keep the desktop on your iPhone and choose **Turn on Bluetooth mic** in **Viewer options**. Check **Mic** for the input iOS selected. Pairhop mutes if the route changes.

## Control the Mac from a native viewer

Start in view-only mode. In Pairhop XR, choose **Main** or **Second** to focus one display. On iPhone, select the display you want. Request control from the viewer and approve the request on your Mac. Only approve a device you trust. The Mac needs Accessibility permission for this feature.

With control active, tap to click, drag to move items and scroll to navigate. Stop control to use local gestures again. A new connection starts in view-only mode. This works independently of voice assistants. A spoken request does not approve control.

### Add a screen from Pairhop XR

Choose **Share second** to request an existing extended display or **Add virtual** to request a temporary Mac desktop. Approve the specific request on your Mac. One additional screen can be shared at a time. **Both** shows the two desktops together in a single XR window. A virtual display depends on macOS support and is intended for the local Mac build.

## Settings

**Open at login** starts the Mac menu app when you sign in. In **Advanced**, leave both voice switches on for hands-free setup. **Use connected device as Mac mic** switches the Mac’s input while you talk and switches it back after mute is confirmed. **Sync Skydive’s mic** starts and stops listening in Skydive when you unmute and mute on your phone or glasses.

Open the Pairhop menu and choose **Pairhop XR**. Turn on **Sharing**, then choose **Pair a device** if the QR isn’t already open. To let any paired device request the main display and the first extended display together, turn on **Share a second display** before turning on **Sharing**. Scan the QR in Pairhop XR or use **Copy R1 invitation** for local paste. The clipboard copy stays on the Mac and expires after one minute. Scan the QR to pair directly on the glasses. The invitation itself is reusable. Keep it private. When you turn off Sharing, the paired iPhone can reconnect.

### Let Skydive see when Pairhop XR is active

Pairhop shows a **Viewing via XREAL glasses** badge on the Mac while an XREAL Aura session is connected. The badge disappears when that session ends. After a silent Wi-Fi drop, the Mac can take about 20 seconds to detect the disconnect and clear the badge. In Skydive settings, add a [custom instruction](https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows) such as the following.

> When you can see my Mac screen, check for the Pairhop badge that reads “Viewing via XREAL glasses”. If it’s visible, I’m working through Pairhop XR. If you can see the full Mac screen and the badge is gone, switch back to normal Mac mode. Check the current screen again when the task depends on which device I’m using.

Skydive needs screen access to read the badge. If the badge is out of view or screen access is unavailable, the current device may be unknown.

## Leave home with an active session

Pair before leaving. With Mac 0.5, an approved session has no fixed time limit. Leave the Mac awake, unlocked and physically secure. Keep the same phone tab. If you switch apps, lock your phone or lose service, return to that tab. Pocketdive reconnects automatically and returns to the selected display when available. You can refresh the phone page if your browser allows tab storage. Turn the mic or camera back on when you’re ready.

Use **Close** on the phone or **End session** on the Mac when finished. The phone encrypts its rotating reconnect key in tab storage using a key held by the browser profile. If storage is unavailable, keep the tab open without refreshing. If you lose the tab or clear its data, end the session on your Mac and scan again. Locking the Mac, sleeping it or quitting Pocketdive ends the menu session. For a connection started from the desktop website, keep the original Mac tab open without refreshing it.

[Connection paths and limits](ARCHITECTURE.md) · [Developer handoff](HANDOFF.md) · [Web development and deployment](Web/README.md)

## License

Pocketdive is free software under the [GNU General Public License, version 3 only](LICENSE) (`GPL-3.0-only`). It comes without warranty. If you distribute a build, include the license, retain notices and provide the corresponding source under the GPL.

The [host notices](ThirdParty.txt) and [web notices](Web/public/third-party.txt) cover third-party dependencies under their respective licenses. The optional [BlackHole driver](https://github.com/ExistentialAudio/BlackHole#license) is a separate download from its publisher. The app asks before installing it.

## Contributors

Built by [@akhchandan](https://github.com/akhchandan) and [@Samraaj](https://github.com/Samraaj).

## Contribute

See [open issues](https://github.com/Samraaj/Pocketdive/issues) or start with the [local browser setup](CONTRIBUTING.md#try-the-browser-on-its-own). You can test the browser and synthetic Mac helper without sharing a real screen or enrolling a Mac in Cloudflare TURN. See the [release checklist](RELEASING.md) for distribution steps.

Please [report security issues privately](SECURITY.md). Never put a pairing link, QR code, verification digits or live screen capture in an issue.

Pocketdive is an independent beta. Skydive requires a supported Mac and ChatGPT account. No affiliation with OpenAI.
