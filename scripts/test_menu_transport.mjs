// SPDX-License-Identifier: GPL-3.0-only
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { test } from "node:test"
import { createContext, runInContext } from "node:vm"

const html = readFileSync(new URL("../MenuTransport.html", import.meta.url), "utf8")
const script = html.match(/<script>([\s\S]*?)<\/script>/)[1]

async function connection(resuming = false, channels = true) {
  let peer
  const events = []
  const sent = []
  const context = createContext({
    ArrayBuffer, Blob, Date, Uint8Array, atob, clearInterval, clearTimeout, setInterval, setTimeout,
    window: { webkit: { messageHandlers: { menuViewer: { postMessage: event => events.push(event) } } } },
    RTCPeerConnection: class {
      constructor() { peer = this }
      iceGatheringState = "complete"
      async setRemoteDescription(offer) { this.offer = offer }
      async createAnswer() { return { type: "answer", sdp: "synthetic answer" } }
      async setLocalDescription(answer) { this.localDescription = { toJSON: () => answer } }
      close() { this.closed = true }
    },
    FileReader: class {
      readAsDataURL(blob) {
        this.pending = blob.arrayBuffer().then(bytes => {
          this.result = "data:image/jpeg;base64," + Buffer.from(bytes).toString("base64")
          this.onload()
        })
        context.frameRead = this.pending
      }
    },
  })
  runInContext(script, context)
  const offer = { type: "offer", sdp: "synthetic offer" }
  const answer = await context.answerOffer(offer, [], resuming)
  assert.equal(peer.offer, offer)
  assert.equal(answer.type, "answer")
  const add = label => {
    const channel = { label, readyState: "connecting", bufferedAmount: 0, close() {}, send: text => sent.push(text) }
    peer.ondatachannel({ channel })
    return channel
  }
  const control = channels ? add("pocketdive") : undefined
  const pictures = channels ? add("pictures") : undefined
  return {
    context, control, pictures, events, sent, peer, add,
    open(channel) {
      channel.readyState = "open"
      channel.onopen()
    },
    host(message) {
      control.onmessage({ data: typeof message === "string" ? message : JSON.stringify(message) })
    },
    part(end, ...bytes) {
      pictures.onmessage({ data: Uint8Array.of(0, end, ...bytes).buffer })
    },
    partFor(display, end, ...bytes) {
      pictures.onmessage({ data: Uint8Array.of(display, end, ...bytes).buffer })
    },
    value(kind) {
      return events.filter(event => event.kind === kind).at(-1)?.value
    },
  }
}

test("waits for approval, assembles the first frame, then requests the next frame", async () => {
  const session = await connection()
  const { context, control, pictures, sent, events } = session
  try {
    session.open(control)
    context.answerSent()
    assert.deepEqual(sent, [])
    session.open(pictures)
    assert.deepEqual(sent, ["ready"])
    session.host({ type: "verify", code: "012345" })
    assert.equal(events[0]?.value, "012345")
    assert.deepEqual(sent, ["ready"])
    session.host({ type: "welcome", count: 2, resume: "synthetic grant" })
    assert.deepEqual(sent, ["ready"])
    assert.equal(session.value("approved"), "synthetic grant")
    assert.deepEqual(JSON.parse(session.value("capabilities")),
      { count: 2, voice: false, meter: false, sync: false })
    context.beginViewing()
    assert.deepEqual(sent, ["ready", "ping", "frame 0"])
    session.part(0, 0xff, 0xd8)
    session.part(1, 0xff, 0xd9)
    await context.frameRead
    assert.equal(session.value("frame"), Buffer.from([0xff, 0xd8, 0xff, 0xd9]).toString("base64"))
    assert.equal(sent.length, 3)
    context.frameDisplayed()
    assert.equal(sent.at(-1), "frame 0")
    context.leave()
    assert.equal(sent.at(-1), "bye")
  } finally {
    context.close()
  }
})

test("refuses a welcome or picture before the Mac verifies the phone", async () => {
  for (const input of ["welcome", "picture"]) {
    const session = await connection()
    session.open(session.control)
    session.open(session.pictures)
    session.context.answerSent()
    if (input === "welcome") session.host({ type: "welcome", count: 1 })
    else session.part(1, 0xff, 0xd8)
    assert.deepEqual(session.sent, ["ready"])
    assert.equal(session.events[0]?.kind, "ended")
    assert.equal(session.peer.closed, true)
  }
})

test("a Mac rejection ends the session without requesting a screen", async () => {
  const session = await connection()
  session.open(session.control)
  session.open(session.pictures)
  session.context.answerSent()
  session.host({ type: "verify", code: "987654" })
  session.host("ended")
  assert.deepEqual(session.sent, ["ready"])
  assert.equal(session.events.at(-1)?.value, "host")
  assert.equal(session.peer.closed, true)
})

test("a recovery welcome rotates the grant before capture without new digits", async () => {
  const session = await connection(true)
  const { context, sent, events } = session
  try {
    session.open(session.control)
    session.open(session.pictures)
    context.answerSent()
    session.host({ type: "welcome", count: 1, resume: "rotated grant" })
    assert.equal(session.value("approved"), "rotated grant")
    assert.equal(events.some(event => event.kind === "verify"), false)
    assert.deepEqual(sent, ["ready"])
    context.beginViewing()
    assert.deepEqual(sent, ["ready", "ping", "frame 0"])
    context.close()
    assert.equal(sent.includes("bye"), false)
  } finally {
    context.close()
  }
})

async function approved(welcome) {
  const session = await connection()
  session.open(session.control)
  session.open(session.pictures)
  session.context.answerSent()
  session.host({ type: "verify", code: "123456" })
  session.host({ type: "welcome", count: 1, ...welcome })
  session.context.beginViewing()
  return session
}

test("a repeated welcome re-reports the same trust key only, and the page keeps no copy of it", async () => {
  const key = "A".repeat(43)
  const session = await approved({ trust: key })
  const { context, sent } = session
  try {
    const trustEvents = () => session.events.filter(event => event.kind === "trust").length
    assert.equal(trustEvents(), 1)
    assert.equal(session.value("trust"), key)
    assert.equal(runInContext("typeof welcomeTrust", context), "undefined")
    assert.notEqual(runInContext("welcomeTag", context), key)
    context.confirmTrusted()
    session.host({ type: "welcome", count: 1, trust: key })
    assert.equal(trustEvents(), 2)
    assert.equal(session.value("trust"), key)
    session.host({ type: "welcome", count: 1, trust: "B".repeat(43) })
    assert.equal(session.value("ended"), "protocol")
    assert.equal(sent.filter(text => text === JSON.stringify({ type: "trusted" })).length, 1)
  } finally {
    context.close()
  }
})

test("switches displays and drops late parts of the old display", async () => {
  const session = await approved({ count: 2 })
  const { context, sent } = session
  try {
    context.selectDisplay(1)
    assert.equal(sent.at(-1), "frame 1")
    context.selectDisplay(2)
    context.selectDisplay(-1)
    context.selectDisplay("1")
    assert.equal(sent.filter(text => text.startsWith("frame")).length, 2)
    session.partFor(0, 0, 0xff, 0xd8)
    session.partFor(1, 1, 0xff, 0xd9)
    await context.frameRead
    assert.equal(session.value("frame"), Buffer.from([0xff, 0xd9]).toString("base64"))
    context.frameDisplayed()
    assert.equal(sent.at(-1), "frame 1")
    session.partFor(2, 1, 0xff, 0xd9)
    assert.equal(session.value("ended"), "protocol")
  } finally {
    context.close()
  }
})

test("relays a Skydive turn: mic, audio, levels, listening and a verified stop", async () => {
  const session = await approved({ voice: true, micMeter: true, sync: true })
  const { context, control, sent } = session
  try {
    assert.deepEqual(JSON.parse(session.value("capabilities")),
      { count: 1, voice: true, meter: true, sync: true })
    assert.equal(context.startMic("42"), true)
    assert.equal(sent.at(-1), "mic 42")
    const pcm = Buffer.alloc(960, 7).toString("base64")
    assert.equal(context.sendAudio(pcm, "42"), true)
    assert.equal(sent.at(-1).byteLength, 960)
    assert.equal(context.sendAudio(Buffer.alloc(10).toString("base64"), "42"), false)
    control.bufferedAmount = 20000
    const before = sent.length
    assert.equal(context.sendAudio(pcm, "42"), false)
    assert.equal(sent.length, before)
    control.bufferedAmount = 0
    session.host("level 41 900")
    assert.equal(session.value("level"), undefined)
    session.host("level 42 900")
    assert.equal(session.value("level"), "900")
    session.host({ type: "skydive", state: "listening", id: "" })
    assert.equal(session.value("skydive"), "listening ")
    context.stopMic("77")
    assert.equal(sent.at(-1), "stop-listening 77")
    session.host({ type: "skydive", state: "stopped", id: "77" })
    assert.equal(session.value("skydive"), "stopped 77")
    session.host("muted")
    assert.equal(session.events.at(-1).kind, "muted")
    assert.equal(session.value("ended"), undefined)
    context.stopMic(null)
    assert.equal(sent.at(-1), "mute")
  } finally {
    context.close()
  }
})

test("a view-only session refuses mic traffic", async () => {
  const session = await approved({ voice: false })
  const { context, sent } = session
  try {
    assert.equal(context.startMic("5"), false)
    assert.equal(context.sendAudio(Buffer.alloc(960).toString("base64")), false)
    context.stopMic("5")
    assert.equal(sent.some(text => typeof text === "string" && /^(mic|mute|stop)/.test(text)), false)
    session.host("level 5 10")
    assert.equal(session.value("ended"), "protocol")
  } finally {
    context.close()
  }
})

test("sends camera frames on the pictures channel in 12 KB chunks and a stop marker", async () => {
  const session = await approved({ voice: false })
  const { context, pictures, control } = session
  try {
    const out = []
    pictures.send = packet => out.push(packet)
    // Not a real JPEG: the Mac checks it, the transport only moves bytes.
    const jpeg = Buffer.alloc(30000, 7)
    assert.equal(context.sendPhoto(jpeg.toString("base64")), true)
    assert.deepEqual(out.map(p => [p[0], p.length - 1]), [[0, 12288], [0, 12288], [1, 5424]])
    assert.equal(Buffer.concat(out.map(p => Buffer.from(p.subarray(1)))).equals(jpeg), true)
    out.length = 0
    context.stopPhoto()
    assert.deepEqual(out.map(p => [...p]), [[2, 0]])
    // Frames that are too big or arrive under upload pressure are dropped.
    out.length = 0
    assert.equal(context.sendPhoto(Buffer.alloc(368641).toString("base64")), false)
    pictures.bufferedAmount = 40000
    assert.equal(context.sendPhoto(jpeg.toString("base64")), false)
    pictures.bufferedAmount = 0
    assert.equal(out.length, 0)
    assert.equal(session.value("ended"), undefined)
    assert.equal(control.readyState, "open")
  } finally {
    context.close()
  }
})

test("camera frames yield to a live microphone and never go out before approval", async () => {
  const early = await connection()
  early.open(early.control)
  early.open(early.pictures)
  early.pictures.send = () => assert.fail("sent before approval")
  assert.equal(early.context.sendPhoto(Buffer.alloc(100, 1).toString("base64")), false)
  early.context.close()

  const session = await approved({ voice: true })
  const { context, pictures, control } = session
  try {
    const out = []
    pictures.send = packet => out.push(packet)
    assert.equal(context.startMic("9"), true)
    control.bufferedAmount = 4000
    assert.equal(context.sendPhoto(Buffer.alloc(100, 1).toString("base64")), false)
    control.bufferedAmount = 0
    assert.equal(context.sendPhoto(Buffer.alloc(100, 1).toString("base64")), true)
    context.stopMic(null)
    assert.equal(out.length, 1)
  } finally {
    context.close()
  }
})

// "The Mac shows the code, the iPhone enters it". Page contract (MenuTransport.html):
//   A new Mac helper, right after "ready", sends {"type":"entry"} on the control channel: the positive signal that it
//   wants the code from the phone. A build 8 to 10 helper never sends it (it sends `verify` and fails ANY packet), so
//   the phone sends nothing until it has seen `entry`.
//   sendCode(code) is called by Swift when the person has entered the code. It may be called at any time while the
//   pairing connects, so it queues. It returns true when it accepted the code and false (sending nothing, now or
//   later) when: the value is not a string of exactly six ASCII digits, this is a resume, a code was already accepted
//   (one attempt), the Mac already sent a legacy `verify`, or the session is approved or closed.
//   The code goes out as exactly {"type":"code","code":"NNNNNN"} on the control channel, at the moment both are true:
//   the `entry` message has arrived and a code is queued. Never before `entry`, and no timer is involved.
//   A legacy `verify` drops a queued code and reports the digits exactly as before (the fallback screen).
//   `entry` is only valid on a fresh pairing, once, and before any `verify`; `verify` after `entry` is likewise a
//   protocol error. The Mac's welcome is accepted after `entry` only once the code has actually gone out. A welcome
//   with no code sent (nothing queued, or queued but no `entry` yet) is still stop("protocol").
//   The page keeps no copy of a code it sent or dropped and never reports it back.
const entryCode = JSON.stringify({ type: "code", code: "730915" })
const entrySignal = { type: "entry" }

async function readyConnection(resuming = false) {
  const session = await connection(resuming)
  session.open(session.control)
  session.open(session.pictures)
  session.context.answerSent()
  return session
}

test("entry: a code typed while connecting is queued and goes out only when the Mac says entry", async () => {
  const session = await connection()
  const { context, sent } = session
  try {
    assert.equal(context.sendCode("730915"), true, "typed before anything is open")
    session.open(session.control)
    context.answerSent()
    assert.deepEqual(sent, [])
    session.open(session.pictures)
    assert.deepEqual(sent, ["ready"])
    await wait(150)
    assert.deepEqual(sent, ["ready"], "never before the entry signal, however long it takes")
    session.host(entrySignal)
    assert.deepEqual(sent, ["ready", entryCode])
    assert.deepEqual(JSON.parse(sent.at(-1)), { type: "code", code: "730915" })
    assert.equal(context.sendCode("730915"), false, "one attempt per QR")
    assert.equal(context.sendCode("111111"), false)
    await wait(50)
    assert.deepEqual(sent, ["ready", entryCode], "never sent twice")
    assert.equal(session.value("ended"), undefined)
  } finally {
    context.close()
  }
})

test("entry: a code typed after the entry signal goes out at once", async () => {
  const session = await readyConnection()
  const { context, sent } = session
  try {
    session.host(entrySignal)
    assert.deepEqual(sent, ["ready"], "nothing to send yet")
    assert.equal(context.sendCode("004217"), true)
    assert.deepEqual(sent, ["ready", JSON.stringify({ type: "code", code: "004217" })])
    assert.equal(session.value("ended"), undefined)
  } finally {
    context.close()
  }
})

test("entry: refuses anything that is not six ASCII digits and keeps the one attempt", async () => {
  for (const bad of ["", "12345", "1234567", "12345a", "123-456", " 730915", "730915 ", "１２３４５６", "١٢٣٤٥٦", null, undefined, 730915, {}]) {
    const session = await readyConnection()
    try {
      assert.equal(session.context.sendCode(bad), false, `accepted ${String(bad)}`)
      session.host(entrySignal)
      assert.deepEqual(session.sent, ["ready"])
      assert.equal(session.value("ended"), undefined, "a bad value is refused, not a protocol failure")
      assert.equal(session.context.sendCode("004217"), true, "the one attempt is still available")
      assert.equal(session.sent.at(-1), JSON.stringify({ type: "code", code: "004217" }))
    } finally {
      session.context.close()
    }
  }
})

test("entry: the Mac's welcome after the code approves without any verify message", async () => {
  const session = await readyConnection()
  const { context, sent } = session
  try {
    assert.equal(context.sendCode("730915"), true)
    session.host(entrySignal)
    assert.equal(sent.at(-1), entryCode)
    session.host({ type: "welcome", count: 2, resume: "synthetic grant", trust: "A".repeat(43) })
    assert.equal(session.events.some(event => event.kind === "verify"), false)
    assert.equal(session.value("approved"), "synthetic grant")
    assert.deepEqual(JSON.parse(session.value("capabilities")), { count: 2, voice: false, meter: false, sync: false })
    assert.equal(session.value("trust"), "A".repeat(43))
    assert.equal(session.value("ended"), undefined)
    assert.equal(context.sendCode("730915"), false, "no second code after approval")
    context.beginViewing()
    assert.deepEqual(sent.slice(-2), ["ping", "frame 0"])
  } finally {
    context.close()
  }
})

test("entry: a welcome with no code sent is still a protocol error", async () => {
  // [entry arrived, code queued]: nothing queued; queued but no entry; neither; the code went out would be fine.
  for (const [entry, queued] of [[true, false], [false, true], [false, false]]) {
    const session = await readyConnection()
    if (queued) assert.equal(session.context.sendCode("730915"), true)
    if (entry) session.host(entrySignal)
    session.host({ type: "welcome", count: 1 })
    assert.equal(session.value("ended"), "protocol", `entry=${entry} queued=${queued}`)
    assert.equal(session.value("approved"), undefined)
    assert.equal(session.peer.closed, true)
    assert.equal(session.context.sendCode("730915"), false, "nothing is sent on a closed session")
    assert.deepEqual(session.sent, ["ready"])
  }
})

test("entry: a wrong code ends the session without a screen request", async () => {
  const session = await readyConnection()
  assert.equal(session.context.sendCode("111111"), true)
  session.host(entrySignal)
  session.host("ended")
  assert.equal(session.value("ended"), "host")
  assert.equal(session.events.some(event => event.kind === "approved"), false)
  assert.equal(session.peer.closed, true)
  assert.deepEqual(session.sent, ["ready", JSON.stringify({ type: "code", code: "111111" })])
})

test("entry: a legacy Mac helper's verify wins: digits are reported and no code is ever sent", async () => {
  // The code was typed before the helper's verify arrived: it must be dropped, not sent.
  const queued = await readyConnection()
  try {
    assert.equal(queued.context.sendCode("730915"), true)
    queued.host({ type: "verify", code: "012345" })
    assert.equal(queued.value("verify"), "012345")
    await wait(150)
    assert.deepEqual(queued.sent, ["ready"], "a legacy helper would fail the check on this packet")
    assert.equal(queued.context.sendCode("730915"), false)
    queued.host({ type: "welcome", count: 1, resume: "synthetic grant" })
    assert.equal(queued.value("approved"), "synthetic grant")
    assert.equal(queued.value("ended"), undefined)
  } finally {
    queued.context.close()
  }
  // The code is typed after the verify arrived: refused at once.
  const late = await readyConnection()
  try {
    late.host({ type: "verify", code: "012345" })
    assert.equal(late.context.sendCode("730915"), false)
    assert.deepEqual(late.sent, ["ready"])
  } finally {
    late.context.close()
  }
})

test("entry: an out of order or repeated entry or verify is a protocol error", async () => {
  const cases = {
    "entry twice": [entrySignal, entrySignal],
    "verify after entry": [entrySignal, { type: "verify", code: "012345" }],
    "entry after verify": [{ type: "verify", code: "012345" }, entrySignal],
    "entry with extra fields": [{ type: "entry", code: "730915" }],
  }
  for (const [name, messages] of Object.entries(cases)) {
    const session = await readyConnection()
    for (const message of messages) session.host(message)
    assert.equal(session.value("ended"), "protocol", name)
    assert.equal(session.peer.closed, true, name)
  }
})

test("entry: a resume has no code step", async () => {
  const session = await readyConnection(true)
  const { context, sent } = session
  try {
    assert.equal(context.sendCode("730915"), false)
    assert.deepEqual(sent, ["ready"])
    session.host({ type: "welcome", count: 1, resume: "rotated grant" })
    assert.equal(session.value("approved"), "rotated grant")
    assert.equal(context.sendCode("730915"), false)
  } finally {
    context.close()
  }
  const stray = await readyConnection(true)
  stray.host(entrySignal)
  assert.equal(stray.value("ended"), "protocol", "a reconnect never gets the entry signal")
})

test("entry: closing the page drops a queued code", async () => {
  const session = await readyConnection()
  assert.equal(session.context.sendCode("730915"), true)
  session.context.close()
  session.host(entrySignal)
  assert.deepEqual(session.sent, ["ready"])
})

test("entry: the page keeps no copy of the code and never reports it back", async () => {
  const session = await readyConnection()
  try {
    assert.equal(session.context.sendCode("730915"), true)
    session.host(entrySignal)
    session.host({ type: "welcome", count: 1 })
    for (const name of ["code", "pendingCode", "queuedCode", "enteredCode", "typedCode", "sentCode"]) {
      assert.notEqual(runInContext(`typeof ${name} === "string" ? ${name} : ""`, session.context), "730915", name)
    }
    assert.equal(session.events.some(event => String(event.value ?? "").includes("730915")), false)
  } finally {
    session.context.close()
  }
})

// Phone-side ICE: the answer goes out after the first srflx plus a short grace, as soon as a relay
// exists, or at the 1 s cap, never after waiting for full gathering.
function gatheringAnswer({ state = "gathering", preset = [] } = {}) {
  const pending = new Set()
  const listeners = { icecandidate: new Set(), icegatheringstatechange: new Set() }
  const lines = [...preset]
  const peer = {
    iceGatheringState: state,
    addEventListener: (type, fn) => listeners[type].add(fn),
    removeEventListener: (type, fn) => listeners[type].delete(fn),
    async setRemoteDescription() {},
    async createAnswer() { return { type: "answer", sdp: "base" } },
    async setLocalDescription() {},
    get localDescription() {
      const sdp = ["base", ...lines].join("\n")
      return { sdp, toJSON: () => ({ type: "answer", sdp }) }
    },
    close() {},
    gather(type) {
      const candidate = `a=candidate:1 1 udp 1 203.0.113.9 5000 typ ${type}`
      lines.push(candidate)
      for (const fn of [...listeners.icecandidate]) fn({ candidate: { type, candidate } })
    },
    complete() {
      peer.iceGatheringState = "complete"
      for (const fn of [...listeners.icegatheringstatechange]) fn({})
    },
  }
  const context = createContext({
    ArrayBuffer, Blob, Date, Uint8Array, atob, clearInterval, setInterval,
    setTimeout: (fn, ms) => { const h = setTimeout(() => { pending.delete(h); fn() }, ms); pending.add(h); return h },
    clearTimeout: h => { pending.delete(h); clearTimeout(h) },
    window: { webkit: { messageHandlers: { menuViewer: { postMessage() {} } } } },
    RTCPeerConnection: class { constructor() { return peer } },
  })
  runInContext(script, context)
  const started = Date.now()
  const done = context.answerOffer({ type: "offer", sdp: "o" }, [], false).then(answer => ({
    answer, ms: Date.now() - started,
  }))
  const listenerCount = () => listeners.icecandidate.size + listeners.icegatheringstatechange.size
  return { peer, done, pending, listenerCount, context }
}

const wait = ms => new Promise(resolve => setTimeout(resolve, ms))

test("ICE: an already complete gathering answers immediately with nothing waiting", async () => {
  const g = gatheringAnswer({ state: "complete" })
  const { answer, ms } = await g.done
  assert.equal(answer.type, "answer")
  assert.ok(ms < 100, `took ${ms} ms`)
  assert.equal(g.pending.size, 0)
  assert.equal(g.listenerCount(), 0)
})

test("ICE: srflx then relay answers right away with the relay included", async () => {
  const g = gatheringAnswer()
  await wait(20)
  g.peer.gather("host")
  g.peer.gather("srflx")
  await wait(50)
  g.peer.gather("relay")
  const { answer, ms } = await g.done
  assert.ok(ms < 250, `took ${ms} ms`)
  assert.match(answer.sdp, / typ relay/)
  assert.match(answer.sdp, / typ srflx/)
  assert.equal(g.pending.size, 0, "grace and cap timers are cleared")
  assert.equal(g.listenerCount(), 0, "listeners are removed")
  g.peer.gather("relay") // a late candidate after the answer changes nothing and throws nothing
})

test("ICE: srflx alone answers after about 300 ms, not at the cap", async () => {
  const g = gatheringAnswer()
  await wait(20)
  g.peer.gather("host")
  g.peer.gather("srflx")
  const { answer, ms } = await g.done
  assert.ok(ms >= 270 && ms < 700, `took ${ms} ms`)
  assert.doesNotMatch(answer.sdp, / typ relay/)
  assert.match(answer.sdp, / typ srflx/)
  assert.equal(g.pending.size, 0)
  assert.equal(g.listenerCount(), 0)
})

test("ICE: nothing but host candidates answers at the 1 s cap with the full description", async () => {
  const g = gatheringAnswer()
  await wait(20)
  g.peer.gather("host")
  const { answer, ms } = await g.done
  assert.ok(ms >= 950 && ms < 1600, `took ${ms} ms`)
  assert.equal(answer.type, "answer")
  assert.match(answer.sdp, /^base\n/)
  assert.match(answer.sdp, / typ host/)
  assert.equal(g.pending.size, 0)
  assert.equal(g.listenerCount(), 0)
})

test("ICE: gathering completing early answers once and clears everything", async () => {
  const g = gatheringAnswer()
  await wait(20)
  g.peer.gather("srflx")
  g.peer.complete()
  const { ms } = await g.done
  assert.ok(ms < 250, `took ${ms} ms`)
  assert.equal(g.pending.size, 0)
  assert.equal(g.listenerCount(), 0)
})

test("ICE: a srflx or relay already in the local description is not waited for twice", async () => {
  const g = gatheringAnswer({ preset: ["a=candidate:1 1 udp 1 203.0.113.9 5000 typ relay"] })
  const { ms } = await g.done
  assert.ok(ms < 100, `took ${ms} ms`)
  assert.equal(g.pending.size, 0)
})

test("reports the Mac's name right after approved and before trust, and trusted stays exactly {type:trusted}", async () => {
  const key = "A".repeat(43)
  const session = await approved({ trust: key, name: "Studio Mac" })
  const { context, sent, events } = session
  try {
    const kinds = events.map(event => event.kind)
    const at = kind => kinds.indexOf(kind)
    assert.ok(at("approved") >= 0 && at("name") === at("approved") + 1 && at("trust") === at("name") + 1,
      "name sits between approved and trust: " + kinds.join(","))
    assert.equal(session.value("name"), "Studio Mac")
    assert.equal(events.filter(event => event.kind === "name").length, 1)
    context.confirmTrusted()
    assert.equal(sent.filter(text => text === '{"type":"trusted"}').length, 1)
    assert.equal(session.value("ended"), undefined)
  } finally {
    context.close()
  }
})

test("reports the name on a resume too, with no trust", async () => {
  const session = await connection(true)
  const { context, events } = session
  try {
    session.open(session.control)
    session.open(session.pictures)
    context.answerSent()
    session.host({ type: "welcome", count: 1, resume: "rotated grant", name: "Studio Mac" })
    const kinds = events.map(event => event.kind)
    assert.equal(kinds.indexOf("name"), kinds.indexOf("approved") + 1)
    assert.equal(session.value("name"), "Studio Mac")
    assert.equal(kinds.includes("trust"), false)
  } finally {
    context.close()
  }
})

test("a missing or odd name never ends the session and is only reported when it is a string", async () => {
  for (const name of [undefined, null, 5, true, ["x"], { a: 1 }]) {
    const session = await approved({ trust: "A".repeat(43), name })
    try {
      assert.equal(session.events.some(event => event.kind === "name"), false, "no name event for " + JSON.stringify(name))
      assert.equal(session.value("ended"), undefined)
      assert.equal(session.value("approved"), null)
      assert.equal(session.value("trust"), "A".repeat(43))
    } finally {
      session.context.close()
    }
  }
  for (const name of ["", "  ", "line\nbreak", "\u202eevil", "x".repeat(500)]) {
    const session = await approved({ name })
    try {
      assert.equal(session.value("ended"), undefined, "odd string name is passed on, not fatal")
      assert.equal(typeof session.value("name"), "string")
    } finally {
      session.context.close()
    }
  }
})

test("the name never reaches the page trace of trust or a repeated welcome", async () => {
  const key = "A".repeat(43)
  const session = await approved({ trust: key, name: "Studio Mac" })
  try {
    session.host({ type: "welcome", count: 1, trust: key, name: "Studio Mac" })
    assert.equal(session.value("ended"), undefined)
    assert.equal(session.events.filter(event => event.kind === "trust").length, 2)
    assert.equal(runInContext("typeof welcomeName", session.context), "undefined")
  } finally {
    session.context.close()
  }
})

// Route: the Mac's selected candidate, reported as one word and never an address.
function pairStats(remote, extra = {}) {
  return new Map([
    ["T", { type: "transport", selectedCandidatePairId: "P" }],
    ["P", { type: "candidate-pair", state: "succeeded", remoteCandidateId: "R", localCandidateId: "L", ...extra }],
    ["R", { type: "remote-candidate", ...remote }],
    ["L", { type: "local-candidate", candidateType: "host", address: "192.168.1.9" }],
  ])
}

async function routeFor(session, stats) {
  session.peer.getStats = async () => stats
  const before = session.events.filter(event => event.kind === "route").length
  await session.context.checkRoute()
  const events = session.events.filter(event => event.kind === "route")
  return events.length > before ? events.at(-1).value : undefined
}

test("route: a host candidate on a private LAN or link-local address is local", async () => {
  for (const address of ["192.168.1.20", "10.0.0.5", "172.16.4.4", "172.31.255.1", "169.254.7.7", "fe80::1c2:3%en0",
    "fd12:3456::1", "::ffff:192.168.0.4"]) {
    const session = await approved({})
    try {
      assert.equal(await routeFor(session, pairStats({ candidateType: "host", address })), "local", address)
    } finally {
      session.context.close()
    }
  }
})

test("route: Tailscale, srflx and relay are internet", async () => {
  const cases = [
    { candidateType: "host", address: "100.64.0.1" }, { candidateType: "host", address: "100.101.102.103" },
    { candidateType: "host", address: "100.127.255.254" },
    { candidateType: "srflx", address: "203.0.113.7" }, { candidateType: "srflx", address: "192.168.1.2" },
    { candidateType: "relay", address: "198.51.100.9" },
  ]
  for (const remote of cases) {
    const session = await approved({})
    try {
      assert.equal(await routeFor(session, pairStats(remote)), "internet", JSON.stringify(remote))
    } finally {
      session.context.close()
    }
  }
})

test("route: anything unclear reports nothing", async () => {
  const unclear = [
    { candidateType: "host", address: "203.0.113.7" }, { candidateType: "host", address: "100.63.0.1" },
    { candidateType: "host", address: "100.128.0.1" }, { candidateType: "host", address: "172.32.0.1" },
    { candidateType: "host", address: "172.15.0.1" }, { candidateType: "host", address: "192.169.1.1" },
    { candidateType: "host", address: "abcd.local" }, { candidateType: "host", address: "" },
    { candidateType: "host", address: "2001:db8::1" }, { candidateType: "host", address: "10.0.0" },
    { candidateType: "host", address: "10.0.0.256" }, { candidateType: "host" },
    { candidateType: "prflx", address: "192.168.1.2" }, { candidateType: "weird", address: "192.168.1.2" },
    { address: "192.168.1.2" },
  ]
  for (const remote of unclear) {
    const session = await approved({})
    try {
      assert.equal(await routeFor(session, pairStats(remote)), undefined, JSON.stringify(remote))
    } finally {
      session.context.close()
    }
  }
  const session = await approved({})
  try {
    assert.equal(await routeFor(session, new Map()), undefined)
    assert.equal(await routeFor(session, new Map([["P", { type: "candidate-pair", remoteCandidateId: "nope" }]])), undefined)
    assert.equal(await routeFor(session, new Map([["T", { type: "transport" }]])), undefined)
    assert.equal(session.value("ended"), undefined)
  } finally {
    session.context.close()
  }
})

test("route: falls back to the nominated pair, reads the older ip field, never reports an address", async () => {
  const session = await approved({})
  try {
    const stats = new Map([
      ["P", { type: "candidate-pair", state: "succeeded", nominated: true, remoteCandidateId: "R" }],
      ["R", { type: "remote-candidate", candidateType: "host", ip: "192.168.50.2" }],
    ])
    assert.equal(await routeFor(session, stats), "local")
    assert.deepEqual(session.events.filter(event => event.kind === "route").map(event => event.value), ["local"])
    assert.equal(JSON.stringify(session.events).includes("192.168"), false)
  } finally {
    session.context.close()
  }
})

test("route: reports again only when it changes, and a stats failure never ends the session", async () => {
  const session = await approved({})
  try {
    const lan = pairStats({ candidateType: "host", address: "192.168.1.20" })
    assert.equal(await routeFor(session, lan), "local")
    assert.equal(await routeFor(session, lan), undefined)
    assert.equal(await routeFor(session, pairStats({ candidateType: "relay", address: "198.51.100.9" })), "internet")
    assert.equal(await routeFor(session, lan), "local")
    session.peer.getStats = async () => { throw new Error("no stats") }
    await session.context.checkRoute()
    session.peer.getStats = () => { throw new Error("sync failure") }
    await session.context.checkRoute()
    session.peer.getStats = undefined
    await session.context.checkRoute()
    assert.equal(session.value("ended"), undefined)
    assert.equal(session.peer.closed, undefined)
  } finally {
    session.context.close()
  }
})

test("route: nothing before approval or after close", async () => {
  const session = await connection()
  try {
    session.peer.getStats = async () => pairStats({ candidateType: "host", address: "192.168.1.20" })
    await session.context.checkRoute()
    assert.equal(session.events.some(event => event.kind === "route"), false)
  } finally {
    session.context.close()
  }
  const done = await approved({})
  done.context.close()
  done.peer.getStats = async () => pairStats({ candidateType: "host", address: "192.168.1.20" })
  await done.context.checkRoute()
  assert.equal(done.events.some(event => event.kind === "route"), false)
})

// WebKit hides the Mac's host address in getStats (empty or missing), but the same candidate is in the offer.
function sdpWith(...lines) {
  const section = ["m=application 9 UDP/DTLS/SCTP webrtc-datachannel", "c=IN IP4 0.0.0.0", ...lines].join("\r\n")
  return ["v=0", "o=- 1 2 IN IP4 127.0.0.1", "s=-", "t=0 0", section, ""].join("\r\n")
}
const cand = (address, port = 54321, protocol = "udp", type = "host", foundation = 1) =>
  `a=candidate:${foundation} 1 ${protocol} 2130706431 ${address} ${port} typ ${type}`

async function routeWithOffer(remote, sdp) {
  const session = await approved({})
  try {
    session.peer.remoteDescription = { type: "offer", sdp }
    const value = await routeFor(session, pairStats(remote))
    assert.equal(session.value("ended"), undefined)
    assert.equal(JSON.stringify(session.events).includes("192.168"), false, "no address leaves the page")
    assert.equal(JSON.stringify(session.events).includes("203.0.113"), false, "no address leaves the page")
    return value
  } finally {
    session.context.close()
  }
}

test("route: an empty host address is read from the offer, LAN is local", async () => {
  const sdp = sdpWith(cand("192.168.1.20"))
  for (const hidden of [{ address: "" }, { address: null }, {}, { address: undefined, ip: "" }]) {
    const remote = { candidateType: "host", port: 54321, protocol: "udp", ...hidden }
    assert.equal(await routeWithOffer(remote, sdp), "local", JSON.stringify(hidden))
  }
  const linkLocal = sdpWith(cand("fe80::1c2:3"))
  assert.equal(await routeWithOffer({ candidateType: "host", address: "", port: 54321, protocol: "udp" }, linkLocal), "local")
})

test("route: an empty host address matching a Tailscale line is internet, a public line reports nothing", async () => {
  const remote = { candidateType: "host", address: "", port: 54321, protocol: "udp" }
  assert.equal(await routeWithOffer(remote, sdpWith(cand("100.101.102.103"))), "internet")
  assert.equal(await routeWithOffer(remote, sdpWith(cand("203.0.113.7"))), undefined)
})

test("route: the same candidate in every m-section agrees; disagreeing lines report nothing", async () => {
  const remote = { candidateType: "host", address: "", port: 54321, protocol: "udp" }
  const twice = sdpWith(cand("192.168.1.20")) + sdpWith(cand("192.168.1.20"))
  assert.equal(await routeWithOffer(remote, twice), "local")
  assert.equal(await routeWithOffer(remote, sdpWith(cand("192.168.1.20"), cand("192.168.1.20", 54321, "udp", "host", 2))), "local")
  assert.equal(await routeWithOffer(remote, sdpWith(cand("192.168.1.20"), cand("100.64.0.9", 54321, "udp", "host", 2))), undefined)
  assert.equal(await routeWithOffer(remote, sdpWith(cand("192.168.1.20"), cand("203.0.113.7", 54321, "udp", "host", 2))), undefined)
})

test("route: no matching line reports nothing (other port, other protocol, other type)", async () => {
  const remote = { candidateType: "host", address: "", port: 54321, protocol: "udp" }
  assert.equal(await routeWithOffer(remote, sdpWith(cand("192.168.1.20", 54322))), undefined)
  assert.equal(await routeWithOffer(remote, sdpWith(cand("192.168.1.20", 54321, "tcp"))), undefined)
  assert.equal(await routeWithOffer(remote, sdpWith(cand("192.168.1.20", 54321, "udp", "srflx"))), undefined)
  assert.equal(await routeWithOffer(remote, sdpWith()), undefined)
  assert.equal(await routeWithOffer({ candidateType: "host", address: "" }, sdpWith(cand("192.168.1.20"))), undefined)
})

test("route: protocol is matched case-insensitively and the stats port may be a string", async () => {
  const sdp = sdpWith(cand("10.0.0.5", 4000, "UDP"))
  assert.equal(await routeWithOffer({ candidateType: "host", address: "", port: "4000", protocol: "udp" }, sdp), "local")
})

test("route: prflx is unknown unless its port and protocol match a host line in the offer", async () => {
  const sdp = sdpWith(cand("192.168.1.20"))
  assert.equal(await routeWithOffer({ candidateType: "prflx", address: "", port: 54321, protocol: "udp" }, sdp), "local")
  assert.equal(await routeWithOffer({ candidateType: "prflx", address: "198.51.100.3", port: 54321, protocol: "udp" }, sdp), "local")
  assert.equal(await routeWithOffer({ candidateType: "prflx", address: "", port: 1, protocol: "udp" }, sdp), undefined)
  assert.equal(await routeWithOffer({ candidateType: "prflx", address: "192.168.1.20" }, sdpWith()), undefined)
})

test("route: an address in the stats still wins over the offer", async () => {
  const sdp = sdpWith(cand("203.0.113.7"))
  assert.equal(await routeWithOffer({ candidateType: "host", address: "192.168.1.20", port: 54321, protocol: "udp" }, sdp), "local")
  assert.equal(await routeWithOffer({ candidateType: "srflx", address: "", port: 54321, protocol: "udp" }, sdp), "internet")
})

test("route: a malformed or missing offer never ends the session", async () => {
  const remote = { candidateType: "host", address: "", port: 54321, protocol: "udp" }
  for (const sdp of [undefined, null, 5, {}, "", "garbage", "a=candidate:", "a=candidate:1 1 udp", "a=candidate:1 1 udp x y z typ host",
    "a=candidate:1 1 udp 1 192.168.1.2 notaport typ host", "a=candidate:1 1 udp 1 192.168.1.2 54321", "\u0000\u0001", "a=candidate:".repeat(5000)]) {
    assert.equal(await routeWithOffer(remote, sdp), undefined, String(sdp).slice(0, 20))
  }
  const session = await approved({})
  try {
    Object.defineProperty(session.peer, "remoteDescription", { get() { throw new Error("no description") } })
    assert.equal(await routeFor(session, pairStats(remote)), undefined)
    assert.equal(session.value("ended"), undefined)
  } finally {
    session.context.close()
  }
})

test("only sends touch gestures after the Mac approves control over an up-to-date frame", async () => {
  const session = await connection(true)
  const { context, control, pictures, sent } = session
  try {
    session.open(control)
    context.answerSent()
    session.open(pictures)
    context.touchMode(true)
    assert.deepEqual(sent, ["ready"])
    session.host({ type: "welcome", count: 2, pairhop: 1 })
    assert.deepEqual(sent, ["ready"])
    context.beginViewing()
    assert.deepEqual(sent, ["ready", "ping", "ph1 hello", "frame 0"])
    context.touchMode(true)
    assert.equal(sent.at(-1), "frame 0")
    session.host("PH1:ready")
    assert.equal(session.value("touch"), "ready")
    context.touchMode(true)
    context.touchCommand("tap 0 10000 10000")
    assert.equal(sent.at(-1), "ph1 request control")
    session.host("PH1:control:on")
    assert.equal(session.value("touch"), "on")
    context.touchCommand("tap 0 10000 10000")
    assert.equal(sent.at(-1), "ph1 request control")
    session.part(1, 0xff, 0xd8, 0xff, 0xd9)
    await context.frameRead
    context.frameDisplayed()
    for (const command of ["tap 1 5000 5000", "tap 0 10001 5000", "scroll 0 5000 5000 -11",
      "drag 0 5000 5000 -1 200", "tap 0 5000 5000 1", "drag 0 0 0 1 1\n"]) {
      context.touchCommand(command)
      assert.equal(sent.at(-1), "frame 0")
    }
    context.touchCommand("tap 0 10000 10000")
    assert.equal(sent.at(-1), "ph1 tap 0 10000 10000")
    context.touchCommand("drag 0 100 200 9000 9900")
    assert.equal(sent.at(-1), "ph1 drag 0 100 200 9000 9900")
    context.touchCommand("scroll 0 5000 5000 -10")
    assert.equal(sent.at(-1), "ph1 scroll 0 5000 5000 -10")
    context.selectDisplay(1)
    context.touchCommand("tap 1 0 0")
    assert.equal(sent.at(-1), "frame 1")
    context.touchMode(false)
    assert.equal(sent.at(-1), "ph1 release control")
    session.host("PH1:control:on")
    assert.equal(sent.at(-1), "ph1 release control")
    session.host("PH1:control:off")
    assert.equal(session.value("touch"), "off")
  } finally {
    context.close()
  }
})

test("the phone never asks an older host for touch control", async () => {
  const session = await connection(true)
  try {
    session.open(session.control)
    session.context.answerSent()
    session.open(session.pictures)
    session.host({ type: "welcome", count: 1 })
    session.context.touchMode(true)
    session.context.touchCommand("tap 0 1 2")
    assert.deepEqual(session.sent, ["ready"])
  } finally {
    session.context.close()
  }
})

test("a second mic start cannot overlap or send stale audio into a new turn", async () => {
  const session = await approved({ voice: true, micMeter: true })
  const { context, sent } = session
  const pcm = Buffer.alloc(960).toString("base64")
  try {
    assert.equal(context.startMic("11"), true)
    assert.equal(context.startMic("12"), false)
    assert.equal(sent.at(-1), "mic 11")
    context.stopMic(null)
    assert.equal(context.sendAudio(pcm, "11"), false)
    assert.equal(context.startMic("12"), true)
    assert.equal(context.sendAudio(pcm, "11"), false)
    assert.equal(context.sendAudio(pcm, "12"), true)
    session.host("muted")
    assert.equal(context.sendAudio(pcm, "12"), false)
  } finally {
    context.close()
  }
})

// A resume whose channels have not arrived, with timers the test runs by hand.
async function stuckConnection(state = "checking") {
  const session = await connection(true, false)
  const timers = new Map()
  let next = 0
  session.context.setTimeout = (run, delay) => {
    timers.set(++next, { run, delay })
    return next
  }
  session.context.clearTimeout = id => timers.delete(id)
  session.peer.iceConnectionState = state
  return {
    ...session,
    timers,
    fire() {
      for (const [id, timer] of [...timers]) {
        timers.delete(id)
        timer.run()
      }
    },
    ice(value) {
      session.peer.iceConnectionState = value
      session.peer.oniceconnectionstatechange()
    },
  }
}

test("fast retry: ICE still new or checking after 8 s ends the connection once", async () => {
  for (const state of ["new", "checking"]) {
    const session = await stuckConnection(state)
    session.context.answerSent(true)
    session.context.answerSent(true)
    assert.deepEqual([...session.timers.values()].map(t => t.delay), [8000])
    session.fire()
    assert.deepEqual(session.events.map(e => [e.kind, e.value]), [["ended", "connection"]])
    assert.equal(session.peer.closed, true)
  }
})

test("fast retry: legacy, fresh and later attempts keep the normal timeouts", async () => {
  for (const flag of [undefined, false, "true", 1]) {
    const session = await stuckConnection()
    session.context.answerSent(flag)
    assert.equal(session.timers.size, 0)
  }
})

test("fast retry: progress or close cancels the timer", async () => {
  const progress = {
    "ICE connected": s => s.ice("connected"),
    "ICE completed": s => s.ice("completed"),
    "peer connected": s => {
      s.peer.connectionState = "connected"
      s.peer.onconnectionstatechange()
    },
    "a channel": s => s.add("pocketdive"),
    "close": s => s.context.close(),
    "leave": s => s.context.leave(),
  }
  for (const [name, happen] of Object.entries(progress)) {
    const session = await stuckConnection()
    session.context.answerSent(true)
    assert.equal(session.timers.size, 1, name)
    happen(session)
    assert.equal(session.timers.size, 0, name)
    assert.equal(session.value("ended"), undefined, name)
  }
})

test("fast retry: progress before the answer is posted never arms, even if ICE checks again", async () => {
  for (const happen of [s => s.ice("connected"), s => s.add("pictures")]) {
    const session = await stuckConnection()
    happen(session)
    session.peer.iceConnectionState = "checking"
    session.context.answerSent(true)
    assert.equal(session.timers.size, 0)
  }
})

test("fast retry: a state that moved on without an event is left alone", async () => {
  for (const state of ["connected", "disconnected"]) {
    const session = await stuckConnection()
    session.context.answerSent(true)
    session.peer.iceConnectionState = state
    session.fire()
    assert.equal(session.value("ended"), undefined)
  }
})

test("fast retry: Swift passes the sealed decision to the page", () => {
  const swift = readFileSync(new URL("../MenuViewer.swift", import.meta.url), "utf8")
  assert.match(swift, /let fast = try await MenuSignaling\(invite: invite\)\.join\(/)
  assert.match(swift, /"answerSent\(fast\)", arguments: \["fast": fast\]/)
})

test("fast retry: only a valid welcome restores eligibility", () => {
  const swift = readFileSync(new URL("../MenuViewer.swift", import.meta.url), "utf8")
  assert.equal(swift.split("fastRetry.welcomed()").length, 2)
  const at = swift.indexOf("fastRetry.welcomed()")
  assert.ok(at > swift.indexOf("The Mac could not renew the session."))
  assert.ok(at > swift.indexOf("recovery = updated\n"))
})

test("fast retry: join keeps both the hello pacing and the opt-in", () => {
  const swift = readFileSync(new URL("../MenuSignaling.swift", import.meta.url), "utf8")
  assert.match(swift, /let retryDelays = MenuPace\.helloDelays\(resuming: resuming\)/)
  assert.match(swift, /try await postHello\(hello, using: session, retryDelays: retryDelays\)/)
  assert.match(swift, /private func postHello\(_ hello: Request, using session: URLSession, retryDelays: \[Int\]\)/)
  assert.match(swift, /let fast = await fastRetry\(offer\)/)
  assert.match(swift, /device: device, fastRetry: fast\)/)
})

test("pointer moves need the same grant and up-to-date frame as taps", async () => {
  const session = await connection(true)
  const { context, control, pictures, sent } = session
  const moves = () => sent.filter(value => typeof value === "string" && value.startsWith("ph1 move"))
  const frame = async display => {
    session.partFor(display, 1, 0xff, 0xd8, 0xff, 0xd9)
    await context.frameRead
    context.frameDisplayed()
  }
  try {
    session.open(control)
    context.answerSent()
    session.open(pictures)
    context.touchCommand("move 0 1 2")
    session.host({ type: "welcome", count: 2, pairhop: 1 })
    context.beginViewing()
    session.host("PH1:ready")
    await frame(0)
    context.touchCommand("move 0 1 2")
    context.touchMode(true)
    context.touchCommand("move 0 1 2")
    assert.deepEqual(moves(), [], "not before or while requesting")
    session.host("PH1:control:on")
    for (const bad of ["move 0 1", "move 0 1 2 3", "move 0 1 2 3 4", "move 0 10001 0", "move 0 0 10001",
      "move 0 -1 2", "move 1 1 2", "move 0 1 2\n", "move 0 1.5 2"]) context.touchCommand(bad)
    assert.deepEqual(moves(), [])
    context.touchCommand("move 0 0 10000")
    assert.deepEqual(moves(), ["ph1 move 0 0 10000"])

    context.selectDisplay(1)
    context.touchCommand("move 1 1 2")
    context.touchCommand("move 0 1 2")
    assert.equal(moves().length, 1, "stale display")
    await frame(1)
    context.touchCommand("move 1 3 4")
    assert.equal(moves().at(-1), "ph1 move 1 3 4")

    session.host("PH1:control:off")
    context.touchCommand("move 1 5 6")
    context.touchMode(true)
    session.host("PH1:control:on")
    context.touchMode(false)
    context.touchCommand("move 1 5 6")
    assert.equal(moves().length, 2, "revoked")
  } finally {
    context.close()
  }
})
