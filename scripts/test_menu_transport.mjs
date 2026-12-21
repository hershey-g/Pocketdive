// SPDX-License-Identifier: GPL-3.0-only
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { test } from "node:test"
import { createContext, runInContext } from "node:vm"

const html = readFileSync(new URL("../MenuTransport.html", import.meta.url), "utf8")
const script = html.match(/<script>([\s\S]*?)<\/script>/)[1]

async function connection(resuming = false) {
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
  const control = add("pocketdive")
  const pictures = add("pictures")
  return {
    context, control, pictures, events, sent, peer,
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
    assert.equal(context.sendAudio(pcm), true)
    assert.equal(sent.at(-1).byteLength, 960)
    assert.equal(context.sendAudio(Buffer.alloc(10).toString("base64")), false)
    control.bufferedAmount = 20000
    const before = sent.length
    assert.equal(context.sendAudio(pcm), true)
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
