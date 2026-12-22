# Meta lens smoke test

Open `MetaLensSmoke.xcodeproj` in Xcode 27 or later. Run the **MetaLensSmoke** scheme on an iPhone simulator with Xcode’s default simulator signing. Use the project’s test-only app ID and leave its Development Team empty. The harness needs no registration, Mac connection, or physical glasses.

The app uses the production `MetaLens.swift` and Meta’s MockDeviceKit. It pairs a mock Display, sends two labeled synthetic images, waits for the second image to expire after 15 seconds, then tests explicit clear, disconnect during a pending send, and reconnect. The app shows **PASS** or the failing stage. Check the Xcode console for `META TEST` messages and the in-app preview for the synthetic images. Keep it in the foreground during the automated sequence.

The separate simulator project is the only target linking MockDeviceKit. A passing smoke test exercises the SDK’s simulated Display lifecycle. Verify Meta AI authorization, Bluetooth, legibility and clearing independently on a physical Display.
