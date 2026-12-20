// SPDX-License-Identifier: GPL-3.0-only
// Platform-neutral pairing logic shared by the Vercel function and the Cloudflare Worker.
// The leading underscore keeps Vercel from deploying this file as its own route.

// Short-lived rendezvous only. The capability in the URL fragment and the
// plaintext descriptions stay on the paired devices. A room can never authorize input.
export type Store = {
  get(key: string): Promise<unknown>
  set(key: string, value: unknown, ttlSeconds: number, name: string): Promise<void>
  delete(key: string): Promise<void>
}
// Returns true when the caller is over the per-IP, per-minute limit for this key.
export type Limiter = (key: string, max: number) => boolean
export type PairEnv = {
  TURN_KEY_ID?: string
  TURN_KEY_API_TOKEN?: string
  TURN_HOST_HASHES?: string
}
export type PairDeps = { store: Store; limited: Limiter; env: PairEnv }
type Room = { expire: number; owner: string; turn: boolean }

export const LIMITS = { all: 540, open: 24, turn: 10, resume: 36 } as const
export const MAX_BODY = 48000

export const reply = (value: object, status = 200) =>
  Response.json(value, { status, headers: { "cache-control": "no-store" } })
export async function hash(value: string) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value))
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("")
}
export const isToken = (t: unknown): t is string => typeof t === "string" && /^[0-9a-f]{64}$/.test(t)

// Authorize the metered service separately from opening a free pairing room.
// Only hashes are registered. Optional Unix deadlines limit temporary lab access.
async function allowedHost(access: string | null, env: PairEnv) {
  if (!access || !isToken(access)) return false
  const id = await hash(access)
  return (env.TURN_HOST_HASHES || "").split(",").some((entry) => {
    const [registered, deadline] = entry.trim().split(":")
    return registered === id && (deadline === undefined || Number(deadline) > Date.now() / 1000)
  })
}

// Request-level checks that need no room state. Returns the parsed body or an error response.
export async function readBody(req: Request, limited: Limiter): Promise<Response | { body: any }> {
  if (req.method !== "POST") return reply({}, 405)
  if (
    req.headers.get("origin") !== new URL(req.url).origin ||
    req.headers.get("content-type") !== "application/json"
  )
    return reply({}, 403)
  if (Number(req.headers.get("content-length")) > MAX_BODY || limited("all", LIMITS.all))
    return reply({}, 429)
  const raw = await req.text()
  if (raw.length > MAX_BODY) return reply({}, 413)
  let body
  try {
    body = JSON.parse(raw)
  } catch {
    return reply({}, 400)
  }
  if (!isToken(body?.id)) return reply({}, 400)
  return { body }
}

// Room logic. `host` is the x-pocketdive-host header. Must run against a store
// that is consistent for this room id.
export async function handleBody(body: any, host: string | null, deps: PairDeps): Promise<Response> {
  const { store: db, limited, env } = deps
  const { id, action, slot, box, owner } = body
  const key = (name: string) => id + "-" + name
  // A disconnected Mac checks for a sealed, one-use room key. These
  // short-lived messages cannot create rooms or issue TURN credentials.
  // Keep Close separate so even a late wake request cannot overwrite it.
  if (action === "resume") {
    if (!slot && !box) {
      const [wake, closed] = await Promise.all([db.get(key("wake")), db.get(key("close"))])
      return reply({ box: wake || null, closed: closed || null })
    }
    if (
      (slot !== "wake" && slot !== "close") ||
      typeof box !== "string" ||
      !/^[a-zA-Z0-9+/=]{40,128}$/.test(box)
    )
      return reply({}, 400)
    if (limited("resume", LIMITS.resume)) return reply({}, 429)
    await db.set(key(slot), box, slot === "wake" ? 60 : 300, "rejoin")
    return reply({ ok: true })
  }
  const room = ((await db.get(key("room"))) || null) as Room | null
  if (action === "create") {
    if (!isToken(owner) || room) return reply({}, 409)
    if (limited("open", LIMITS.open)) return reply({}, 429)
    const turn = !!(env.TURN_KEY_ID && env.TURN_KEY_API_TOKEN && (await allowedHost(host, env)))
    await db.set(key("room"), { expire: Date.now() + 300000, owner: await hash(owner), turn }, 300, "invite")
    return reply({ ok: true, turn })
  }
  if (!room || Date.now() >= room.expire) return reply({}, 410)
  if (action === "end") {
    if (!isToken(owner) || room.owner !== (await hash(owner))) return reply({}, 403)
    await Promise.all(["room", "hello", "offer", "answer", "turn"].map((slot) => db.delete(key(slot))))
    return reply({ ok: true })
  }
  if (action === "turn") {
    const keyId = env.TURN_KEY_ID,
      secret = env.TURN_KEY_API_TOKEN
    if (
      !room.turn ||
      !(await allowedHost(host, env)) ||
      !keyId ||
      !secret ||
      !isToken(owner) ||
      room.owner !== (await hash(owner))
    )
      return reply({}, 403)
    if (limited("turn", LIMITS.turn) || !(await db.get(key("hello"))) || (await db.get(key("turn"))))
      return reply({}, 429)
    await db.set(key("turn"), true, 300, "turn")
    // Ephemeral TURN username/password only. The service token never leaves this function.
    const endpoint =
      "https://rtc.live.cloudflare.com/v1/turn/keys/" +
      encodeURIComponent(keyId) +
      "/credentials/generate-ice-servers"
    for (let attempt = 0; attempt < 2; ++attempt) {
      try {
        const result = await fetch(endpoint, {
          method: "POST",
          headers: {
            Authorization: "Bearer " + secret,
            "User-Agent": "Pocketdive/0.4",
            "Content-Type": "application/json",
          },
          body: JSON.stringify({ ttl: 7200 }),
          signal: AbortSignal.timeout(3250),
        })
        if (result.ok) {
          const { iceServers } = (await result.json()) as { iceServers?: { credential?: string }[] }
          if (Array.isArray(iceServers) && iceServers.some((s) => s.credential)) return reply({ iceServers })
        }
        if (result.status >= 400 && result.status < 500 && result.status !== 429) break
      } catch {
        // Do not log headers or credential responses. A direct path can still work.
      }
      if (attempt === 0) await new Promise((resolve) => setTimeout(resolve, 1050))
    }
    return reply({}, 502)
  }
  if (slot !== "hello" && slot !== "offer" && slot !== "answer") return reply({}, 400)
  const field = slot as "hello" | "offer" | "answer"
  // Each phase has one writer. Never overwrite another phase with a stale copy
  // of the whole room when the edge hands successive requests to different instances.
  const existing = await db.get(key(field))
  if (action === "read") return reply({ box: existing || null })
  if (action !== "send" || typeof box !== "string" || !/^[a-zA-Z0-9+/=]{40,46000}$/.test(box))
    return reply({}, 400)
  if (field === "hello" && box.length > 320) return reply({}, 400)
  if (field === "offer" && (!isToken(owner) || room.owner !== (await hash(owner)))) return reply({}, 403)
  if (existing) return existing === box ? reply({ ok: true }) : reply({}, 409)
  await db.set(key(field), box, Math.max(1, Math.ceil((room.expire - Date.now()) / 1000)), "invite")
  return reply({ ok: true })
}

// Full request handler in one place (Vercel function and Vite dev server).
export async function handlePair(req: Request, deps: PairDeps): Promise<Response> {
  const parsed = await readBody(req, deps.limited)
  if (parsed instanceof Response) return parsed
  return handleBody(parsed.body, req.headers.get("x-pocketdive-host"), deps)
}
