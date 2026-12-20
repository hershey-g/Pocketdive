// SPDX-License-Identifier: GPL-3.0-only
// Runs the Cloudflare Worker locally (wrangler dev --local) and exercises /api/pair.
// Needs a fresh build in dist/ (npm run test:worker does both).
import { spawn } from "node:child_process"
import { createHash, randomBytes } from "node:crypto"
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs"
import { createServer } from "node:net"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { setTimeout as wait } from "node:timers/promises"
import assert from "node:assert/strict"

if (!existsSync("dist/index.html")) throw Error("Run npm run build first")
// Invocation logs would store request headers, including the host TURN access token.
assert.match(readFileSync("wrangler.jsonc", "utf8"), /"observability":\s*\{\s*"enabled":\s*false\s*\}/)
const freePort = () =>
  new Promise((resolve, reject) => {
    const server = createServer()
    server.on("error", reject)
    server.listen(0, "127.0.0.1", () => {
      const { port } = server.address()
      server.close(() => resolve(port))
    })
  })
const port = Number(process.env.PORT) || (await freePort())
const origin = `http://127.0.0.1:${port}`
const token = () => randomBytes(32).toString("hex")
const box = (n = 44) => randomBytes(n).toString("base64").slice(0, n)
// Fake TURN settings only. The upstream call fails, which is the point.
const hostToken = token()
const hostHash = createHash("sha256").update(hostToken).digest("hex")
const state = mkdtempSync(join(tmpdir(), "pocketdive-worker-"))
const wrangler = spawn(
  "npx",
  [
    "wrangler",
    "dev",
    "--local",
    "--ip",
    "127.0.0.1",
    "--port",
    String(port),
    "--persist-to",
    state,
    "--show-interactive-dev-session=false",
    "--var",
    "TURN_KEY_ID:fake-key-id",
    "--var",
    "TURN_KEY_API_TOKEN:fake-api-token",
    "--var",
    `TURN_HOST_HASHES:${hostHash}`,
  ],
  // Own process group, so stop() can end npx, wrangler and workerd together.
  { stdio: ["ignore", "pipe", "pipe"], detached: true, env: { ...process.env, WRANGLER_SEND_METRICS: "false" } },
)
let log = ""
wrangler.stdout.on("data", (d) => (log += d))
wrangler.stderr.on("data", (d) => (log += d))
const stop = () => {
  // The group can outlive npx, so signal it even after npx exited.
  try {
    process.kill(-wrangler.pid, "SIGTERM")
  } catch {}
  rmSync(state, { recursive: true, force: true })
}
process.on("exit", stop)
for (const signal of ["SIGINT", "SIGTERM"]) process.on(signal, () => process.exit(130))

const post = (body, headers = {}) =>
  fetch(origin + "/api/pair", {
    method: "POST",
    headers: { origin, "content-type": "application/json", ...headers },
    body: typeof body === "string" ? body : JSON.stringify(body),
  })
const call = async (body, headers) => {
  const res = await post(body, headers)
  return { status: res.status, body: await res.json().catch(() => null), headers: res.headers }
}
let passed = 0
const check = async (name, fn) => {
  await fn()
  passed++
  console.log("PASS", name)
}

try {
  for (let i = 0; ; i++) {
    if (wrangler.exitCode !== null) throw Error("wrangler exited\n" + log)
    if (i > 300) throw Error("wrangler did not start\n" + log)
    try {
      if ((await fetch(origin + "/")).ok) break
    } catch {}
    await wait(200)
  }

  const expected = JSON.parse(readFileSync("vercel.json", "utf8")).headers[0].headers
  await check("security headers on / match vercel.json", async () => {
    const res = await fetch(origin + "/")
    assert.equal(res.status, 200)
    assert.match(await res.text(), /<html/i)
    for (const { key, value } of expected) assert.equal(res.headers.get(key), value, key)
  })
  await check("security headers and no-store on /api/pair", async () => {
    const res = await call({ id: token(), action: "read", slot: "hello" })
    assert.equal(res.status, 410)
    assert.equal(res.headers.get("cache-control"), "no-store")
    assert.equal(res.headers.get("x-pd-used"), null)
    for (const { key, value } of expected) assert.equal(res.headers.get(key), value, key)
  })
  await check("405 on GET", async () => {
    const res = await fetch(origin + "/api/pair")
    assert.equal(res.status, 405)
    assert.equal(res.headers.get("cache-control"), "no-store")
  })
  await check("403 on wrong Origin", async () => {
    const res = await call({ id: token(), action: "read", slot: "hello" }, { origin: "https://evil.example" })
    assert.equal(res.status, 403)
  })
  await check("403 on wrong content-type", async () => {
    const res = await call({ id: token(), action: "read", slot: "hello" }, { "content-type": "text/plain" })
    assert.equal(res.status, 403)
  })
  await check("400 on bad id and bad JSON", async () => {
    assert.equal((await call({ id: "nope", action: "create", owner: token() })).status, 400)
    assert.equal((await call("{not json")).status, 400)
  })
  await check("413 on oversized body", async () => {
    // Chunked so content-length cannot short-circuit to 429.
    const big = JSON.stringify({ id: token(), pad: "a".repeat(48100) })
    const res = await fetch(origin + "/api/pair", {
      method: "POST",
      headers: { origin, "content-type": "application/json" },
      body: new Blob([big]).stream(),
      duplex: "half",
    })
    assert.equal(res.status, 413)
  })

  const id = token(),
    owner = token()
  await check("create, then 409 on second create; no host token means turn:false", async () => {
    const first = await call({ id, action: "create", owner })
    assert.deepEqual([first.status, first.body], [200, { ok: true, turn: false }])
    assert.equal((await call({ id, action: "create", owner: token() })).status, 409)
  })
  const hello = box()
  await check("send hello, read hello", async () => {
    assert.equal((await call({ id, action: "read", slot: "hello" })).body.box, null)
    assert.equal((await call({ id, action: "send", slot: "hello", box: hello })).status, 200)
    assert.equal((await call({ id, action: "read", slot: "hello" })).body.box, hello)
  })
  await check("single writer: conflicting send 409, same box idempotent", async () => {
    assert.equal((await call({ id, action: "send", slot: "hello", box: box() })).status, 409)
    assert.deepEqual((await call({ id, action: "send", slot: "hello", box: hello })).body, { ok: true })
  })
  await check("offer requires owner", async () => {
    const offer = box(200)
    assert.equal((await call({ id, action: "send", slot: "offer", box: offer })).status, 403)
    assert.equal((await call({ id, action: "send", slot: "offer", box: offer, owner: token() })).status, 403)
    assert.equal((await call({ id, action: "send", slot: "offer", box: offer, owner })).status, 200)
    assert.equal((await call({ id, action: "read", slot: "offer" })).body.box, offer)
  })
  await check("turn is 403 when the room has no TURN", async () => {
    assert.equal((await call({ id, action: "turn", owner }, { "x-pocketdive-host": hostToken })).status, 403)
  })
  await check("bad slot is 400", async () => {
    assert.equal((await call({ id, action: "read", slot: "room" })).status, 400)
  })
  await check("end: wrong owner 403, right owner OK, then 410", async () => {
    assert.equal((await call({ id, action: "end", owner: token() })).status, 403)
    assert.deepEqual((await call({ id, action: "end", owner })).body, { ok: true })
    assert.equal((await call({ id, action: "read", slot: "hello" })).status, 410)
    assert.equal((await call({ id, action: "send", slot: "answer", box: box() })).status, 410)
  })
  await check("resume wake/close set and get", async () => {
    const rid = token(),
      wake = box(60),
      close = box(60)
    assert.deepEqual((await call({ id: rid, action: "resume" })).body, { box: null, closed: null })
    assert.equal((await call({ id: rid, action: "resume", slot: "wake", box: "short" })).status, 400)
    assert.equal((await call({ id: rid, action: "resume", slot: "nope", box: wake })).status, 400)
    assert.deepEqual((await call({ id: rid, action: "resume", slot: "wake", box: wake })).body, { ok: true })
    assert.deepEqual((await call({ id: rid, action: "resume", slot: "close", box: close })).body, {
      ok: true,
    })
    assert.deepEqual((await call({ id: rid, action: "resume" })).body, { box: wake, closed: close })
  })
  await check("create with a registered host token gets turn:true", async () => {
    const res = await call(
      { id: token(), action: "create", owner: token() },
      { "x-pocketdive-host": hostToken },
    )
    assert.deepEqual(res.body, { ok: true, turn: true })
    const other = await call(
      { id: token(), action: "create", owner: token() },
      { "x-pocketdive-host": token() },
    )
    assert.deepEqual(other.body, { ok: true, turn: false })
  })
  // Fires each step the moment the previous response arrives. Fake credentials make
  // the upstream call fail, so turn must be 502 (never 410 missing room, never 429 no hello).
  const pairFast = async (ip) => {
    const tid = token(),
      towner = token(),
      auth = { "x-pocketdive-host": hostToken, ...(ip ? { "cf-connecting-ip": ip } : {}) }
    const created = await post({ id: tid, action: "create", owner: towner }, auth)
    const sent = await post({ id: tid, action: "send", slot: "hello", box: box() }, auth)
    const turn = await post({ id: tid, action: "turn", owner: towner }, auth)
    const again = await post({ id: tid, action: "turn", owner: towner }, auth)
    return [created.status, (await created.json()).turn, sent.status, turn.status, again.status]
  }
  await check("back-to-back create -> hello -> turn sees the room", async () => {
    for (let i = 0; i < 3; i++) assert.deepEqual(await pairFast(), [200, true, 200, 502, 429])
  })
  await check("8 rooms in parallel: create -> hello -> turn sees each room", async () => {
    // Own IP per room so the per-IP TURN limit (10) does not interfere.
    const results = await Promise.all(Array.from({ length: 8 }, (_, i) => pairFast(`198.51.100.${i + 1}`)))
    for (const result of results) assert.deepEqual(result, [200, true, 200, 502, 429])
  })
  await check("turn needs the host token and a hello", async () => {
    const tid = token(),
      towner = token(),
      auth = { "x-pocketdive-host": hostToken }
    assert.equal((await call({ id: tid, action: "create", owner: towner }, auth)).status, 200)
    assert.equal((await call({ id: tid, action: "turn", owner: towner })).status, 403)
    assert.equal((await call({ id: tid, action: "turn", owner: token() }, auth)).status, 403)
    assert.equal((await call({ id: tid, action: "turn", owner: towner }, auth)).status, 429)
  })
  await check("hello over 320 chars is rejected", async () => {
    const tid = token()
    await call({ id: tid, action: "create", owner: token() })
    assert.equal((await call({ id: tid, action: "send", slot: "hello", box: box(321) })).status, 400)
  })
  await check("resume limit is 36 per minute per IP", async () => {
    // Earlier checks used 2 successful resume writes; invalid ones do not count.
    // Counters reset each minute; avoid a reset mid-loop.
    const reset = Date.now() % 60000 > 55000
    if (reset) await wait(60500 - (Date.now() % 60000))
    const rid = token()
    let last = 0,
      allowed = 0
    for (let i = 0; i < 40; i++) {
      last = (await call({ id: rid, action: "resume", slot: "wake", box: box(60) })).status
      if (last === 200) allowed++
      else break
    }
    assert.equal(last, 429)
    assert.ok(allowed === 34 || (reset && allowed === 36), `allowed ${allowed}`)
  })
  // Parallel bursts from one fresh IP must not slip past the per-IP limits.
  const tally = (statuses) => statuses.reduce((t, s) => ({ ...t, [s]: (t[s] || 0) + 1 }), {})
  const burst = async (n, make) => {
    if (Date.now() % 60000 > 50000) await wait(60500 - (Date.now() % 60000))
    return tally(
      await Promise.all(Array.from({ length: n }, (_, i) => post(...make(i)).then((r) => r.status))),
    )
  }
  await check("60 parallel creates from one IP: 24 open, 36 limited", async () => {
    const ip = { "cf-connecting-ip": "203.0.113.10" }
    assert.deepEqual(await burst(60, () => [{ id: token(), action: "create", owner: token() }, ip]), {
      200: 24,
      429: 36,
    })
  })
  await check("60 parallel resume writes from one IP: 36 stored, 24 limited", async () => {
    const ip = { "cf-connecting-ip": "203.0.113.11" },
      rid = token()
    assert.deepEqual(
      await burst(60, () => [{ id: rid, action: "resume", slot: "close", box: box(60) }, ip]),
      { 200: 36, 429: 24 },
    )
  })
  await check("requests that never reach the room limit do not use it up", async () => {
    const ip = { "cf-connecting-ip": "203.0.113.12" },
      taken = token()
    assert.equal((await call({ id: taken, action: "create", owner: token() }, ip)).status, 200)
    // 30 creates on an existing room are 409 and must give their reserved slot back.
    assert.deepEqual(await burst(30, () => [{ id: taken, action: "create", owner: token() }, ip]), {
      409: 30,
    })
    assert.deepEqual(await burst(30, () => [{ id: token(), action: "create", owner: token() }, ip]), {
      200: 23,
      429: 7,
    })
  })
  await check("unknown /api path is 404 with headers", async () => {
    const res = await fetch(origin + "/api/other")
    assert.equal(res.status, 404)
    assert.equal(res.headers.get("x-frame-options"), "DENY")
  })
  // SLOW=1 waits out the 60 second wake TTL.
  if (process.env.SLOW)
    await check("wake expires after 60s, close stays", async () => {
      // The limit check above used up this minute's resume writes.
      await wait(60500 - (Date.now() % 60000))
      const rid = token(),
        wake = box(60),
        close = box(60)
      assert.equal((await call({ id: rid, action: "resume", slot: "wake", box: wake })).status, 200)
      assert.equal((await call({ id: rid, action: "resume", slot: "close", box: close })).status, 200)
      assert.deepEqual((await call({ id: rid, action: "resume" })).body, { box: wake, closed: close })
      await wait(61500)
      assert.deepEqual((await call({ id: rid, action: "resume" })).body, { box: null, closed: close })
    })
  console.log(`${passed} worker checks passed`)
} catch (error) {
  console.error(error)
  console.error(log.slice(-4000))
  process.exitCode = 1
} finally {
  stop()
  // Leftover pipes from a child must never keep CI waiting; the short wait lets logs flush.
  setTimeout(() => process.exit(process.exitCode ?? 0), 500).unref()
}
