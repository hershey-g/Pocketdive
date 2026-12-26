# Pairhop contributor notes

For product and design calls read docs/PRODUCT.md and docs/DESIGN.md, and to check a change use .claude/skills/verify/SKILL.md.

Read HANDOFF.md before setup. Work on a feature branch and review changes against main. The build does not deploy or enable automatic login.

- Pairhop on iPhone and XR starts each connection in view-only mode. Allow taps, scrolling and completed drags on a shared display only after a viewer request and explicit approval on the Mac. Private R1 and XR approval is for that session. The menu path iPhone may also move the Mac cursor after a grant, and the Mac may remember its approval only for the same confirmed paired key, until forgotten, replaced or revoked. Never match by name, grant retroactively or add general auto control. Keep a visible way to revoke control and clear the active grant on disconnect, lock or reconnect. Send no input, camera or mic while the app is away. Keep legacy pointer and keyboard commands blocked. Keep camera, microphone, stop listening, additional displays and disconnect actions explicit. These rules apply with Skydive, Grok or any other assistant.
- Test using the synthetic host first. Avoid starting a second host on an occupied address. Leave the user's actual pairing, audio, login, and privacy settings alone during build tests.
- Treat every R1 invitation and QR as a reusable credential. Do not commit, log, post, or screenshot live pairing data. Keep certificate pinning, authentication, and the one-session limit intact.
- Use the recipient's own signing team. Keep provisioning files, Xcode user state, personal identifiers, builds, vendor packages, and helper binaries out of commits.
- Run the checks in HANDOFF.md for the targets you change. State which checks were simulated. Do not claim end-to-end speech or Windows verification from a compile.
