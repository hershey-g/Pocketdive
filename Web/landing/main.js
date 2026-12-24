// SPDX-License-Identifier: GPL-3.0-only
import { TESTFLIGHT_URL, TESTFLIGHT_OPEN } from "./config.js"

const iphone = document.getElementById("iphone-cta")
if (iphone && TESTFLIGHT_OPEN && /^https:\/\/testflight\.apple\.com\/join\/[A-Za-z0-9]+$/.test(TESTFLIGHT_URL)) {
  iphone.href = TESTFLIGHT_URL
  iphone.textContent = "Join the TestFlight beta"
  iphone.classList.remove("pending")
  iphone.removeAttribute("aria-disabled")
}
document.getElementById("year").textContent = String(new Date().getFullYear())
