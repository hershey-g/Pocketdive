# Pairhop product notes

Setup and use are in the [README](../README.md). Data handling is in [PRIVACY](../PRIVACY.md).

## Who it is for

- People who want to reach their own Mac from their iPhone or Pairhop XR.
- Mostly Skydive users who want to talk to it from the phone (inferred, please confirm). Skydive is optional.
- People comfortable building the Mac app from source, until a signed download ships (inferred, please confirm).

## What it does

- Pairs an iPhone and a Mac with one QR scan and a six-digit check.
- Shows the Mac's screens, sends the phone camera to the Mac and relays voice to Skydive.
- Lets a paired iPhone reconnect with one tap.
- Lets approved native viewers click, drag and scroll. The Mac can remember approval for individual verified private devices.
- Connects XREAL glasses through Pairhop XR and Meta Ray-Ban Display through the native iPhone app. Pairhop XR offers direct touch and a trackpad, with separate Main and Second windows on supported devices.

Status today:

- iPhone app: TestFlight invite not open yet. Mac app: build from source.
- Windows, Android and glasses are listed as coming soon on the site. Some code for them exists already.
- The Windows host has only been cross-compiled.

## What it does not do

- No Mac audio back to the phone.
- No remote keyboard, clipboard or arbitrary UI control.
- Cannot wake or unlock a Mac.
- No recordings.
- No accounts and no server for users to run.
- Not an OpenAI product.

## Principles that decide trade-offs

1. **The person at the Mac grants access.** A new pairing needs a one-time code check, tied to the Mac's screen or a local entry on the Mac. Control and extra displays need approval on the Mac. People can forget a saved iPhone and revoke remembered control for a verified private device. The viewer still chooses Control each session.
2. **View first, control by request.** Each connection starts view-only. Control is visible, revocable and cleared on disconnect, lock or reconnect.
3. **Sensitive actions are explicit.** Camera, mic, stop listening, extra displays and disconnect are deliberate user actions. These rules hold for Skydive, Grok or any assistant. Saved-computer sessions have a remembered **Start with mic on** choice. It starts off on XR. The Mac reports Skydive listening separately from mic audio sent by the viewer.
4. **Pair once, then stay out of the way.** A paired device can start a session while its mode is available. Switching modes during a live session needs confirmation in the Mac menu.
5. **Useful without voice.** Screens and camera work when voice is not set up.
6. **Do not break installs.** Internal Pocketdive names stay. Protocol changes stay compatible with older phones and Macs.
7. **Claim only what was tested.** Say what was simulated. A compile is not proof of speech or Windows support.
8. **Free and open source**, GPL-3.0-only, with upstream credit kept.
9. **Publishing is the owner's call.** Web deploys, releases and source publication need owner approval.
10. **Metered relay stays limited.** Cloudflare TURN is for enrolled Macs only.

## Open points to confirm

- The pitch leads with the iPhone app and Mac menu app. The browser and desktop website paths look secondary now that pairhop.app is an app-only page (inferred, please confirm).
- The site and README say to check that the digits match and approve on the Mac. For new iPhone apps, [ARCHITECTURE](../ARCHITECTURE.md) says you type the Mac's digits on the iPhone. The copy looks out of date (inferred, please confirm).
- CONTRIBUTING and AGENTS say to work against `main`. Recent product PRs merge into `pairhop`, the default branch (inferred, please confirm which is right).
