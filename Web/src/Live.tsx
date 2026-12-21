// SPDX-License-Identifier: GPL-3.0-only
import { useRef, useState, useEffect } from "react"
import {
  AlertCircle,
  Camera,
  CameraOff,
  CircleHelp,
  CircleStop,
  Maximize,
  Minimize,
  FlipHorizontal,
  Mic,
  MicOff,
  Monitor,
  MonitorUp,
  PictureInPicture2,
  Plus,
  Power,
  X,
  ZoomIn,
  ZoomOut,
  Video,
  Laptop,
  LockKeyhole,
} from "lucide-react"
import { Brand, type LiveProps } from "./App"
import type { Screen } from "./session"

function Stream({ track, fit = false }: { track: MediaStreamTrack; fit?: boolean }) {
  const ref = useRef<HTMLVideoElement>(null)
  useEffect(() => {
    const el = ref.current!
    el.srcObject = new MediaStream([track])
    const play = () => {
      void el.play().catch(() => {})
    }
    play()
    track.addEventListener("unmute", play)
    return () => {
      track.removeEventListener("unmute", play)
      el.pause()
      el.srcObject = null
    }
  }, [track])
  return <video ref={ref} className={fit ? "cover" : ""} muted autoPlay playsInline />
}
function Warning({ link, s }: LiveProps) {
  return s.alert ? (
    <div className="warning" role="alert">
      <AlertCircle size={19} />
      <span>{s.alert}</span>
      <button className="icon" aria-label="Dismiss" onClick={() => link.warn("")}>
        <X size={18} />
      </button>
    </div>
  ) : null
}
function Meter({ track, read }: { track?: MediaStreamTrack; read?: () => number }) {
  const bar = useRef<HTMLDivElement>(null)
  useEffect(() => {
    if (read) {
      const timer = setInterval(() => {
        if (bar.current) bar.current.style.width = read() + "%"
      }, 100)
      return () => clearInterval(timer)
    }
    if (!track || !window.AudioContext) return
    const ctx = new AudioContext()
    const src = ctx.createMediaStreamSource(new MediaStream([track]))
    const analyser = ctx.createAnalyser()
    analyser.fftSize = 256
    src.connect(analyser)
    const buf = new Uint8Array(analyser.fftSize)
    const timer = setInterval(() => {
      if (!bar.current) return
      analyser.getByteTimeDomainData(buf)
      const level = Math.max(...buf) - Math.min(...buf)
      bar.current.style.width = Math.min(100, level * 2) + "%"
    }, 100)
    return () => {
      clearInterval(timer)
      src.disconnect()
      void ctx.close()
    }
  }, [track, read])
  return (
    <div className="meter">
      <div ref={bar} key={track?.id} />
    </div>
  )
}
function AudioPanel({ link, s, show }: LiveProps) {
  const waiting = s.voice === "opening" || s.voice === "confirm"
  const ready = s.voice === "ready"
  return (
    <section className="group">
      <div className="row">
        <h3>
          <Mic size={18} />
          Talk to Skydive
        </h3>
        <button className="icon dim" aria-label="Voice setup" onClick={() => show("audio")}>
          <CircleHelp size={19} />
        </button>
      </div>
      <div className="line">
        <span>{s.microphone ? "Mic on" : "Mic off"}</span>
        <Meter track={s.microphone} />
      </div>
      <p className={s.route ? "audioReady" : s.voice === "missing" ? "audioSetup" : ""}>
        {ready
          ? s.microphone
            ? "Phone mic is on. Check that Skydive says Listening before you speak."
            : "Voice is connected. Unmute on your phone and check for Listening in Skydive."
          : s.route
            ? "Sending to BlackHole 2ch. Select it as the Mac input and unmute Skydive manually."
            : s.voice === "missing"
              ? "Couldn’t reach Pairhop. Finish setup in the Mac app and allow Chrome’s local network request."
              : waiting
                ? s.voice === "opening"
                  ? "Open Pairhop and allow access to the local network."
                  : "Check the six digits in Pairhop and approve voice on this Mac."
                : "Connect the Pairhop Mac app to talk to Skydive from your phone."}
      </p>
      <button
        className={s.route ? "danger" : "primary"}
        onClick={s.route || waiting ? link.disconnectVoice : link.connectVoice}
      >
        <Mic size={17} />
        {s.route ? "Disconnect voice" : waiting ? "Cancel" : "Connect Mac app"}
      </button>
      {!waiting && !s.route && (
        <details>
          <summary>Manual setup without the app</summary>
          <p>
            Choose BlackHole 2ch in Sound → Input. Chrome may request brief mic access to find it. Start
            Skydive yourself and restore your input after use.
          </p>
          <button className="soft" onClick={link.useBlackHole}>
            Use BlackHole 2ch
          </button>
        </details>
      )}
    </section>
  )
}
export function Mac(props: LiveProps) {
  const { link, s, show } = props
  const stage = useRef<HTMLDivElement>(null)

  return (
    <main className="desk">
      <header>
        <Brand />
        <nav>
          <button className="guide" onClick={() => show("guide")}>
            <CircleHelp size={18} />
            Help
          </button>
          <button className="danger" onClick={() => link.end()}>
            <Power size={17} />
            End session
          </button>
        </nav>
      </header>
      <div className="deskgrid">
        <div className="deskmain">
          <div className="row connected">
            <span>
              <i className="dot" />
              Phone connected
            </span>
            <button title="Connection details" onClick={() => show("privacy")}>
              <LockKeyhole size={15} />
              {s.code.slice(0, 3)} {s.code.slice(3)}
            </button>
          </div>
          <Warning {...props} />
          <div className="stage" ref={stage}>
            {s.camera ? (
              <Stream track={s.camera} />
            ) : (
              <div className="empty">
                <div className="bubble">
                  <CameraOff size={30} />
                </div>
                <h2>Phone camera is off</h2>
                <p>Tap Camera on your phone to show Skydive what you see.</p>
              </div>
            )}
            {s.camera && (
              <div className="float">
                <button
                  className="glass"
                  onClick={async () => {
                    try {
                      const video = stage.current!.querySelector("video")!
                      if (document.pictureInPictureElement) await document.exitPictureInPicture()
                      else await video.requestPictureInPicture()
                    } catch {
                      link.warn(
                        "Picture-in-picture is unavailable. Keep this tab visible to show Skydive your camera.",
                      )
                    }
                  }}
                >
                  <PictureInPicture2 size={17} />
                  Float video
                </button>
                <button
                  className="glass"
                  aria-label="Fullscreen camera"
                  onClick={() => {
                    void stage.current?.requestFullscreen?.()
                  }}
                >
                  <Maximize size={16} />
                </button>
              </div>
            )}
          </div>
          <div className="advice">
            <Video size={20} />
            <div>
              <strong>Keep the camera in view</strong>
              <p>
                Skydive can see the video while it’s visible on your display. Float it over another app to
                keep it in sight.
              </p>
            </div>
          </div>
        </div>
        <aside>
          <section className="group">
            <h3>
              <MonitorUp size={19} />
              Shared screens
            </h3>
            {s.screen.map((item) => (
              <div className="item" key={item.mid}>
                <div className="row">
                  <span>
                    <Monitor size={17} />
                    {item.label}
                  </span>
                  <button
                    className="icon dim"
                    title="Stop sharing"
                    aria-label={"Stop sharing " + item.label}
                    onClick={() => link.unshare(item.mid)}
                  >
                    <X size={17} />
                  </button>
                </div>
              </div>
            ))}
            <p>
              {s.screen.length
                ? "Repeat for each display."
                : "Pick a display, window or tab. You can add more than one."}
            </p>
            <button className="primary" disabled={!!s.busy} onClick={link.share}>
              <Plus size={18} />
              {s.busy ? "Adding…" : s.screen.length ? "Add another screen" : "Share a screen"}
            </button>
          </section>
          <AudioPanel {...props} />
        </aside>
      </div>
    </main>
  )
}
function View({ item, link }: { item: Screen; link: LiveProps["link"] }) {
  const photo = useRef<HTMLImageElement>(null)
  useEffect(() => {
    if (!link.pocket) return
    link.pocket.attach(Number(item.mid), photo.current)
    return () => link.pocket?.attach(Number(item.mid), null)
  }, [item.mid, link])
  const [scale, zoom] = useState(1)
  const [pan, move] = useState({ x: 0, y: 0 })
  const [full, toggle] = useState(false)
  const lastTap = useRef(0)
  const pointers = useRef(new Map<number, { x: number; y: number }>())
  const start = useRef({ x: 0, y: 0, at: 0, dist: 0, scale: 1, moved: false, ox: 0, oy: 0 })
  useEffect(() => {
    const orientation = window.matchMedia("(orientation: landscape)")
    const fit = () => {
      pointers.current.clear()
      lastTap.current = 0
      zoom(1)
      move({ x: 0, y: 0 })
    }
    orientation.addEventListener("change", fit)
    return () => orientation.removeEventListener("change", fit)
  }, [])
  const dist = () => {
    const [a, b] = [...pointers.current.values()]
    return Math.hypot(a.x - b.x, a.y - b.y)
  }
  function position(el: HTMLElement, x: number, y: number, k: number) {
    const video = el.querySelector<HTMLElement>("video,img")!
    const mx = Math.max(0, (video.offsetWidth * k - el.offsetWidth) / 2)
    const my = Math.max(0, (video.offsetHeight * k - el.offsetHeight) / 2)
    move({ x: Math.max(-mx, Math.min(mx, x)), y: Math.max(-my, Math.min(my, y)) })
  }
  return (
    <div className={"view" + (full ? " full" : "")}>
      <div
        className="viewport"
        onPointerDown={(e) => {
          const { clientX: x, clientY: y } = e
          e.currentTarget.setPointerCapture(e.pointerId)
          pointers.current.set(e.pointerId, { x, y })
          if (pointers.current.size === 1)
            start.current = { x, y, at: Date.now(), dist: 0, scale, moved: false, ox: pan.x, oy: pan.y }
          else if (pointers.current.size === 2) {
            start.current.dist = dist()
            start.current.scale = scale
            start.current.moved = true
          }
        }}
        onPointerMove={(e) => {
          if (!pointers.current.has(e.pointerId)) return
          const f = start.current,
            dx = e.clientX - f.x,
            dy = e.clientY - f.y
          pointers.current.set(e.pointerId, { x: e.clientX, y: e.clientY })
          if (pointers.current.size === 2 && f.dist) {
            const k = Math.max(1, Math.min(6, (f.scale * dist()) / f.dist))
            zoom(k)
            position(e.currentTarget, pan.x, pan.y, k)
          } else if (!f.dist && Math.hypot(dx, dy) > 6) {
            f.moved = true
            position(e.currentTarget, f.ox + dx, f.oy + dy, scale)
          }
        }}
        onPointerCancel={() => pointers.current.clear()}
        onPointerUp={(e) => {
          if (!pointers.current.delete(e.pointerId)) return
          if (start.current.moved || Date.now() - start.current.at > 350) {
            lastTap.current = 0
            return
          }
          if (Date.now() - lastTap.current < 330) {
            const el = e.currentTarget
            const video = el.querySelector<HTMLElement>("video,img")!
            const fill = Math.max(el.offsetWidth / video.offsetWidth, el.offsetHeight / video.offsetHeight)
            zoom(scale === 1 ? Math.max(1.25, Math.min(6, fill)) : 1)
            move({ x: 0, y: 0 })
            lastTap.current = 0
          } else lastTap.current = Date.now()
        }}
      >
        <div
          className="screenVideo"
          style={{ transform: "translate(" + pan.x + "px," + pan.y + "px) scale(" + scale + ")" }}
        >
          {item.track ? (
            <Stream track={item.track} />
          ) : (
            <img ref={photo} draggable={false} alt="Shared Mac display" />
          )}
        </div>
      </div>
      <div className="viewtools">
        <button
          className="glass"
          aria-label={scale === 1 ? "Zoom in" : "Reset zoom"}
          onClick={() => {
            zoom(scale === 1 ? 2.5 : 1)
            move({ x: 0, y: 0 })
          }}
        >
          {scale === 1 ? <ZoomIn /> : <ZoomOut />}
        </button>
        <button
          className="glass"
          aria-label={full ? "Exit full screen" : "Expand screen"}
          onClick={() => {
            toggle(!full)
            zoom(1)
            move({ x: 0, y: 0 })
          }}
        >
          {full ? <Minimize /> : <Maximize />}
        </button>
      </div>
    </div>
  )
}
export function Phone(props: LiveProps) {
  const { s, link, show } = props
  const [selected, select] = useState(link.display)

  useEffect(() => {
    const key = (e: KeyboardEvent) => {
      if (e.ctrlKey && e.altKey && e.code === "Space" && !e.repeat) {
        e.preventDefault()
        void link.toggle("microphone")
      }
    }
    window.addEventListener("keydown", key)
    return () => window.removeEventListener("keydown", key)
  }, [link])
  const canStop = s.listening !== "off" && s.listening !== "idle"
  const stopping = s.listening === "stopping"
  const status =
    s.listening === "unknown"
      ? s.microphone
        ? "Check Skydive on Mac"
        : "Phone muted · Check Skydive"
      : stopping
        ? "Stopping mic…"
        : s.listening === "stopped"
          ? "Skydive mic off"
          : s.listening === "starting"
            ? "Starting Skydive…"
            : s.listening === "listening"
              ? "Skydive is listening"
              : s.microphone
                ? s.route
                  ? "Microphone on"
                  : "Mic on · Set up voice on Mac"
                : s.route
                  ? "Talk to Skydive"
                  : "Set up voice on Mac"
  const item = s.screen.find((s) => s.label === selected) || s.screen[0]
  return (
    <main className="phone">
      <header>
        <div className="phoneBrand">
          <Laptop size={22} />
          Connected to Mac <i className="dot" />
        </div>
        <nav>
          <button className="icon" aria-label="Help" onClick={() => show("guide")}>
            <CircleHelp size={20} />
          </button>
          <button className="danger" onClick={() => link.end()}>
            <Power size={16} />
            Close
          </button>
        </nav>
      </header>
      <Warning {...props} />
      {s.screen.length > 1 && (
        <div className="tabs" role="group" aria-label="Mac screens">
          {s.screen.map((scr) => (
            <button
              key={scr.mid}
              aria-pressed={scr === item}
              className={scr === item ? "active" : ""}
              onClick={() => {
                link.selectDisplay(scr.label)
                select(scr.label)
              }}
            >
              <Monitor size={16} />
              {scr.label}
            </button>
          ))}
        </div>
      )}
      <div className="viewblock">
        {item ? (
          <View key={item.mid} item={item} link={link} />
        ) : (
          <div className="empty">
            <div className="bubble">
              <MonitorUp size={28} />
            </div>
            <h2>Ready for a screen</h2>
            <p>Choose “Share a screen” in the Mac tab. You can also share your camera here.</p>
          </div>
        )}
        {s.camera && (
          <div className="self">
            <Stream track={s.camera} fit />
            <button
              className="glass"
              aria-label="Flip camera"
              disabled={!!s.busy}
              onClick={() => link.toggle("camera", true)}
            >
              <FlipHorizontal size={18} />
            </button>
          </div>
        )}
      </div>
      <section className="console">
        <button className="voiceStatus" onClick={() => show("audio")}>
          {!s.route ? (
            <CircleHelp size={16} />
          ) : canStop && !s.microphone ? (
            <MicOff size={16} />
          ) : (
            <Mic size={16} />
          )}
          <span role="status">{status}</span>
          {s.microphone && <Meter track={s.microphone} read={link.pocket?.meter} />}
        </button>
        <div className={"toolbar" + (canStop ? " withStop" : "")}>
          <button
            className={"talk" + (s.microphone ? " active" : "")}
            aria-label={s.microphone ? "Mute" : "Unmute"}
            aria-pressed={!!s.microphone}
            disabled={stopping || (!!s.busy && !(canStop && s.microphone))}
            onClick={() => link.toggle("microphone")}
          >
            {s.microphone ? <Mic /> : <MicOff />}
            {s.microphone ? "Mute" : "Unmute"}
          </button>
          {canStop && (
            <button
              className="stopListening"
              aria-label="Stop listening"
              title="Stop listening"
              disabled={stopping || s.busy === "microphone"}
              onClick={link.stopListening}
            >
              <CircleStop />
              {stopping ? "Stopping…" : "Stop listening"}
            </button>
          )}
          <button
            className={s.camera ? "active" : ""}
            aria-label="Camera"
            aria-pressed={!!s.camera}
            disabled={!!s.busy}
            onClick={() => link.toggle("camera")}
          >
            {s.camera ? <Camera /> : <CameraOff />}Camera
          </button>
        </div>
      </section>
    </main>
  )
}
