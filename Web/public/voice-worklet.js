// SPDX-License-Identifier: GPL-3.0-only
// Convert Web Audio's render clock to 20 ms frames of mono PCM for Pairhop.
// Output remains silent. Disconnect and discard partial frames on every mute.
class VoiceProcessor extends AudioWorkletProcessor {
  offset = 0
  time = 0
  weight = 0
  buffer = new DataView(new ArrayBuffer(960))
  process(inputs) {
    const samples = inputs[0]?.[0]
    if (!samples) return true
    const period = sampleRate / 24000
    for (const sample of samples) {
      let remaining = 1
      while (remaining > 0) {
        const take = Math.min(remaining, period - this.time)
        this.weight += sample * take
        this.time += take
        remaining -= take
        if (this.time + 1e-8 >= period) {
          const level = Math.max(-1, Math.min(1, this.weight / period))
          this.buffer.setInt16(this.offset, Math.round(level * 32767), true)
          this.offset += 2
          this.time = this.weight = 0
          if (this.offset === 960) {
            const frame = this.buffer.buffer
            this.port.postMessage(frame, [frame])
            this.buffer = new DataView(new ArrayBuffer(960))
            this.offset = 0
          }
        }
      }
    }
    return true
  }
}
registerProcessor("pocketdive-voice", VoiceProcessor)
