import type { ApiError } from '../api/client'
import { getHealthChecks, type CheckStatus, type HealthCheck, type HealthChecks } from '../api/health'
import type { ConnState } from '../connection/socket'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import type { LiveConnection } from '../stream/live'

export type ChecksView =
  | { phase: 'loading'; data?: HealthChecks }
  | { phase: 'ready'; data: HealthChecks }
  | { phase: 'failed'; error: ApiError; data?: HealthChecks }

/**
 * The checks on the health page: read once when the page opens, and once
 * more after a `health` frame or a reconnect, so the rows change by
 * themselves when something changes. A burst of frames causes one read.
 */
export function createHealthChecks(ports: Ports, live: LiveConnection): Store<ChecksView> & { retry(): void; follow(): () => void } {
  const store = createStore<ChecksView>({ phase: 'loading' })
  let running = false
  let again = false
  const load = () => {
    if (running) { again = true; return }
    running = true
    void getHealthChecks(ports).then((r) => {
      running = false
      const data = store.get().data
      store.set(r.ok ? { phase: 'ready', data: r.value } : { phase: 'failed', error: r.error, data })
      if (again) { again = false; load() }
    })
  }
  load()
  return {
    get: store.get,
    subscribe: store.subscribe,
    retry: load,
    follow() {
      const offFrames = live.onFrame((f) => { if (f.type === 'health') load() })
      let wasLive = live.state.get().s === 'live'
      const offState = live.state.subscribe(() => {
        const isLive = live.state.get().s === 'live'
        if (isLive && !wasLive) load()
        wasLive = isLive
      })
      return () => { offFrames(); offState() }
    },
  }
}

/** One row of the health page, in words. `time` formats a server time for the reader: "today 14:03". */
export type CheckRow = {
  id: string
  label: string
  status: CheckStatus
  /** A short strong line for rows that aren't simply working. */
  title: string | null
  detail: string
  /** A word for a row that states a setting rather than whether something works ("Off"). */
  fact: string | null
}

const ORDER = ['access', 'vault', 'provider', 'channels', 'schedules']
const LABELS: Record<string, string> = { access: 'Access', vault: 'Vault', provider: 'Provider', channels: 'Channels', schedules: 'Schedules' }

const n = (v: unknown): number | null => (typeof v === 'number' && Number.isFinite(v) ? v : null)
const plural = (count: number, one: string, many: string) => `${count} ${count === 1 ? one : many}`

/** The sentence for a check, from its fixed code and its counts only. */
function detailFor(c: HealthCheck, time: (iso: string) => string): { title: string | null; detail: string; fact?: string } {
  const at = c.checkedAt ? time(c.checkedAt) : null
  switch (c.code) {
    // A choice the owner made, not a fault: the row says Off, as the top bar does.
    case 'access_open': return { title: 'Access control is off', detail: 'Anyone who can reach this address can use Seal.', fact: 'Off' }
    case 'passkey_required': {
      const keys = n(c.data.passkeys)
      return { title: null, detail: `This page is protected.${keys === null ? '' : ` ${plural(keys, 'passkey is', 'passkeys are')} registered.`}` }
    }
    case 'no_passkeys': return { title: 'No passkeys registered', detail: 'Passkeys are required, but none is registered.' }
    case 'access_not_set_up': return { title: 'Access is not set up', detail: 'Choose who may use this page in Settings, Access.' }
    case 'vault_available': return { title: null, detail: 'Unlocked.' }
    case 'vault_locked': return { title: 'Vault is locked', detail: "Secrets can't be used until it is unlocked." }
    case 'vault_not_set_up': return { title: null, detail: 'No vault is set up.' }
    case 'provider_not_used_yet': return { title: 'Not checked', detail: 'No turn has used the provider since Seal started.' }
    case 'provider_answered': return { title: null, detail: `The provider answered the last request${at ? ` ${at}` : ''}.` }
    case 'no_schedules_on': return { title: null, detail: 'No schedules are on.' }
    case 'scheduler_running': {
      const on = n(c.data.on)
      return { title: null, detail: `The scheduler is running.${on === null ? '' : ` ${plural(on, 'schedule is', 'schedules are')} on.`}` }
    }
    case 'scheduler_not_running': return { title: "The scheduler isn't running", detail: 'Schedules that are on will not start until it runs again.' }
    case 'no_channels': return { title: null, detail: 'No channels are set up.' }
    case 'channels_not_checked': return { title: 'Not checked', detail: "Seal can't check channels yet. This doesn't mean that something is wrong." }
    case 'settings_unreadable': return { title: 'Unknown', detail: "The channel settings couldn't be read." }
    case 'check_failed': return { title: "Couldn't check", detail: 'This check could not be read.' }
  }
  // A provider failure carries the turn's cause code.
  if (c.id === 'provider' && c.status === 'failed') return { title: 'The last request failed', detail: `The provider's last answer${at ? ` ${at}` : ''} was a failure. The session it happened in shows it.` }
  return { title: c.status === 'ok' ? null : 'Unknown', detail: 'This app does not know this result.' }
}

export function checkRows(data: HealthChecks, time: (iso: string) => string): CheckRow[] {
  const rank = (id: string) => { const i = ORDER.indexOf(id); return i < 0 ? ORDER.length : i }
  return [...data.checks]
    .sort((a, b) => rank(a.id) - rank(b.id))
    .map((c) => ({ id: c.id, label: LABELS[c.id] ?? 'Other', status: c.status, fact: null, ...detailFor(c, time) }))
}

/** The browser's own row: whether live updates reach this page. */
export function liveRow(c: ConnState): CheckRow {
  if (c.s === 'live') return { id: 'live', label: 'Live updates', status: 'ok', title: null, detail: 'Connected.', fact: null }
  if (c.s === 'connecting') return { id: 'live', label: 'Live updates', status: 'not_checked', title: 'Connecting…', detail: 'This page updates by itself once connected.', fact: null }
  return { id: 'live', label: 'Live updates', status: 'attention', title: 'Reconnecting', detail: 'Live updates are disconnected. This page may be out of date.', fact: null }
}
