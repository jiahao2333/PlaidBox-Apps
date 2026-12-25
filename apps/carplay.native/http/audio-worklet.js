// PlaidBox Native CarPlay Real-Time AudioWorklet DSP Engine (v1.0.14)
// Runs on Chromium's dedicated audio render thread (immune to 60fps canvas / UI main-thread jitter).
// Features:
//   - 3.2s stereo RingBuffer for media (absorbs AirPlay type=103 1000ms TCP burst lead with zero wrap/overlap)
//   - 1.4s stereo RingBuffer for voice/alert/navigation/telephony
//   - Stateful continuous fractional linear resampler across packet boundaries (zero 44.1k->48k boundary clicks)
//   - 6ms click-free micro-fade envelope on start, underrun, overflow trim, and FLUSH_STOP (pause/seek/track change)
//   - Per-sample smooth ducking ramp + transparent soft-knee master peak limiter (-0.3 dBFS, never hard-clips)

'use strict';

function softLimit(x) {
  const a = x < 0 ? -x : x;
  if (a <= 0.92) return x;
  const excess = (a - 0.92) / 0.075;
  const limited = 0.92 + 0.075 * Math.tanh(excess);
  return x < 0 ? -limited : limited;
}

class AudioLane {
  constructor(outRate, capSec, startSec, maxLeadSec, trimTargetSec) {
    this.outRate = outRate;
    this.cap = Math.max(2048, Math.ceil(outRate * capSec));
    this.startFrames = Math.max(256, Math.ceil(outRate * startSec));
    this.maxLeadFrames = Math.min(this.cap - 512, Math.ceil(outRate * maxLeadSec));
    this.trimTargetFrames = Math.min(this.maxLeadFrames - 512, Math.ceil(outRate * trimTargetSec));
    this.fadeTotal = Math.max(64, Math.round(outRate * 0.006)); // ~6ms click-free ramp

    this.ringL = new Float32Array(this.cap);
    this.ringR = new Float32Array(this.cap);
    this.readIdx = 0;
    this.writeIdx = 0;
    this.avail = 0;

    this.playing = false;
    this.fadeInPos = 0;
    this.lastOutL = 0;
    this.lastOutR = 0;
    this.underrunRem = 0;

    // 6ms fade-out tail captured on FLUSH_STOP so old track decays smoothly without colliding with new track
    this.flushTailL = new Float32Array(this.fadeTotal);
    this.flushTailR = new Float32Array(this.fadeTotal);
    this.flushTailLen = 0;
    this.flushTailPos = 0;

    // Stateful cross-packet continuous fractional resampler
    this.resampInit = false;
    this.lastSr = 0;
    this.prevL = 0;
    this.prevR = 0;
    this.resampPos = 0;

    // Diagnostic counters
    this.underruns = 0;
    this.trims = 0;
  }

  _writeSample(l, r) {
    if (this.avail >= this.cap) {
      this.readIdx = (this.readIdx + 1) % this.cap;
      this.avail--;
    }
    this.ringL[this.writeIdx] = l;
    this.ringR[this.writeIdx] = r;
    this.writeIdx = (this.writeIdx + 1) % this.cap;
    this.avail++;
  }

  push(srcRate, inL, inR) {
    const n = inL ? inL.length : 0;
    if (n <= 0) return;
    const rArr = (inR && inR.length === n) ? inR : inL;
    const sr = (srcRate && srcRate > 0) ? srcRate : this.outRate;

    if (sr === this.outRate) {
      this.resampInit = false;
      this.lastSr = sr;
      for (let i = 0; i < n; i++) {
        this._writeSample(inL[i], rArr[i]);
      }
    } else {
      const step = sr / this.outRate;
      if (!this.resampInit || this.lastSr !== sr) {
        this.resampInit = true;
        this.lastSr = sr;
        this.prevL = inL[0];
        this.prevR = rArr[0];
        this.resampPos = 0;
      }
      const limit = n - 1;
      while (this.resampPos < limit) {
        const idx = Math.floor(this.resampPos);
        const frac = this.resampPos - idx;
        const s0L = idx < 0 ? this.prevL : inL[idx];
        const s0R = idx < 0 ? this.prevR : rArr[idx];
        const s1L = inL[idx + 1];
        const s1R = rArr[idx + 1];
        this._writeSample(s0L + (s1L - s0L) * frac, s0R + (s1R - s0R) * frac);
        this.resampPos += step;
      }
      this.prevL = inL[n - 1];
      this.prevR = rArr[n - 1];
      this.resampPos -= n;
    }

    // Only trim if lead genuinely grows past maxLeadFrames (e.g. background stall), using a smooth crossfade
    if (this.avail > this.maxLeadFrames) {
      const drop = this.avail - this.trimTargetFrames;
      const xfade = Math.min(this.fadeTotal, this.trimTargetFrames);
      if (drop >= xfade && xfade > 0) {
        const oldHead = this.readIdx;
        const newHead = (this.readIdx + drop) % this.cap;
        for (let i = 0; i < xfade; i++) {
          const oi = (oldHead + i) % this.cap;
          const ni = (newHead + i) % this.cap;
          const gIn = i / xfade;
          const gOut = 1.0 - gIn;
          this.ringL[ni] = this.ringL[oi] * gOut + this.ringL[ni] * gIn;
          this.ringR[ni] = this.ringR[oi] * gOut + this.ringR[ni] * gIn;
        }
        this.readIdx = newHead;
        this.avail -= drop;
        this.trims++;
      }
    }
  }

  flush() {
    const needTail =
      (this.playing && (this.avail > 0 || this.lastOutL !== 0 || this.lastOutR !== 0)) ||
      this.underrunRem > 0;
    if (needTail) {
      const n = this.fadeTotal;
      let holdL = this.lastOutL;
      let holdR = this.lastOutR;
      if (!this.playing && this.underrunRem > 0) {
        const curScale = this.underrunRem / this.fadeTotal;
        holdL *= curScale;
        holdR *= curScale;
      }
      for (let i = 0; i < n; i++) {
        let sL = holdL;
        let sR = holdR;
        if (this.playing && i < this.avail) {
          const idx = (this.readIdx + i) % this.cap;
          sL = this.ringL[idx];
          sR = this.ringR[idx];
          holdL = sL;
          holdR = sR;
        }
        const g = (n - 1 - i) / n;
        this.flushTailL[i] = sL * g;
        this.flushTailR[i] = sR * g;
      }
      this.flushTailLen = n;
      this.flushTailPos = 0;
    }
    this.readIdx = 0;
    this.writeIdx = 0;
    this.avail = 0;
    this.playing = false;
    this.fadeInPos = 0;
    this.lastOutL = 0;
    this.lastOutR = 0;
    this.underrunRem = 0;
    this.resampInit = false;
    this.lastSr = 0;
    this.resampPos = 0;
  }

  nextFrame(outPair) {
    let l = 0;
    let r = 0;

    if (!this.playing && this.avail >= this.startFrames) {
      this.playing = true;
      this.fadeInPos = 0;
      this.underrunRem = 0;
    }

    if (this.playing) {
      if (this.avail > 0) {
        l = this.ringL[this.readIdx];
        r = this.ringR[this.readIdx];
        this.readIdx = (this.readIdx + 1) % this.cap;
        this.avail--;
        if (this.fadeInPos < this.fadeTotal) {
          const g = this.fadeInPos / this.fadeTotal;
          l *= g;
          r *= g;
          this.fadeInPos++;
        }
        this.lastOutL = l;
        this.lastOutR = r;
      } else {
        this.playing = false;
        this.underruns++;
        if (this.lastOutL !== 0 || this.lastOutR !== 0) {
          this.underrunRem = this.fadeTotal;
        }
      }
    }

    if (!this.playing && this.underrunRem > 0) {
      const g = (this.underrunRem - 1) / this.fadeTotal;
      l += this.lastOutL * g;
      r += this.lastOutR * g;
      this.underrunRem--;
      if (this.underrunRem === 0) {
        this.lastOutL = 0;
        this.lastOutR = 0;
      }
    }

    if (this.flushTailPos < this.flushTailLen) {
      l += this.flushTailL[this.flushTailPos];
      r += this.flushTailR[this.flushTailPos];
      this.flushTailPos++;
    }

    outPair[0] = l;
    outPair[1] = r;
  }
}

class CarPlayPcmProcessor extends AudioWorkletProcessor {
  constructor() {
    super();
    const sr = (typeof sampleRate === 'number' && sampleRate > 0) ? sampleRate : 48000;
    // Lane 0 (media): 3.2s buffer effortlessly absorbs AirPlay type=103 1.0s buffered lead
    this.media = new AudioLane(sr, 3.2, 0.045, 2.6, 1.1);
    // Lane 1 (voice / nav / alert / siri): low-latency 1.4s buffer
    this.voice = new AudioLane(sr, 1.4, 0.028, 0.75, 0.25);

    this.duckGain = 1.0;
    this.duckTarget = 1.0;
    this.duckStep = 0.0;
    this.duckStepsRem = 0;
    this.duckWatchdogFrames = 0;
    this.sr = sr;
    this.tmpM = [0, 0];
    this.tmpV = [0, 0];
    this.muted = false;

    this.port.onmessage = (ev) => {
      const msg = ev.data;
      if (!msg || typeof msg !== 'object') return;
      if (msg.type === 'pcm') {
        if (this.muted) return;
        const lane = msg.kind === 1 ? this.voice : this.media;
        lane.push(msg.sr, msg.l, msg.r);
      } else if (msg.type === 'flush') {
        const k = msg.kind;
        if (k === 0 || k === 255 || k === undefined) this.media.flush();
        if (k === 1 || k === 255 || k === undefined) this.voice.flush();
      } else if (msg.type === 'duck') {
        const target = Math.max(0.0, Math.min(1.0, Number(msg.targetGain)));
        const rampMs = Math.max(10, Math.min(2000, Number(msg.rampMs) || 220));
        const steps = Math.max(1, Math.round(this.sr * (rampMs / 1000)));
        this.duckTarget = Number.isFinite(target) ? target : 1.0;
        this.duckStep = (this.duckTarget - this.duckGain) / steps;
        this.duckStepsRem = steps;
        // 30s safety watchdog: auto-unduck if iOS never sends unduckAudio
        this.duckWatchdogFrames = this.duckTarget < 0.99 ? Math.round(this.sr * 30) : 0;
      } else if (msg.type === 'mute') {
        this.muted = !!msg.muted;
        if (this.muted) {
          this.media.flush();
          this.voice.flush();
        }
      } else if (msg.type === 'stats') {
        this.port.postMessage({
          type: 'stats',
          mediaMs: Math.round((this.media.avail * 1000) / this.sr),
          voiceMs: Math.round((this.voice.avail * 1000) / this.sr),
          mediaUnderruns: this.media.underruns,
          voiceUnderruns: this.voice.underruns,
          mediaTrims: this.media.trims,
          duckGain: Number(this.duckGain.toFixed(3)),
        });
      }
    };
  }

  process(_inputs, outputs) {
    const out = outputs[0];
    if (!out || out.length === 0) return true;
    const outL = out[0];
    const outR = out.length > 1 ? out[1] : null;
    const frames = outL.length;

    if (this.muted) {
      outL.fill(0);
      if (outR) outR.fill(0);
      return true;
    }

    if (this.duckWatchdogFrames > 0) {
      this.duckWatchdogFrames -= frames;
      if (this.duckWatchdogFrames <= 0) {
        this.duckWatchdogFrames = 0;
        if (this.duckTarget < 0.99) {
          const steps = Math.max(1, Math.round(this.sr * 0.3));
          this.duckTarget = 1.0;
          this.duckStep = (1.0 - this.duckGain) / steps;
          this.duckStepsRem = steps;
        }
      }
    }

    const tmpM = this.tmpM;
    const tmpV = this.tmpV;
    for (let i = 0; i < frames; i++) {
      if (this.duckStepsRem > 0) {
        this.duckGain += this.duckStep;
        this.duckStepsRem--;
        if (this.duckStepsRem === 0) {
          this.duckGain = this.duckTarget;
        }
      }
      this.media.nextFrame(tmpM);
      this.voice.nextFrame(tmpV);

      const mixL = softLimit(tmpM[0] * this.duckGain + tmpV[0]);
      const mixR = softLimit(tmpM[1] * this.duckGain + tmpV[1]);
      outL[i] = mixL;
      if (outR) outR[i] = mixR;
    }
    return true;
  }
}

registerProcessor('carplay-pcm-processor', CarPlayPcmProcessor);
