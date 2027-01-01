import type { CaptureFacts } from '../bugreport/facts'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import { fileName } from './format'

/** Whether this browser can record at all, before anything is asked of it. */
export type RecordingSupport = 'ok' | 'insecure' | 'unsupported'

/**
 * Why a start ended without a recording. Codes only: a browser's own message can
 * name the window that was picked, so it never leaves the device module.
 *
 * `dismissed` covers both "the picker was closed" and "permission was refused":
 * the browser reports them identically, so the app cannot tell them apart and
 * says the same quiet sentence for either.
 */
export type StartRefusal = 'dismissed' | 'failed'

/** What a recording produced. */
export type RecordingBytes = { bytes: Blob; type: string }

export type RecordingHandle = {
  /** Stop now; resolves with what was captured, and never rejects. Bounded by the device. */
  stop(): Promise<RecordingBytes>
  /** The browser's own end (Stop sharing, the window closing, an encoder error). */
  onEnded(fn: () => void): () => void
}

/** The browser's screen capture, behind an interface the core can be given in tests. */
export interface RecordingDevice {
  support(): RecordingSupport
  /** Opens the browser's picker and starts. Rejects with a `StartRefusal`. */
  start(): Promise<RecordingHandle>
}

/** How long a recording may run. A policy constant, not a setting. */
export const MAX_RECORDING_MS = 60_000

export type RecorderState =
  | { s: 'idle' }
  | { s: 'pick' }
  /** `stopping`: stop() is in flight; the elapsed figure is frozen at the cap. */
  | { s: 'recording'; startedAt: number; elapsedMs: number; stopping: boolean }
  /** The preview. `bytes` is null when nothing was captured. */
  | { s: 'ready'; facts: CaptureFacts; startedAt: number; ms: number; type: string; bytes: Blob | null }
  /** Recording cannot work at this address or in this browser. */
  | { s: 'unavailable'; why: 'insecure' | 'unsupported' }
  /** A press ended without a recording. */
  | { s: 'failed'; why: 'dismissed' | 'failed' }

/** What the top bar says under the header, or null when it says nothing. */
export type RecorderNote = { text: string; tone: 'warn' | 'plain' }

/**
 * The sentence for a recorder that cannot record, or a press that ended without
 * one. A pure function, so every piece of user-facing wording is tested without a
 * DOM and lives in exactly one place.
 *
 * `warn` is a standing condition: this page cannot record at all. `plain` is the
 * quiet sentence for a cancel or a refusal, which must not look like a banner.
 */
export function note(state: RecorderState, address: string): RecorderNote | null {
  switch (state.s) {
    case 'unavailable':
      return state.why === 'insecure'
        ? { text: `Recording needs https:// or localhost. This page is at ${address}.`, tone: 'warn' }
        : { text: "This browser can't record video.", tone: 'warn' }
    case 'failed':
      return { text: 'Nothing was recorded.', tone: 'plain' }
    default:
      return null
  }
}

/** What the clock and the writer are; nothing else is reachable from here. */
export type RecorderDeps = {
  clock: Pick<Ports['clock'], 'now' | 'setTimer'>
  /** Hand the bytes to the browser. Injected, as the files page injects its writer. */
  save(name: string, bytes: Blob): void
}

export type Recorder = Store<RecorderState> & {
  /** Open the browser's picker and start. Does nothing while picking, recording or previewing. */
  start(facts: CaptureFacts): Promise<void>
  /** Stop now: the Stop button, the cap, or the browser's own end. */
  stop(): Promise<void>
  /** Save the previewed recording; the name it went under, or null when there is none. */
  save(): string | null
  /** Drop the previewed recording. Safe to call twice. */
  discard(): void
}

/**
 * One recording: the browser's picker, the 60-second cap, and the preview that is
 * saved or dropped.
 *
 * A typed clock rather than the whole `Ports`, so "nothing is uploaded" is a
 * type rather than a promise: there is no `http`, `upload` or store in reach. The
 * writer is injected for the same reason (`ui/session/FilesPanelSave.ts:21`).
 */
export function createRecorder(device: RecordingDevice, deps: RecorderDeps): Recorder {
  const { clock, save } = deps
  const store = createStore<RecorderState>({ s: 'idle' })
  let handle: RecordingHandle | null = null
  let cancelTick: (() => void) | null = null
  let cancelCap: (() => void) | null = null
  let cancelEnd: (() => void) | null = null
  let stopping: Promise<void> | null = null
  let ended = false
  /** Where and when the current recording started; carried from `start` into `ready`. */
  let capturedFacts: CaptureFacts | null = null

  const clearTimers = () => {
    cancelTick?.()
    cancelCap?.()
    cancelTick = null
    cancelCap = null
  }

  const releaseEnd = () => {
    cancelEnd?.()
    cancelEnd = null
  }

  /**
   * The display tick, re-armed at each second boundary. It is also where the cap
   * is enforced, as a comparison against the clock: a throttled or coalesced timer
   * can then never keep a recording alive past it. The next tick is armed before
   * the value is computed, so a throw here cannot end the chain.
   */
  const armTick = () => {
    cancelTick = clock.setTimer(1000 - (clock.now() % 1000), () => {
      const s = store.get()
      if (s.s !== 'recording' || s.stopping) return
      const elapsed = clock.now() - s.startedAt
      if (elapsed >= MAX_RECORDING_MS) { void finish(); return }
      const next = { ...s, elapsedMs: elapsed }
      armTick()
      store.set(next)
    })
  }

  /** Stop the current recording once, and settle into the preview. */
  function finish(): Promise<void> {
    const s = store.get()
    if (s.s !== 'recording') return stopping ?? Promise.resolve()
    if (stopping) return stopping
    clearTimers()
    const startedAt = s.startedAt
    const ms = Math.min(Math.max(clock.now() - startedAt, s.elapsedMs), MAX_RECORDING_MS)
    store.set({ s: 'recording', startedAt, elapsedMs: ms, stopping: true })
    const h = handle
    handle = null
    stopping = (async () => {
      let out: RecordingBytes | null = null
      if (h) { try { out = await h.stop() } catch { out = null } }
      releaseEnd()
      // A capture with no bytes is still the preview: it says nothing was captured.
      const bytes = out && out.bytes.size > 0 ? out.bytes : null
      const facts = capturedFacts
      if (!facts) { store.set({ s: 'idle' }); stopping = null; return }
      store.set({ s: 'ready', facts, startedAt, ms, type: out?.type ?? 'video/webm', bytes })
      stopping = null
    })()
    return stopping
  }

  return {
    get: store.get,
    subscribe: store.subscribe,

    async start(facts: CaptureFacts) {
      const now = store.get()
      if (now.s === 'pick' || now.s === 'recording' || now.s === 'ready') return
      const support = device.support()
      if (support !== 'ok') { store.set({ s: 'unavailable', why: support }); return }
      store.set({ s: 'pick' })
      ended = false
      capturedFacts = facts
      let picked: RecordingHandle
      try {
        picked = await device.start()
      } catch (e) {
        store.set({ s: 'failed', why: e === 'dismissed' ? 'dismissed' : 'failed' })
        return
      }
      // Something else moved the state on while the picker was open.
      if (store.get().s !== 'pick') { try { await picked.stop() } catch { /* nothing to stop */ }; return }
      handle = picked
      const startedAt = clock.now()
      store.set({ s: 'recording', startedAt, elapsedMs: 0, stopping: false })
      // Registered before this resolves, and the device latches an end that
      // arrived first, so an immediate end is never missed.
      cancelEnd = picked.onEnded(() => { if (ended) return; ended = true; void finish() })
      armTick()
      cancelCap = clock.setTimer(MAX_RECORDING_MS, () => {
        const s = store.get()
        if (s.s === 'recording' && !s.stopping && clock.now() - s.startedAt >= MAX_RECORDING_MS) void finish()
      })
    },

    stop: finish,

    save() {
      const s = store.get()
      if (s.s !== 'ready' || !s.bytes) return null
      const name = fileName(s.startedAt, 'video', s.type)
      try { save(name, s.bytes) } catch { return null }
      // Save keeps the take: the dialog stays open so the report can still be
      // copied. Closing is discard() / the dialog's own close.
      return name
    },

    discard() {
      if (store.get().s === 'ready') store.set({ s: 'idle' })
    },
  }
}
