# Pairhop

**Pair once. Hop anywhere.** Pairhop by [Hershey G](https://hersheyg.com) links your iPhone and your Mac with one QR scan. See your Mac's screens, show your phone camera and talk to Skydive from your phone. Free and open source.

Follow [@hershgo on X](https://x.com/hershgo) for updates.

Website: [pairhop.app](https://pairhop.app/) · Source: [GitHub](https://github.com/hershey-g/pairhop) · [ZIP](https://github.com/hershey-g/pairhop/archive/refs/heads/pairhop.zip)

Pairhop is a fork of [Pocketdive](https://github.com/Samraaj/Pocketdive) by [Samraaj Bath](https://x.com/samraaj), licensed GPL-3.0-only. Skydive is a product of OpenAI. Pairhop is an independent project and is not affiliated with or endorsed by OpenAI.

[Contribute](CONTRIBUTING.md) · [Privacy and permissions](PRIVACY.md) · [Security](SECURITY.md) · [License](LICENSE)

## Get the app

Pairhop is an app on both ends. You install it on your iPhone and on your Mac.

- **iPhone:** the TestFlight beta invite is coming soon. Needs iOS 18 or later.
- **Mac:** [download Pairhop 0.8.1](https://github.com/hershey-g/pairhop/releases/download/v0.8.1-beta/Pairhop-0.8.1-Mac.zip), signed and notarized. Apple silicon, macOS 14 or later. Or build it from source (below).
- **Windows:** coming soon.
- **Android and XREAL Aura:** [download the Pairhop XR beta APK](https://github.com/hershey-g/pairhop/releases/download/v0.8.3-beta/Pairhop-XR-0.8.3-beta.apk). Android 10 or later, or XREAL Aura on Android XR.
- **Coming soon:** Meta glasses.

## What you need

- **ChatGPT with Skydive on your Mac**, to talk to Skydive. Skydive needs macOS 26 or later and a ChatGPT plan that includes it. See [OpenAI's Skydive help page](https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac) for current plans and regions.
- **An Apple silicon Mac** with macOS 14 or later, for the Pairhop Mac app.
- **An iPhone** with the Pairhop app.

No Skydive? You can still see your screens and share your camera. Only voice needs it.

Away from home? Install [Tailscale](https://tailscale.com/download) on your Mac and your phone, sign in to the same account, and Pairhop works over cellular. Pairhop XR needs to pair once on the same Wi-Fi first.

## How it works

1. Install Pairhop on your iPhone and your Mac.
2. Click Pairhop in your Mac menu bar and scan the QR with your iPhone.
3. Check that the six digits match, approve on your Mac and you're in.

## Build the Mac app

You need an Apple silicon Mac with macOS 14 or later, Apple's Command Line Tools and Go 1.26.12 or newer. From Terminal, clone the project and build it. If you already extracted the source ZIP, open its folder and run just the last command.

```sh
git clone https://github.com/hershey-g/pairhop.git
cd pairhop
bash setup-mac.sh
```

After the self-test passes, move **Pairhop.app** from the printed output folder to Applications and open it. A local development build is ad hoc signed. Use your own build or a verified, notarized release. Never disable Gatekeeper to run someone else's copy.

- Open [Skydive](https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac) in ChatGPT if prompted. Allow **Screen Recording** to see your displays.
- For voice, choose **Agree & Install** only if prompted. Pairhop downloads the pinned BlackHole 2ch driver from its publisher. First install needs administrator approval and a restart. **View license** shows the full terms.
- Allow **Accessibility** so Pairhop can control Skydive's mic. You can also **Continue without voice** to use just your screens and camera.

## Connect

Click Pairhop in the Mac menu bar. Open Pairhop on your iPhone, tap **Pair a computer** and scan the QR on your Mac. Check that the six digits on both screens match, then approve on your Mac. Never approve digits someone sent you. Pair in private, and decline any prompt you didn't expect. [See how pairing and recovery work](PRIVACY.md).

Approving gives that iPhone access to every shared display and, when enabled, voice to Skydive. Your iPhone remembers the Mac. Next time, choose it from Computers and tap **Start session**. **Start with mic on** is enabled by default. Switch it off before starting for a silent session. Pairhop remembers that choice.

The main display opens first. Tap a screen tab to switch displays. Pinch to zoom, drag to pan, or use the expand button for a sideways, full-screen view. Keep your Mac awake and unlocked.

- **Mic on** lets you talk to Skydive. Allow the iPhone microphone and wait for Skydive to say it's listening. **Mic off** cuts your audio right away and asks Skydive to stop listening.
- **Camera** shows your iPhone camera in a floating preview on the Mac, so Skydive can see it. Tap again to hide it.
- **End** on the iPhone or **End session** on the Mac stops sharing.

If a direct connection fails, [enrolled beta Macs](Web/README.md#cloudflare-turn) can use Cloudflare TURN.

## Use Meta glasses with the iPhone app

Pair the glasses in Meta AI and follow the [iPhone developer setup](HANDOFF.md#meta-ray-ban-display-developer-setup). On the Mac, open **Pairhop XR**, turn on **Sharing**, and choose **Pair a device**. On the iPhone, open **Pair a computer** and choose **Scan QR code**, or paste the R1 invitation. Keep it private. Tap the saved Mac to open the viewer over Wi-Fi or a private VPN.

Tap **Connect glasses** from the iPhone home screen once a Mac is saved, or from the private viewer. Finish authorization in Meta AI, return to Pairhop, and tap **Connect glasses** again.

Select **Main** or **Second**, then zoom and pan to the area you want. Tap **Start live** to keep sending the visible area to Meta Ray-Ban Display. **Both** is available for live view when the Mac shares two displays. Keep Pairhop in the foreground. **Stop live** clears the lens and keeps the iPhone viewer open. Live view also stops when a display changes or a connection ends. Tap **Start live** again when ready.

For a single image of **Main** or **Second**, tap **Show on glasses**. Tap **Refresh snapshot** for another image. Pairhop clears the snapshot after 15 seconds or when you switch displays, leave the app, or disconnect.

Live view sends successive images over Bluetooth. Updates can lag behind the iPhone, especially with two displays or a slow connection. After about two seconds without a fresh frame, the lens clears and waits for the next frame. After about eight seconds without one, live view ends. If the glasses stop responding to sends, reconnect them before starting live again. The rate shown on iPhone counts completed sends. Check update speed and readability on the physical glasses.

With the lens connected, tap **Mic off** to turn on the Bluetooth mic. On glasses without a display, keep the desktop on your iPhone and choose **Turn on Bluetooth mic** in **Viewer options**. Check **Mic** for the input iOS selected. Pairhop mutes if the route changes.

## Control the Mac from a native viewer

Start in view-only mode. In Pairhop XR, choose **Main** or **Second** to focus one display. On iPhone, select the display you want. Request control from the viewer and approve the request on your Mac. Only approve a device you trust. The Mac needs Accessibility permission for this feature.

On iPhone, slide one finger to position the cursor, then press **Click**. With the menu app pairing, sliding moves the Mac's real cursor once control is granted. With a private R1 invitation, it only positions the cursor in the viewer. To move an item, press **Drag**, move the cursor and press **Drop**. Use the arrows to scroll. Pinch to zoom or pan with two fingers. On XR, tap to click, drag to move items and scroll to navigate. A new connection starts in view-only mode. This works independently of voice assistants. A spoken request does not approve control.

With the menu app pairing, you can approve control once or choose on the Mac to remember it. A remembered choice applies only to that confirmed paired iPhone key, never to a name, and lasts until you forget, replace or revoke it. Earlier approvals don't carry over. Each connection still starts view-only, so request control when you want it. Private R1 and XR viewers still need approval for each session.

You can leave Pairhop briefly to approve at the Mac, for as long as iOS allows it to run in the background. No input, camera or mic is sent while you're away.

### Add a screen from Pairhop XR

Choose **Share second** to request an existing extended display or **Add virtual** to request a temporary Mac desktop. Approve the specific request on your Mac. One additional screen can be shared at a time. **Both** shows the two desktops together in a single XR window. A virtual display depends on macOS support and is intended for the local Mac build.

## Settings

**Open at login** starts the Mac menu app when you sign in. In **Advanced**, leave both voice switches on for hands-free setup. **Use connected device as Mac mic** switches the Mac’s input while you talk and switches it back after mute is confirmed. **Sync Skydive’s mic** starts and stops listening in Skydive when you unmute and mute on your phone or glasses.

Open the Pairhop menu and choose **Pairhop XR**. Turn on **Sharing**, then choose **Pair a device** if the QR isn’t already open. To let any paired device request the main display and the first extended display together, turn on **Share a second display** before turning on **Sharing**. Scan the QR in Pairhop XR or use **Copy R1 invitation** for local paste. The clipboard copy stays on the Mac and expires after one minute. Scan the QR to pair directly on the glasses. The invitation itself is reusable. Keep it private. When you turn off Sharing, the paired iPhone can reconnect.

### Let Skydive see when Pairhop XR is active

Pairhop shows a **Viewing via XREAL glasses** badge on the Mac while an XREAL Aura session is connected. The badge disappears when that session ends. After a silent Wi-Fi drop, the Mac can take about 20 seconds to detect the disconnect and clear the badge. In Skydive settings, add a [custom instruction](https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows) such as the following.

> When you can see my Mac screen, check for the Pairhop badge that reads “Viewing via XREAL glasses”. If it’s visible, I’m working through Pairhop XR. If you can see the full Mac screen and the badge is gone, switch back to normal Mac mode. Check the current screen again when the task depends on which device I’m using.

Skydive needs screen access to read the badge. If the badge is out of view or screen access is unavailable, the current device may be unknown.

## Leave home with a paired Mac

Pair at home first. Leave the Mac awake, unlocked and physically secure. Away from home, open Pairhop on your iPhone and tap your Mac. If you switch apps, lock your phone or lose service, Pairhop reconnects when you come back. Turn the mic or camera back on when you're ready.

Tap **End** when you're done. Locking or sleeping the Mac, or quitting Pairhop, ends the session. To remove a pairing, choose **Forget this Mac** on the iPhone or **Forget this iPhone** on the Mac.

[Connection paths and limits](ARCHITECTURE.md) · [Developer handoff](HANDOFF.md) · [Web development and deployment](Web/README.md)

## License

Pairhop is free software under the [GNU General Public License, version 3 only](LICENSE) (`GPL-3.0-only`). It comes without warranty. If you distribute a build, include the license, retain notices and provide the corresponding source under the GPL.

The [host notices](ThirdParty.txt) and [web notices](Web/public/third-party.txt) cover third-party dependencies under their respective licenses. The optional [BlackHole driver](https://github.com/ExistentialAudio/BlackHole#license) is a separate download from its publisher. The app asks before installing it.

## Contributors

The original Pocketdive was built by [@akhchandan](https://github.com/akhchandan) and [@Samraaj](https://github.com/Samraaj).

## Contribute

See [open issues](https://github.com/hershey-g/pairhop/issues). See the [release checklist](RELEASING.md) for distribution steps.

Please [report security issues privately](SECURITY.md). Never put a pairing link, QR code, verification digits or live screen capture in an issue.

Pairhop is an independent beta. Skydive requires a supported Mac and ChatGPT account. No affiliation with OpenAI.
