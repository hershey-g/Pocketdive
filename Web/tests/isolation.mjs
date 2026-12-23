// SPDX-License-Identifier: GPL-3.0-only
// Two fresh demo hosts and isolated phone browsers. Never use real displays
// or pass invitations, verification digits or exception URLs to test logs.
import { spawn } from "node:child_process"
import { createInterface } from "node:readline"
import { setTimeout as delay } from "node:timers/promises"
import { chromium } from "playwright"
import assert from "node:assert/strict"

const browser = await chromium.launch()
const children = []
async function pair() {
  const page = await browser.newPage({
    viewport: { width: 393, height: 852 },
    isMobile: true,
    hasTouch: true,
  })
  const host = spawn("../.build/pairhop-host", [
    "-panel",
    "-pocket",
    "-demo",
    "-no-voice",
    ...(process.env.PRODUCTION ? [] : ["-local-pair"]),
  ])
  children.push(host)
  host.stdin.on("error", () => {})
  const state = { joined: false, asked: false }
  let invitation
  createInterface({ input: host.stdout }).on("line", (line) => {
    if (line.startsWith("pocket ")) invitation = line.slice(7)
    if (line === "verify phone") state.asked = true
    if (line === "session pocket") {
      state.joined = true
      host.stdin.write("visible\n")
    }
  })
  for (let i = 0; i < 200 && !invitation && host.exitCode === null; i++) await delay(60)
  assert(invitation)
  await page.goto(invitation)
  const digits = (await page.locator(".digits").innerText()).replace(/\s/g, "")
  assert(/^\d{6}$/.test(digits) && state.asked && !state.joined)
  assert(await page.evaluate(() => !location.hash && !sessionStorage.getItem("pocketdive.rejoin.v2")))
  return { host, page, digits, current: () => state.joined }
}
try {
  const [a, b] = await Promise.all([pair(), pair()])
  // If random codes coincide, still test a distinct input on the second Mac.
  const wrong = a.digits !== b.digits ? a.digits : String((Number(b.digits) + 1) % 1000000).padStart(6, "0")
  a.host.stdin.write("allow " + a.digits + "\n")
  b.host.stdin.write("allow " + wrong + "\n")
  await Promise.all([
    a.page.waitForFunction(() => document.querySelector(".screenVideo img")?.naturalWidth === 800),
    b.page.getByText("Session closed", { exact: true }).waitFor(),
  ])
  assert(a.current() && !b.current())
  assert.equal(await b.page.locator(".screenVideo").count(), 0)
  assert(await b.page.evaluate(() => !sessionStorage.getItem("pocketdive.rejoin.v2")))
  await a.page.getByRole("button", { name: "Close", exact: true }).click()
  await a.page.getByText("Session closed", { exact: true }).waitFor()
  console.log(
    "PASS two simultaneous Macs and two browser profiles, only the locally verified pair received a screen",
  )
} catch (error) {
  console.error("Isolation test failed", error.name)
  process.exitCode = 1
} finally {
  for (const child of children) child.kill()
  await browser.close()
}
