/**
 * Records a position once per drawn frame, so a jump that lasts a single
 * frame or a correction that comes a frame late shows up. Each sample is
 * taken in a message posted from the frame callback: by the time it runs
 * the frame's layout, size observers and paint are done. Measuring inside
 * the frame callback itself would see the frame before those.
 */

export type Sampler = {
  readonly samples: readonly number[]
  /** Resolves after `n` more samples. */
  frames(n: number): Promise<void>
  stop(): number[]
}

export function startSampler(read: () => number): Sampler {
  const samples: number[] = []
  const channel = new MessageChannel()
  const waiting: { at: number; done: () => void }[] = []
  let running = true
  let raf = 0

  channel.port1.onmessage = () => {
    if (!running) return
    samples.push(read())
    for (let i = waiting.length - 1; i >= 0; i--) {
      const w = waiting[i]!
      if (samples.length >= w.at) {
        waiting.splice(i, 1)
        w.done()
      }
    }
    raf = requestAnimationFrame(tick)
  }
  const tick = () => channel.port2.postMessage(0)
  raf = requestAnimationFrame(tick)

  return {
    samples,
    frames: (n) => new Promise<void>((done) => waiting.push({ at: samples.length + n, done })),
    stop() {
      running = false
      cancelAnimationFrame(raf)
      channel.port1.close()
      for (const w of waiting.splice(0)) w.done()
      return samples
    },
  }
}

/** The largest distance of any sample from `from`. */
export function worstDrift(samples: readonly number[], from: number): number {
  return samples.reduce((worst, s) => Math.max(worst, Math.abs(s - from)), 0)
}
