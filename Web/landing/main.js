// SPDX-License-Identifier: GPL-3.0-only
import { TESTFLIGHT_URL, TESTFLIGHT_OPEN, ANDROID_URL, ANDROID_OPEN } from "./config.js"

const iphone = document.getElementById("iphone-cta")
if (iphone && TESTFLIGHT_OPEN && /^https:\/\/testflight\.apple\.com\/join\/[A-Za-z0-9]+$/.test(TESTFLIGHT_URL)) {
  iphone.href = TESTFLIGHT_URL
  iphone.textContent = "Join the TestFlight beta"
  iphone.classList.remove("pending")
  iphone.removeAttribute("aria-disabled")
}
const android = document.getElementById("android-cta")
const play = /^https:\/\/play\.google\.com\/(store\/apps\/details\?id=[A-Za-z0-9._]+|apps\/(internaltest|testing)\/[A-Za-z0-9._/-]+)$/
const apk = /^https:\/\/github\.com\/hershey-g\/pairhop\/releases\/download\/[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+\.apk$/
if (android && ANDROID_OPEN && (play.test(ANDROID_URL) || apk.test(ANDROID_URL))) {
  android.href = ANDROID_URL
  android.textContent = apk.test(ANDROID_URL) ? "Download the beta APK" : "Join the Android beta"
  android.classList.remove("pending")
  android.removeAttribute("aria-disabled")
  for (const item of document.querySelectorAll("[data-android-soon]")) item.remove()
}
document.getElementById("year").textContent = String(new Date().getFullYear())
