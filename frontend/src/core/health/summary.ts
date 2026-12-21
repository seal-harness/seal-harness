import { getHealthChecks, type HealthCheck } from '../api/health'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import type { LiveConnection } from '../stream/live'
import type { HealthOverall } from '../wire/stream'

/** The server's health summary: the worst state, how many checks need attention, and the reason codes. */
export type HealthSummary = { overall: HealthOverall; attention: number; reasons: string[] }

export const needsAttention = (c: HealthCheck): boolean => c.status === 'attention' || c.status === 'failed'

/**
 * The health summary for the top bar. It is read once each time the stream
 * opens (a change may have been missed), then follows `health` frames, which
 * the server sends only when the summary changes. Nothing asks on a timer.
 * A read that started before a frame arrived is dropped.
 */
export function createHealthSummary(ports: Ports, live: LiveConnection): Store<HealthSummary | null> & {
  follow(): () => void
} {
  const store = createStore<HealthSummary | null>(null)
  let latest = 0
  const read = () => {
    const mine = ++latest
    void getHealthChecks(ports).then((r) => {
      if (mine !== latest || !r.ok) return
      store.set({ overall: r.value.overall, attention: r.value.checks.filter(needsAttention).length, reasons: r.value.reasons })
    })
  }
  return {
    get: store.get,
    subscribe: store.subscribe,
    follow() {
      return live.onFrame((f) => {
        if (f.type === 'hello') read()
        else if (f.type === 'health') {
          latest++
          store.set({ overall: f.overall, attention: f.attention, reasons: f.reasons })
        }
      })
    },
  }
}

export type HealthLook = { text: string; tone: 'ok' | 'warn' | 'bad' | 'neutral' }

/**
 * The wording the top bar's status and the status page use. "All systems
 * ready" only when the server says every check that applies is ok; a check
 * that wasn't run is never shown as ready. The word for what is not known is
 * "status", not "health": this says what Seal can see, not a diagnosis.
 */
export function healthLook(s: HealthSummary): HealthLook {
  if (s.overall === 'ok') return { text: 'All systems ready', tone: 'ok' }
  if (s.overall === 'attention') {
    if (s.reasons.length === 1 && s.reasons[0] === 'vault_locked') return { text: 'Vault is locked', tone: 'bad' }
    const n = Math.max(1, s.attention)
    return { text: n === 1 ? '1 thing needs attention' : `${n} things need attention`, tone: 'warn' }
  }
  if (s.reasons.length === 1 && s.reasons[0] === 'channels_not_checked') return { text: 'Status unknown: channels not checked', tone: 'neutral' }
  return { text: 'Status unknown', tone: 'warn' }
}
