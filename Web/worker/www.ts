// SPDX-License-Identifier: GPL-3.0-only
// www.pairhop.app sends every request to the apex, keeping path, query and fragment.
export default {
  fetch(req: Request): Response {
    const url = new URL(req.url)
    url.hostname = "pairhop.app"
    url.protocol = "https:"
    url.port = ""
    return new Response(null, { status: 301, headers: { location: url.toString(), "strict-transport-security": "max-age=63072000" } })
  },
}
