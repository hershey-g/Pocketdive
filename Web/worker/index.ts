// SPDX-License-Identifier: GPL-3.0-only
import { DurableObject } from "cloudflare:workers"
import { LIMITS, handleBody, readBody, reply, type PairEnv, type Store } from "../api/_pair-core.js"
import vercel from "../vercel.json"

// Cloudflare entry. Static assets are served directly (public/_headers adds the
// security headers); only /api/* runs this Worker.
type Env = PairEnv & { ROOMS: DurableObjectNamespace<PairRoom> }
type Entry = { v: unknown; exp: number }
// What the front Worker hands each room.
type RoomRequest = { body: unknown; host: string | null; over: Partial<Record<string, boolean>> }

// Same values vercel.json sends on every path, so the two deploys cannot drift.
const security = vercel.headers[0].headers
function secure(res: Response) {
  const out = new Response(res.body, res)
  for (const { key, value } of security) out.headers.set(key, value)
  out.headers.set("cache-control", "no-store")
  out.headers.delete("x-pd-used")
  return out
}

// Per-isolate, per-minute counters keyed by limit name + client IP (same scheme as Vercel).
// Room-level limits are checked inside the room so the response order stays identical.
// The front Worker reserves a slot for the action's limit before calling the room (so
// parallel requests cannot all slip under it), sends whether that slot is over the limit,
// and gives the slot back if the room reports it never reached the check.
const counts = new Map<string, number>()
let minute = -1
function count(key: string, ip: string, add = 0) {
  const now = Math.floor(Date.now() / 60000)
  if (minute !== now) {
    counts.clear()
    minute = now
  }
  const value = Math.max(0, (counts.get(key + ip) || 0) + add)
  if (add) counts.set(key + ip, value)
  return value
}
// The one room-level limit each action can hit.
const roomLimit = { resume: "resume", create: "open", turn: "turn" } as const

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    if (new URL(req.url).pathname !== "/api/pair") return secure(new Response("Not found", { status: 404 }))
    const ip = req.headers.get("cf-connecting-ip") || "dev"
    const parsed = await readBody(req, (key, max) => count(key, ip, 1) > max)
    if (parsed instanceof Response) return secure(parsed)
    const action = parsed.body.action
    const limit = Object.hasOwn(roomLimit, action) ? roomLimit[action as keyof typeof roomLimit] : null
    const over = limit ? { [limit]: count(limit, ip, 1) > LIMITS[limit] } : {}
    const room: RoomRequest = { body: parsed.body, host: req.headers.get("x-pocketdive-host"), over }
    let res: Response
    try {
      // One Durable Object per pairing id: every request for a room is serialized
      // and reads its own writes, so create -> hello -> turn never sees a missing room.
      const stub = env.ROOMS.get(env.ROOMS.idFromName(parsed.body.id))
      res = await stub.fetch("https://room/", { method: "POST", body: JSON.stringify(room) })
    } catch {
      if (limit) count(limit, ip, -1)
      return secure(reply({}, 503))
    }
    if (limit && !(res.headers.get("x-pd-used") || "").split(",").includes(limit)) count(limit, ip, -1)
    return secure(res)
  },
} satisfies ExportedHandler<Env>

export class PairRoom extends DurableObject<Env> {
  // Values carry their own expiry. Expired reads count as missing; the alarm
  // clears storage once the last value expires.
  private store: Store = {
    get: async (key) => {
      const entry = await this.ctx.storage.get<Entry>(key)
      if (!entry) return null
      if (entry.exp > Date.now()) return entry.v
      await this.ctx.storage.delete(key)
      return null
    },
    set: async (key, v, ttl) => {
      const exp = Date.now() + ttl * 1000
      await this.ctx.storage.put<Entry>(key, { v, exp })
      const alarm = await this.ctx.storage.getAlarm()
      if (alarm === null || alarm < exp) await this.ctx.storage.setAlarm(exp)
    },
    delete: async (key) => {
      await this.ctx.storage.delete(key)
    },
  }

  async fetch(req: Request) {
    const { body, host, over } = (await req.json()) as RoomRequest
    const used: string[] = []
    const res = await handleBody(body, host, {
      store: this.store,
      env: this.env,
      limited: (key) => {
        used.push(key)
        return !!over[key]
      },
    })
    res.headers.set("x-pd-used", used.join(","))
    return res
  }

  async alarm() {
    let last = 0
    for (const entry of (await this.ctx.storage.list<Entry>()).values()) last = Math.max(last, entry.exp)
    if (last > Date.now()) await this.ctx.storage.setAlarm(last)
    else await this.ctx.storage.deleteAll()
  }
}
