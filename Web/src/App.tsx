// SPDX-License-Identifier: GPL-3.0-only
import { useEffect, useRef, useState, useSyncExternalStore } from "react"
import {
  RefreshCw,
  LoaderCircle,
  ShieldCheck,
  QrCode,
  X,
  ChevronRight,
  ScanLine,
  Camera,
  Smartphone,
  Mic,
  LockKeyhole,
  ArrowUpRight,
  Monitor,
  CircleHelp,
  Download,
} from "lucide-react"
import { Session, type State } from "./session"
import { Mac, Phone } from "./Live"
import { restore, forget } from "./grant"

// Only move new visits. An older Mac's QR and a returning phone must stay
// with their original signaling service and origin-bound browser key.
const previousSite = ["https://getpocketdive.vercel.app", "https://pocketdive-cyan.vercel.app"].includes(
  location.origin,
)
const params = new URLSearchParams(location.hash.slice(1))
const returning = location.hash ? undefined : await restore()
const native = params.has("pocket") || !!returning?.menu
const secret = params.get("pocket") ?? params.get("join")
if (params.has("pocket") || params.has("join")) forget()
if (location.hash) history.replaceState(null, "", location.pathname)
params.delete("join")
params.delete("pocket")
const smallDevice =
  /iPhone|Android|iPod|iPad/.test(navigator.userAgent) ||
  (navigator.maxTouchPoints > 1 && /MacIntel/.test(navigator.platform))

declare const __MAC_VERSION__: string | null
const macVersion = __MAC_VERSION__
const archive = (kind: "Mac" | "source") => `/downloads/Pocketdive-${macVersion}-${kind}.zip`

export type Panel = "guide" | "audio" | "privacy" | "install"
export type LiveProps = { s: State; link: Session; show: (which: Panel) => void }
export function Brand() {
  return (
    <div className="brand">
      <svg width="38" height="38" viewBox="0 0 48 48" aria-hidden="true">
        <path
          d="M2 24a22 22 0 0 1 44 0l-8-3Q35 7 24 2q8 8 10 20l-10-2-10 2Q16 10 24 2 13 7 10 21Z"
          fill="currentColor"
        />
        <path
          d="m5 26 15 13m-7-14 9 13m21-12L28 39m7-14-9 13"
          stroke="currentColor"
          fill="none"
          strokeWidth="2.6"
          strokeLinecap="round"
        />
        <rect x="19" y="33" width="10" height="14" rx="3" fill="currentColor" />
      </svg>
      Pairhop
      <span className="by">by Hershey G</span>
    </div>
  )
}
const sourceURL = macVersion ? archive("source") : "https://github.com/hershey-g/Pocketdive/archive/refs/heads/rename/pairhop.zip"

function ProjectLink() {
  return (
    <div className="project">
      <span>Free and open source.</span>
      <a href="https://github.com/hershey-g/Pocketdive/tree/rename/pairhop" target="_blank" rel="noopener noreferrer">
        GitHub <ArrowUpRight size={15} />
      </a>
      <a href={sourceURL} download>
        Source code <Download size={15} />
      </a>
    </div>
  )
}
const info: Record<Panel, { title: string; icon: typeof Camera }> = {
  guide: { title: "How it works", icon: ScanLine },
  install: { title: "Open Pairhop", icon: Download },

  audio: { title: "Talk to Skydive", icon: Mic },
  privacy: { title: "Your connection", icon: ShieldCheck },
}
function Sheet({ panel, show, close }: { panel: Panel; show: (p: Panel) => void; close: () => void }) {
  const dialog = useRef<HTMLDialogElement>(null)
  const Icon = info[panel].icon
  useEffect(() => {
    const el = dialog.current!
    el.showModal()
    return () => el.close()
  }, [])
  return (
    <dialog
      ref={dialog}
      aria-label={info[panel].title}
      onCancel={close}
      onClick={(e) => {
        if (e.target === e.currentTarget) close()
      }}
    >
      <div className="inset">
        <div className="row">
          <div className="badge">
            <Icon size={24} />
          </div>
          <button className="icon dim" aria-label="Close" onClick={close}>
            <X />
          </button>
        </div>
        <h2>{info[panel].title}</h2>
        {panel === "install" && macVersion && (
          <>
            <p>
              Open the ZIP, move <strong>Pocketdive.app</strong> to Applications and open it. Scan the code from
              the parachute in your Mac’s menu bar.
            </p>
            <p className="tip">
              Voice uses Skydive in ChatGPT. First-time mic setup may require admin approval and a restart.
            </p>
            <a className="listlink" href={archive("Mac")} download>
              <Download /> Download again
            </a>
            <small>
              Pairhop {macVersion} · Apple silicon · macOS 14 or later
              <br />
              <a href={archive("source")} download>
                Source code
              </a>{" "}
              ·{" "}
              <a href="/downloads/SHA256SUMS.txt" download>
                Checksums
              </a>
            </small>
          </>
        )}
        {native && panel === "guide" && (
          <>
            <ol className="steps">
              <li>
                <strong>Turn your phone sideways</strong> for a wider view. Tap a screen to switch displays.
                Pinch to zoom or drag to look around. Your gestures stay on your phone.
              </li>
              <li>
                <strong>Tap Unmute to talk.</strong> Wait for Skydive to say Listening. Tap Mute when you’re
                done.
              </li>
              <li>
                <strong>Share your camera.</strong> A floating window appears on your Mac so Skydive can see
                what you see. Tap Camera again to close it.
              </li>
            </ol>
            <p className="tip">
              Keep this tab open and your Mac awake and unlocked. If you switch apps or lose service, return
              here to reconnect. Tap Unmute to talk again.
            </p>
            <button className="listlink" onClick={() => show("privacy")}>
              <ShieldCheck />
              Your connection
              <ChevronRight />
            </button>
          </>
        )}
        {native && panel === "audio" && (
          <>
            <p>
              Tap Unmute and allow microphone access on your phone. Pairhop routes your voice to Skydive on
              your Mac. Check for Listening before speaking.
            </p>
            <p>
              If voice isn’t ready, finish setup in the Pairhop menu on your Mac and scan a new code. Open
              Skydive in the ChatGPT sidebar if it isn’t running.
            </p>
            <p className="tip">
              Mute turns off your phone mic. With mic sync on, it also asks Skydive to stop. Tap Stop
              listening to try again, even while muted. Look for “Skydive mic off.” Other Mac apps using the
              microphone could hear you while you talk.
            </p>
          </>
        )}
        {!native && panel === "guide" && (
          <>
            <ol className="steps">
              <li>
                <strong>Scan the code on your Mac.</strong> Point your phone’s camera at the code and tap the
                link. Follow the check on your Mac before sharing.
              </li>
              <li>
                <strong>Choose what to share.</strong> Add each display, window or tab separately. Keep the
                Mac awake and both tabs open.
              </li>
              <li>
                <strong>Show Skydive what you see.</strong> Turn on your phone camera and keep the video
                visible on the Mac. Use picture-in-picture when you change apps.
              </li>
            </ol>
            <button className="listlink" onClick={() => show("audio")}>
              <Mic />
              Set up voice input
              <ChevronRight />
            </button>
            <button className="listlink" onClick={() => show("privacy")}>
              <LockKeyhole />
              Privacy and permissions
              <ChevronRight />
            </button>
          </>
        )}
        {!native && panel === "audio" && (
          <>
            {macVersion && !smallDevice ? (
              <>
                <a className="primary big" href={archive("Mac")} download onClick={() => show("install")}>
                  <Download size={18} /> Download for Mac
                </a>
                <small className="requires">Apple silicon · macOS 14 or later</small>
              </>
            ) : (
              <p>
                {macVersion ? (
                  "Open github.com/hershey-g/Pocketdive on your Mac to download Pairhop."
                ) : (
                  <>
                    For voice,{" "}
                    <a href={sourceURL} download>
                      download the source code
                    </a>{" "}
                    on your Mac and follow the build steps in README.md. You can share a screen and camera in
                    your browser without the app.
                  </>
                )}
              </p>
            )}
            <ol className="steps">
              <li>
                Open Pairhop on the Mac and follow the setup prompts. Open Skydive in ChatGPT and leave it
                muted.
              </li>
              <li>
                For the quickest connection, open the Pairhop menu bar icon and scan its code. If you
                paired from this browser instead, use the step below.
              </li>
              <li>
                After pairing, click <strong>Connect Mac app</strong> in the Mac tab. Allow the local
                connection and verify the six digits in Pairhop. Tap <strong>Unmute</strong> on your phone
                and check for Listening in Skydive.
              </li>
            </ol>
            <p>
              Other apps using the Mac input may hear you. Check Skydive’s mic after muting or disconnecting.
            </p>
            <a
              className="minor"
              href="https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac"
              target="_blank"
              rel="noreferrer"
            >
              Read OpenAI’s Skydive guide <ArrowUpRight size={15} />
            </a>
          </>
        )}
        {panel === "privacy" && (
          <>
            <p>
              {native
                ? "Keep the QR and six digits private. Use Pairhop 0.5 or later to require approval on your Mac. End the session in the Mac menu or tap Close here."
                : "Each browser code expires after five minutes. Enter only the six digits shown on your own phone. Keep the code private."}
            </p>
            <p>
              Your screens, voice and camera are encrypted between devices. Pairhop doesn’t record them.
              Vercel briefly stores encrypted pairing messages. Cloudflare may carry the encrypted call.
              Network providers including Google and Cloudflare may see your IP address.
            </p>
            <p>
              Pinching and dragging only change the view on your phone. Skydive can act on what it hears and
              see what’s on your Mac. Only approve your own phone. End the session to stop sharing and check
              that Skydive is muted.
            </p>
            {(secret || returning) && (
              <p>
                To reconnect after a refresh, this tab keeps an encrypted reconnect key. Use Close to forget
                it. Your mic and camera stay off until you turn them on again.
              </p>
            )}
            <small>Pairhop is an independent tool. It isn’t affiliated with OpenAI.</small>
          </>
        )}
        {panel !== "guide" && panel !== "install" && (
          <button className="minor" onClick={() => show("guide")}>
            How it works <ChevronRight size={15} />
          </button>
        )}
      </div>
    </dialog>
  )
}
function QR({ s, restart }: { s: State; restart: () => void }) {
  const [now, setNow] = useState(Date.now())
  useEffect(() => {
    const t = setInterval(() => setNow(Date.now()), 1000)
    return () => clearInterval(t)
  }, [])
  const left = Math.max(0, Math.ceil((s.expires - now) / 1000))
  return (
    <div className="qrbox">
      {s.qr ? (
        <img alt="Scan to pair your phone" src={s.qr} draggable={false} />
      ) : (
        <div className="qrwait">
          <LoaderCircle className="spin" />
        </div>
      )}
      <div className="qrtext">
        <h2>Scan to connect</h2>
        <p>Scan with your phone’s camera and tap the link.</p>
        <div className="qrtools">
          <button className="refresh" title="New QR code" aria-label="New QR code" onClick={restart}>
            <RefreshCw size={15} />
            {s.qr ? Math.floor(left / 60) + ":" + String(left % 60).padStart(2, "0") : "–:––"}
          </button>
          <span>Keep the code private</span>
        </div>
      </div>
    </div>
  )
}
function Match({ s, link }: { s: State; link: Session }) {
  const [digits, setDigits] = useState("")
  return (
    <div className="paper match">
      <div className="badge">
        <ShieldCheck />
      </div>
      <h2>{s.phone ? "Enter this on your Mac" : "Check your phone"}</h2>
      {s.phone ? (
        <>
          <p>
            {native
              ? "Type these six digits in the Pairhop menu on your own Mac."
              : "Type these six digits in the Pairhop tab on your own computer."}{" "}
            Never send them to anyone.
          </p>
          <div className="digits">
            {s.code.slice(0, 3)} {s.code.slice(3)}
          </div>
          <div className="pending">
            <LoaderCircle className="spin" />
            Waiting for approval
          </div>
        </>
      ) : (
        <>
          <p>Enter the six digits on your own phone. Never use a code someone sent you.</p>
          <input
            className="digits"
            aria-label="Six digits from your phone"
            autoFocus
            inputMode="numeric"
            autoComplete="off"
            placeholder="000 000"
            value={digits}
            onChange={(e) => setDigits(e.target.value.replace(/\D/g, "").slice(0, 6))}
          />
          <button className="primary big" disabled={digits.length !== 6} onClick={() => link.approve(digits)}>
            Connect my phone <ChevronRight size={19} />
          </button>
        </>
      )}
      <button className="minor" onClick={() => link.end("Pairing canceled.")}>
        {s.phone ? "Cancel" : "Decline"}
      </button>
    </div>
  )
}
export default function App() {
  const [panel, show] = useState<Panel>()
  const [isGuest, setGuest] = useState(smallDevice && !secret && !returning)
  const [link, setLink] = useState(() => new Session(secret !== null || !!returning, native, returning))
  const s = useSyncExternalStore(link.subscribe, link.get)
  useEffect(() => {
    if (previousSite && !link.phone) {
      location.replace("https://pocketdive.ai/")
      return
    }
    if (!isGuest) void link.start(secret ?? undefined)
  }, [link, isGuest])
  function restart() {
    link.end()
    setGuest(smallDevice && s.phone)
    setLink(new Session(false))
  }
  const setup = !isGuest && !s.phone && (s.phase === "waiting" || s.phase === "starting")
  return (
    <>
      {s.phase === "live" ? (
        s.phone ? (
          <Phone link={link} s={s} show={show} />
        ) : (
          <Mac link={link} s={s} show={show} />
        )
      ) : (
        <main className={"home" + (setup ? "" : " prompt")}>
          <header>
            <Brand />
            <nav>
              <button className="guide" onClick={() => show("guide")}>
                <CircleHelp size={19} />
                How it works
              </button>
              {!s.phone && !smallDevice && macVersion && (setup || s.phase === "ended") ? (
                <div className="macDownload">
                  <a className="download" href={archive("Mac")} download onClick={() => show("install")}>
                    <Download size={17} />
                    Download for Mac
                  </a>
                  <span>Apple silicon · macOS 14+</span>
                </div>
              ) : (
                !s.phone &&
                !isGuest && (
                  <button className="download" onClick={() => show("audio")}>
                    <Mic size={17} />
                    Voice setup
                  </button>
                )
              )}
            </nav>
          </header>
          <section className="hero">
            {setup ? (
              <div className="intro">
                <ProjectLink />
                <h1>
                  Pair once.
                  <br />
                  Hop anywhere.
                </h1>
                <p className="sub">
                  {macVersion
                    ? "Talk to Skydive and see all your displays with the Mac app. Or scan below to share a screen from this browser."
                    : "See your Mac’s screen and share your phone camera. To talk to Skydive, build the Mac app from source."}
                </p>
                <QR s={s} restart={restart} />
                <button className="trust" onClick={() => show("privacy")}>
                  <LockKeyhole size={15} />
                  End-to-end encrypted
                </button>
              </div>
            ) : isGuest ? (
              <div className="paper">
                <div className="badge">
                  <Monitor />
                </div>
                <h2>Start on your Mac</h2>
                <p>
                  {macVersion
                    ? "Visit github.com/hershey-g/Pocketdive on your Mac to download Pairhop. Scan the code in the Mac menu bar with your phone’s camera."
                    : "Open pairhop.app on your Mac, or click Pairhop in the menu bar. Scan the code with your phone’s camera."}
                </p>
                <ProjectLink />
                <button className="minor" onClick={() => setGuest(false)}>
                  I’m on my computer
                </button>
              </div>
            ) : s.phase === "check" ? (
              <Match link={link} s={s} />
            ) : s.phase === "ended" ? (
              <div className="paper">
                <div className="badge">
                  <QrCode />
                </div>
                <h2>Session closed</h2>
                <p>{s.message}</p>
                {s.phone ? (
                  <p>Scan a new QR code on your Mac to reconnect.</p>
                ) : (
                  <button className="primary big" onClick={restart}>
                    <RefreshCw size={18} />
                    New pairing code
                  </button>
                )}
              </div>
            ) : (
              <div className="paper">
                <div className="badge">
                  <Smartphone />
                </div>
                <h2>{s.phase === "reconnecting" ? "Reconnecting…" : "Connecting…"}</h2>
                <p>
                  {s.phase === "reconnecting"
                    ? s.phone
                      ? "Keep this tab open. Your mic and camera are off. We’ll reconnect automatically."
                      : "Return to the same tab on your phone. Your screens will reconnect automatically."
                    : native
                      ? "Keep the Pairhop menu open on your Mac."
                      : "Keep both devices on this page."}
                </p>
                <div className="pending">
                  <LoaderCircle className="spin" />
                  {s.phase === "reconnecting" ? "Waiting for a connection" : "Creating a private connection"}
                </div>
                <button
                  className="minor"
                  onClick={() => (s.phase === "reconnecting" ? link.end() : link.end("Pairing canceled."))}
                >
                  {s.phase === "reconnecting" ? (s.phone ? "Close" : "End session") : "Cancel"}
                </button>
              </div>
            )}
          </section>
          <footer className="credit">
            <p>
              Pairhop by Hershey G lets you see your Mac’s screens, show your phone camera and talk to Skydive from your phone. A fork of Pocketdive by Samraaj Bath, GPL-3.0-only.
            </p>
            <p>Skydive is a product of OpenAI. Pairhop is an independent project and is not affiliated with or endorsed by OpenAI.</p>
          </footer>
        </main>
      )}
      {panel && <Sheet panel={panel} show={show} close={() => show(undefined)} />}
    </>
  )
}
