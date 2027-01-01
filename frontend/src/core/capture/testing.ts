import type { Rect } from './region'

/**
 * A `ScreenshotDevice` a test drives by hand. The real one lives in
 * `ui/platform/screenshotDevice.ts`; this one is never bundled into the app.
 */
export type FakeScreenshotDevice = ScreenshotDevice & {
  /** How many times `grab()` was called, and resolved. */
  grabs(): number
  /** How many frames were cut. */
  crops(): number
  /** How many frames were released (by cancel, a 0-size frame, or select). */
  releases(): number
  /** Reject the next `grab()` with this refusal. */
  refuse(why: StartRefusal): void
  /** Say what `support()` reports. */
  supported(s: Support): void
  /**
   * Hold `grab()` open until `answer()` — the real picker is open while the
   * person chooses a window. While held, the machine sits in `pick`.
   */
  hold(): void
  /** Answer a held `grab()`: accepts. */
  answer(): void
  /** Hold `crop()` open until `cut()` — a real encode is async. */
  holdCrop(): void
  /** Resolve a held crop with a Blob (defaults to a small PNG). */
  cut(bytes?: Blob): void
  /** The frame the next successful grab yields. */
  yieldsFrame(width?: number, height?: number): void
  /** The next `crop()` rejects (e.g. toBlob failed). */
  failCrop(): void
}

export type Support = 'ok' | 'insecure' | 'unsupported'
export type StartRefusal = 'dismissed' | 'failed'

/** The device seam the machine uses — mirrors `RecordingDevice` in core/recording. */
export interface ScreenshotDevice {
  support(): Support
  grab(): Promise<GrabbedFrame>
}

export type GrabbedFrame = {
  image: Blob
  width: number
  height: number
  crop(rect: Rect): Promise<Blob>
  release(): void
}

export function fakeScreenshotDevice(opts: { support?: Support } = {}): FakeScreenshotDevice {
  let support: Support = opts.support ?? 'ok'
  let grabs = 0
  let crops = 0
  let releases = 0
  let refusal: StartRefusal | null = null
  let frameWidth = 800
  let frameHeight = 600
  let grabHeld = false
  let cropHeld = false
  let cropNext: Blob | null = new Blob(['png'], { type: 'image/png' })
  let failCrop = false
  let answerGrab: (() => void) | null = null
  let cutCrop: ((b: Blob) => void) | null = null

  return {
    support: () => support,
    grabs: () => grabs,
    crops: () => crops,
    releases: () => releases,
    refuse(why) { refusal = why },
    supported(s) { support = s },
    hold() { grabHeld = true },
    answer() {
      const a = answerGrab
      answerGrab = null
      a?.()
    },
    holdCrop() { cropHeld = true },
    cut(bytes) {
      const c = cutCrop
      cutCrop = null
      c?.(bytes ?? new Blob(['png'], { type: 'image/png' }))
    },
    yieldsFrame(width = 800, height = 600) { frameWidth = width; frameHeight = height },
    failCrop() { failCrop = true },

    async grab(): Promise<GrabbedFrame> {
      grabs++
      if (grabHeld) {
        grabHeld = false
        await new Promise<void>((r) => { answerGrab = r })
      }
      if (refusal) {
        const why = refusal
        refusal = null
        throw why
      }
      const frame: GrabbedFrame = {
        image: frameWidth === 0 || frameHeight === 0 ? new Blob([]) : new Blob(['full'], { type: 'image/png' }),
        width: frameWidth,
        height: frameHeight,
        crop(_rect: Rect) {
          crops++
          if (cropHeld) {
            cropHeld = false
            return new Promise<Blob>((resolve, reject) => {
              cutCrop = (b) => resolve(b)
              if (failCrop) reject(new Error('nope'))
            })
          }
          if (failCrop) { failCrop = false; return Promise.reject(new Error('nope')) }
          return Promise.resolve(cropNext ?? new Blob(['crop'], { type: 'image/png' }))
        },
        release() { releases++ },
      }
      return frame
    },
  }
}
