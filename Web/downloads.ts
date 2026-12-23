// SPDX-License-Identifier: GPL-3.0-only
import { createHash } from "node:crypto"
import { existsSync, lstatSync, readFileSync, readdirSync } from "node:fs"
import { join } from "node:path"
import type { Plugin } from "vite"

// Only the separate, notarized staging tree has a downloads directory.
// Reject incomplete or modified sets before emitting any public assets.
export function macDownload(dir: string, build: boolean): Plugin {
  let version: string | null = null
  const files = new Map<string, Buffer>()
  if (build && existsSync(dir)) {
    const fail = () => new Error("Invalid Mac download set. Regenerate it with scripts/prepare_mac.py.")
    if (!lstatSync(dir).isDirectory() || readdirSync(dir).length !== 3) throw fail()
    const read = (name: string) => {
      const path = join(dir, name)
      if (!lstatSync(path).isFile()) throw fail()
      const data = readFileSync(path)
      files.set(name, data)
      return data
    }
    const sums = read("SHA256SUMS.txt").toString("utf8")
    const match = /^[a-f0-9]{64}  Pairhop-(\d+\.\d+\.\d+)-Mac\.zip\n/.exec(sums)
    if (!match) throw fail()
    version = match[1]
    const expected = ["Mac", "source"].map((kind) => {
      const name = `Pairhop-${version}-${kind}.zip`
      const data = read(name)
      if (data.readUInt32LE(0) !== 0x04034b50) throw fail()
      return `${createHash("sha256").update(data).digest("hex")}  ${name}\n`
    })
    if (sums !== expected.join("")) throw fail()
  }
  return {
    name: "pairhop-downloads",
    config: () => ({ define: { __MAC_VERSION__: JSON.stringify(version) } }),
    generateBundle() {
      for (const [name, source] of files) {
        this.emitFile({ type: "asset", fileName: `downloads/${name}`, source })
      }
    },
  }
}
