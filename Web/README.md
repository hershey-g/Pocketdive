# Pairhop in your phone’s browser

Start in the [Mac menu](../README.md). Open Pairhop, scan the menu QR with your iPhone camera and tap the link. Enter the six digits from your phone in the Mac menu. New scans require Mac 0.5 or later for this protection. The phone shows the main screen first, offers all displays available at pairing and sends voice or camera only when enabled. Hiding the page stops phone capture. Mac 0.5 keeps the pairing active across network changes, phone suspension and same-tab phone reloads. Keep the Mac awake. There is no Mac audio return.

The QR opens a standard HTTPS link. The phone browser needs WebRTC and Web Crypto for the connection, media capture for camera and microphone access, and AudioWorklet for voice. Test on physical devices as well as WebKit and Chromium. Rotate the phone while the camera is live. Verify that the display stays selected, the view fits the new orientation and all controls remain reachable.

## Optional desktop website

For a single window, individual Chrome tabs or a Mac without the app, open [the website](https://pairhop.app/) in Chrome on the Mac. Use the browser QR, type the six digits from your phone in the Mac tab and approve. Chrome asks the Mac user to pick each display, tab or window separately. This picker applies only to the desktop website. Keep the Mac tab open without reloading it. If the phone loses service, only previously approved screen tracks that are still live will be reattached. The phone can switch tracks, zoom and pan. For camera use, keep its preview visible to Skydive or float it in picture-in-picture.

For voice in the website path, finish setup in the Mac app. Choose **Connect Mac app** in the Mac tab. Allow local network access and the Pairhop launch. Check the digits again in the Mac app before approving. Unmute on your phone and confirm Listening in Skydive. Mute or disconnect to stop. Check the previous input returns. Other apps using the default Mac microphone can hear you too.

## Develop and verify

Use Node 22.13+ or a newer supported LTS. Run `npm ci --ignore-scripts`, then `npm run dev -- --host 127.0.0.1 --strictPort`. Vite handles the pairing endpoint locally. Phone capture requires HTTPS outside localhost. Use a real hosted origin for a physical phone. No private IP should be exposed on the internet.

Run the following from this folder. Install Playwright’s Chromium and WebKit builds first if missing. Use unused test ports. The native tests require macOS and Go.

```sh
npm run build
mkdir -p ../.build
(cd ../Host && go build -trimpath -o ../.build/pocketdive-host .)
npm run test:menu
VOICE_STRESS=1 npm run test:menu
WEBKIT=1 VOICE_STRESS=1 npm run test:menu
node tests/isolation.mjs
REJECT=wrong npm run test:menu
REJECT=cancel npm run test:menu
REJECT=mac npm run test:menu
REJECT=expire npm run test:menu
ISOLATION=1 REJOIN=1 HANDOFF=1 npm run test:menu
MEDIA=1 WRONG=1 npm test
WEBKIT=1 LAG=1 STOP_TIMEOUT=1 npm run test:menu
NO_SYNC=1 npm run test:menu
SCREEN_ONLY=1 npm run test:menu
npm run test:voice
MEDIA=1 HELPER=1 npm test
MEDIA=mac WEBKIT=1 HELPER=1 npm test
MEDIA=1 DECLINE=1 npm test
TAB=1 MEDIA=mac REJOIN=1 npm test
REJOIN=1 MEDIA=mac WEBKIT=1 HELPER=1 npm test
REJOIN=1 GAP_SECONDS=145 npm run test:menu
WEBKIT=1 REJOIN=1 FLAKY=1 HANDOFF=1 npm run test:menu
END_OFFLINE=mac npm run test:menu
END_OFFLINE=mac LATE_CLOSE=1 npm run test:menu
END_OFFLINE=phone npm run test:menu
```

The isolation script pairs two separate test Macs with two browser profiles and verifies that entering the other phone’s digits cannot grant access. LATE_CLOSE ends access while the phone is already asking for a new connection. ISOLATION copies the encrypted tab value into a separate browser profile and checks that it cannot rejoin. REJECT tests incorrect digits, phone cancellation, a closed parent pipe or timeout. WRONG tests incorrect digits on the desktop site. REJOIN exercises a transport loss and a reload of the phone tab. In the menu test it also simulates a hidden phone, verifies the key rotates and checks the second display’s pixels. GAP_SECONDS sets the real time to keep that phone offline. FLAKY forces two failed wake requests. END_OFFLINE checks revocation with no data channel and with the signaling service reachable. The Go tests use a simulated clock to exercise a 72-hour session and three-hour outage.

Mac 0.4.3 and later can confirm Stop listening in the menu connection. The test harness simulates the Accessibility results over the helper pipe. It checks stopping, retry while muted, a stale reply, an unconfirmed stop and continued camera and screen delivery. Set `STOP_TIMEOUT=1` to drop one reply or `NO_SYNC=1` to test manual control.

The two `VOICE_STRESS` runs send 200 and 400 ms bursts from a generated microphone while the camera is running. They check that the meter follows transmitted sound, stays connected through silent samples, and clears when Mac feedback is withheld. They verify an explicit retry with the same screen and camera. These checks simulate the audio device and Skydive. The separate Go tests exercise the native buffer without opening a microphone.

The menu harness launches a synthetic Go helper, decodes a QR in memory and checks the pixel pattern from two displays, camera flip and hide, audio, mute, disconnect and replay. It expects Vite at http://127.0.0.1:5173. Set PRODUCTION=1 on the menu test to use the production pairing service with synthetic media. WebKit runs in a phone-sized viewport with generated media. Set LAG=1 to simulate three missing-room responses after a fresh scan and check that the phone reuses its encrypted hello. Test a physical iPhone separately.

The desktop website harness decodes its QR in memory. It checks pre-approval isolation, displays, camera, local gestures, audio analysis, mute and cleanup. HELPER swaps only the OS launch for an auto-approved synthetic Go process with audio output disabled. TAB captures a dedicated sample tab using Chrome. Run one voice test at a time. The optional POCKET_URL points to the deployed origin, without a trailing slash. Never log a QR or invitation.

## Cloudflare Worker

`wrangler.jsonc` deploys the same `dist/` plus the pairing API as the `pocketdive` Worker. Static files are served directly with the headers in `public/_headers` (keep them equal to `vercel.json`; `npm run test:worker` checks). `/api/pair` runs `worker/index.ts`: request checks and per-IP limits happen in the front Worker, then each room id goes to its own Durable Object, so requests for one room are serialized and always see earlier writes. Both deploys share `api/_pair-core.ts`.

Set `TURN_KEY_ID`, `TURN_KEY_API_TOKEN` and `TURN_HOST_HASHES` with `npx wrangler secret put`, never as vars. `npm run cf:dev` runs it locally, `npm run cf:deploy` deploys. `npm run test:worker` builds, starts `wrangler dev --local` on a free port with fake TURN settings and checks the API. Add `SLOW=1` to wait out the 60 second wake expiry.

## Check the download

Run `npm run test:download` after installing the Playwright browsers. The test builds temporary sites with and without sample ZIPs, downloads the archives and checksums from localhost, compares the received bytes, checks the phone layout and rejects a damaged package. Pass a [signed staging folder](../RELEASING.md#apple-signing-and-notarization) as `npm run test:download -- /path/to/signed/Web` to test the real downloads. The test only modifies temporary copies.

## Deploy

The production build includes [Pairhop’s license](public/license.txt) and [third-party notices](public/third-party.txt). Regenerate both from the repository root with `python3 scripts/notices.py` after installing locked dependencies.

The **GitHub** link opens the [Pairhop branch](https://github.com/hershey-g/Pocketdive/tree/rename/pairhop) in a separate tab. The **Source code** link downloads the rename/pairhop branch from GitHub, or the matching source ZIP on a site staged with a Mac download. To update such a site, [stage the web app and source together](../RELEASING.md#stage-a-website-with-public-source). The staging command creates `public/source` outside Git. Do not deploy an ordinary checkout over the source download.

The **Download for Mac** button appears only in a signed staging tree with `Web/downloads`, two matching ZIPs and checksums. Keep that directory outside the Git checkout. The Vite build verifies that the files match the checksum list. It does not verify Apple signatures. Use only the output of the signed packaging command.

The Vercel project root must be **Web**. Deploy only this directory. Exclude native build artifacts, installers, credentials and signing materials from the deployment. The server uses short-lived regional runtime cache entries, so select a single function region. Eviction can require scanning a fresh code. Session content is sent over WebRTC.

### Cloudflare TURN

STUN runs by default. The menu app on an enrolled Mac can use Cloudflare TURN when WebRTC cannot connect directly. The optional desktop website and unenrolled installations use direct connections. The optional native iPhone app has its own private network requirements.

1. Create a dedicated [Cloudflare TURN key](https://developers.cloudflare.com/realtime/turn/generate-credentials/). Save the ID and API token in Vercel as sensitive server-side production variables `TURN_KEY_ID` and `TURN_KEY_API_TOKEN`. Never ship them in a client, bundle or QR.
2. On the Mac to enroll, run `/Applications/Pocketdive.app/Contents/MacOS/Pocketdive --turn-id` as the person who uses Pairhop. This creates a random installation secret in that user’s local application preferences if needed. It prints only the SHA-256 hash of the lowercase hex string. Keep installation details private.
3. Add the hash to the sensitive production variable `TURN_HOST_HASHES`. Preserve the existing comma-separated list. Temporary entries can use `hash:unixExpirySeconds`. Redeploy the Web project and reopen the Mac app. To revoke future issuance, remove that entry and redeploy. Already issued credentials can last up to two hours.
4. Scan the menu QR and keep the same browser tab open while switching networks. Check that the screen reappears in the same tab. Use the test harness below to verify the network route. Reconnection on Mac 0.5 continues while the session remains open. Each new connection can request fresh temporary credentials. After recovery verify the mic and camera are off, then test both again.

Use a dedicated, expiring test enrollment for the following synthetic production checks. Set `POCKETDIVE_TURN_ACCESS` privately in the test environment to a random 64-character lowercase hex string. Enroll its SHA-256 hash as above. Never print the secret or pass it as a command argument. The first two runs force the phone to use TURN after an interruption. The last run forces TURN throughout.

```sh
PRODUCTION=1 WEBKIT=1 HANDOFF=turn npm run test:menu
PRODUCTION=1 HANDOFF=turn npm run test:menu
PRODUCTION=1 WEBKIT=1 HANDOFF=1 POCKETDIVE_TEST_TURN_ONLY=1 npm run test:menu
```

The helper checks its selected ICE candidate pair. The tests also check for display pixels and fresh microphone samples. They simulate the outage and media. Repeat on a physical iPhone with Wi-Fi off to confirm carrier behavior. For a separate loopback test of the desktop website, supply a local TURN server as `POCKETDIVE_TEST_TURN=127.0.0.1:PORT` and `POCKETDIVE_TEST_PASSWORD` for user `probe` to the browser harness only.

Review [Cloudflare usage and pricing](https://developers.cloudflare.com/realtime/sfu/platform/pricing/) before enrolling more Macs. The current rate limiter is per function instance. Add durable quotas and a managed enrollment flow before offering metered access publicly.

Mac 0.5.1 generates `https://pocketdive.ai/` links and trusts only that exact origin for the browser voice bridge. The website builds its QR on the current origin. Vercel redirects www to the apex. The two previous production aliases move new visits to the apex before creating a room. Keep their pairing APIs live for existing installations. A server redirect on those aliases could carry a private fragment to another site and break recovery. Upgrade the Mac app to use the new site’s voice bridge.

For a domain change update Host/webvoice.go, Mac/PocketdiveMac.swift, Web/src/App.tsx, the canonical link and their tests together. Development localhost is permitted only with the synthetic host. Test the QR on the canonical site, www, and the previous aliases with POCKET_URL. Verify a previous menu build can still pair and reconnect on its original site. See [the architecture comparison](../ARCHITECTURE.md).
