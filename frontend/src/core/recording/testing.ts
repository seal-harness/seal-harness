import type { RecordingDevice, RecordingHandle, RecordingSupport, StartRefusal } from './recorder'

/**
 * A `RecordingDevice` a test drives by hand: it says how it starts, when the
 * browser's own end fires, and what stopping yields. The real one lives in
 * `ui/platform/recordingDevice.ts`; this one is never bundled into the app.
 */
export type FakeRecordingDevice = RecordingDevice & {
  /** How many times `start()` was called. */
  starts(): number
  /** How many times the returned handle's `stop()` was called. */
  stops(): number
  /** What `stop()` resolves with, by default one small Blob. */
  yields(bytes: Blob | null, type?: string): void
  /** Reject the next `start()` with this refusal. */
  refuse(why: StartRefusal): void
  /** The browser ends the share by itself. */
  end(): void
  /** Say what `support()` reports, e.g. after a permission is granted. */
  supported(s: RecordingSupport): void
  /**
   * Keep the picker open until `answer()`, as the real one is while a person
   * chooses a window. Without this `start()` resolves at once and `pick` is
   * never observable.
   */
  hold(): void
  /** Answer a held picker: `null` accepts, otherwise the start is refused. */
  answer(why?: StartRefusal): void
}

export function fakeRecordingDevice(opts: { support?: RecordingSupport } = {}): FakeRecordingDevice {
  let support: RecordingSupport = opts.support ?? 'ok'
  let starts = 0
  let stops = 0
  let refusal: StartRefusal | null = null
  let bytes: Blob | null = new Blob(['recorded'], { type: 'video/webm' })
  let type = 'video/webm'
  const ended: (() => void)[] = []
  // An end that arrives before a listener is attached is still delivered to it.
  let endedFirst = false
  // Held pickers wait here until the test answers them.
  let held: (() => void) | null = null
  let holds = false

  const handle: RecordingHandle = {
    async stop() {
      stops++
      return { bytes: bytes ?? new Blob([], { type }), type }
    },
    onEnded(fn) {
      if (endedFirst) { fn(); return () => {} }
      ended.push(fn)
      return () => { const at = ended.indexOf(fn); if (at >= 0) ended.splice(at, 1) }
    },
  }

  return {
    starts: () => starts,
    stops: () => stops,
    hold() { holds = true },
    answer(why) {
      holds = false
      if (why) refusal = why
      held?.()
      held = null
    },
    yields(next, nextType = 'video/webm') { bytes = next; type = nextType },
    refuse(why) { refusal = why },
    supported(s) { support = s },
    end() {
      endedFirst = true
      const fns = ended.splice(0, ended.length)
      fns.forEach((fn) => fn())
    },
    support: () => support,
    async start() {
      starts++
      if (holds) await new Promise<void>((r) => { held = r })
      if (refusal) { const why = refusal; refusal = null; throw why }
      return handle
    },
  }
}
