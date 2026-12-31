/**
 * Downloading a file of any size in checked chunks, then handing it to the
 * browser as one saved file.
 *
 *   const d = createChunkedDownload({ ports, sha256, save })
 *   await d.start(path)     asks for the file's manifest; over the limit it waits in `confirm`
 *   await d.confirm('all')  or 'start': only the first `limit` bytes, saved as `<name>.<saved>-of-<total>.partial`
 *   d.cancel()              stops before the next chunk; nothing is saved
 *   await d.resume()        after a failure that allows it: fetches only the chunks still missing
 *
 * Each chunk's bytes are checked against the SHA-256 the gateway sent with
 * them; a mismatch is fetched once more, and a second mismatch stops the
 * download. A file that changes while it downloads starts over once.
 * Nothing is saved unless every chunk arrived and checked out.
 */

import { getManifest, getChunk, type FileManifest } from '../api/files'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import { formatFileSize, partialName } from './format'
import { problemOf } from './problem'

/** Above this size a download asks first. */
export const DOWNLOAD_CONFIRM_BYTES = 256 * 1024 * 1024

export const needsConfirm = (size: number, threshold = DOWNLOAD_CONFIRM_BYTES): boolean => size > threshold

export type ChunkedState =
  | { phase: 'idle' }
  | { phase: 'preparing'; path: string; name: string }
  /** The file is larger than `limit`: all of it, or only its first `limit` bytes? */
  | { phase: 'confirm'; path: string; name: string; size: number; limit: number }
  | { phase: 'running'; path: string; name: string; done: number; total: number; bytesPerSecond: number | null; secondsLeft: number | null }
  | { phase: 'done'; path: string; name: string; savedAs: string; partial: boolean; total: number }
  /** `canResume`: trying again carries on from the chunks already held. */
  | { phase: 'failed'; path: string; name: string; done: number; total: number; message: string; canResume: boolean }
  | { phase: 'cancelled'; path: string; name: string }

export type ChunkedDownload = Store<ChunkedState> & {
  start(path: string): Promise<void>
  confirm(which: 'all' | 'start'): Promise<void>
  cancel(): void
  resume(): Promise<void>
  reset(): void
}

type Job = {
  path: string
  name: string
  manifest: FileManifest
  /** How many chunks this download takes: all of them, or the ones covering the limit. */
  count: number
  total: number
  partial: boolean
  held: Map<number, Blob>
  restarted: boolean
}

type Fetched = { ok: true; bytes: Blob } | { ok: false; changed: boolean; message: string; canResume: boolean }

export function createChunkedDownload(deps: {
  ports: Ports
  /** Lower-case hex SHA-256 of the bytes. */
  sha256(bytes: Blob): Promise<string>
  save(name: string, bytes: Blob): void
  threshold?: number
}): ChunkedDownload {
  const { ports, sha256, save } = deps
  const threshold = deps.threshold ?? DOWNLOAD_CONFIRM_BYTES
  const store = createStore<ChunkedState>({ phase: 'idle' })
  let job: Job | null = null
  let pendingManifest: { path: string; name: string; manifest: FileManifest } | null = null
  // Every start, cancel and resume moves this on; a run whose number is old stops.
  let seq = 0

  const held = (j: Job) => { let n = 0; for (const b of j.held.values()) n += b.size; return n }
  const fail = (j: Job, message: string, canResume: boolean) =>
    store.set({ phase: 'failed', path: j.path, name: j.name, done: held(j), total: j.total, message, canResume })

  const fetchChunk = async (j: Job, i: number): Promise<Fetched> => {
    const { size, mtimeEpoch } = j.manifest
    for (let attempt = 0; attempt < 2; attempt++) {
      const r = await getChunk(ports, j.path, i, size, mtimeEpoch)
      if (!r.ok) {
        if (r.error.status === 409) return { ok: false, changed: true, message: '', canResume: false }
        const p = problemOf(r.error)
        // `machine` too: the execution machine did not answer, so nothing is
        // known about the file and the chunks already held are still good.
        return { ok: false, changed: false, message: p.text, canResume: p.kind === 'unreachable' || p.kind === 'machine' || p.kind === 'other' }
      }
      const actual = await sha256(r.value.bytes)
      if (r.value.sha256 !== null && actual === r.value.sha256) return { ok: true, bytes: r.value.bytes }
      // Damaged on the way, or sent without a check: fetched once more.
    }
    return { ok: false, changed: false, message: `Part ${i + 1} arrived damaged twice, so nothing was saved.`, canResume: true }
  }

  const run = async (j: Job): Promise<void> => {
    const mine = ++seq
    const startedAt = ports.clock.now()
    const heldAtStart = held(j)
    for (let i = 0; i < j.count; i++) {
      if (j.held.has(i)) continue
      const done = held(j)
      const elapsed = (ports.clock.now() - startedAt) / 1000
      const bytesPerSecond = elapsed > 0 && done > heldAtStart ? (done - heldAtStart) / elapsed : null
      store.set({ phase: 'running', path: j.path, name: j.name, done, total: j.total, bytesPerSecond,
        secondsLeft: bytesPerSecond ? (j.total - done) / bytesPerSecond : null })
      const r = await fetchChunk(j, i)
      if (mine !== seq) return
      if (!r.ok && r.changed) {
        if (j.restarted) return fail(j, 'The file kept changing while it downloaded. Try again once it has stopped changing.', false)
        j.restarted = true
        j.held.clear()
        i = -1
        continue
      }
      if (!r.ok) return fail(j, r.message, r.canResume)
      j.held.set(i, r.bytes)
    }
    const parts = Array.from({ length: j.count }, (_, i) => j.held.get(i)!)
    const whole = new Blob(parts)
    if (whole.size !== j.total) return fail(j, `Seal sent ${whole.size} bytes of ${j.total}, so nothing was saved.`, false)
    const savedAs = j.partial ? partialName(j.name, j.total, j.manifest.size) : j.name
    save(savedAs, whole)
    job = null
    store.set({ phase: 'done', path: j.path, name: j.name, savedAs, partial: j.partial, total: j.total })
  }

  const begin = (path: string, name: string, manifest: FileManifest, limit: number | null): Promise<void> => {
    const { size, chunkSize, chunkCount } = manifest
    const count = limit === null ? chunkCount : Math.min(chunkCount, Math.ceil(limit / chunkSize))
    const total = Math.min(size, count * chunkSize)
    job = { path, name, manifest, count, total, partial: total < size, held: new Map(), restarted: false }
    return run(job)
  }

  const busy = () => { const p = store.get().phase; return p === 'preparing' || p === 'running' }

  return {
    get: store.get,
    subscribe: store.subscribe,
    async start(path) {
      if (busy()) return
      const name = path.split('/').pop() || 'download'
      const mine = ++seq
      job = null
      pendingManifest = null
      store.set({ phase: 'preparing', path, name })
      const r = await getManifest(ports, path)
      if (mine !== seq) return
      if (!r.ok) {
        store.set({ phase: 'failed', path, name, done: 0, total: 0, message: problemOf(r.error).text, canResume: false })
        return
      }
      if (needsConfirm(r.value.size, threshold)) {
        pendingManifest = { path, name, manifest: r.value }
        store.set({ phase: 'confirm', path, name, size: r.value.size, limit: threshold })
        return
      }
      await begin(path, name, r.value, null)
    },
    async confirm(which) {
      const p = pendingManifest
      if (!p || store.get().phase !== 'confirm') return
      pendingManifest = null
      await begin(p.path, p.name, p.manifest, which === 'all' ? null : threshold)
    },
    cancel() {
      const s = store.get()
      seq++
      job = null
      pendingManifest = null
      if (s.phase === 'confirm' || s.phase === 'idle') store.set({ phase: 'idle' })
      else if (s.phase === 'preparing' || s.phase === 'running') store.set({ phase: 'cancelled', path: s.path, name: s.name })
    },
    async resume() {
      const s = store.get()
      if (s.phase !== 'failed' || !s.canResume || !job) return
      await run(job)
    },
    reset() {
      if (busy()) return
      seq++
      job = null
      pendingManifest = null
      store.set({ phase: 'idle' })
    },
  }
}

const percent = (done: number, total: number) => (total > 0 ? Math.floor((done / total) * 100) : 0)

function timeLeft(seconds: number): string {
  if (seconds < 60) return `${Math.ceil(seconds)} s left`
  if (seconds < 3600) return `${Math.ceil(seconds / 60)} min left`
  return `${Math.ceil(seconds / 3600)} h left`
}

/** One line on how the download is going; empty when there is none. */
export function describeDownload(s: ChunkedState): string {
  switch (s.phase) {
    case 'idle':
    case 'confirm': return ''
    case 'preparing': return `Getting ${s.name} ready to download…`
    case 'running': {
      const parts = [`${percent(s.done, s.total)} %`, `${formatFileSize(s.done)} of ${formatFileSize(s.total)}`]
      if (s.bytesPerSecond !== null && s.bytesPerSecond > 0) parts.push(`${formatFileSize(Math.round(s.bytesPerSecond))}/s`)
      if (s.secondsLeft !== null) parts.push(timeLeft(s.secondsLeft))
      return `Downloading ${s.name}: ${parts.join(' · ')}`
    }
    case 'done': return s.partial ? `Saved the first ${formatFileSize(s.total)} as ${s.savedAs}.` : `Downloaded ${s.name}.`
    case 'failed': return s.total > 0 ? `Download of ${s.name} stopped at ${percent(s.done, s.total)} %: ${s.message}` : `Couldn't download ${s.name}: ${s.message}`
    case 'cancelled': return `Download of ${s.name} cancelled.`
  }
}

/**
 * What a screen reader is told: that a download started, each quarter it
 * passes, and how it ended. It changes only at those points, so the
 * running count isn't read out at every chunk.
 */
export function announceDownload(s: ChunkedState): string {
  if (s.phase === 'running') {
    const quarter = Math.min(75, Math.floor(percent(s.done, s.total) / 25) * 25)
    return quarter === 0 ? 'Download started' : `${quarter} % complete`
  }
  return s.phase === 'preparing' ? '' : describeDownload(s)
}
