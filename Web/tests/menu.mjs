// SPDX-License-Identifier: GPL-3.0-only
import { chromium, webkit } from "playwright"
import { spawn } from "node:child_process"
import { createInterface } from "node:readline"
import { setTimeout as wait } from "node:timers/promises"
import assert from "node:assert/strict"
import { PNG } from "pngjs"
import jsQR from "jsqr"
import QRCode from "qrcode"

const moveToTURN = process.env.HANDOFF === "turn"
const handoff = !!process.env.HANDOFF
const forced = process.env.POCKETDIVE_TEST_TURN_ONLY === "1"
let recovering = false
let paths = [],
  invitations = 0
const local = !process.env.PRODUCTION
const useWebkit = !!process.env.WEBKIT
const silent = !!process.env.SCREEN_ONLY
const sync = !silent && !process.env.LEGACY && !process.env.NO_SYNC
const evidence = process.env.STOP_REVIEW
let stopCount = 0,
  previousStop = "",
  noResponse = false,
  cannotVerify = false
const args = [
  "-panel",
  "-demo",
  "-pocket",
  ...(silent ? ["-no-voice"] : []),
  ...(sync ? ["-sync-voice"] : []),
  ...(local ? ["-local-pair"] : []),
]
const host = spawn(process.env.POCKETDIVE_TEST_HOST || "../.build/pairhop-host", args)
let invite = "",
  joined = false,
  checks = 0,
  audio = false,
  peak = 0,
  photos = 0,
  hidden = false,
  ended = false
const events = createInterface({ input: host.stdout })
events.on("line", (line) => {
  if (/^(ice|transport) [a-z]+$/.test(line)) console.log("native", line)
  if (line.startsWith("pocket ")) {
    invite = line.slice(7)
    invitations++
  }
  if (/^path (turn|direct)$/.test(line)) {
    paths.push(line.slice(5))
    console.log("Selected", line)
  }
  if (line === "verify phone") checks++
  if (line === "session pocket") {
    joined = true
    host.stdin.write("visible\n")
  }
  if (line === "voice 1") {
    audio = true
    if (sync) host.stdin.write("listening\n")
  }
  // Stand in for the Mac accessibility check, never the actual Skydive UI.
  if (sync && /^stop-listening [0-9]+$/.test(line)) {
    const id = line.split(" ")[1]
    stopCount++
    if (previousStop) host.stdin.write("stopped " + previousStop + "\n")
    previousStop = id
    if (!noResponse) {
      const response = cannotVerify ? "unknown" : "stopped"
      setTimeout(() => {
        if (host.stdin.writable) host.stdin.write(response + " " + id + "\n")
      }, 420)
    }
  }
  if (line === "voice 0") audio = false
  if (line.startsWith("peak ")) peak = Math.max(peak, Number(line.slice(5)))
  if (line === "photo -") hidden = true
  else if (line.startsWith("photo ") && Buffer.from(line.slice(6), "base64").length > 500) photos++
  if (line === "recovering 1") recovering = true
  if (line === "recovering 0") recovering = false
  if (line === "session -") ended = true
  if (line.startsWith("error ")) console.log("Test host reported", line.slice(6, 20))
})
host.stdin.on("error", () => {})
host.on("error", () => console.error("Build the demo host first"))
const until = async (fn, label, ms = 15400) => {
  for (let i = 0; i * 70 < ms; i++) {
    if (fn()) return
    await wait(70)
  }
  throw Error("Timeout waiting for " + label)
}
const browser = useWebkit
  ? await webkit.launch()
  : await chromium.launch({ args: ["--use-fake-device-for-media-stream", "--use-fake-ui-for-media-stream"] })
const page = await browser.newPage({ viewport: { width: 393, height: 852 }, hasTouch: true, isMobile: true })
page.setDefaultTimeout(32000)
const button = (name) => page.getByRole("button", { name, exact: true })
try {
  await until(() => invite, "menu QR")
  const png = PNG.sync.read(await QRCode.toBuffer(invite, { width: 512 }))
  const scan = jsQR(new Uint8ClampedArray(png.data), png.width, png.height)?.data
  assert(scan && scan === invite)
  const expected = local ? "http://127.0.0.1:5173" : "https://pocketdive.ai"
  assert(scan.startsWith(expected + "/#pocket="), "Menu QR opened the wrong origin")
  if (!useWebkit) await page.context().grantPermissions(["camera", "microphone"])
  if (useWebkit)
    await page.addInitScript(() => {
      Object.getPrototypeOf(navigator.mediaDevices).getUserMedia = async ({ video }) => {
        if (video) {
          const c = document.createElement("canvas")
          c.width = 480
          c.height = 300
          const ctx = c.getContext("2d")
          setInterval(() => {
            ctx.fillStyle = "#1266da"
            ctx.fillRect(0, 0, 480, 300)
            ctx.fillStyle = "white"
            ctx.fillRect((Date.now() / 6) % 440, 130, 30, 30)
          }, 45)
          return c.captureStream(15)
        }
        const a = new AudioContext()
        const oscillator = a.createOscillator()
        const output = a.createMediaStreamDestination()
        oscillator.connect(output)
        oscillator.start()
        await a.resume()
        window.oscillator = oscillator
        return output.stream
      }
    })
  page.on("console", (msg) => {
    if (msg.text().startsWith("transport ")) console.log(msg.text().slice(0, 85))
  })
  await page.addInitScript(
    (force) => {
      const Peer = window.RTCPeerConnection
      window.RTCPeerConnection = class extends Peer {
        constructor(...args) {
          if (force === true || (force === "second" && window.testPeer))
            args[0] = { ...args[0], iceTransportPolicy: "relay" }
          super(...args)
          window.testPeer = this
          this.addEventListener("iceconnectionstatechange", () =>
            console.log("transport ice", this.iceConnectionState),
          )
          this.addEventListener("connectionstatechange", () =>
            console.log("transport pc", this.connectionState),
          )
          this.addEventListener("icecandidate", (e) =>
            console.log("transport candidate", e.candidate?.type || "complete"),
          )
          this.addEventListener("datachannel", (e) => {
            console.log("transport datachannel", e.channel.label)
            if (e.channel.label !== "pocketdive") return
            if (window.delivery)
              e.channel.addEventListener(
                "message",
                (e) => {
                  if (typeof e.data !== "string" || !e.data.startsWith("level ")) return
                  window.delivery.levels++
                  if (window.delivery.drop) e.stopImmediatePropagation()
                },
                { capture: true },
              )
            e.channel.addEventListener("message", ({ data }) => {
              if (typeof data !== "string" || !data.startsWith("{")) return
              const msg = JSON.parse(data)
              if (msg.type === "welcome" && msg.resume) {
                // Compare only fingerprints, never print a secret. A different IV
                // alone does not prove that the host rotated the actual grant.
                window.grantDigest = crypto.subtle
                  .digest("SHA-256", new TextEncoder().encode(msg.resume))
                  .then((bytes) => Array.from(new Uint8Array(bytes)).join(","))
              }
            })
          })
        }
      }
    },
    moveToTURN ? "second" : forced,
  )
  if (process.env.VOICE_STRESS) {
    assert(sync && !silent)
    await page.addInitScript(() => {
      // Batch only the phone's generated PCM. Keep control messages in order
      // and let the real WebRTC connection carry the desktop and camera.
      window.delivery = { batch: 1, levels: 0, silence: false, drop: false, frames: 0 }
      const original = RTCDataChannel.prototype.send
      const packets = []
      RTCDataChannel.prototype.send = function (data) {
        if (this.label !== "pocketdive") return original.call(this, data)
        if (typeof data === "string") {
          if (data === "mute" || data.startsWith("stop-listening ")) packets.length = 0
          return original.call(this, data)
        }
        if (data.byteLength !== 960) throw Error("Bad frame length")
        const d = window.delivery
        d.frames++
        packets.push(d.silence ? new ArrayBuffer(960) : data)
        if (packets.length >= d.batch) for (const frame of packets.splice(0)) original.call(this, frame)
      }
    })
  }
  let misses = 0
  if (process.env.LAG) {
    let firstHello
    await page.route("**/api/pair", async (route) => {
      const body = route.request().postDataJSON()
      if (body.action === "send" && body.slot === "hello" && misses < 3) {
        firstHello ??= body.box
        assert(firstHello === body.box, "A retry must use the same encrypted hello")
        misses++
        await route.fulfill({ status: 410, json: {} })
        return
      }
      await route.continue()
    })
  }
  await page.goto(scan)
  if (!process.env.LEGACY) {
    await page.locator(".digits").waitFor()
    await until(() => checks === 1, "local approval requested")
    const code = (await page.locator(".digits").innerText()).replace(/\s/g, "")
    assert(/^\d{6}$/.test(code))
    assert(!joined && !audio && !photos && !peak)
    assert(!(await page.locator(".screenVideo").count()))
    assert(await page.evaluate(() => !location.hash && !sessionStorage.getItem("pocketdive.rejoin.v2")))
    if (process.env.REJECT) {
      if (process.env.REJECT === "cancel") await button("Cancel").click()
      else if (process.env.REJECT === "mac") host.stdin.end()
      else if (process.env.REJECT !== "expire")
        host.stdin.write("allow " + ((+code + 1) % 1000000).toString().padStart(6, "0") + "\n")
      await until(() => host.exitCode !== null || host.signalCode !== null, "host refused pairing", 70000)
      assert(!joined && !audio && !photos && !peak && checks === 1)
      assert(await page.evaluate(() => sessionStorage.getItem("pocketdive.rejoin.v2") === null))
      console.log("PASS unapproved connection refused without media or rejoin access")
      process.exitCode = 0
      await browser.close()
      process.exit(0)
    }
    host.stdin.write("allow " + code + "\n")
    console.log("PASS phone code required before media and rejoin access")
  }
  // The synthetic desktops have identical dimensions and different white
  // markers. Check the received pixels so a frozen first display cannot pass.
  const seeDisplay = (second) =>
    page.waitForFunction((second) => {
      const image = document.querySelector(".screenVideo img")
      if (!image?.complete || image.naturalWidth !== 800) return false
      const canvas = document.createElement("canvas")
      canvas.width = 2
      canvas.height = 1
      const ctx = canvas.getContext("2d")
      ctx.drawImage(image, 285, 255, 1, 1, 0, 0, 1, 1)
      ctx.drawImage(image, 525, 255, 1, 1, 1, 0, 1, 1)
      const pixels = ctx.getImageData(0, 0, 2, 1).data
      return second ? pixels[4] > 210 && pixels[0] < 60 : pixels[0] > 210 && pixels[4] < 60
    }, second)
  await seeDisplay(false)
  assert.doesNotMatch(await page.locator("body").innerText(), /Via TURN|\bDirect\b|WebRTC|Safari/)
  assert(joined && !audio && !photos)
  if (process.env.LAG) {
    assert.equal(misses, 3)
    assert.equal(invitations, 1)
    console.log("PASS paired after three temporary missing-room responses with one QR")
  }
  assert.equal(await page.evaluate(() => location.hash), "")
  console.log("PASS scan to screen after local approval", useWebkit ? "WebKit" : "Chromium")
  await button("Screen 2").click()
  await seeDisplay(true)
  await button("Screen 1").click()
  await seeDisplay(false)
  await page.locator(".viewport").tap()
  await button("Zoom in").click()
  await button("Reset zoom").click()
  await button("Unmute").click()
  if (silent) {
    await page.getByText(/Finish voice setup/).waitFor()
    assert(!audio && !peak)
    console.log("PASS screen-only session keeps voice disabled")
  } else await until(() => audio && peak > 80, "non-silent PCM")
  if (sync) await page.getByText("Skydive is listening", { exact: true }).waitFor()
  else assert.equal(await button("Stop listening").count(), 0)
  if (evidence) await page.screenshot({ path: evidence + "/phone-voice.png" })
  await button("Camera").click()
  await until(() => photos > 1, "phone camera")
  if (process.env.VOICE_STRESS) {
    const meter = (on) =>
      page.waitForFunction(
        (on) => {
          const bar = document.querySelector(".voiceStatus .meter div")
          return bar && bar.style.width && parseFloat(bar.style.width) > 0 === on
        },
        on,
        { timeout: 5000 },
      )
    await meter(true)
    const before = photos
    for (const batch of [10, 20, 1]) {
      const levels = await page.evaluate((n) => {
        window.delivery.batch = n
        return window.delivery.levels
      }, batch)
      await wait(4000)
      assert(audio && !stopCount && !recovering)
      assert((await page.evaluate(() => window.delivery.levels)) >= levels + 5)
      await meter(true)
    }
    assert(photos > before + 5)
    // Mute the transmitted samples only. The local test source keeps playing.
    await page.evaluate(() => {
      window.delivery.silence = true
    })
    await meter(false)
    await wait(3000)
    assert(audio && !stopCount, "silence was incorrectly treated as a lost mic")
    await page.evaluate(() => {
      window.delivery.silence = false
    })
    await meter(true)
    // Simulate the reverse feedback path stalling during live capture.
    const sent = await page.evaluate(() => {
      window.delivery.drop = true
      return window.delivery.frames
    })
    await meter(false)
    await page.getByText(/Audio stopped reaching your Mac/).waitFor({ timeout: 5500 })
    assert((await page.evaluate(() => window.delivery.frames)) > sent + 60)
    await page.getByText("Skydive mic off", { exact: true }).waitFor()
    assert(!audio && stopCount === 1)
    const after = photos
    await until(() => photos > after + 1, "camera stayed on through audio failure")
    await seeDisplay(false)
    await page.evaluate(() => {
      window.delivery.drop = false
    })
    await button("Unmute").click()
    await meter(true)
    await until(() => audio, "explicit restart after audio loss")
    stopCount = 0
    console.log("PASS bursty audio, Mac meter, natural silence, lost playback feedback and explicit retry")
  }
  // Rotate in the same active tab. The screen should fit again and the phone
  // controls must stay reachable even with a short browser viewport.
  const checkControls = async (full = false) => {
    const names = [silent ? "Unmute" : "Mute", "Camera", "Flip camera", "Zoom in"]
    if (sync) names.push("Stop listening")
    if (full) names.push("Exit full screen")
    else names.push("Help", "Close", "Screen 1", "Screen 2", "Expand screen")
    for (const name of names) {
      const reachable = await button(name).evaluate((el) => {
        const box = el.getBoundingClientRect()
        const target = document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2)
        return (
          box.width > 0 &&
          box.height > 0 &&
          box.left >= 0 &&
          box.top >= 0 &&
          box.right <= innerWidth + 1 &&
          box.bottom <= innerHeight + 1 &&
          el.contains(target)
        )
      })
      assert(reachable, name + " is off screen or blocked at " + JSON.stringify(page.viewportSize()))
    }
  }
  await button("Zoom in").click()
  for (const [width, height] of [
    [852, 393],
    [667, 278],
    [568, 320],
    [932, 430],
  ]) {
    await page.setViewportSize({ width, height })
    await button("Zoom in").waitFor()
    await checkControls()
    if (evidence && width === 852) await page.screenshot({ path: evidence + "/phone-horizontal.png" })
    const frame = await page.locator(".viewport").boundingBox()
    assert(frame.height >= height - 1 && frame.width >= width * 0.7)
  }
  await button("Screen 2").click()
  await seeDisplay(true)
  await button("Expand screen").click()
  await checkControls(true)
  if (evidence) await page.screenshot({ path: evidence + "/phone-fullcamera.png" })
  await page.setViewportSize({ width: 320, height: 600 })
  await checkControls(true)
  await page.setViewportSize({ width: 393, height: 852 })
  await checkControls(true)
  await button("Exit full screen").click()
  await checkControls()
  assert.equal(await button("Screen 2").getAttribute("aria-pressed"), "true")
  assert.equal(invitations, 1)
  assert.equal(await button("Camera").getAttribute("aria-pressed"), "true")
  await button("Screen 1").click()
  await seeDisplay(false)
  console.log(
    "PASS portrait, landscape and expanded controls with camera, same connection and selected screen",
  )
  if (evidence) await page.screenshot({ path: evidence + "/phone-camera.png" })
  if (sync) {
    const before = photos
    await button("Stop listening").click()
    await until(() => !audio && stopCount === 1, "stop cuts off audio")
    await page.getByText("Stopping mic…", { exact: true }).waitFor()
    assert(await button("Unmute").isDisabled())
    if (evidence) await page.screenshot({ path: evidence + "/phone-stopping.png" })
    await page.getByText("Skydive mic off", { exact: true }).waitFor()
    await until(() => photos > before + 1, "stop kept camera")
    assert.equal(await button("Camera").getAttribute("aria-pressed"), "true")
    assert.equal(await button("Screen 1").getAttribute("aria-pressed"), "true")
    if (evidence) await page.screenshot({ path: evidence + "/phone-stopped.png" })
    cannotVerify = true
    await button("Stop listening").click()
    await until(() => stopCount === 2, "retry while muted")
    await page.getByText("Phone muted · Check Skydive", { exact: true }).waitFor()
    assert(!audio)
    if (evidence) await page.screenshot({ path: evidence + "/phone-check.png" })
    cannotVerify = false
    if (process.env.STOP_TIMEOUT) {
      noResponse = true
      await button("Stop listening").click()
      await page.getByText("Stopping mic…", { exact: true }).waitFor()
      await page.getByText("Phone muted · Check Skydive", { exact: true }).waitFor()
      noResponse = false
    }
    await button("Stop listening").click()
    await page.getByText("Skydive mic off", { exact: true }).waitFor()
    assert(!audio)
    await button("Unmute").click()
    await until(() => audio, "unmute after retry")
    console.log("PASS verified stop, retry without unmute, stale reply ignored, camera and screen retained")
  }
  await button("Flip camera").click()
  const count = photos
  await until(() => photos > count + 1, "camera flip")
  hidden = false
  await button("Camera").click()
  await until(() => hidden, "camera off")
  if (!silent) await button("Mute").click()
  await until(() => !audio, "mic off")
  if (sync) {
    await page.getByText("Skydive mic off", { exact: true }).waitFor()
    await button("Stop listening").click()
    await page.getByText("Stopping mic…", { exact: true }).waitFor()
    await page.getByText("Skydive mic off", { exact: true }).waitFor()
    assert(!audio)
    console.log("PASS stop after ordinary Mute cannot re-enable voice")
  }
  if (evidence) await page.screenshot({ path: evidence + "/phone-muted.png" })
  console.log(
    "PASS display selection, zoom, camera frames, flip and hide",
    silent ? "screen only" : "with audio and mute",
  )
  if (handoff) {
    if (!silent) {
      await button("Unmute").click()
      await until(() => audio, "audio before handoff")
    }
    const initial = photos
    await button("Camera").click()
    await until(() => photos > initial, "camera before handoff")
    // Remove the existing transport without sending an intentional session end.
    await page.context().setOffline(true)
    await page.evaluate(() => window.testPeer.close())
    await page.getByText("Reconnecting…", { exact: true }).waitFor()
    await wait(1300)
    await page.context().setOffline(false)
    await seeDisplay(false)
    await until(() => !audio, "audio stopped during handoff")
    assert.equal(invitations, 1)
    assert.equal(await page.evaluate(() => location.hash), "")
    assert.equal(await button("Camera").getAttribute("aria-pressed"), "false")
    assert.equal(await button("Unmute").getAttribute("aria-pressed"), "false")
    await button("Screen 2").click()
    await seeDisplay(true)
    if (!silent) {
      peak = 0
      await button("Unmute").click()
      await until(() => audio && peak > 80, "voice after handoff")
      await button("Mute").click()
      await until(() => !audio, "mute after handoff")
    }
    console.log("PASS recovered without a new QR, camera and mic remained off, screen and speech resumed")
  }
  if (process.env.REJOIN) {
    let failures = 0
    if (process.env.FLAKY)
      await page.route("**/api/pair", async (route) => {
        const body = route.request().postDataJSON()
        if (body.action === "resume" && body.slot === "wake" && failures < 2) {
          failures++
          await route.fulfill({ status: 503, json: {} })
          return
        }
        await route.continue()
      })
    await button("Screen 2").click()
    await seeDisplay(true)
    const mediaOff = async () => {
      await button("Unmute").waitFor()
      assert.equal(await button("Camera").getAttribute("aria-pressed"), "false")
      assert.equal(await button("Unmute").getAttribute("aria-pressed"), "false")
      assert.equal(await button("Screen 2").getAttribute("aria-pressed"), "true")
      assert(!audio && !ended && invitations === 1)
    }
    const remember = () =>
      page.evaluate(async () => {
        const raw = sessionStorage.getItem("pocketdive.rejoin.v2")
        if (!raw || location.hash || localStorage.length) return ""
        return (await window.grantDigest) || ""
      })
    await page.waitForFunction(() => sessionStorage.getItem("pocketdive.rejoin.v2"))
    const key = await remember()
    assert(key)
    if (process.env.ISOLATION) {
      const sealed = await page.evaluate(() => sessionStorage.getItem("pocketdive.rejoin.v2"))
      assert(!sealed.includes("{") && !sealed.includes('"key"'))
      const stranger = await browser.newPage({
        viewport: { width: 393, height: 852 },
        hasTouch: true,
        isMobile: true,
        userAgent: "iPhone",
      })
      let attempts = 0
      stranger.on("request", (r) => {
        if (new URL(r.url()).pathname === "/api/pair") attempts++
      })
      await stranger.addInitScript((value) => sessionStorage.setItem("pocketdive.rejoin.v2", value), sealed)
      await stranger.goto(new URL(scan).origin)
      await stranger.getByText("Start on your Mac").waitFor()
      assert.equal(attempts, 0)
      assert(await stranger.evaluate(() => !sessionStorage.getItem("pocketdive.rejoin.v2")))
      await stranger.close()
      console.log("PASS a copy of the tab data in another browser profile cannot start a reconnect")
    }
    if (!silent) {
      await button("Unmute").click()
      await until(() => audio, "mic active before hiding")
    }
    const before = photos
    await button("Camera").click()
    await until(() => photos > before, "camera active before hiding")
    hidden = false
    const background = async (value) =>
      page.evaluate((hidden) => {
        Object.defineProperty(document, "hidden", { get: () => hidden, configurable: true })
        document.dispatchEvent(new Event("visibilitychange"))
      }, value)
    await background(true)
    await until(() => !audio && hidden, "mic and camera released on hide")
    await page.context().setOffline(true)
    await page.evaluate(() => window.testPeer.close())
    await until(() => recovering, "Mac waiting for same phone")
    const gap = Number(process.env.GAP_SECONDS || 2)
    console.log("Pausing the hidden phone for", gap, "seconds")
    await wait(gap * 1000)
    assert(recovering && !ended && !audio)
    await page.context().setOffline(false)
    await background(false)
    await seeDisplay(true)
    await mediaOff()
    if (process.env.FLAKY) assert.equal(failures, 2)
    const next = await remember()
    assert(next && key !== next, "expected a fresh recovery key")
    console.log("PASS phone returned to Screen 2 after", gap, "seconds without another scan")
    await page.reload()
    await seeDisplay(true)
    await mediaOff()
    assert((await remember()) !== next, "refresh did not rotate the key")
    assert.equal(paths.length, handoff ? 4 : 3)
    console.log("PASS same-tab reload, rotated key and retained display, voice and camera stayed off")
  }
  if (moveToTURN) assert.equal(paths[1], "turn")
  if (forced) assert(paths.length > 0 && paths.every((p) => p === "turn"))
  if (process.env.END_OFFLINE) {
    // No channel is available for "bye". Exercise both directions of
    // authenticated revocation without allowing a new transport to start.
    await page.evaluate(() => {
      Object.defineProperty(document, "hidden", { get: () => true, configurable: true })
      document.dispatchEvent(new Event("visibilitychange"))
      window.testPeer.close()
    })
    await page.getByText("Reconnecting…", { exact: true }).waitFor()
    await until(() => recovering, "waiting for phone")
    if (process.env.END_OFFLINE === "mac") {
      if (process.env.LATE_CLOSE) {
        // The phone has already requested a fresh room when the Mac ends.
        const waking = page.waitForRequest(
          (r) =>
            new URL(r.url()).pathname === "/api/pair" &&
            r.method() === "POST" &&
            r.postDataJSON()?.slot === "wake",
        )
        await page.evaluate(() => {
          Object.defineProperty(document, "hidden", { get: () => false, configurable: true })
          document.dispatchEvent(new Event("visibilitychange"))
        })
        await waking
      }
      host.stdin.end()
      await until(() => ended, "Mac ended")
      if (!process.env.LATE_CLOSE)
        await page.evaluate(() => {
          Object.defineProperty(document, "hidden", { get: () => false, configurable: true })
          document.dispatchEvent(new Event("visibilitychange"))
        })
      await page.getByText("Session closed").waitFor()
    } else await button("Close").click()
    await until(() => ended, "revocation while disconnected")
    console.log("PASS", process.env.END_OFFLINE, "ended a session with no live transport")
  }
  if (process.env.LAG) {
    // An explicit Close must reach the Mac before either channel is torn down.
    await page.evaluate(() => {
      const send = RTCDataChannel.prototype.send
      RTCDataChannel.prototype.send = function (data) {
        if (data === "bye") {
          setTimeout(() => {
            if (this.readyState === "open") send.call(this, data)
          }, 350)
          return
        }
        return send.call(this, data)
      }
    })
  }
  if (!process.env.END_OFFLINE) await button("Close").click()
  await until(() => ended, "session end")
  if (!process.env.LEGACY) assert.equal(checks, 1)
  assert(await page.evaluate(() => sessionStorage.getItem("pocketdive.rejoin.v2") === null))
  if (process.env.LAG) console.log("PASS delayed Close ended the Mac session")
  await page.goto(scan)
  await page.getByText("Session closed").waitFor()
  console.log("PASS disconnect and replay rejection")
} catch (e) {
  console.error(
    (await page.locator("h2").allTextContents()).slice(0, 2),
    String(e)
      .split("\n")[0]
      .replace(/#pocket=[^ ]+/g, "[redacted]"),
  )
  process.exitCode = 1
} finally {
  host.kill()
  await browser.close()
}
