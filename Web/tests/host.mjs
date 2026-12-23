// SPDX-License-Identifier: GPL-3.0-only
import { spawn } from "node:child_process"
import { createInterface } from "node:readline"
import { setTimeout as wait } from "node:timers/promises"
import { createServer } from "node:net"
import assert from "node:assert/strict"

export async function startDemo(key, automatic = false) {
  // Never connect tests to a running menu helper or a live BlackHole device.
  const probe = createServer()
  await new Promise((resolve, reject) => {
    probe.once("error", reject)
    probe.listen(49877, "127.0.0.1", () => probe.close(resolve))
  })
  const child = spawn(process.env.POCKETDIVE_TEST_HOST || "../.build/pairhop-host", [
    "-panel",
    "-web-voice",
    "-demo",
  ])
  let failure
  const events = []
  const approve = (code) => child.stdin.write("allow " + code + "\n")
  child.on("error", (e) => (failure = e))
  child.stdin.on("error", (e) => (failure = e))
  child.stdin.write(key + "\n")
  createInterface({ input: child.stdout }).on("line", (line) => {
    if (line.startsWith("confirm ")) {
      events.push("confirm")
      if (automatic) approve(line.slice(8))
    } else if (/^(web ready|session (browser|-)|voice [01]|peak [0-9]+)$/.test(line)) events.push(line)
  })
  const until = async (condition) => {
    for (let i = 0; i < 120; i++) {
      if (failure) throw failure
      if (condition(events)) return
      await wait(50)
    }
    assert.fail("Timed out waiting for synthetic voice state")
  }
  try {
    await until((e) => e.includes("web ready"))
  } catch (e) {
    child.kill()
    throw e
  }
  return { child, approve, events, until }
}
