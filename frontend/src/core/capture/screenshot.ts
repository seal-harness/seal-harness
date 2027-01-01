import type { CaptureFacts } from '../bugreport/facts'
import { fileName } from '../recording/format'
import type { RecordingSupport, StartRefusal } from '../recording/recorder'
import { createStore, type Store } from '../store'
import type { Rect } from './region'

export type { RecordingSupport, StartRefusal }

/** One frozen frame, and the way to cut a rectangle out of it. */
export type GrabbedFrame = {
  /** The whole frame. */
  image: Blob
  /** Its pixel size — not its CSS size. */
  width: number
  height: number
  /** Cut `rect` (frame pixels) out; releases the frame once the Blob resolves. */
  crop(rect: Rect): Promise<Blob>
  /** Drop the frame canvas now (idempotent). */
  release(): void
}

/** The browser's still-frame capture, behind an interface the core can be given in tests. */
export interface ScreenshotDevice {
  support(): RecordingSupport
  /** Opens the picker and takes one frame, stopping every track. Rejects with a `StartRefusal`. */
  grab(): Promise<GrabbedFrame>
}

export type ShotState =
  | { s: 'idle' }
  | { s: 'pick' }
  | { s: 'frozen'; frame: GrabbedFrame }
  /** `image` is empty (size 0) when nothing was captured. */
  | { s: 'ready'; facts: CaptureFacts; image: Blob; width: number; height: number }
  | { s: 'unavailable'; why: 'insecure' | 'unsupported' }
  | { s: 'failed'; why: StartRefusal }

export type Screenshot = Store<ShotState> & {
  /** Open the picker and take one frame. A no-op while busy. */
  start(facts: CaptureFacts): Promise<void>
  /** Keep `rect` (frame pixels) of the frozen frame and settle into `ready`. */
  select(rect: Rect): Promise<void>
  /** Abandon a pending picker, drop a frozen frame, or clear a ready image. Idempotent. */
  cancel(): void
  /** Save the ready image; the name it went under, or null when there is nothing or the writer threw. */
  save(): string | null
  /** Drop the ready image or a frozen frame. */
  discard(): void
}

export type ScreenshotDeps = {
  /** Hand the bytes to the browser. Injected, as the recorder's is. */
  save(name: string, bytes: Blob): void
}

const empty = () => new Blob([])

/**
 * One screenshot: the browser's picker, ONE frozen frame, the rectangle the
 * person drags, and the image that is saved or dropped.
 *
 * Every await carries a generation token: `cancel()` is legal in every state, so
 * a grab or a crop in flight can be superseded by a newer `start()`. On a
 * mismatch the resolved frame is released (or the Blob dropped) and the store is
 * NOT written — the state belongs to whoever bumped the token.
 */
export function createScreenshot(device: ScreenshotDevice, deps: ScreenshotDeps): Screenshot {
  const store = createStore<ShotState>({ s: 'idle' })
  const { save: write } = deps
  let gen = 0
  /** Where and when the current capture started; carried from `start` to `ready`. */
  let facts: CaptureFacts | null = null

  return {
    get: store.get,
    subscribe: store.subscribe,

    async start(next: CaptureFacts) {
      const now = store.get()
      if (now.s === 'pick' || now.s === 'frozen' || now.s === 'ready') return
      const support = device.support()
      if (support !== 'ok') { store.set({ s: 'unavailable', why: support }); return }
      const mine = ++gen
      facts = next
      store.set({ s: 'pick' })
      let frame: GrabbedFrame
      try {
        frame = await device.grab()
      } catch (e) {
        if (gen !== mine) return
        store.set({ s: 'failed', why: e === 'dismissed' ? 'dismissed' : 'failed' })
        return
      }
      // A cancel, or a newer start, moved the machine on while the picker was open.
      if (gen !== mine || store.get().s !== 'pick') { frame.release(); return }
      if (frame.width === 0 || frame.height === 0) {
        frame.release()
        store.set({ s: 'ready', facts: next, image: empty(), width: 0, height: 0 })
        return
      }
      store.set({ s: 'frozen', frame })
    },

    async select(rect: Rect) {
      const now = store.get()
      if (now.s !== 'frozen') return
      const { frame } = now
      const mine = ++gen
      let bytes: Blob
      try {
        bytes = await frame.crop(rect)
      } catch {
        frame.release()
        if (gen === mine) store.set({ s: 'idle' })
        return
      }
      frame.release()
      // A cancel, a discard or a newer capture won while the PNG encoded.
      if (gen !== mine || store.get().s !== 'frozen') return
      const current = facts
      if (!current) { store.set({ s: 'idle' }); return }
      store.set({
        s: 'ready',
        facts: current,
        image: bytes.size === 0 ? empty() : bytes,
        width: rect.width,
        height: rect.height,
      })
    },

    cancel() {
      ++gen
      const now = store.get()
      if (now.s === 'frozen') now.frame.release()
      if (now.s !== 'idle') store.set({ s: 'idle' })
    },

    save() {
      const s = store.get()
      if (s.s !== 'ready' || s.image.size === 0) return null
      const name = fileName(s.facts.at, 'image', s.image.type)
      try { write(name, s.image) } catch { return null }
      return name
    },

    discard() {
      ++gen
      const now = store.get()
      if (now.s === 'frozen') now.frame.release()
      if (now.s !== 'idle') store.set({ s: 'idle' })
    },
  }
}
