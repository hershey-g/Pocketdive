# Pairhop contributor notes

Read HANDOFF.md before setup. Work on a feature branch and review changes against main. The build does not deploy or enable automatic login.

- Keep the phone viewer touch-safe. Single taps never click, pinch and drag stay local, and remote keyboard or pointer events must never control the Mac. Keep the camera, mute, stop listening and disconnect actions explicit. Preserve the menu host's input filter even if you change the iOS UI.
- Test using the synthetic host first. Avoid starting a second host on an occupied address. Leave the user's actual pairing, audio, login, and privacy settings alone during build tests.
- Treat every R1 invitation and QR as a reusable credential. Do not commit, log, post, or screenshot live pairing data. Keep certificate pinning, authentication, and the one-session limit intact.
- Use the recipient's own signing team. Keep provisioning files, Xcode user state, personal identifiers, builds, vendor packages, and helper binaries out of commits.
- Run the checks in HANDOFF.md for the targets you change. State which checks were simulated. Do not claim end-to-end speech or Windows verification from a compile.
