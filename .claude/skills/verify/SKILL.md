---
name: verify
description: Prove a Pairhop change works by driving the web app, pairing API, landing page and Windows host build on Linux, and say what needs a Mac or phone.
---

# Verify a Pairhop change

Run from the repo root. Needs Node 22.13+, Python 3 and curl. All test data is fake.

## Setup

Shell state may not carry between calls. Setup saves it to a file and prints the line to start every later block with. Run each block as one call, so servers start and stop together.

```sh
T=$(mktemp -d)
cat >$T/env.sh <<EOF
export T=$T PLAYWRIGHT_BROWSERS_PATH=$T/pw WRANGLER_SEND_METRICS=false
freeport() { python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])'; }
EOF
. $T/env.sh && (cd Web && npm ci --ignore-scripts && npx --no-install playwright install chromium)
echo ". $T/env.sh"
```

## Pick checks by what you changed

| Changed | Run |
| --- | --- |
| `Web/src`, `Web/api` | Build, browser pairing |
| `Web/worker`, `Web/api`, `wrangler.jsonc` | Pairing API |
| `Web/landing`, `wrangler.pairhop.jsonc` | Landing page |
| `MenuTransport.html`, `scripts/` | Script tests |
| `Host/` | Host on Linux, then a Mac |
| `*.swift`, `Mac/`, Xcode project | A Mac ([HANDOFF](../../../HANDOFF.md#regression-checks)) |

## Build, pairing API, script tests

```sh
. /tmp/tmp.XXXXXXXXXX/env.sh   # use the line Setup printed
(cd Web && npm run test:worker)   # builds, type-checks, runs wrangler dev --local on a free port
node --test scripts/test_menu_transport.mjs
python3 -m unittest discover -s scripts
```

Pass: `25 worker checks passed`, then `fail 0`, then `OK`. Counts grow as tests are added.

## Browser pairing, end to end

A desktop page and a phone-sized page pair through the local API and stream over WebRTC.

```sh
. /tmp/tmp.XXXXXXXXXX/env.sh   # use the line Setup printed
PORT=$(freeport)
(cd Web && exec node_modules/.bin/vite --host 127.0.0.1 --port $PORT --strictPort >$T/vite.log 2>&1) &
VITE=$!; sleep 4
for flags in "" WRONG=1 DECLINE=1 REJOIN=1; do
  (cd Web && env $flags POCKET_URL=http://127.0.0.1:$PORT SHOTS=$T/shots/ npm test) || echo "FAILED $flags"
done
kill $VITE
```

Pass: no `FAILED`. The plain run ends with `PASS screen removal, re-add, disconnection and track cleanup`. Screenshots land in `$T/shots`. Open them for UI changes. Lines like `/api/pair 410` during `REJOIN=1` are expected.

Browser path only. No Go helper, no Mac app.

## Landing page (pairhop.app)

```sh
. /tmp/tmp.XXXXXXXXXX/env.sh   # use the line Setup printed
PORT=$(freeport)
(cd Web && exec node_modules/.bin/wrangler dev --local -c wrangler.pairhop.jsonc --ip 127.0.0.1 \
  --port $PORT --inspector-port 0 --persist-to $T/wrangler --show-interactive-dev-session=false >$T/wrangler.log 2>&1) &
SITE=$!; sleep 7
(cd Web && BASE=http://127.0.0.1:$PORT SHOTS=$T/landing node --input-type=module) <<'EOF'
import { chromium } from "playwright"
import assert from "node:assert/strict"
const b = await chromium.launch()
for (const [name, width, height, colorScheme] of [["desktop", 1280, 800, "light"], ["phone", 393, 852, "dark"]]) {
  const p = await b.newPage({ viewport: { width, height }, colorScheme })
  const errors = []
  p.on("pageerror", (e) => errors.push(e.message))
  p.on("console", (m) => m.type() === "error" && errors.push(m.text()))
  assert.equal((await p.goto(process.env.BASE)).status(), 200)
  assert.match(await p.locator("h1").innerText(), /Pair once/)
  assert(await p.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "sideways scroll")
  await p.screenshot({ path: `${process.env.SHOTS}-${name}.png`, fullPage: true })
  assert.equal((await p.goto(process.env.BASE + "/privacy")).status(), 200)
  assert.deepEqual(errors, [])
  console.log("PASS", name)
}
await b.close()
EOF
kill $SITE
```

Pass: `PASS desktop` and `PASS phone`. Look at `$T/landing-*.png`. Add an assert for the thing you changed. The page loads Google Fonts, so it needs internet.

## Host on Linux

The host does not compile for Linux. You can cross-compile and vet the Windows build. Get the Go version in `Host/go.mod` into the temp folder if `go` is missing:

```sh
. /tmp/tmp.XXXXXXXXXX/env.sh   # use the line Setup printed
V=$(awk '$1=="go"{print $2}' Host/go.mod)
curl -sSfL https://go.dev/dl/go$V.linux-amd64.tar.gz | tar -xz -C $T   # x86_64 only
export PATH=$T/go/bin:$PATH GOPATH=$T/gopath GOCACHE=$T/gocache GOFLAGS=-modcacherw GOTOOLCHAIN=local
(cd Host && go mod download && go mod verify && GOOS=windows GOARCH=amd64 go vet ./... \
  && GOOS=windows GOARCH=amd64 go build -trimpath -o $T/host.exe .)
python3 scripts/notices.py && git status --short   # after dependency changes; needs npm ci and go
```

Pass: `all modules verified` and no errors. This type-checks Windows and shared code. It runs no Go tests and skips macOS files. For any `Host/` change, say the tests still need a Mac.

## Cannot be checked here

| What | Needs |
| --- | --- |
| Go tests, `test:menu`, `test:voice`, `HELPER=1`, `tests/isolation.mjs` | A Mac ([Web guide](../../../Web/README.md#develop-and-verify)) |
| Menu app, iPhone build, Swift tests, Meta lens smoke test | A Mac with Xcode ([HANDOFF](../../../HANDOFF.md#6-change-the-code)) |
| `WEBKIT=1`, `test:download` | WebKit system libraries (not on this box, needs sudo) |
| Camera, real mic, speech to Skydive, cellular, TURN | Real devices |

## Gotchas

- Never run `cf:deploy`, `wrangler deploy` or anything with `PRODUCTION=1`. They touch live services.
- Start `vite` and `wrangler` directly, as above. Killing `npm run dev` can leave Vite running.
- Use free ports. Stop only what you started.
- To check the source export, commit first, then `python3 scripts/source.py --output $T/src.zip`. It reads HEAD.
- CI (`.github/workflows/apple-build.yml`) runs for `main` only. A PR into `pairhop` gets no checks, so run these yourself.
- Never log, screenshot or commit a real pairing link or QR.
