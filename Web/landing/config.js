// SPDX-License-Identifier: GPL-3.0-only
// The public TestFlight invite for the iPhone app. The link only works once
// Apple approves the beta, so it stays saved here with TESTFLIGHT_OPEN false
// and the page shows "Beta invite coming soon". Flip TESTFLIGHT_OPEN to true
// once the link opens the join page.
export const TESTFLIGHT_URL = "https://testflight.apple.com/join/WCcNHTnG"
export const TESTFLIGHT_OPEN = false

// The Pairhop XR beta for Android phones, tablets and XREAL Aura. Put the Play
// testing opt-in link or a signed beta APK from this repo's GitHub Releases in
// ANDROID_URL, then flip ANDROID_OPEN to true. While it's false the card says
// "Beta coming soon" and Android and XREAL stay in the Coming soon list.
export const ANDROID_URL = "https://github.com/hershey-g/pairhop/releases/download/v0.8.1-beta/Pairhop-XR-0.8.1-beta.apk"
export const ANDROID_OPEN = true
