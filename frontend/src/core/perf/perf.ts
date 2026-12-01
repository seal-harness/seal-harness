/**
 * Timings of the app's busy paths, for the performance panel.
 *
 *   const done = perf.begin('transcript.load')
 *   ...work...
 *   done(entries.length, { session: id })
 *
 *   perf.record('server.GET /api/lists', ms)
 *   perf.recordServerTiming(header, 'transcript')   the gateway's own phases
 *
 * Off by default. While off, `begin` hands back one shared function that
 * does nothing and `record` returns at once, so the measured code pays one
 * flag check. Callers that build details for a sample check `enabled()`
 * first, so nothing is made while it is off.
 *
 * While on, each operation keeps its newest samples in a ring of fixed
 * size, and only so many operations are kept: the one heard from longest
 * ago goes first. Turning it off forgets every sample.
 *
 * It is a store: `get()` returns the same snapshot until a sample or the
 * setting changes. Listeners hear every change at once; a page drawing it
 * should draw at most once per frame.
 *
 * The setting is kept under `seal.perf` ("1" when on), the name the
 * earlier app used, so a choice made there carries over.
 */

import type { KeyValuePort, Ports } from '../ports'
import type { Store } from '../store'

export type PerfMeta = Readonly<Record<string, string | number>>

export type PerfSample = {
  /** Milliseconds, to two decimals. */
  durMs: number
  /** How many items the work handled (entries, rows), when that applies. */
  count?: number
  meta?: PerfMeta
}

export type PerfSnapshot = {
  enabled: boolean
  /** Each operation's samples, newest first. */
  operations: ReadonlyMap<string, readonly PerfSample[]>
}

export type PerfDone = (count?: number, meta?: PerfMeta) => void

export interface Perf extends Store<PerfSnapshot> {
  enabled(): boolean
  /** The clock samples are timed by, in milliseconds. */
  now(): number
  /** Times samples by `now` from here on. */
  useClock(now: () => number): void
  setEnabled(on: boolean): void
  /** Starts timing `name`; call the result when the work is done. */
  begin(name: string): PerfDone
  record(name: string, durMs: number, count?: number, meta?: PerfMeta): void
  /** Files each phase of a `Server-Timing` header as `server.<label>.<phase>`. */
  recordServerTiming(header: string | undefined, label: string): void
  clear(): void
}

export const PERF_KEY = 'seal.perf'

const NOTHING: PerfDone = () => {}

type Ring = { samples: PerfSample[]; next: number }

const round = (ms: number) => Math.round(ms * 100) / 100

export function createPerf(options: { now: () => number; capacity?: number; maxOperations?: number }): Perf {
  let now = options.now
  const capacity = options.capacity ?? 32
  const maxOperations = options.maxOperations ?? 64
  let on = false
  // Map order is the order operations were last heard from.
  let rings = new Map<string, Ring>()
  let snapshot: PerfSnapshot = { enabled: false, operations: new Map() }
  let stale = false
  const listeners = new Set<() => void>()
  const changed = () => {
    stale = true
    listeners.forEach((fn) => fn())
  }

  const push = (name: string, sample: PerfSample) => {
    let ring = rings.get(name)
    if (ring) {
      rings.delete(name)
    } else {
      ring = { samples: [], next: 0 }
      if (rings.size >= maxOperations) {
        const oldest = rings.keys().next().value
        if (oldest !== undefined) rings.delete(oldest)
      }
    }
    rings.set(name, ring)
    if (ring.samples.length < capacity) ring.samples.push(sample)
    else ring.samples[ring.next] = sample
    ring.next = (ring.next + 1) % capacity
    changed()
  }

  const newestFirst = (ring: Ring): PerfSample[] => {
    const out: PerfSample[] = []
    const n = ring.samples.length
    for (let i = 1; i <= n; i++) out.push(ring.samples[(ring.next - i + n * 2) % n]!)
    return out
  }

  const sample = (durMs: number, count?: number, meta?: PerfMeta): PerfSample => ({
    durMs: round(durMs),
    ...(count === undefined ? {} : { count }),
    ...(meta === undefined ? {} : { meta }),
  })

  const record = (name: string, durMs: number, count?: number, meta?: PerfMeta) => {
    if (on) push(name, sample(durMs, count, meta))
  }

  return {
    get() {
      if (stale) {
        stale = false
        const operations = new Map<string, readonly PerfSample[]>()
        for (const [name, ring] of rings) operations.set(name, newestFirst(ring))
        snapshot = { enabled: on, operations }
      }
      return snapshot
    },
    subscribe(fn) {
      listeners.add(fn)
      return () => { listeners.delete(fn) }
    },
    enabled: () => on,
    now: () => now(),
    useClock(next) {
      now = next
    },
    setEnabled(next) {
      if (next === on) return
      on = next
      rings = new Map()
      changed()
    },
    begin(name) {
      if (!on) return NOTHING
      const start = now()
      return (count, meta) => record(name, now() - start, count, meta)
    },
    record,
    recordServerTiming(header, label) {
      if (!on || !header) return
      const phases = parseServerTiming(header)
      const source = phases.find((p) => p.name === 'src')?.desc
      const n = Number.parseInt(phases.find((p) => p.name === 'n')?.desc ?? '', 10)
      for (const p of phases) {
        if (p.dur === undefined) continue
        record(`server.${label}.${p.desc ?? p.name}`, p.dur, Number.isNaN(n) ? undefined : n, source === undefined ? undefined : { source })
      }
    },
    clear() {
      if (rings.size === 0) return
      rings = new Map()
      changed()
    },
  }
}

/** The app's one recorder; the measured paths all report here. Its clock comes from `restorePerf`. */
export const perf: Perf = createPerf({ now: () => 0 })

/** Takes up the setting this browser keeps, and the clock to time by. */
export function restorePerf(p: Perf, ports: Pick<Ports, 'clock' | 'sharedStore'>): void {
  p.useClock(ports.clock.precise ?? ports.clock.now)
  p.setEnabled(ports.sharedStore.get(PERF_KEY) === '1')
}

/** Turns it on or off and keeps the choice; when it can't be kept, it still changes for now. */
export function togglePerf(p: Perf, store: KeyValuePort): void {
  const next = !p.enabled()
  try {
    if (next) store.set(PERF_KEY, '1')
    else store.remove(PERF_KEY)
  } catch {
    // Not kept: this page alone changes.
  }
  p.setEnabled(next)
}

type Keys = { key: string; ctrlKey: boolean; metaKey: boolean; shiftKey: boolean; altKey: boolean }

/** Ctrl Shift P, or Cmd Shift P on a Mac, shows or hides the panel. */
export const isPerfToggle = (e: Keys): boolean =>
  (e.ctrlKey || e.metaKey) && e.shiftKey && !e.altKey && (e.key === 'P' || e.key === 'p')

// Collections whose next part names one item.
const COLLECTIONS = new Set(['sessions', 'agents', 'skills', 'repos', 'channels', 'cron', 'secrets', 'providers', 'machines', 'credentials', 'models', 'tabs', 'questions'])
// Fixed words that can follow a collection.
const FIXED = new Set(['new', 'default', 'all'])

/** A request's operation name: its method and route, with item names left out so one route is one operation. */
export function routeName(method: string, path: string): string {
  const parts = (path.split('?')[0] ?? '').split('/')
  const named = parts.map((part, i) => (i > 0 && COLLECTIONS.has(parts[i - 1]!) && part !== '' && !FIXED.has(part) ? ':id' : part))
  return `${method} ${named.join('/')}`
}

export type ServerTimingPhase = { name: string; dur?: number; desc?: string }

/** The phases of a `Server-Timing` header: `name;dur=N;desc="..."`, comma separated. */
export function parseServerTiming(header: string): ServerTimingPhase[] {
  const parts: string[] = []
  let quoted = false
  let cur = ''
  for (const ch of header) {
    if (ch === '"') quoted = !quoted
    if (ch === ',' && !quoted) {
      parts.push(cur)
      cur = ''
    } else {
      cur += ch
    }
  }
  parts.push(cur)
  const out: ServerTimingPhase[] = []
  for (const part of parts) {
    const [name, ...params] = part.split(/;(?=(?:[^"]*"[^"]*")*[^"]*$)/).map((s) => s.trim())
    if (!name) continue
    const phase: ServerTimingPhase = { name }
    for (const p of params) {
      if (p.startsWith('dur=')) {
        const d = Number.parseFloat(p.slice(4))
        if (!Number.isNaN(d)) phase.dur = d
      } else if (p.startsWith('desc=')) {
        const v = p.slice(5)
        phase.desc = v.length >= 2 && v.startsWith('"') && v.endsWith('"') ? v.slice(1, -1) : v
      }
    }
    out.push(phase)
  }
  return out
}

const GROUPS: readonly (readonly [string, string])[] = [
  ['transcript', 'Transcript'],
  ['stream', 'Stream'],
  ['server', 'Server'],
  ['render', 'Render'],
]

export type PerfGroup = { label: string; operations: { name: string; samples: readonly PerfSample[] }[] }

/** Operations grouped by their first word, in a fixed order; the rest under Other. */
export function perfGroups(operations: ReadonlyMap<string, readonly PerfSample[]>): PerfGroup[] {
  const groups: PerfGroup[] = [...GROUPS.map(([, label]) => ({ label, operations: [] })), { label: 'Other', operations: [] }]
  const names = [...operations.keys()].sort()
  for (const name of names) {
    const at = GROUPS.findIndex(([prefix]) => name.startsWith(`${prefix}.`))
    groups[at === -1 ? GROUPS.length : at]!.operations.push({ name, samples: operations.get(name)! })
  }
  return groups.filter((g) => g.operations.length > 0)
}

export type PerfSummary = { last: number; median: number; max: number; samples: number }

/** The newest, middle and largest time of samples given newest first. */
export function summary(samples: readonly PerfSample[]): PerfSummary {
  const sorted = samples.map((s) => s.durMs).sort((a, b) => a - b)
  return { last: samples[0]?.durMs ?? 0, median: sorted[Math.floor(sorted.length / 2)] ?? 0, max: sorted[sorted.length - 1] ?? 0, samples: samples.length }
}

/** The details of a sample as one line: `n=50 source=conv+entries`. */
export function details(s: PerfSample): string {
  const parts = s.count === undefined ? [] : [`n=${s.count}`]
  for (const [k, v] of Object.entries(s.meta ?? {})) parts.push(`${k}=${v}`)
  return parts.join(' ')
}

/** Every operation as text, to paste into an issue. */
export function perfReport(snap: PerfSnapshot): string {
  const groups = perfGroups(snap.operations)
  if (groups.length === 0) return 'No samples yet.'
  const lines: string[] = []
  for (const g of groups) {
    lines.push(`## ${g.label}`)
    for (const op of g.operations) {
      const s = summary(op.samples)
      const more = op.samples[0] ? details(op.samples[0]) : ''
      lines.push(`${op.name}: last=${s.last} med=${s.median} max=${s.max} (${s.samples} samples)${more ? ` ${more}` : ''}`)
    }
    lines.push('')
  }
  return lines.join('\n').trim()
}
