# Pairhop for Windows x64

**Pair once. Hop anywhere.**

Pairhop by Hershey G. Pairhop lets you see your PC's screens, show your phone camera and talk to Skydive from your phone.

This Windows build shares the main display and sends iPhone or Android XR microphone audio to a compatible input. Camera preview and Skydive controls are available on Mac.

Open **Pairhop.exe**. Keep **PairhopHost-Windows.exe** beside it in a trusted folder. Sharing starts off. No admin rights or changes to login or audio settings are required by the app.

1. Select the private network your iPhone or Android XR device can reach. Click **Start sharing**. If prompted by Windows Firewall, allow only the trusted private network. Never forward TCP 49721.
2. The pairing QR appears automatically. Scan it in Pairhop on your iPhone or Android XR device, or click **Copy pairing link** and paste the R1 link there. Save the PC there. No second Windows approval is needed. Copy overwrites the current clipboard. Keep the link private and replace it on the clipboard when finished. Anyone with a copy and network access can connect while sharing is on. The window requests Windows capture exclusion and hides the QR when a viewer connects. Never rely on capture exclusion alone.
3. The viewer sees your primary display. It cannot type, click or move the pointer. For voice, an existing VB-CABLE device is required. Select **CABLE Output** as the input in the receiving app and unmute on the phone or headset. Other apps using that input can hear the audio.

   The first time you unmute in a connection, after audio reaches VB-CABLE, Pairhop opens the official ChatGPT app (winget `OpenAI.ChatGPT`, Store package `OpenAI.Codex`) if it is closed. It does not open on QR display or connection alone, and it does not install anything or open ChatGPT Classic. Pairhop cannot type, click or see whether Skydive is listening. Select Skydive yourself if needed.
4. **Stop sharing** or close the window to disconnect. Disconnecting from the viewer leaves the PC available for reconnection. Locking or suspending the PC stops sharing. The R1 pairing remains in Windows Credential Manager. If your IP changes, rescan. To invalidate old codes, stop sharing and choose **Revoke pairings...**. Confirming rotates the identity before binding, so a port conflict can still leave old viewers revoked. Close any standalone host first.

This uses the native pinned TLS WebSocket path. Safari pairing, camera preview, multiple display selection and Mac Skydive automation are outside this path.

## Building from source

With Go 1.26.12 or newer on Windows x64, run `Windows\build.ps1` from PowerShell. Go uses the existing Host module and may fetch missing pinned dependencies. Output goes to `dist\windows-x64`. The portable build is unsigned.

The Windows bundle contains both executables, this README, LICENSE and ThirdParty.txt. The window and taskbar use the icon embedded in the app. If you change the artwork or Windows resource metadata, regenerate the checked-in ICO and resource object from the repo root with these PowerShell commands.

```powershell
Push-Location Host
go run ../Windows/icon/main.go cmd/pocketdive/winres/Pairhop.ico
Push-Location cmd/pocketdive
go run github.com/tc-hib/go-winres@v0.3.3 make --arch amd64
Pop-Location
Pop-Location
```

## Credits

Pairhop is a fork of Pocketdive by Samraaj Bath, licensed GPL-3.0-only. [Source code](https://github.com/hershey-g/Pocketdive).

Skydive is a product of OpenAI. Pairhop is an independent project and is not affiliated with or endorsed by OpenAI.

## Windows verification

- Check the Pairhop icon in the title bar, taskbar and File Explorer. Open About and check branding and credits.
- Check startup with no private network, reconnect and refresh. Test a missing helper and a busy port. Neither should show a QR or leave a hidden sharing process.
- Test at 100% and 150% display scaling. Use a disposable test pairing. Confirm the QR appears on Start, stays hidden after Hide and returns on Show. Check Copy and paste in Pairhop without screenshots or logging. Verify Windows clipboard history omits the link. Verify the window is excluded from the display stream and the QR disappears on connection.
- Check a second phone cannot connect concurrently. Test a saved phone after restart, then verify revocation with disposable test pairings only.
- With ChatGPT closed, connect and confirm nothing opens. Unmute with VB-CABLE present and confirm ChatGPT opens once. Repeat with it open (no second window), in the tray, not installed, and without VB-CABLE (nothing opens, mic stays off). Lock right after unmuting. Test with iPhone and Android XR.
- Check primary display motion, pinch and drag with no remote input. Test mute, unmute, missing VB-CABLE and actual speech with a test recording app.
- During streaming, test Stop, close, lock, sleep and forced UI exit. Verify the helper exits, audio stops and the listener is gone before restarting.
