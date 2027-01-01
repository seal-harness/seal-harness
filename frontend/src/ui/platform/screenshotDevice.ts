import type { GrabbedFrame, ScreenshotDevice } from '../../core/capture/screenshot'
import type { RecordingSupport } from '../../core/recording/recorder'
import type { Rect } from '../../core/capture/region'
import { displaySupport, refusalOf } from './displayCapture'

/** How long a frame grab may wait before settling with nothing. */
export const FRAME_DEADLINE_MS = 2000

/** Stop every track: the browser's sharing indicator must never outlive the grab. */
function stopTracks(stream: MediaStream) {
  for (const t of stream.getTracks()) t.stop()
}

/** A canvas's PNG, or an empty Blob when the browser gives no picture. */
function toPng(canvas: HTMLCanvasElement): Promise<Blob> {
  return new Promise<Blob>((resolve) => {
    try {
      canvas.toBlob((b) => resolve(b ?? new Blob([])), 'image/png')
    } catch {
      resolve(new Blob([]))
    }
  })
}

function withDeadline<T>(p: Promise<T>, ms: number, fallback: () => T): Promise<T> {
  return new Promise<T>((resolve) => {
    let done = false
    const finish = (v: T) => { if (done) return; done = true; clearTimeout(t); resolve(v) }
    const t = setTimeout(() => finish(fallback()), ms)
    p.then((v) => finish(v), () => finish(fallback()))
  })
}

/**
 * The browser's still-frame capture. With `recordingDevice.ts`, one of the two
 * places `getDisplayMedia` appears; the gate and the refusal mapping are shared
 * through `displayCapture.ts`.
 *
 * One frame, taken with `ImageCapture.grabFrame()` — a still, not a playback:
 * `<video>` never decodes a MediaStream in every browser, while `grabFrame`
 * works in both Chromium and WebKit. `stopTracks` runs in a `finally`, so every
 * exit — a frame, the deadline, a track that ended, a `grabFrame` error, a
 * `toBlob` failure — leaves no live track and no sharing indicator.
 */
export const browserScreenshot: ScreenshotDevice = {
  support(): RecordingSupport {
    return displaySupport()
  },

  async grab(): Promise<GrabbedFrame> {
    let stream: MediaStream
    try {
      stream = await navigator.mediaDevices.getDisplayMedia({ video: true, audio: false })
    } catch (e) {
      throw refusalOf(e)
    }

    try {
      const track = stream.getVideoTracks()[0]
      if (!track) return emptyFrame()
      // A browser without ImageCapture cannot take a still: no frame, and the
      // `finally` below still stops every track.
      if (typeof ImageCapture === 'undefined') return emptyFrame()
      let bitmap: ImageBitmap | null = null
      try {
        const capture = new ImageCapture(track)
        bitmap = await withDeadline<ImageBitmap | null>(capture.grabFrame(), FRAME_DEADLINE_MS, () => null)
      } catch {
        bitmap = null
      }
      if (!bitmap || bitmap.width === 0 || bitmap.height === 0) return emptyFrame()
      const w = bitmap.width
      const h = bitmap.height
      const canvas = document.createElement('canvas')
      canvas.width = w
      canvas.height = h
      const ctx = canvas.getContext('2d')
      if (!ctx) return emptyFrame()
      ctx.drawImage(bitmap, 0, 0, w, h)
      bitmap.close()
      const image = await toPng(canvas)
      return {
        image,
        width: w,
        height: h,
        async crop(rect: Rect): Promise<Blob> {
          const cut = document.createElement('canvas')
          cut.width = Math.max(1, rect.width)
          cut.height = Math.max(1, rect.height)
          const c = cut.getContext('2d')
          if (!c) return new Blob([])
          c.drawImage(canvas, rect.x, rect.y, rect.width, rect.height, 0, 0, cut.width, cut.height)
          return toPng(cut)
        },
        release() { /* the frame canvas is local; dropping the frame drops it */ },
      }
    } finally {
      stopTracks(stream)
    }
  },
}

/** A frame with no pixels: the dialog's "Nothing was captured." is its row. */
function emptyFrame(): GrabbedFrame {
  return {
    image: new Blob([]),
    width: 0,
    height: 0,
    async crop() { return new Blob([]) },
    release() {},
  }
}
