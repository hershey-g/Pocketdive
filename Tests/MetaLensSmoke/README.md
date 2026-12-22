# Meta lens smoke test

Open `MetaLensSmoke.xcodeproj` in Xcode 27 or later. Run the **MetaLensSmoke** scheme on an iPhone simulator with Xcode’s default simulator signing. Use the project’s test-only app ID and leave its Development Team empty. The harness needs no registration, Mac connection, or physical glasses.

The app uses the production `MetaLens.swift` and Meta’s MockDeviceKit. It pairs a mock Display, refreshes a labeled snapshot, waits for its 15-second expiry, and checks explicit clear, disconnect during a pending send, and reconnect.

The live test streams a numbered synthetic desktop with a moving window for at least 10 seconds. It checks that the mock preview changes, that the SDK completes 4–9 sends per second on average around the 8 fps target, and that a snapshot request is declined during Live. It also checks explicit stop and clear, automatic stop after the source stops supplying fresh frames, and disconnect during Live. After reconnecting, another explicit start is required to send frames.

Keep the app in the foreground during the automated sequence. The app shows **PASS** or the failing stage. The Xcode console logs `META TEST` messages, including the completed sends, elapsed time, average completion rate, and whether the mock preview changed.

The separate simulator project is the only target linking MockDeviceKit. A passing smoke test exercises the SDK’s simulated Display lifecycle. Verify Meta AI authorization, Bluetooth performance, legibility, and clearing independently on a physical Display. The simulator’s completed send rate does not measure the physical lens refresh rate.
