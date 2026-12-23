// SPDX-License-Identifier: GPL-3.0-only
import { TESTFLIGHT_URL, TESTFLIGHT_PENDING_REVIEW } from "./config.js"

const iphone = document.getElementById("iphone-cta")
const note = document.getElementById("iphone-note")
if (iphone && /^https:\/\/testflight\.apple\.com\/join\/[A-Za-z0-9]+$/.test(TESTFLIGHT_URL)) {
  iphone.href = TESTFLIGHT_URL
  iphone.textContent = "Join the TestFlight beta"
  iphone.classList.remove("pending")
  iphone.removeAttribute("aria-disabled")
  if (note && TESTFLIGHT_PENDING_REVIEW) {
    note.textContent = "Apple is still reviewing the beta. If the link says it’s not open yet, check back soon. iOS 18 or later."
  }
}
document.getElementById("year").textContent = String(new Date().getFullYear())
