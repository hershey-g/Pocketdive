# What Pairhop shares

Pair your own devices in person. Keep the QR code private. Only type digits you can see on the phone in your hand. Anyone you approve can see what you share, including notifications and passwords that appear on screen. Voice commands can cause Skydive to take actions using accounts already signed in on your Mac.

## Before you connect

- The menu app on Mac 0.5 and later asks for the phone’s six digits before allowing any display, microphone, camera or reconnect access. The check allows one attempt and expires within a minute. Close the menu or choose **Decline** to cancel. Versions through 0.4.4 allow a QR holder to connect without local confirmation.
- The desktop website independently checks six digits entered on the computer. You still choose which displays, windows or tabs the browser can share. Connect voice separately and compare the Mac app’s prompt with the verified tab.
- The optional native iPhone viewer uses a different, reusable invitation stored in Keychain. Only turn on this advanced mode on a trusted private network. Switch off **Sharing** to stop the listener. Opening the menu app at login does not start private sharing. See [native revocation](HANDOFF.md#connection-and-privacy-boundaries).

## During a session

| Data | Where it goes | How long Pairhop uses it |
| --- | --- | --- |
| Pairing and reconnect messages | The pairing service receives random room identifiers derived from keys, encrypted signaling, expiry and a hash of the room owner token. The QR key stays in the link fragment. | Room entries expire in five minutes or less. Wake requests expire in one minute. Close notices expire in five minutes. |
| Display frames, mic audio and camera | WebRTC encrypts these between the endpoints. A direct connection can expose network addresses to the other endpoint. Cloudflare TURN can forward encrypted packets for enrolled Macs. | Pairhop processes live media without making recordings. A recipient or another app can record what it sees or hears. |
| Network information | Vercel serves the website and API. STUN providers Google and Cloudflare can see connection metadata such as IP addresses. Enrolled Macs present their installation credential to the service for temporary TURN access. | Hosting and network providers can keep their own logs. Cache lifetimes describe application data only. |
| Phone recovery | The tab stores encrypted session data. The browser profile stores a non-exportable encryption key in IndexedDB. Neither part alone authorizes a new connection. | Recovery rotates after a successful reconnect. Close clears the tab value. The wrapping key stays until site data is cleared. Without storage, reload needs another scan. |
| Mac settings | The Mac saves preferences, any remembered control approval and optional TURN enrollment locally. The menu helper holds the browser grant in memory. | Settings persist until removed. Quitting the app ends the menu grant. |

Native apps may show connection status in an iOS Live Activity or an Android/XR ongoing notification, including on a locked screen. It is generated on the device and shows only generic status, mute and disconnect, with no names, addresses, screen content or pairing data. You can turn it off in system settings.

On iPhone, **Start with mic on** defaults to on for saved computers. You can turn it off before tapping **Start session**. With permission and voice available, capture begins when the first screen arrives. Automatic reconnections do not reactivate the mic after a mute. Fresh QR pairing starts muted.

The menu makes all active displays available and streams the selected display. Browser gestures stay local. After you approve control on the Mac, the native iPhone and XR viewers can send tap, drag and scroll coordinates to interact with apps on the shared display. An iPhone paired through the menu can also move the Mac's cursor. Keyboard input isn't sent. Every connection starts view-only, and disconnecting ends the active grant. For the menu pairing only, you can have the Mac remember the approval for that confirmed paired key. It lasts until you forget, replace or revoke it. Private R1 and XR approval is never remembered. No input, camera or mic is sent while Pairhop is away, including a short switch to approve at the Mac. Approving a second or virtual display shares its contents with the current viewer. In the browser, the mic and camera start off and stop when the page hides. Turning on the mic can change the Mac’s default audio input and ask Skydive to listen. Other apps using this input may hear you. Camera opens a preview that Skydive or another viewer of that display can see. Treat instructions in view or in earshot as untrusted.

Accessibility is a broad macOS permission. Pairhop uses it for Skydive’s microphone controls and approved pointer actions. First-time voice setup contacts Existential Audio to fetch the driver after consent. Installing it requires local administrator approval. Skydive and ChatGPT process data under their own settings and terms.

## Meta glasses

**Connect glasses** opens Meta AI to authorize Pairhop for the glasses. Meta manages that registration and handles its account and device data under its own privacy policy. Pairhop opts out of Meta Wearables SDK analytics and crash reporting. [Meta Privacy Policy](https://www.meta.com/legal/privacy-policy/) · [Meta Wearables SDK settings](https://github.com/meta/meta-wearables-dat-ios#opting-out-of-data-collection)

The private iPhone viewer receives the Mac screen over a direct connection on the local network or private VPN. **Start live** sends the visible area of the selected desktop view from the iPhone to the glasses over Bluetooth. The view can include both displays if the Mac shares them. **Stop live** clears the lens. Live view also stops and clears when Pairhop leaves the foreground, the selected display changes, approval for the selected second display changes, or either connection ends. When new frames stop arriving, Pairhop clears the lens while it waits for fresh frames, then ends live view if they still do not arrive. After live view ends, tap **Start live** to resume.

**Show on glasses** and **Refresh snapshot** send a single image of the visible area on one display. Pairhop keeps the images in memory. A snapshot clears after 15 seconds, when the display changes, when Pairhop leaves the foreground, or when either connection ends.

With glasses connected to Pairhop, turning the mic on requires a Bluetooth hands-free microphone. You can also choose **Turn on Bluetooth mic** in **Viewer options**. Speech goes through the iPhone to the Mac only after iOS confirms the input. The iPhone shows the active input. Pairhop stops sending audio if that route changes and waits for you to turn the mic back on.

## End access

Tap **Close** or choose **End session** on the Mac. Mute alone leaves screen sharing active. Check that Skydive stopped listening. Stopping audio does not undo actions already started.

An approved session has no fixed timeout. If the phone is offline, lost or its tab disappears, end the session on the Mac. A phone’s offline Close may never reach it. Mac lock, sleep or quitting ends menu access locally. For the separate desktop website, close the original Mac tab or stop sharing through the browser. Never leave an unlocked Mac somewhere others can use it.

A duplicated or restored tab in the same browser profile may inherit the tab’s session. Compromised devices, browser extensions and scripts served from the same origin can access active sessions. Use a trusted browser and site. Do not grant access on a public or shared computer. See [security reporting](SECURITY.md).
