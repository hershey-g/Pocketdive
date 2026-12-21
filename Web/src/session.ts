// SPDX-License-Identifier: GPL-3.0-only
import { Pocket, type ListeningState } from "./pocket"
import { Invite, isSecret, newSecret, Recovery } from "./pair"
import { Reconnect } from "./reconnect"
import { forget, save, type Grant } from "./grant"
import { VoiceBridge, type VoiceStatus } from "./voice"

type Phase = "starting" | "waiting" | "reconnecting" | "connecting" | "check" | "live" | "ended"
export type Screen = { mid: string; label: string; track?: MediaStreamTrack }
export type State = {
  phase: Phase
  phone: boolean
  code: string
  qr: string
  expires: number
  message: string
  alert: string
  screen: Screen[]
  camera?: MediaStreamTrack
  microphone?: MediaStreamTrack
  busy: string
  route: string
  listening: ListeningState
  voice: VoiceStatus
}
type Item = Omit<Screen, "track">
const init = (phone: boolean): State => ({
  phase: "starting",
  phone,
  code: "",
  qr: "",
  expires: 0,
  message: "",
  alert: "",
  screen: [],
  busy: "",
  voice: "off",
  listening: "off",
  route: "",
})
export const stopped = (track?: MediaStreamTrack) => track?.stop()
export class Session {
  private invite = new Invite()
  private pc!: RTCPeerConnection
  private channel?: RTCDataChannel
  private bridge?: VoiceBridge
  private mediaVersion = 0
  private expiry?: number
  private wait?: number
  private heartbeat?: number
  private lastSignal = 0
  private legacyKey = ""
  private recovery?: Recovery
  private previous?: Recovery
  private retry?: Reconnect
  private attempting = false
  private saved = false
  private saveVersion = 0
  private epoch = 0
  private sharing: RTCRtpTransceiver[] = []
  display = ""
  private listeners = new Set<() => void>()
  private senders: { camera?: RTCRtpSender; microphone?: RTCRtpSender } = {}
  private camFacing = "environment"
  private audio = new Audio()
  // Chromium can leave WebRTC playout idle for a Web Audio source alone.
  // This element drives decoding for the meter/worklet. It is always muted.
  private decode = new Audio()
  private closed = false
  private negotiating = false
  private count = 0
  private activate?: WakeLockSentinel
  state: State
  pocket?: Pocket
  constructor(
    readonly phone: boolean,
    native = false,
    returning?: Grant,
  ) {
    if (native && phone) this.pocket = this.receiver()
    this.state = init(phone)
    if (returning) {
      this.recovery = new Recovery(returning.key)
      this.display = returning.display
      this.saved = true
    }
    document.addEventListener("visibilitychange", this.visibility)
    window.addEventListener("online", this.online)
    window.addEventListener("pageshow", this.show)
    window.addEventListener("pagehide", this.exit)
  }
  selectDisplay(label: string) {
    this.display = label
    if (this.phone && this.recovery && !this.closed) {
      const version = ++this.saveVersion
      void save({ key: this.recovery.secret, menu: !!this.pocket, display: label }).then((saved) => {
        if (!this.closed && version === this.saveVersion) this.saved = saved
      })
    }
  }
  private grant(key: unknown) {
    if (!isSecret(key)) return
    if (!this.phone) this.previous = this.recovery
    this.recovery = new Recovery(key)
    this.selectDisplay(this.display)
  }
  private receiver() {
    return new Pocket(
      (code) => {
        if (this.closed || this.state.phase !== "connecting") return
        clearTimeout(this.wait)
        this.wait = window.setTimeout(() => this.end("Pairing expired. Scan a new code on your Mac."), 61000)
        this.patch({ code, phase: "check" })
      },
      (count, voice, resume, rejoin) => {
        if (this.closed) return
        clearTimeout(this.wait)
        this.invite.dispose()
        if (rejoin) this.grant(resume)
        else this.legacyKey = isSecret(resume) ? resume : ""
        this.patch({
          code: "",
          route: voice ? "Voice ready" : "",
          screen: Array.from({ length: count }, (_, i) => ({ mid: String(i), label: "Screen " + (i + 1) })),
        })
        this.live()
      },
      this.warn,
      () => this.end("Your Mac ended the session."),
      this.interrupted,
      (reason) => {
        this.pocket?.stopMic(true)
        stopped(this.state.microphone)
        this.patch({
          microphone: undefined,
          alert: reason || "Your microphone paused. Tap Unmute to resume.",
        })
      },
      (listening) => this.patch({ listening }),
    )
  }
  // Only replace the transport. Retain the Mac's approved screen tracks and
  // local voice connection. No mic or camera track survives an interruption.
  private detach() {
    ++this.epoch
    ++this.mediaVersion
    clearTimeout(this.wait)
    clearInterval(this.heartbeat)
    clearTimeout(this.expiry)
    this.invite.dispose()
    if (this.pc) {
      this.pc.onconnectionstatechange = null
      this.pc.ondatachannel = null
    }
    if (this.channel) {
      this.channel.onmessage = this.channel.onopen = this.channel.onclose = this.channel.onerror = null
      this.channel = undefined
    }
    this.pocket?.close(false)
    stopped(this.state.microphone)
    stopped(this.state.camera)
    this.pc?.close()
    this.bridge?.feed()
    this.decode.pause()
    this.decode.srcObject = null
    this.audio.pause()
    this.audio.srcObject = null
    this.senders = {}
    this.sharing = []
    this.negotiating = false
    this.attempting = false
  }
  private interrupted = () => {
    if (this.closed) return
    const retrying = this.state.phase === "reconnecting"
    if (retrying && !this.attempting) return
    if (!this.recovery && (!this.legacyKey || this.state.phase !== "live")) {
      this.end("Connection lost. Scan a new code.")
      return
    }
    this.detach()
    this.patch({
      phase: "reconnecting",
      microphone: undefined,
      camera: undefined,
      screen: this.phone ? [] : this.state.screen,
      listening: "off",
      busy: "",
      alert: "",
    })
    if (this.recovery) {
      this.retry ??= new Reconnect(
        this.phone,
        this.recovery,
        this.attempt,
        () => this.end("The other device ended the session."),
        this.previous,
      )
      this.retry.schedule(retrying)
    } else {
      // Older menu builds accept the original single-use resume key only.
      const key = this.legacyKey
      this.legacyKey = ""
      this.attempt(key)
    }
  }
  private attempt = (key: string) => {
    if (this.closed || this.state.phase !== "reconnecting" || this.attempting) return
    this.attempting = true
    if (this.pocket) this.pocket = this.receiver()
    this.invite = new Invite(true)
    void this.start(key)
  }
  private online = () => {
    if (this.state.phase === "reconnecting" && !this.attempting) this.retry?.schedule()
    else if (this.state.phase === "live" && !document.hidden) this.pocket?.foreground()
  }
  private show = (e: PageTransitionEvent) => {
    if (e.persisted) location.reload()
  }
  private visibility = () => {
    if (this.closed) return
    if (this.state.phase === "reconnecting" && this.phone && this.retry) {
      if (document.hidden) {
        this.retry.stop()
        if (this.attempting) this.detach()
      } else this.retry.schedule()
    } else if (!document.hidden) this.online()
    void this.keepAwake()
  }
  subscribe = (cb: () => void) => {
    this.listeners.add(cb)
    return () => this.listeners.delete(cb)
  }
  get = () => this.state
  private keepAwake = async () => {
    if (document.hidden && this.phone) {
      ++this.mediaVersion
      this.pocket?.stopMic(!!this.state.microphone)
      this.pocket?.stopCamera()
      // iOS may suspend background tabs. Stop local capture before suspension.
      for (const kind of ["microphone", "camera"] as const) {
        stopped(this.state[kind])
        void this.senders[kind]?.replaceTrack(null).catch(() => {})
      }
      this.patch({ microphone: undefined, camera: undefined, busy: "" })
      this.announce()
    }
    if (
      !document.hidden &&
      (this.state.phase === "live" || this.state.phase === "reconnecting") &&
      (!this.activate || this.activate.released)
    ) {
      try {
        const lock = await navigator.wakeLock?.request("screen")
        if (this.closed) void lock?.release()
        else this.activate = lock
      } catch {
        /* Low power mode can disable wake locks. */
      }
    }
  }
  private patch(p: Partial<State>) {
    if (this.closed) return
    this.state = { ...this.state, ...p }
    this.listeners.forEach((cb) => cb())
  }
  warn = (alert: string) => this.patch({ alert })
  private exit = () => {
    // A reload, back-forward cache or browser discard can tear down the
    // document without ending the user's grant. Explicit Close always ends it.
    if (this.phone && this.recovery && this.saved) {
      this.closed = true
      this.retry?.stop()
      this.detach()
      void this.activate?.release()
    } else this.end()
  }
  end = (message = "Session ended. Both devices have disconnected.") => {
    if (this.closed) return
    ++this.epoch
    ++this.mediaVersion
    this.retry?.stop()
    this.recovery?.close()
    this.previous?.close()
    this.recovery = this.previous = undefined
    this.legacyKey = ""
    if (this.phone) forget()
    this.pocket?.close()
    this.send({ type: "bye" })
    this.bridge?.close()
    this.invite.dispose()
    clearTimeout(this.expiry)
    clearTimeout(this.wait)
    clearInterval(this.heartbeat)
    window.removeEventListener("pagehide", this.exit)
    window.removeEventListener("pageshow", this.show)
    window.removeEventListener("online", this.online)
    document.removeEventListener("visibilitychange", this.visibility)
    void this.activate?.release()
    this.state.screen.forEach((s) => stopped(s.track))
    stopped(this.state.microphone)
    stopped(this.state.camera)
    this.audio.pause()
    this.audio.srcObject = null
    this.decode.pause()
    this.decode.srcObject = null
    if (this.pc) {
      const pc = this.pc
      pc.onconnectionstatechange = null
      // Give the ordered channel a moment to deliver an intentional Close.
      if (this.state.phase === "live" || this.state.phase === "check")
        window.setTimeout(() => pc.close(), 1200)
      else pc.close()
    }
    this.patch({ ...init(this.phone), microphone: undefined, camera: undefined, phase: "ended", message })
    this.closed = true
  }
  private connecting = () => {
    if (this.closed || this.state.phase === "reconnecting") return
    this.patch({ phase: "connecting", qr: "" })
    this.wait = window.setTimeout(
      () => this.end("Couldn’t reach the other device. Check your connection and scan a fresh code."),
      35000,
    )
  }
  async start(secret?: string) {
    if (this.recovery && this.state.phase === "starting") return this.interrupted()
    const epoch = this.epoch
    const current = () => !this.closed && epoch === this.epoch
    const recovering = this.state.phase === "reconnecting"
    const invite = this.invite
    try {
      if (recovering) {
        // A single broken negotiation is disposable. Its timeout never
        // terminates a 0.4.4+ session or consumes the original approval.
        this.wait = window.setTimeout(
          () => {
            if (!current()) return
            if (this.retry) this.interrupted()
            else this.end("Your Mac didn’t reconnect in time. Scan a new code to start again.")
          },
          this.retry ? (this.phone ? 43000 : 25000) : 120000,
        )
      } else
        this.expiry = window.setTimeout(
          () => this.end("This pairing code expired. Start again on your Mac."),
          300000,
        )
      if (typeof RTCPeerConnection === "undefined") {
        throw Error(
          "This browser can’t connect to your Mac. Scan the code again and open the link in your phone’s main browser.",
        )
      }
      const pc = (this.pc = new RTCPeerConnection({
        iceServers: [{ urls: ["stun:stun.cloudflare.com:3478", "stun:stun.l.google.com:19302"] }],
        bundlePolicy: "max-bundle",
      }))
      pc.onconnectionstatechange = () => {
        if (current() && ["disconnected", "failed", "closed"].includes(pc.connectionState)) this.interrupted()
      }
      let code: string
      if (this.phone) {
        this.connecting()
        if (this.pocket) {
          const direct = this.pocket
          pc.ondatachannel = (e) => direct.bind(e.channel)
          await invite.join(secret || "", pc, () => {})
          if (current()) direct.connected()
          return
        }
        pc.ondatachannel = (e) => {
          if (current()) this.bind(e.channel)
        }
        code = await invite.join(secret || "", pc, () => {
          if (!current()) return
          const [mic, cam] = pc.getTransceivers()
          mic.direction = "sendonly"
          cam.direction = "sendonly"
          this.senders = { camera: cam.sender, microphone: mic.sender }
        })
      } else {
        pc.addTransceiver("audio", { direction: "recvonly" })
        pc.addTransceiver("video", { direction: "recvonly" })
        this.sharing = Array.from({ length: Math.max(this.state.screen.length, 1) }, () =>
          pc.addTransceiver("video", { direction: "sendonly" }),
        )
        this.bind(pc.createDataChannel("pocketdive"))
        if (recovering) await invite.create(secret!)
        else {
          const { qr } = await invite.open()
          if (!current()) return
          this.patch({ qr, expires: invite.expires, phase: "waiting" })
        }
        code = await invite.host(pc, () => {
          if (current()) this.connecting()
        })
      }
      if (!current()) return
      if (!recovering) this.patch({ code })
      this.ready()
    } catch (e) {
      if (!current()) return
      if (this.state.phase === "live") return
      if (recovering && this.retry) return this.interrupted()
      this.end(
        e instanceof Error && e.name === "Error"
          ? e.message
          : "Check your connection, then scan a new code on your Mac.",
      )
    }
  }
  private ready = () => {
    if (this.channel?.readyState !== "open") return
    if (this.state.phase === "reconnecting") {
      if (!this.phone && !this.negotiating) {
        this.negotiating = true
        const epoch = this.epoch
        void this.reattach(epoch).catch(() => {
          if (this.epoch === epoch) this.interrupted()
        })
      }
      return
    }
    if (this.state.phase !== "connecting" || !this.state.code) return
    clearTimeout(this.wait)
    this.invite.dispose()
    this.wait = window.setTimeout(() => this.end("Pairing expired. Scan a new code on your Mac."), 60000)
    this.patch({ phase: "check" })
  }
  private bind(c: RTCDataChannel) {
    if (this.closed || this.channel || c.label !== "pocketdive") {
      c.close()
      return
    }
    this.channel = c
    c.onopen = this.ready
    if (c.readyState === "open") this.ready()
    c.onclose = c.onerror = () => {
      if (c === this.channel) this.interrupted()
    }
    c.onmessage = (e) => {
      if (typeof e.data !== "string" || e.data.length > 128000) return
      if (c !== this.channel || this.closed) return
      void this.receive(e.data).catch(() => {
        if (c === this.channel) this.end("The other device sent an invalid message.")
      })
    }
  }
  private send(obj: object) {
    const c = this.channel
    if (c?.readyState === "open" && c.bufferedAmount < 262144) {
      try {
        c.send(JSON.stringify(obj))
      } catch {
        /* onclose handles shutdown */
      }
    }
  }
  private live() {
    clearTimeout(this.expiry)
    clearTimeout(this.wait)
    this.invite.dispose()
    this.retry?.stop()
    this.retry = undefined
    this.attempting = false
    this.patch({ phase: "live" })
    void this.keepAwake()
    if (!this.pocket && this.recovery) {
      this.lastSignal = Date.now()
      this.heartbeat = window.setInterval(() => {
        if (Date.now() - this.lastSignal > 20000) return this.interrupted()
        this.send({ type: "ping" })
      }, 4500)
    }
  }
  // Reattach the exact tracks still approved by the user. A stopped tab is
  // never recaptured. No track is sent before authenticating this new peer.
  private async reattach(epoch: number) {
    const screens = this.state.screen.filter((s) => s.track?.readyState === "live")
    await Promise.all(screens.map((s, i) => this.sharing[i].sender.replaceTrack(s.track!)))
    if (epoch !== this.epoch) return
    this.negotiating = false
    this.patch({
      screen: screens.flatMap((s, i) => {
        const mid = this.sharing[i].mid
        if (!mid || s.track?.readyState !== "live") return []
        s.track.onended = () => this.unshare(mid)
        return [{ ...s, mid }]
      }),
    })
    this.allow()
    this.publishScreens()
    this.route(this.state.route)
  }
  private allow() {
    this.grant(newSecret())
    this.live()
    this.send({ type: "approved", resume: this.recovery!.secret })
  }
  approve = (digits: string) => {
    if (this.phone || this.state.phase !== "check") return
    if (!/^[0-9]{6}$/.test(digits) || digits !== this.state.code) {
      this.end("That code didn’t match. Scan a new code to try again.")
      return
    }
    this.allow()
  }
  private async receive(raw: string) {
    const msg = JSON.parse(raw)
    if (msg.type === "bye") {
      this.end("The other device ended the session.")
      return
    }
    if (
      this.phone &&
      (this.state.phase === "check" || this.state.phase === "reconnecting") &&
      msg.type === "approved"
    ) {
      if (this.retry && !isSecret(msg.resume)) return this.interrupted()
      this.grant(msg.resume)
      this.live()
      this.send({ type: "joined" })
      return
    }
    if (this.state.phase !== "live") return
    this.lastSignal = Date.now()
    if (msg.type === "joined") this.previous = undefined
    if (msg.type === "ping") return this.send({ type: "pong" })
    const pc = this.pc
    if (this.phone) {
      if (msg.type === "screens") {
        const screen = (msg.items as Item[]).map((item) => {
          const track = pc.getTransceivers().find((t) => t.mid === item.mid)?.receiver.track
          if (!track) throw Error()
          return { ...item, track }
        })
        this.patch({ screen })
      } else if (msg.type === "add" && msg.offer.type === "offer") {
        await pc.setRemoteDescription(msg.offer)
        await pc.setLocalDescription(await pc.createAnswer())
        if (pc === this.pc && this.state.phase === "live")
          this.send({ type: "answer", answer: pc.localDescription })
      } else if (msg.type === "route") {
        this.patch({ route: String(msg.route).slice(0, 80) })
      }
      return
    }
    if (msg.type === "feed") {
      const [mic, cam] = pc.getTransceivers()
      const camera = msg.camera ? cam.receiver.track : undefined
      const microphone = msg.microphone ? mic.receiver.track : undefined
      const changed = microphone !== this.state.microphone
      this.patch({ camera, microphone })
      if (changed) {
        this.decode.muted = true
        this.decode.srcObject = microphone ? new MediaStream([microphone]) : null
        if (microphone) void this.decode.play().catch(() => {})
        if (this.state.voice === "ready") this.bridge?.feed(microphone)
        else if (!microphone) this.audio.pause()
        else if (this.state.route) await this.playAudio()
      }
    } else if (msg.type === "answer" && this.negotiating && msg.answer.type === "answer") {
      await pc.setRemoteDescription(msg.answer)
      if (pc !== this.pc || this.state.phase !== "live") return
      this.negotiating = false
      this.patch({ busy: "" })
      this.publishScreens()
    }
  }
  private publishScreens() {
    const items = this.state.screen.map(({ label, mid }) => ({ label, mid }))
    this.send({ type: "screens", items })
  }
  private track(m: MediaStreamTrack) {
    return this.pc.getTransceivers().find((t) => t.sender.track === m)
  }
  share = async () => {
    if (this.phone || this.state.phase !== "live" || this.state.busy) return
    const epoch = this.epoch
    const pc = this.pc
    this.patch({ busy: "share", alert: "" })
    let track: MediaStreamTrack | undefined
    try {
      if (!navigator.mediaDevices?.getDisplayMedia)
        throw Error("Open this page in a desktop browser that supports sharing your screen.")
      const stream = await navigator.mediaDevices.getDisplayMedia({
        video: { frameRate: { ideal: 24, max: 30 }, width: { ideal: 1920 } },
        audio: false,
      })
      track = stream.getVideoTracks()[0]
      if (epoch !== this.epoch) {
        track.stop()
        return
      }
      track.contentHint = "detail"
      const nt = pc
        .getTransceivers()
        .slice(2)
        .find((t) => !t.sender.track)
      const trans = nt || pc.addTransceiver(track, { direction: "sendonly" })
      if (nt) await trans.sender.replaceTrack(track)
      else {
        this.negotiating = true
        await pc.setLocalDescription(await pc.createOffer())
      }
      if (epoch !== this.epoch) {
        track.stop()
        return
      }
      const mid = trans.mid!
      const surface = track.getSettings().displaySurface
      const name = surface === "browser" ? "Tab" : surface === "window" ? "Window" : "Screen"
      const label = name + " " + ++this.count
      track.onended = () => this.unshare(mid)
      this.patch({ screen: [...this.state.screen, { mid, label, track }] })
      if (!nt) this.send({ type: "add", offer: this.pc.localDescription })
      else this.publishScreens()
    } catch (e) {
      stopped(track)
      if (epoch !== this.epoch) return
      if (this.negotiating) {
        this.end("Couldn’t add this screen. Pair again to try another.")
        return
      }
      if (e instanceof Error && e.name === "Error") this.warn(e.message)
      else
        this.warn(
          "Screen sharing was canceled or blocked. Check Screen Recording access on your Mac and try again.",
        )
    } finally {
      if (epoch === this.epoch && !this.negotiating) this.patch({ busy: "" })
    }
  }
  unshare = (mid: string) => {
    const item = this.state.screen.find((s) => s.mid === mid)
    if (!item?.track) return
    const t = this.state.phase === "live" ? this.track(item.track) : undefined
    item.track.stop()
    void t?.sender.replaceTrack(null)
    this.patch({ screen: this.state.screen.filter((s) => s.mid !== mid) })
    if (this.state.phase === "live" && !this.negotiating) this.publishScreens()
  }
  private announce() {
    this.send({ type: "feed", camera: !!this.state.camera, microphone: !!this.state.microphone })
  }
  stopListening = () => {
    if (
      this.closed ||
      !this.pocket ||
      this.state.phase !== "live" ||
      this.state.listening === "off" ||
      this.state.listening === "idle" ||
      this.state.listening === "stopping"
    )
      return
    // The browser mic is cut immediately, including when a camera request
    // is pending. This never starts a track and never ends the screen session.
    stopped(this.state.microphone)
    this.patch({ microphone: undefined, alert: "" })
    this.pocket.stopMic(true)
  }
  toggle = async (kind: "camera" | "microphone", flip = false) => {
    if (kind === "microphone" && this.state.listening === "stopping") return
    if (kind === "microphone" && this.state.microphone && this.state.listening !== "off")
      return this.stopListening()
    if (!this.phone || this.state.busy || this.state.phase !== "live") return
    const version = this.mediaVersion
    const sender = this.senders[kind]
    const direct = this.pocket
    if (direct && kind === "microphone" && !this.state.route) {
      this.warn("Finish voice setup in the Pairhop menu on your Mac, then scan again.")
      return
    }
    const stopNative = () => (kind === "camera" ? direct?.stopCamera() : direct?.stopMic())
    const prev = this.state[kind]
    this.patch({ busy: kind, alert: "" })
    let track: MediaStreamTrack | undefined
    try {
      if (prev) {
        prev.stop()
        stopNative()
        await sender?.replaceTrack(null)
        if (version !== this.mediaVersion) return
        this.patch({ [kind]: undefined })
        this.announce()
        if (!flip) return
        this.camFacing = this.camFacing === "environment" ? "user" : "environment"
      }
      if (direct && kind === "microphone") await direct.prepareMic()
      if (this.closed || version !== this.mediaVersion) return
      const stream = await navigator.mediaDevices.getUserMedia(
        kind === "camera"
          ? {
              video: {
                facingMode: { ideal: this.camFacing },
                width: { ideal: 1280 },
                height: { ideal: 720 },
                frameRate: { ideal: 24 },
              },
            }
          : { audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true } },
      )
      track = stream.getTracks()[0]
      if (this.closed || version !== this.mediaVersion) {
        track.stop()
        return
      }
      if (direct) {
        if (kind === "camera") await direct.startCamera(track)
        else direct.startMic(track)
      } else await sender!.replaceTrack(track)
      if (this.closed || version !== this.mediaVersion) {
        track.stop()
        return
      }
      track.onended = () => {
        if (this.state[kind] === track) {
          if (kind === "microphone" && direct) direct.stopMic(true)
          else stopNative()
          this.patch({ [kind]: undefined })
          this.announce()
        }
      }
      this.patch({ [kind]: track })
      this.announce()
    } catch {
      stopped(track)
      if (version !== this.mediaVersion) return
      stopNative()
      this.warn("Couldn’t start the " + kind + ". Check browser permissions, then try again.")
    } finally {
      if (version === this.mediaVersion) this.patch({ busy: "" })
    }
  }
  private route(route: string) {
    this.patch({ route })
    this.send({ type: "route", route })
  }
  private async playAudio() {
    const track = this.pc.getTransceivers()[0].receiver.track
    if (!this.audio.srcObject) this.audio.srcObject = new MediaStream([track])
    try {
      await this.audio.play()
    } catch {
      if (!this.closed && this.state.microphone) {
        this.warn("Select BlackHole again in the Mac tab to resume phone audio.")
        this.route("")
      }
    }
  }
  private manual = 0
  private clearOutput() {
    ++this.manual
    this.audio.pause()
    this.audio.srcObject = null
    this.route("")
  }
  disconnectVoice = () => {
    this.bridge?.close()
    this.bridge = undefined
    this.patch({ voice: "off" })
    this.clearOutput()
  }
  connectVoice = () => {
    if (this.phone || this.state.phase !== "live") return
    this.disconnectVoice()
    this.warn("")
    const bridge = new VoiceBridge((voice) => {
      if (this.bridge !== bridge || this.closed) return
      const previous = this.state.voice
      this.patch({ voice })
      if (voice === "ready") {
        this.route("Pairhop · BlackHole 2ch")
        bridge.feed(this.state.microphone)
      } else {
        this.route("")
        if (voice === "audio-error") this.warn("Voice stopped. Check BlackHole 2ch and reconnect Pairhop.")
        else if (previous === "ready") this.warn("Pairhop disconnected. Reconnect it to resume voice.")
      }
    })
    this.bridge = bridge
    try {
      bridge.open(this.state.code)
    } catch {
      bridge.close("missing")
    }
  }
  // Browser-only fallback, restricted to a specific virtual device. Never
  // use the default output, which could send the phone to the loudspeakers.
  useBlackHole = async () => {
    if (this.phone || this.state.phase !== "live") return
    this.disconnectVoice()
    this.warn("")
    const version = this.manual
    const current = () => !this.closed && version === this.manual
    const find = async () =>
      (await navigator.mediaDevices.enumerateDevices()).find(
        (d) =>
          d.kind === "audiooutput" &&
          !!d.deviceId &&
          d.deviceId !== "default" &&
          /^BlackHole 2ch(?:$| \()/i.test(d.label),
      )
    try {
      if (!("setSinkId" in this.audio)) throw Error("Use Chrome on your Mac for manual BlackHole routing.")
      let device = await find()
      if (!device && current()) {
        const s = await navigator.mediaDevices.getUserMedia({ audio: true })
        s.getTracks().forEach(stopped)
        device = await find()
      }
      if (!current()) return
      if (!device) throw Error("BlackHole 2ch wasn’t found. Install the driver and restart when ready.")
      await this.audio.setSinkId(device.deviceId)
      if (!current()) return
      this.route("BlackHole 2ch")
      await this.playAudio()
    } catch (e) {
      if (current())
        this.warn(
          e instanceof Error && e.name === "Error"
            ? e.message
            : "Allow Chrome mic access to find BlackHole 2ch.",
        )
    }
  }
}
