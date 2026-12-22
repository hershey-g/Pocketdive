// SPDX-License-Identifier: GPL-3.0-only
// Test a temporary website with inert ZIPs, or pass an actual staged Web folder.
// Nothing is deployed. No live pairing or access to devices is required.
import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { createHash } from "node:crypto"
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { chromium, webkit } from "playwright"
import { preview } from "vite"

const work = mkdtempSync(join(tmpdir(), "pocketdive-download-"))
const target = join(work, "Web")
const staged = process.argv[2]
const bytes = (file) => readFileSync(join(target, "downloads", file))
const compile = () =>
  execFileSync(process.execPath, ["node_modules/vite/bin/vite.js", "build"], {
    cwd: target,
    stdio: "pipe",
  })

async function check(browserType, hasDownload) {
  const serve = await preview({
    root: target,
    configFile: false,
    preview: { host: "127.0.0.1", port: 0 },
    logLevel: "silent",
  })
  const url = `http://127.0.0.1:${serve.httpServer.address().port}`
  const browser = await browserType.launch()
  try {
    const page = await browser.newPage({ viewport: { width: 1280, height: 800 } })
    page.setDefaultTimeout(9000)
    await page.route("**/api/pair", (route) => route.fulfill({ json: {} }))
    await page.goto(url)
    await page.locator(".qrbox img").waitFor()
    const link = page.getByRole("link", { name: "Download for Mac" })
    const checkSource = async (tab) => {
      const project = tab.locator(".project")
      assert.match(await project.innerText(), /Free and open source\./)
      const github = project.getByRole("link", { name: "GitHub", exact: true })
      assert(await github.isVisible())
      assert.equal(await github.getAttribute("href"), "https://github.com/hershey-g/Pocketdive/tree/rename/pairhop")
      assert.equal(await github.getAttribute("target"), "_blank")
      assert.equal(await github.getAttribute("rel"), "noopener noreferrer")
      const source = project.getByRole("link", { name: "Source code" })
      assert(await source.isVisible())
      assert(await source.evaluate((link) => link.hasAttribute("download")))
      const href = await source.getAttribute("href")
      if (hasDownload) assert.match(href, /^\/downloads\/Pocketdive-\d+\.\d+\.\d+-source\.zip$/)
      else assert.equal(href, "https://github.com/hershey-g/Pocketdive/archive/refs/heads/rename/pairhop.zip")
    }
    await checkSource(page)
    const shot = async (view, name) => {
      if (!process.env.SHOTS || browserType !== chromium) return
      mkdirSync(process.env.SHOTS, { recursive: true })
      await view.evaluate(() => document.fonts.ready)
      await view.screenshot({
        path: join(process.env.SHOTS, name + ".png"),
        animations: "disabled",
        fullPage: true,
      })
    }
    const phone = await browser.newPage({
      userAgent: "Mozilla/5.0 (iPhone)",
      isMobile: true,
      hasTouch: true,
      viewport: { width: 393, height: 852 },
    })
    await phone.goto(url)
    await phone.getByRole("heading", { name: "Start on your Mac" }).waitFor()
    assert.equal(await phone.getByRole("link", { name: "Download for Mac" }).count(), 0)
    await checkSource(phone)
    if (hasDownload) await shot(phone, "03-iPhone")
    await phone.setViewportSize({ width: 852, height: 393 })
    await checkSource(phone)
    if (hasDownload) await shot(phone, "04-iPhone-landscape")
    assert(await phone.evaluate(() => document.documentElement.scrollWidth <= innerWidth))
    await phone.close()
    if (!hasDownload) {
      assert.equal(await link.count(), 0)
      assert.equal(await page.locator('[href^="/downloads/"]').count(), 0)
      await page.getByRole("button", { name: "Voice setup" }).click()
      const voiceSource = page.getByRole("dialog").getByRole("link", { name: "download the source code" })
      assert.equal(
        await voiceSource.getAttribute("href"),
        "https://github.com/hershey-g/Pocketdive/archive/refs/heads/rename/pairhop.zip",
      )
      return
    }
    const download = async (where, name, file) => {
      const [item] = await Promise.all([
        page.waitForEvent("download"),
        where.getByRole("link", { name, exact: true }).click(),
      ])
      assert.equal(item.url(), url + "/downloads/" + file)
      assert.equal(item.suggestedFilename(), file)
      assert(readFileSync(await item.path()).equals(bytes(file)), "Downloaded bytes changed")
    }
    const [app, source] = bytes("SHA256SUMS.txt")
      .toString()
      .trim()
      .split("\n")
      .map((line) => line.split("  ")[1])
    if (staged) {
      const published = async (file) => {
        const response = await page.request.get(url + "/source/" + file)
        assert.equal(response.status(), 200)
        return response.body()
      }
      assert((await published("Pocketdive-source.zip")).equals(bytes(source)))
      const hash = createHash("sha256").update(bytes(source)).digest("hex")
      assert.equal((await published("SHA256SUMS.txt")).toString(), hash + "  Pocketdive-source.zip\n")
      assert.match((await published("security.txt")).toString(), /Report privately/)
    }
    if (process.env.SHOTS) {
      // Replace the synthetic invitation itself before capturing any pixels.
      await page.locator(".qrbox img").evaluate((img) => {
        const placeholder = document.createElement("div")
        placeholder.className = "qrwait"
        placeholder.textContent = "QR hidden"
        img.replaceWith(placeholder)
      })
    }
    await shot(page, "01-Mac-download")
    await download(page, "Download for Mac", app)
    const dialog = page.getByRole("dialog", { name: "Open Pairhop" })
    await dialog.getByText(/Apple silicon/).waitFor()
    await shot(page, "02-Open-Pairhop")
    await download(dialog, "Download again", app)
    await download(dialog, "Source code", source)
    await download(dialog, "Checksums", "SHA256SUMS.txt")
    await dialog.getByRole("button", { name: "Close" }).click()
    for (const viewport of [
      { width: 1024, height: 680 },
      { width: 740, height: 740 },
      { width: 360, height: 720 },
    ]) {
      await page.setViewportSize(viewport)
      assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth))
      assert(await link.isVisible())
    }
  } finally {
    await browser.close()
    await serve.close()
  }
}
try {
  mkdirSync(target)
  for (const name of [
    "api",
    "src",
    "public",
    "vite.config.ts",
    "downloads.ts",
    "tsconfig.json",
    "package.json",
    "index.html",
  ]) {
    cpSync(resolve(staged || ".", name), join(target, name), { recursive: true })
  }
  symlinkSync(resolve("node_modules"), join(target, "node_modules"), "dir")
  compile()
  for (const browser of [chromium, webkit]) await check(browser, false)
  console.log("PASS Chromium and WebKit desktop and phone source links without a Mac release")
  const dir = join(target, "downloads")
  if (staged) {
    cpSync(resolve(staged, "downloads"), dir, { recursive: true })
  } else {
    mkdirSync(dir)
    const sums = ["Mac", "source"].map((name) => {
      const file = `Pocketdive-0.0.0-${name}.zip`
      const sample = join(work, name + ".txt")
      writeFileSync(sample, "Inert local download test only.")
      execFileSync("python3", ["-m", "zipfile", "-c", join(dir, file), sample])
      return createHash("sha256").update(bytes(file)).digest("hex") + "  " + file + "\n"
    })
    writeFileSync(join(dir, "SHA256SUMS.txt"), sums.join(""))
  }
  compile()
  for (const browser of [chromium, webkit]) {
    await check(browser, true)
    console.log("PASS " + browser.name() + " Mac download, retry, source, checksums and mobile layout")
  }
  const filename = bytes("SHA256SUMS.txt").toString().split("\n")[0].split("  ")[1]
  writeFileSync(join(dir, filename), "corrupted")
  assert.throws(compile, /Invalid Mac download set/)
  console.log("PASS damaged archive blocks web build")
} finally {
  rmSync(work, { recursive: true, force: true })
}
