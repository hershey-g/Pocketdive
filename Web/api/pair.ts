// SPDX-License-Identifier: GPL-3.0-only
import { getCache, ipAddress } from "@vercel/functions"
import { handlePair, type Store } from "./_pair-core.js"

// Vercel wrapper. Request logic lives in _pair-core.ts, shared with the Cloudflare Worker.
const cache = getCache({ namespace: "pd2" })
const db: Store = {
  get: (key) => cache.get(key),
  set: (key, value, ttl, name) => cache.set(key, value, { ttl, name }),
  delete: (key) => cache.delete(key),
}

const limits = new Map<string, number>()
let minute = -1
function limited(req: Request, key: string, max: number) {
  const now = Math.floor(Date.now() / 60000)
  if (minute !== now) {
    limits.clear()
    minute = now
  }
  const k = key + (ipAddress(req) || "dev")
  const count = (limits.get(k) || 0) + 1
  limits.set(k, count)
  return count > max
}
export default {
  fetch(req: Request): Promise<Response> {
    return handlePair(req, {
      store: db,
      limited: (key, max) => limited(req, key, max),
      env: process.env,
    })
  },
}
